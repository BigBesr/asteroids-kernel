# Nothing Phone (3a) / (3a) Pro — Custom Kernel (KernelSU + SUSFS)

> [!WARNING]
> **Personal experiments only.** This repository is my own testing ground for a
> Nothing Phone (3a) kernel: root hiding, SELinux experiments, OrangeFox recovery
> and ODM policy rebuilds, and it's not perfect. It is provided **"as is", with no warranty of any kind**.
> Flashing kernels, recoveries or partitions can brick, wipe or void your device.
> **I am not responsible for anything that happens to your device or data if you
> use this.** Do not use it unless you are prepared to lose the device.

Personal experiments with a custom Android kernel for the **Nothing Phone (3a)/(3a) Pro** — codename **`asteroids`**,
SoC Qualcomm **SM7635** (Snapdragon 7s Gen 3, platform codename `pitti`),
kernel **Linux 6.1.172** (GKI `android14-6.1`).

Built entirely in CI (GitHub Actions) from Nothing's official GPL source — no source
tree is vendored here, only the build pipeline and device packaging.

## Features

- **KernelSU-Next** (pershoot `dev-susfs`, pinned `ca03c0f9`) — kernel-level root with
  `CONFIG_KSU_SUSFS` integration.
- **SUSFS** (susfs4ksu, branch `gki-android14-6.1-dev`, pinned `70a5e440`, v2.4.0) — hide root
  from Play Integrity / banking / games. **Already at the latest commit on the branch**
  (`70a5e440`, 2026-12-18), which includes the symbol_hide `strcmp` exact-match fix,
  the sucompat cred-leak fix, and upstream KernelSU syncs.
