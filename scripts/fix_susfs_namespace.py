#!/usr/bin/env python3
"""Manual fixup for SUSFS patch hunk #1 on fs/namespace.c (sm7635/c/mr).

The upstream SUSFS patch (50_add_susfs_in_gki-android14-6.1.patch) expects
`#include <trace/hooks/blk.h>` after `#include "internal.h"`, but the
Nothing 6.1.172 tree does not carry that include, so hunk #1 fails while the
remaining hunks apply cleanly. This script performs exactly the two
insertions of that hunk so the kernel gets the full SUSFS hook set:

  1. `#include <linux/susfs_def.h>` guarded by CONFIG_KSU_SUSFS, inserted
     after `#include <linux/mnt_idmapping.h>`.
  2. The CONFIG_KSU_SUSFS_SUS_MOUNT extern block (incl. CL_COPY_MNT_NS),
     inserted before the "Maximum number of mounts" comment.

Idempotent: running it twice (or on an already-patched tree) is a no-op.
Must be run from the kernel source root.
"""

from pathlib import Path

p = Path("fs/namespace.c")
t = p.read_text(encoding="utf-8")

inc_anchor = "#include <linux/mnt_idmapping.h>\n"
inc_block = (
    inc_anchor
    + "#ifdef CONFIG_KSU_SUSFS\n"
    + "#include <linux/susfs_def.h>\n"
    + "#endif // #ifdef CONFIG_KSU_SUSFS\n"
)
assert inc_anchor in t, "mnt_idmapping include anchor not found in fs/namespace.c"
if "#include <linux/susfs_def.h>" not in t:
    t = t.replace(inc_anchor, inc_block, 1)

anchor = "/* Maximum number of mounts in a mount namespace */"
block = (
    "#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
    "extern bool susfs_is_current_ksu_domain(void);\n"
    "extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;\n"
    "\n"
    "#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */\n"
    "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
    "\n"
)
assert anchor in t, "mount-count comment anchor not found in fs/namespace.c"
# NOTE: match on the extern DECLARATION, not the function name - after the
# SUSFS patch applies its other hunks, call sites of
# susfs_is_current_ksu_domain() already exist in the file, which would
# false-positive a name-based guard and skip the declaration block.
if "extern bool susfs_is_current_ksu_domain(void);" not in t:
    t = t.replace(anchor, block + anchor, 1)

p.write_text(t, encoding="utf-8")

rej = Path("fs/namespace.c.rej")
if rej.exists():
    rej_text = rej.read_text(encoding="utf-8", errors="replace")
    hunk_headers = [line for line in rej_text.splitlines() if line.startswith("@@")]
    # Only hunk #1 (the include + extern block at the top of the file) is
    # expected to fail on this tree. Every other hunk inserts the actual hook
    # code; if any of those are rejected, hide nothing: leave the .rej in
    # place and fail so CI's rejects check aborts the build.
    known_hunk_only = (
        len(hunk_headers) == 1
        and "#include <linux/susfs_def.h>" in rej_text
        and "CL_COPY_MNT_NS" in rej_text
    )
    if not known_hunk_only:
        raise SystemExit(
            "fix_susfs_namespace: fs/namespace.c.rej contains rejects other than "
            "the known hunk #1; leaving it in place (build will fail):\n"
            + "\n".join(rej_text.splitlines()[:40])
        )
    rej.unlink()
    print("fix_susfs_namespace: removed fs/namespace.c.rej (known hunk #1 only)")

print("fix_susfs_namespace: hunk #1 insertions applied to fs/namespace.c")
