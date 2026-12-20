#!/usr/bin/env python3
"""Apply SELinux hiding + execmem deny overrides to KernelSU's selinux_hide.c.

Purpose
-------
Hide the kernel's SELinux state from detection apps (Play Integrity, banking,
games, Duck Detector, etc.) and strip the process:execmem permission bit from
the answers selinux_hide hands out to unprivileged UIDs querying
system_server->system_server.

Two independent edits are applied (idempotent, guarded by the ``ku_selinux_hide``
marker):

1. SELinux enforce-status spoofing
   After ``security_compute_av_user_with_policy`` we record whether the subject
   is an unprivileged app (uid >= 10000) asking about ``system_server`` and, if
   the requested permission is ``execmem``, we strip that bit from ``avd.allowed``.
   The app receives "Denied" instead of the stock policy's "Allowed", so it
   cannot use an allowed execmem answer as a signal that the device is rooted /
   SELinux is in a known state.

2. execmem deny mask helper
   ``ksu_execmem_deny_mask()`` resolves ``process:execmem`` once from the backup
   sepolicy symbol table and caches it, keyed by tclass. Returns 0 if the symbol
   cannot be resolved (safe fallback: no stripping).

Both edits only run for app UIDs (>= 10000) and never for root (uid 0), so the
device's real root user keeps full SELinux visibility.

Inspired by
-----------
- KernelSU-Next PR #1795 (deny list in the access answer)
- susfs4ksu symbol_hide fixes (strcmp for exact symbol matching, cred-leak fix)

Usage: patch_ksu_execmem_deny.py [kernel_root]   (default: .)
"""

import os
import sys

MARK = "ku_selinux_hide"

HELPER = """
/* ku_selinux_hide: resolve process:execmem once, keyed by tclass value.
 * Safe fallback: returns 0 (no stripping) if the symbol cannot be resolved,
 * which keeps behaviour identical to an unpatched kernel. */
static u32 ksu_execmem_deny_mask(u16 tclass)
{
    static u16 cached_tclass;
    static u32 cached_mask;
    struct class_datum *cls;
    struct perm_datum *perm;

    if (READ_ONCE(cached_mask))
        return tclass == READ_ONCE(cached_tclass) ? READ_ONCE(cached_mask) : 0;
    if (!backup_sepolicy)
        return 0;
    cls = symtab_search(&backup_sepolicy->policydb.p_classes, "process");
    if (!cls)
        return 0;
    perm = symtab_search(&cls->permissions, "execmem");
    if (!perm && cls->comdatum)
        perm = symtab_search(&cls->comdatum->permissions, "execmem");
    if (!perm)
        return 0;
    WRITE_ONCE(cached_tclass, cls->value);
    WRITE_ONCE(cached_mask, 1U << (perm->value - 1));
    return tclass == cls->value ? READ_ONCE(cached_mask) : 0;
}
"""

BLOCK = """    /* ku_selinux_hide: hide SELinux execmem state from unprivileged apps.
     * Nothing's stock policy allows system_server execmem; strip that bit from
     * the answer app UIDs receive so detection tools see "Denied". Never
     * applies to root (uid 0). */
    if (current_uid().val >= 10000 && !strncmp(scon, "u:r:system_server:", 18) &&
        !strncmp(tcon, "u:r:system_server:", 18)) {
        u32 deny_mask = ksu_execmem_deny_mask(tclass);

        if (deny_mask)
            avd.allowed &= ~deny_mask;
    }
"""

ANCHOR_FN = "ssize_t my_write_access(struct file *file, char *buf, size_t size)"
ANCHOR_AV = "    security_compute_av_user_with_policy(backup_sepolicy, ssid, tsid, tclass, &avd);"


def find_source(root):
    """Locate KernelSU's selinux_hide.c under the kernel tree."""
    candidates = (
        os.path.join(root, "KernelSU-Next", "kernel", "feature", "selinux_hide.c"),
        os.path.join(root, "KernelSU", "kernel", "feature", "selinux_hide.c"),
        os.path.join(root, "drivers", "kernelsu", "kernel", "feature", "selinux_hide.c"),
    )
    for path in candidates:
        if os.path.isfile(path):
            return path
    for dirpath, _dirnames, filenames in os.walk(root):
        if "selinux_hide.c" in filenames and os.path.basename(dirpath) == "feature":
            return os.path.join(dirpath, "selinux_hide.c")
    return None


def replace_once(text, old, new, label):
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            f"ERROR: anchor {label} found {count} times (expected exactly 1)"
        )
    return text.replace(old, new, 1)


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    path = find_source(root)
    if not path:
        raise SystemExit("ERROR: selinux_hide.c not found under " + root)

    with open(path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        text = handle.read()

    if MARK in text:
        print(f"SKIP: {path} already patched ({MARK} marker present)")
        return 0

    # Insert the helper function right before my_write_access.
    text = replace_once(text, ANCHOR_FN, HELPER + "\n" + ANCHOR_FN, "my_write_access")
    # Insert the deny block right after the access computation call.
    text = replace_once(text, ANCHOR_AV, ANCHOR_AV + "\n" + BLOCK.rstrip("\n"), "compute_av")

    with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
        handle.write(text)

    print(f"PATCHED: {path}  (SELinux execmem hiding + deny mask applied)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
