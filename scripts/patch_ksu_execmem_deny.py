#!/usr/bin/env python3
"""Strip process:execmem from system_server SELinux access queries for app UIDs.

Purpose
-------
When an unprivileged app UID (>= 10000) queries ``system_server -> system_server``
via selinuxfs ``/sys/fs/selinux/access``, strip the ``process:execmem`` bit from
``avd.allowed`` so detection tools (Duck Detector, Play Integrity, banking apps,
etc.) see "Denied". Root (uid 0) is never affected.

Target selection
----------------
* **With SUSFS applied (preferred / active path):**
  Under ``CONFIG_KSU_SUSFS=y``, KernelSU-Next's ``selinux_hide.c`` skips hooking
  ``selinux_write_op[SEL_ACCESS]`` (wrapped in ``#ifndef CONFIG_KSU_SUSFS``), so
  ``my_write_access()`` is never called. Instead, ``susfs4ksu`` routes
  ``[SEL_ACCESS]`` to ``susfs_sel_write_access()`` in
  ``security/selinux/selinuxfs.c``. This script therefore patches
  ``susfs_sel_write_access()`` directly inside ``#ifdef CONFIG_KSU_SUSFS``.

* **Without SUSFS (fallback):**
  If ``security/selinux/selinuxfs.c`` does not contain ``susfs_sel_write_access``,
  the script falls back to patching ``my_write_access()`` in KernelSU's
  ``kernel/feature/selinux_hide.c``.

Concurrency and bounds safety
-----------------------------
* Uses ``rcu_read_lock()`` / ``rcu_dereference(state->policy)`` for the live
  policy lookup (SUSFS path) so a concurrent policy reload cannot free the
  policydb under ``symtab_search()``.
* Uses a ``spin_lock``-protected cache keyed by ``policy->latest_granting``
  (SUSFS path) or ``backup_sepolicy`` pointer (non-SUSFS path), avoiding the
  ARM64 ``READ_ONCE``/``WRITE_ONCE`` ordering race between ``cached_tclass`` and
  ``cached_mask``.
* Validates ``perm->value >= 1 && perm->value <= 32`` and
  ``cls->value >= 1 && cls->value <= 0xffff`` before shifting/caching.

Idempotent: guarded by the ``ku_selinux_hide`` marker.

Usage: patch_ksu_execmem_deny.py [kernel_root]   (default: .)
"""

import os
import sys

MARK = "ku_selinux_hide"

# --- SUSFS path: security/selinux/selinuxfs.c --------------------------------
SELINUXFS_INCLUDE_ANCHOR = '#include "ima.h"\n'
SELINUXFS_INCLUDES = """#include "ima.h"
#ifdef CONFIG_KSU_SUSFS
/* ku_selinux_hide: headers for execmem deny helper */
#include <linux/rcupdate.h>
#include <linux/spinlock.h>
#include "ss/services.h"
#endif /* CONFIG_KSU_SUSFS */
"""

SELINUXFS_ANCHOR_FN = (
    "static ssize_t susfs_sel_write_access(struct file *file, char *buf, size_t size)"
)
SELINUXFS_ANCHOR_AV = (
    "\tsusfs_security_compute_av_user(state, ssid, tsid, tclass, &avd);"
)

SELINUXFS_HELPER = """/* ku_selinux_hide: resolve process:execmem for the active policy generation.
 * Protected by RCU for policy lifetime and a spinlock for the cached entry.
 * Safe fallback: returns 0 (no stripping) if the symbol cannot be resolved. */
static u32 ksu_execmem_deny_mask(struct selinux_state *state, u16 tclass)
{
\tstatic DEFINE_SPINLOCK(cache_lock);
\tstatic bool cached_valid;
\tstatic u32 cached_gen;
\tstatic u16 cached_tclass;
\tstatic u32 cached_mask;
\tstruct selinux_policy *policy;
\tstruct class_datum *cls;
\tstruct perm_datum *perm;
\tu32 gen, mask = 0;
\tu16 cls_val = 0;
\tunsigned long flags;

\trcu_read_lock();
\tpolicy = rcu_dereference(state->policy);
\tif (!policy) {
\t\trcu_read_unlock();
\t\treturn 0;
\t}
\tgen = policy->latest_granting;

\tspin_lock_irqsave(&cache_lock, flags);
\tif (cached_valid && cached_gen == gen) {
\t\tmask = (tclass == cached_tclass) ? cached_mask : 0;
\t\tspin_unlock_irqrestore(&cache_lock, flags);
\t\trcu_read_unlock();
\t\treturn mask;
\t}
\tspin_unlock_irqrestore(&cache_lock, flags);

\tcls = symtab_search(&policy->policydb.p_classes, "process");
\tif (cls && cls->value >= 1 && cls->value <= 0xffff) {
\t\tperm = symtab_search(&cls->permissions, "execmem");
\t\tif (!perm && cls->comdatum)
\t\t\tperm = symtab_search(&cls->comdatum->permissions, "execmem");
\t\tif (perm && perm->value >= 1 && perm->value <= 32) {
\t\t\tcls_val = (u16)cls->value;
\t\t\tmask = 1U << (perm->value - 1);
\t\t}
\t}
\trcu_read_unlock();

\tspin_lock_irqsave(&cache_lock, flags);
\tif (!cached_valid || (s32)(gen - cached_gen) >= 0) {
\t\tcached_gen = gen;
\t\tcached_tclass = cls_val;
\t\tcached_mask = mask;
\t\tcached_valid = true;
\t}
\tspin_unlock_irqrestore(&cache_lock, flags);
\treturn (tclass == cls_val) ? mask : 0;
}
"""