- **SELinux hiding** (`scripts/patch_ksu_execmem_deny.py`, KernelSU-Next PR #1795 approach) —
  strips `process:execmem` from the access answer given to unprivileged app UIDs querying
  `system_server -> system_server`, so detection tools see "Denied" and cannot use an
  allowed execmem answer as a root/SELinux signal. Patches the active
  `susfs_sel_write_access()` hook in `security/selinux/selinuxfs.c` when SUSFS is applied
  (falling back to `selinux_hide.c` on non-SUSFS builds). Root (uid 0) always keeps real SELinux visibility.
- **Baseband-guard** (vc-teahouse, pinned `48d9fdea`) — lightweight LSM blocking writes to critical partitions/nodes.
- **BBR** congestion control + `fq` qdisc (network tweaks).
- `TMPFS_XATTR` / `TMPFS_POSIX_ACL` (Mountify support).
- **LTO: none by default** — the stock kernel ships `LTO_NONE` and we reuse the
  stock vendor modules; Thin/Full LTO changes CFI/codegen and makes those modules
  fault at runtime (bootloop). Only use `thin` if you also rebuild the modules.
- Packaged as a flashable **AnyKernel3** zip (boot-partition GKI flash).

## Kernel source

| | |
|---|---|
| Repo | [`NothingOSS/android_kernel_msm-6.1_nothing_sm7635`](https://github.com/NothingOSS/android_kernel_msm-6.1_nothing_sm7635) |
| Branch | `sm7635/c/mr` |
| Version | **6.1.172** (`android14-6.1-keystone-qcom-release.6.1.172+`, NOS 5 Asteroids) |
| Config | **pure `gki_defconfig`** (+ our add-on fragment). The flashable `boot` Image is generic GKI; `vendor/pitti_GKI.config` is for the vendor-module build and must NOT be merged in — doing so bakes Qualcomm drivers into the Image that conflict with the stock `vendor_dlkm` modules and bootloops. |
| Toolchain | AOSP clang `r487747c`, `LLVM=1` (matches `build.config.constants`) |

## SELinux & root hiding — how it works

| Goal | Mechanism | Where |
|------|-----------|-------|
| Hide **root** (KernelSU) from apps | **SUSFS** (susfs4ksu) hides the KSU device, su binary, and KSU symbols from app visibility; `CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS` removes KSU symbols from `/proc/kallsyms`. | `configs/nothing_asteroids_addons.config`, SUSFS patch |
| Hide **SELinux execmem state** | With `CONFIG_KSU_SUSFS=y`, KernelSU-Next skips hooking `selinux_write_op[SEL_ACCESS]` and SUSFS routes access queries to `susfs_sel_write_access()` in `security/selinux/selinuxfs.c`. The patch intercepts `susfs_sel_write_access()` (or `my_write_access()` on non-SUSFS builds) and strips the `process:execmem` bit when an app UID (>= 10000) asks `system_server -> system_server`. | `scripts/patch_ksu_execmem_deny.py` |
| Keep **real root SELinux visibility** | The deny block only applies to `current_uid().val >= 10000`; uid 0 (root) is never affected. | `scripts/patch_ksu_execmem_deny.py` |
| Block `system_server` execmem in ODM policy | Precompiled sepolicy on `/odm` is patched to deny `system_server system_server process execmem`, then the ODM EROFS image is rebuilt with xattrs preserved. | `.github/workflows/odm-rebuild.yml` |

### Verifying the hide works
After flashing and booting:
1. Install **KernelSU-Next Manager** matching the KSU-Next build; confirm root is granted.
2. Install **SUSFS** via a module (as needed) and enable root hiding for target apps.
3. Run **Duck Detector** / Play Integrity API check - the `execmem` answer for `system_server` should now report **Denied** (when `selinux_hide` is enabled in KernelSU-Next Manager, so `ksu_selinux_hide_running` is active).
   *Expected behaviour only: on-device verification is still pending. Previously, the patch targeted
   `my_write_access()` in `selinux_hide.c`, which is never hooked when `CONFIG_KSU_SUSFS=y`.*
4. Confirm root itself still works: `su` / a root checker app should report root as available (SELinux hiding does not disable root).

## Build

Push this repo to GitHub, then run **Actions → “Build Kernel (Nothing 3a Pro / asteroids)” → Run workflow**.
Inputs: `lto` (thin/none), `ksu_repo` (default pershoot KernelSU-Next), `ksu_branch`
(default `ca03c0f9`, a commit/tag/branch ref), `make_release`. Output: an AnyKernel3 zip artifact
(and optionally a Release created by a separate least-privilege `release` job).

The pipeline ([`.github/workflows/build.yml`](.github/workflows/build.yml)):

1. Clones the kernel (`sm7635/c/mr`) and checks the version against `EXPECTED_KERNEL_VER` (`6.1.172`), plus the pinned AOSP clang.
2. Clones KernelSU at the requested `ksu_repo` / `ksu_branch` ref and wires it into
   `drivers/kernelsu` directly (the upstream `kernel/setup.sh` is avoided: it hardcodes its
   own repo and hides a failed checkout).
3. Applies SUSFS (verifying `HEAD == SUSFS_COMMIT`): copies kernel-side files, applies `50_add_susfs_in_gki-android14-6.1.patch`
   (with `scripts/fix_susfs_namespace.py` for the `trace/hooks/blk.h` hunk; it only clears
   `namespace.c.rej` when that known hunk is the sole reject), applies the KernelSU-side
   enable patch automatically when the KernelSU tree has no built-in `CONFIG_KSU_SUSFS`
   (vanilla tiann/forks), drops the GKI protected-exports lists, and fails loudly on any
   remaining `.rej`. Then applies the execmem deny override to `susfs_sel_write_access()` in
   `security/selinux/selinuxfs.c` (falling back to `selinux_hide.c` if SUSFS is absent) via
   `scripts/patch_ksu_execmem_deny.py`.
4. Integrates Baseband-guard at pinned commit `48d9fdea` (symlink + `security/Makefile` +
   `security/Kconfig` wiring; upstream `setup.sh` double-clones, is not idempotent and
   aborts on Ubuntu's `mawk`). `CONFIG_LSM` must contain `baseband_guard`; the step appends
   it and fails if it is missing.
5. Merges `gki_defconfig` + [`configs/nothing_asteroids_addons.config`](configs/nothing_asteroids_addons.config)
   (never `vendor/pitti_GKI.config`).
6. Builds the GKI `Image` (`make … LLVM=1 Image`, LTO none by default, stock `LOCALVERSION`
   suffix so stock vendor modules accept the vermagic).
7. Packs [`anykernel3/anykernel.sh`](anykernel3/anykernel.sh) + `Image` into a flashable zip
   using pinned AnyKernel3 commit `41f04bdb` and the SHA256-verified arm64 Magisk `v31.1` tools.

> **Why plain `make` and not `bazel`?** The repo's `BUILD.bazel` loads `//build/kernel/kleaf`,
> which is **not** in this repo — Qualcomm's bazel/kleaf build needs the full `kernel_platform`
> manifest (prebuilts, external, `build/`). A bare clone can't run it. For a GKI root kernel we
> only need the `Image`, so the pipeline builds it directly and flashes it via AnyKernel3, keeping
> the stock `vendor_dlkm`/modules (they load because we build from Nothing's exact 6.1.172 source).

## ODM policy rebuild
**Make sure to backup your device first if you want to use this yourself.**

[`.github/workflows/odm-rebuild.yml`](.github/workflows/odm-rebuild.yml) rebuilds the `/odm`
EROFS image with a patched `etc/selinux/precompiled_sepolicy` (denies `system_server`
`execmem`). Ubuntu 24.04's `erofs-utils` 1.7.1 cannot extract xattrs, which would strip
every SELinux label from `/odm`; the workflow therefore builds pinned `erofs-utils`
v1.8.10 from source, extracts with `--xattrs --preserve`, preserves the original UUID and
mtimes, checks `precompiled_sepolicy` is a regular file whose `security.selinux` label is
unchanged, and verifies contents, ownership, modes, xattrs (including root `.`), and
explicit presence of non-empty `security.selinux` labels across the extract → `mkfs.erofs`
round trip.

## Flashing

Prerequisites: unlocked bootloader, and you are already rooted (needed to run a
kernel flasher). Back up your current `boot` partition first.

**Use the maintained [fatalcoder524 fork of Kernel Flasher](https://github.com/fatalcoder524/KernelFlasher/releases/latest)** —
*not* the original (capntrips) Kernel Flasher, and not the KernelSU manager's
built-in flasher. On newer A/B devices like the 3a Pro those older AnyKernel3
runners fail partition detection with **"Unable to determine partition. Aborting..."**;
the fork fixes exactly that.

1. Install `KernelFlasher_x.y.z.apk` from the fork above.
2. Flash the AnyKernel3 zip **to the active slot** with it.
3. Install the **KernelSU-Next Manager** app matching the KSU-Next build used by the
   kernel (the manager shows the root version after install), open it to confirm root.
4. Configure SUSFS via a module as needed.

> Only for the 3a Pro (`asteroids`). Device-check is **on**: `anykernel.sh` requires
> `ro.product.device=Asteroids` and aborts on the wrong device.

## TODO / to verify

- **On-device validation** — a green CI run only proves the tree builds. Boot, root and
  SUSFS behaviour are not tested on hardware by CI; back up `boot` and verify with
  `fastboot boot` before flashing.
- **SUSFS pin** — `70a5e440` is already the latest commit on `gki-android14-6.1-dev` (2026-12-18,
  SUSFS v2.4.0). If SUSFS misbehaves, bisect against the previous pinned commit in `build.yml`;
  to advance the pin, update `SUSFS_COMMIT` in both `build.yml` and `build-local.sh` and re-run
  the SUSFS apply step (hunk #1 for `fs/namespace.c` is handled by `scripts/fix_susfs_namespace.py`).
- **BBRv3** — only BBRv1 (`CONFIG_TCP_CONG_BBR`) is a Kconfig option in `android14-6.1`.
  BBRv3 requires patching `net/ipv4/tcp_bbr.c` — not included.
- **Droidspaces-OSS** — evaluated as optional; not integrated.

## Credits

- [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next) — rifsxd
- [KernelSU-Next dev-susfs](https://github.com/pershoot/KernelSU-Next) — pershoot
- [susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu) — simonpunk
- [Baseband-guard](https://github.com/vc-teahouse/Baseband-guard) — vc-teahouse
- [AnyKernel3](https://github.com/osm0sis/AnyKernel3) — osm0sis
- [android_kernel_msm-6.1_nothing_sm7635](https://github.com/NothingOSS/android_kernel_msm-6.1_nothing_sm7635) — Nothing (GPL source)
- Structure/stack inspired by [Origin-Kernel](https://github.com/samakshkambxj/Origin-Kernel) — samakshkambxj
- [asteroids-kernel](https://github.com/poke-anis/asteroids-kernel) — poke-anis (original repo)


## License

GPL-2.0 — inherits the Linux kernel license.
