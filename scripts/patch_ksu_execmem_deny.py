#!/usr/bin/env python3
"""Apply a minimal execmem deny override to KernelSU's selinux_hide.c.

Based on the approach of KernelSU-Next PR #1795 (deny list in the access
answer). This version is deliberately minimal: when an app UID queries
"system_server system_server process", the process:execmem permission bit is
stripped from the answer that selinux_hide hands out, so Duck Detector sees
"Denied" instead of the stock policy's "Allowed".

The edit is idempotent (marker `ku_execmem_deny`) and fails loudly if the
anchors are not found exactly once.

Usage: patch_ksu_execmem_deny.py [kernel_root]   (default: .)
"""

import os
import sys

MARK = "ku_execmem_deny"

HELPER = """
/* ku_execmem_deny: resolve process:execmem once, keyed by tclass value. */
static u32 ksu_execmem_deny_mask(u16 tclass)
{
    static u16 cached_tclass;
    static u32 cached_mask;
    struct class_datum *cls;
    struct perm_datum *perm;

    if (READ_ONCE(cached_mask))
        return tclass == READ_ONCE(cached_tclass) ? READ_ONCE(cached_mask) : 0;
    if (!backup_sepolicy) {
        pr_err("selinux_hide: execmem: no backup policy\\n");
        return 0;
    }
    cls = symtab_search(&backup_sepolicy->policydb.p_classes, "process");
    if (!cls) {
        pr_err("selinux_hide: execmem: no process class\\n");
        return 0;
    }
    perm = symtab_search(&cls->permissions, "execmem");
    if (!perm && cls->comdatum)
        perm = symtab_search(&cls->comdatum->permissions, "execmem");
    if (!perm) {
        pr_err("selinux_hide: execmem: no execmem perm\\n");
        return 0;
    }
    WRITE_ONCE(cached_tclass, cls->value);
    WRITE_ONCE(cached_mask, 1U << (perm->value - 1));
    pr_err("selinux_hide: execmem tclass=%u mask=0x%x\\n", cls->value, READ_ONCE(cached_mask));
    return tclass == cls->value ? READ_ONCE(cached_mask) : 0;
}
"""

BLOCK = """    /* ku_execmem_deny: Nothing's stock policy allows system_server execmem;
     * strip that bit from the answer app UIDs receive. */
    pr_err("selinux_hide: execmem probe uid=%d tclass=%u scon=%s tcon=%s\\n",
           current_uid().val, tclass, scon, tcon);
    if (!strncmp(scon, "u:r:system_server:", 18) && !strncmp(tcon, "u:r:system_server:", 18)) {
        u32 deny_mask = ksu_execmem_deny_mask(tclass);

        pr_err("selinux_hide: execmem mask=0x%x allowed_before=0x%x\\n", deny_mask, avd.allowed);
        if (deny_mask)
            avd.allowed &= ~deny_mask;
    }
"""

ANCHOR_FN = "ssize_t my_write_access(struct file *file, char *buf, size_t size)"
ANCHOR_AV = "    security_compute_av_user_with_policy(backup_sepolicy, ssid, tsid, tclass, &avd);"


def find_source(root):
    for rel in ("KernelSU-Next/kernel/feature/selinux_hide.c", "KernelSU/kernel/feature/selinux_hide.c"):
        path = os.path.join(root, rel)
        if os.path.isfile(path):
            return path
    for dirpath, _dirnames, filenames in os.walk(root):
        if "selinux_hide.c" in filenames and os.path.basename(dirpath) == "feature":
            return os.path.join(dirpath, "selinux_hide.c")
    return None


def replace_once(text, old, new, label):
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"ERROR: anchor {label} found {count} times (expected 1)")
    return text.replace(old, new, 1)


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    path = find_source(root)
    if not path:
        raise SystemExit("ERROR: selinux_hide.c not found under " + root)
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        text = handle.read()
    if MARK in text:
        print(f"SKIP: {path} already patched")
        return 0
    text = replace_once(text, ANCHOR_FN, HELPER + "\n" + ANCHOR_FN, "my_write_access")
    text = replace_once(text, ANCHOR_AV, ANCHOR_AV + "\n" + BLOCK.rstrip("\n"), "compute_av")
    with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
        handle.write(text)
    print(f"PATCHED: {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