SELINUXFS_BLOCK = """\t/* ku_selinux_hide: strip system_server -> system_server process:execmem
\t * from the access answer handed to unprivileged app UIDs (>= 10000).
\t * Never applies to root (uid 0). */
\tif (current_uid().val >= 10000 &&
\t    !strncmp(scon, "u:r:system_server:", 18) &&
\t    !strncmp(tcon, "u:r:system_server:", 18)) {
\t\tu32 deny_mask = ksu_execmem_deny_mask(state, tclass);

\t\tif (deny_mask)
\t\t\tavd.allowed &= ~deny_mask;
\t}"""

# --- Non-SUSFS fallback path: KernelSU kernel/feature/selinux_hide.c ---------
KSU_INCLUDE_ANCHOR = "#include <linux/mutex.h>\n"
KSU_INCLUDES = "#include <linux/mutex.h>\n#include <linux/spinlock.h> /* ku_selinux_hide */\n"
KSU_ANCHOR_FN = "ssize_t my_write_access(struct file *file, char *buf, size_t size)"
KSU_ANCHOR_AV = "    security_compute_av_user_with_policy(backup_sepolicy, ssid, tsid, tclass, &avd);"

KSU_HELPER = """/* ku_selinux_hide: resolve process:execmem from backup_sepolicy (non-SUSFS path).
 * Uses a spinlock-protected cache keyed by policy pointer and bounds-checks
 * perm/class values. Safe fallback: returns 0 if unresolved. */
static u32 ksu_execmem_deny_mask(u16 tclass)
{
    static DEFINE_SPINLOCK(cache_lock);
    static struct selinux_policy *cached_pol;
    static u16 cached_tclass;
    static u32 cached_mask;
    struct selinux_policy *pol = backup_sepolicy;
    struct class_datum *cls;
    struct perm_datum *perm;
    u32 mask = 0;
    u16 cls_val = 0;
    unsigned long flags;

    if (!pol)
        return 0;

    spin_lock_irqsave(&cache_lock, flags);
    if (cached_pol == pol) {
        mask = (tclass == cached_tclass) ? cached_mask : 0;
        spin_unlock_irqrestore(&cache_lock, flags);
        return mask;
    }
    spin_unlock_irqrestore(&cache_lock, flags);

    cls = symtab_search(&pol->policydb.p_classes, "process");
    if (cls && cls->value >= 1 && cls->value <= 0xffff) {
        perm = symtab_search(&cls->permissions, "execmem");
        if (!perm && cls->comdatum)
            perm = symtab_search(&cls->comdatum->permissions, "execmem");
        if (perm && perm->value >= 1 && perm->value <= 32) {
            cls_val = (u16)cls->value;
            mask = 1U << (perm->value - 1);
        }
    }

    spin_lock_irqsave(&cache_lock, flags);
    cached_pol = pol;
    cached_tclass = cls_val;
    cached_mask = mask;
    spin_unlock_irqrestore(&cache_lock, flags);
    return (tclass == cls_val) ? mask : 0;
}
"""

KSU_BLOCK = """    /* ku_selinux_hide: strip system_server -> system_server process:execmem
     * from the access answer handed to unprivileged app UIDs (>= 10000).
     * Never applies to root (uid 0). */
    if (current_uid().val >= 10000 && !strncmp(scon, "u:r:system_server:", 18) &&
        !strncmp(tcon, "u:r:system_server:", 18)) {
        u32 deny_mask = ksu_execmem_deny_mask(tclass);

        if (deny_mask)
            avd.allowed &= ~deny_mask;
    }"""


def find_selinux_hide_source(root):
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


def read_text(path):
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        return handle.read()


def write_text(path, text):
    with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
        handle.write(text)


def patch_susfs_selinuxfs(path):
    text = read_text(path)
    if MARK in text:
        print(f"SKIP: {path} already patched ({MARK} marker present)")
        return 0

    text = replace_once(text, SELINUXFS_INCLUDE_ANCHOR, SELINUXFS_INCLUDES, "ima.h include")
    text = replace_once(text, SELINUXFS_ANCHOR_FN, SELINUXFS_HELPER + "\n" + SELINUXFS_ANCHOR_FN, "susfs_sel_write_access")
    text = replace_once(text, SELINUXFS_ANCHOR_AV, SELINUXFS_ANCHOR_AV + "\n" + SELINUXFS_BLOCK, "susfs_security_compute_av_user")
    write_text(path, text)
    print(f"PATCHED: {path} (SUSFS active path: susfs_sel_write_access)")
    return 0


def patch_ksu_selinux_hide(path):
    text = read_text(path)
    if MARK in text:
        print(f"SKIP: {path} already patched ({MARK} marker present)")
        return 0

    text = replace_once(text, KSU_INCLUDE_ANCHOR, KSU_INCLUDES, "mutex.h include")
    text = replace_once(text, KSU_ANCHOR_FN, KSU_HELPER + "\n" + KSU_ANCHOR_FN, "my_write_access")
    text = replace_once(text, KSU_ANCHOR_AV, KSU_ANCHOR_AV + "\n" + KSU_BLOCK, "compute_av")
    write_text(path, text)
    print(f"PATCHED: {path} (non-SUSFS fallback path: my_write_access)")
    return 0


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    selinuxfs = os.path.join(root, "security", "selinux", "selinuxfs.c")
    if os.path.isfile(selinuxfs) and SELINUXFS_ANCHOR_FN in read_text(selinuxfs):
        return patch_susfs_selinuxfs(selinuxfs)

    ksu_hide = find_selinux_hide_source(root)
    if not ksu_hide:
        raise SystemExit(
            f"ERROR: neither SUSFS-patched {selinuxfs} nor selinux_hide.c found under {root}"
        )
    return patch_ksu_selinux_hide(ksu_hide)


if __name__ == "__main__":
    sys.exit(main())
