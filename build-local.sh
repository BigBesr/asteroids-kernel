#!/usr/bin/env bash
# Local build, mirrors .github/workflows/build.yml. Run inside WSL2 Ubuntu.
#   ./build-local.sh [thin|none]
# Re-runs are fast: toolchain/kernel/susfs are cached, ccache speeds recompiles.
# Force a clean tree with:  CLEAN=1 ./build-local.sh
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(pwd)
LTO="${1:-none}"   # default none: matches stock kernel so stock vendor modules stay CFI/ABI-compatible

# --- same knobs as the workflow ----------------------------------------------
KERNEL_REPO=https://github.com/NothingOSS/android_kernel_msm-6.1_nothing_sm7635
KERNEL_BRANCH=sm7635/c/mr
EXPECTED_KERNEL_VER=6.1.172
CLANG_URL=https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/android14-release/clang-r487747c.tar.gz
SUSFS_REPO=https://gitlab.com/simonpunk/susfs4ksu
SUSFS_BRANCH=gki-android14-6.1-dev
SUSFS_COMMIT=70a5e44087316611021e9cc355e6c19d5c01a1d2   # 2026-12-18 sync (SUSFS v2.4.0), keep in sync with build.yml
BBGUARD_REPO=https://github.com/vc-teahouse/Baseband-guard
BBGUARD_COMMIT=48d9fdea643bcb41d204541400e9d8656b97a54f   # pinned 2026-11-23 main, keep in sync with build.yml
ANYKERNEL_REPO=https://github.com/osm0sis/AnyKernel3
ANYKERNEL_COMMIT=41f04bdb4ee30a44e429c2c1131d5e8bb32b15f1   # pinned 2026-10-27 master, keep in sync with build.yml
MAGISK_VERSION=v31.1   # source of the arm64 busybox/magiskboot/magiskpolicy binaries
MAGISK_SHA256=89cefac0a318afa39fb3880c45c87b036c05bc1ebf02a7a715b7f8d7c26ac6e7
KSU_REPO="${KSU_REPO:-https://github.com/pershoot/KernelSU-Next}"
KSU_BRANCH="${KSU_BRANCH:-ca03c0f9b08dbf74694f3f5480bb39c9df3c43f2}"  # dev-susfs commit (CONFIG_KSU_SUSFS), same as build.yml default
# Default SUSFS to follow KSU so `KSU=0 ./build-local.sh` produces a clean baseline.
KSU="${KSU:-1}"
SUSFS="${SUSFS:-$KSU}"
BBG="${BBG:-1}"

W="$ROOT/build"                 # all working files live here
[ "${CLEAN:-0}" = "1" ] && rm -rf "$W"
mkdir -p "$W"

# --- deps (idempotent) -------------------------------------------------------
sudo apt-get update -qq
sudo apt-get install -y -qq --no-install-recommends \
  bc bison flex libssl-dev make gcc git zip curl patch python3 python-is-python3 \
  libelf-dev cpio ccache build-essential zstd lz4 file dwarves unzip
export PATH="/usr/lib/ccache:$PATH" CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"

# --- toolchain (cached) ------------------------------------------------------
if [ ! -x "$W/toolchain/clang/bin/clang" ]; then
  mkdir -p "$W/toolchain/clang"
  curl -fLSs "$CLANG_URL" -o "$W/clang.tar.gz"
  file "$W/clang.tar.gz" | grep -q gzip || { echo "CLANG_URL not a gzip"; exit 1; }
  tar -C "$W/toolchain/clang" -xzf "$W/clang.tar.gz"
fi
export PATH="$W/toolchain/clang/bin:$PATH"
clang --version | head -1

# --- kernel + integrations (only on first run) -------------------------------
K="$W/kernel"
if [ ! -d "$K" ]; then
  rm -f "$W/.integrated"
  git clone --depth=1 -b "$KERNEL_BRANCH" "$KERNEL_REPO" "$K"
elif [ ! -f "$W/.integrated" ]; then
  echo "ERROR: $K exists but a previous integration did not finish." >&2
  echo "       Re-run with CLEAN=1 to rebuild from a fresh clone." >&2
  exit 1
fi
KVER=$(make -C "$K" -s kernelversion)
echo "Kernel version: $KVER"
if [ "$KVER" != "$EXPECTED_KERNEL_VER" ]; then
  echo "WARN: kernel version is $KVER (expected $EXPECTED_KERNEL_VER); check hardcoded LOCALVERSION" >&2
fi

if [ ! -f "$W/.integrated" ]; then
  cd "$K"
  # KernelSU (skipped when KSU=0 -> plain stock-config baseline). Cloned and
  # wired directly at the requested ref; upstream kernel/setup.sh hardcodes its
  # own repo and hides a failed checkout behind "|| echo".
  if [ "$KSU" = 1 ]; then
    git init -q KernelSU
    git -C KernelSU remote add origin "$KSU_REPO"
    git -C KernelSU fetch --depth=1 origin "$KSU_BRANCH"
    git -C KernelSU checkout -q --detach FETCH_HEAD
    ACTUAL=$(git -C KernelSU rev-parse HEAD)
    if [[ "$KSU_BRANCH" =~ ^[0-9a-f]{40}$ ]] && [ "$ACTUAL" != "$KSU_BRANCH" ]; then
      echo "ERROR: KernelSU checkout mismatch: wanted $KSU_BRANCH, got $ACTUAL" >&2
      exit 1
    fi
    test -f KernelSU/kernel/Kconfig
    ln -sfn ../KernelSU/kernel drivers/kernelsu
    grep -q 'kernelsu' drivers/Makefile || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
    grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || sed -i '/^endmenu$/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
    test -f drivers/kernelsu/Kconfig
  fi
  # SUSFS (defaults to KSU; skipped when SUSFS=0 so KSU=0 gives a clean tree)
  if [ "$SUSFS" = 1 ]; then
    git clone -b "$SUSFS_BRANCH" "$SUSFS_REPO" "$W/susfs4ksu"
    git -C "$W/susfs4ksu" checkout "$SUSFS_COMMIT"
    ACTUAL=$(git -C "$W/susfs4ksu" rev-parse HEAD)
    if [ "$ACTUAL" != "$SUSFS_COMMIT" ]; then
      echo "ERROR: SUSFS checkout mismatch: wanted $SUSFS_COMMIT, got $ACTUAL" >&2
      exit 1
    fi
    cp "$W"/susfs4ksu/kernel_patches/fs/* fs/
    cp "$W"/susfs4ksu/kernel_patches/include/linux/* include/linux/
    if [ "$KSU" = 1 ]; then
      # KernelSU-Next already carries CONFIG_KSU_SUSFS in kernel/Kconfig;
      # vanilla KernelSU and forks (tiann) need this SUSFS-side patch.
      if ! grep -q 'config KSU_SUSFS' KernelSU/kernel/Kconfig; then
        echo "KernelSU tree has no built-in SUSFS support; applying the susfs4ksu KernelSU patch"
        patch -d KernelSU -p1 --forward --batch < "$W/susfs4ksu/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"
      fi
    fi
    if ! patch -p1 --forward --batch < "$W/susfs4ksu/kernel_patches/50_add_susfs_in_gki-android14-6.1.patch"; then
      echo "WARN: SUSFS patch returned non-zero (hunk #1 is fixed below; .rej check is authoritative)"
    fi
    # sm7635/c/mr dropped <trace/hooks/blk.h> from fs/namespace.c -> fix hunk #1.
    python3 "$ROOT/scripts/fix_susfs_namespace.py"
    # Protected-exports lists make stock vendor modules (WiFi) refuse to load.
    rm -f android/abi_gki_protected_exports_aarch64 android/abi_gki_protected_exports_x86_64
    # A half-applied SUSFS patch builds a kernel that reports SUSFS but hooks nothing.
    if [ -n "$(find . -name '*.rej' -print -quit)" ]; then
      echo "ERROR: SUSFS patch rejects:"
      find . -name '*.rej' | head -20
      exit 1
    fi
    test -f fs/susfs.c
  fi
  # Baseband-guard (skipped when BBG=0). Wired manually at a pinned commit:
  # upstream setup.sh double-clones, is not idempotent and dies on mawk.
  if [ "$BBG" = 1 ]; then
    git clone -q "$BBGUARD_REPO" Baseband-guard
    git -C Baseband-guard checkout -q "$BBGUARD_COMMIT"
    ACTUAL=$(git -C Baseband-guard rev-parse HEAD)
    [ "$ACTUAL" = "$BBGUARD_COMMIT" ] || { echo "ERROR: Baseband-guard checkout mismatch: wanted $BBGUARD_COMMIT, got $ACTUAL" >&2; exit 1; }
    ln -sfn ../Baseband-guard security/baseband-guard
    grep -q 'baseband-guard' security/Makefile || printf '\nobj-$(CONFIG_BBG) += baseband-guard/\n' >> security/Makefile
    if ! grep -q 'security/baseband-guard/Kconfig' security/Kconfig; then
      # Insert before the last endmenu (same as setup.sh, minus gawk-isms).
      awk '
        { line[NR] = $0 }
        END {
          last = 0
          for (i = 1; i <= NR; i++) if (line[i] ~ /^endmenu[[:space:]]*$/) last = i
          for (i = 1; i <= NR; i++) {
            if (i == last) print "source \"security/baseband-guard/Kconfig\""
            print line[i]
          }
        }
      ' security/Kconfig > security/Kconfig.tmp
      mv security/Kconfig.tmp security/Kconfig
    fi
    test -f security/baseband-guard/Kconfig
  fi
  # Strip system_server execmem from the answer app UIDs get.
  # Runs after SUSFS so it patches the active susfs_sel_write_access() hook in
  # security/selinux/selinuxfs.c (falls back to selinux_hide.c if SUSFS=0).
  if [ "$KSU" = 1 ]; then
    python3 "$ROOT/scripts/patch_ksu_execmem_deny.py" "$K"
  fi
  {
    echo "KSU=$KSU SUSFS=$SUSFS BBG=$BBG"
    echo "PINS KSU_REPO=$KSU_REPO KSU_BRANCH=$KSU_BRANCH SUSFS_COMMIT=$SUSFS_COMMIT BBG_COMMIT=$BBGUARD_COMMIT"
  } > "$W/.integrated"
fi
cd "$K"

# The cached tree can only disable features it was integrated with.
if [ "$KSU" = 1 ] && ! grep -q 'KSU=1' "$W/.integrated"; then
  echo "ERROR: cached tree was integrated with KSU=0; re-run with CLEAN=1" >&2; exit 1
fi
if [ "$SUSFS" = 1 ] && ! grep -q 'SUSFS=1' "$W/.integrated"; then
  echo "ERROR: cached tree was integrated with SUSFS=0; re-run with CLEAN=1" >&2; exit 1
fi
if [ "$BBG" = 1 ] && ! grep -q 'BBG=1' "$W/.integrated"; then
  echo "ERROR: cached tree was integrated with BBG=0; re-run with CLEAN=1" >&2; exit 1
fi
PINS="PINS KSU_REPO=$KSU_REPO KSU_BRANCH=$KSU_BRANCH SUSFS_COMMIT=$SUSFS_COMMIT BBG_COMMIT=$BBGUARD_COMMIT"
if ! grep -qxF "$PINS" "$W/.integrated"; then
  echo "ERROR: cached tree was integrated with different pins; re-run with CLEAN=1" >&2; exit 1
fi

# --- defconfig ---------------------------------------------------------------
mkdir -p out
# PURE gki_defconfig — do NOT merge vendor/pitti_GKI.config. That fragment bakes
# Qualcomm vendor drivers (DMABUF heaps, minidump, RPMCC, gunyah, QTEE...) into
# the Image; the stock boot kernel is plain GKI and those drivers live in the
# stock vendor_dlkm modules. Baking them in double-registers against those
# modules -> HALs fail -> bootloop. The flashable GKI Image must stay generic.
bash scripts/kconfig/merge_config.sh -m -O out \
  arch/arm64/configs/gki_defconfig \
  "$ROOT/configs/nothing_asteroids_addons.config"
case "$LTO" in
  none) ./scripts/config --file out/.config -d LTO_CLANG_THIN -d LTO_CLANG_FULL -e LTO_NONE ;;
  thin) ./scripts/config --file out/.config -e LTO_CLANG_THIN -d LTO_CLANG_FULL -d LTO_NONE ;;
  *) echo "ERROR: unsupported LTO mode: $LTO (use none|thin)" >&2; exit 1 ;;
esac
# Stock release has no -g<sha> suffix; CONFIG_LOCALVERSION_AUTO appends one
# from the kernel git checkout and changes the vermagic.
./scripts/config --file out/.config -d LOCALVERSION_AUTO
# Bisect toggles (config-only; works on the cached tree). Default on.
#   BBG=0   -> drop baseband_guard LSM         (prime bootloop suspect)
#   SUSFS=0 -> drop SUSFS hooks
[ "$KSU" = 1 ]   || ./scripts/config --file out/.config -d KSU -d KSU_SUSFS
[ "$BBG" = 1 ]   || ./scripts/config --file out/.config -d BBG
[ "$SUSFS" = 1 ] || ./scripts/config --file out/.config -d KSU_SUSFS
make O=out ARCH=arm64 LLVM=1 olddefconfig
CUR_LSM=$(sed -n 's/^CONFIG_LSM="\(.*\)"$/\1/p' out/.config)
if [ "$BBG" = 1 ]; then
  [ -n "$CUR_LSM" ] || { echo 'ERROR: CONFIG_LSM empty after olddefconfig - cannot register baseband_guard' >&2; exit 1; }
  if ! echo "$CUR_LSM" | grep -qw baseband_guard; then
    ./scripts/config --file out/.config --set-str LSM "${CUR_LSM},baseband_guard"
  fi
fi
make O=out ARCH=arm64 LLVM=1 olddefconfig
echo "toggles: BBG=$BBG SUSFS=$SUSFS | $(grep -E '^CONFIG_(BBG|KSU_SUSFS)=' out/.config | tr '\n' ' ')"
if [ "$KSU" = 1 ]; then
  grep -qx 'CONFIG_KSU=y' out/.config || { echo 'ERROR: CONFIG_KSU=y missing' >&2; exit 1; }
  if [ "$SUSFS" = 1 ]; then
    grep -qx 'CONFIG_KSU_SUSFS=y' out/.config || { echo 'ERROR: CONFIG_KSU_SUSFS=y missing' >&2; exit 1; }
  fi
fi
if [ "$BBG" = 1 ]; then
  grep -q '^CONFIG_LSM=".*baseband_guard' out/.config || { echo 'ERROR: baseband_guard missing from CONFIG_LSM' >&2; exit 1; }
  grep -qx 'CONFIG_BBG=y' out/.config || { echo 'ERROR: CONFIG_BBG=y missing' >&2; exit 1; }
fi

# --- build -------------------------------------------------------------------
# Match the stock uname suffix exactly so stock vendor modules accept this
# kernel (vermagic). Strip the -dirty tag from our patches too.
sed -i "s/printf '%s' -dirty/printf '%s' ''/" scripts/setlocalversion
# In-tree libbpf breaks under modern host GCC (-Werror on a const discard).
python3 "$ROOT/scripts/fix_libbpf.py"
make -j"$(nproc)" O=out ARCH=arm64 LLVM=1 WERROR=0 CC="ccache clang" \
  LOCALVERSION="-android14-11-g4538f521463f-ab16467005" \
  Image
ls -lh out/arch/arm64/boot/Image

# --- package -----------------------------------------------------------------
AK="$W/ak3"
rm -rf "$AK"
git init -q "$AK"
git -C "$AK" remote add origin "$ANYKERNEL_REPO"
git -C "$AK" fetch --depth=1 origin "$ANYKERNEL_COMMIT"
git -C "$AK" checkout -q --detach FETCH_HEAD
ACTUAL=$(git -C "$AK" rev-parse HEAD)
[ "$ACTUAL" = "$ANYKERNEL_COMMIT" ] || { echo "ERROR: AnyKernel3 checkout mismatch: wanted $ANYKERNEL_COMMIT, got $ACTUAL" >&2; exit 1; }
# Swap AnyKernel3's 32-bit tools for the official arm64 binaries from the pinned
# Magisk release (the 3a Pro has no 32-bit userspace -> "busybox setup failed").
MAGISK_STAMP="$W/magisk_x/.version"
if [ ! -f "$MAGISK_STAMP" ] || [ "$(cat "$MAGISK_STAMP")" != "${MAGISK_VERSION}:${MAGISK_SHA256}" ]; then
  rm -rf "$W/magisk_x"
  curl -fLSs "https://github.com/topjohnwu/Magisk/releases/download/${MAGISK_VERSION}/Magisk-${MAGISK_VERSION}.apk" -o "$W/magisk.apk"
  echo "${MAGISK_SHA256}  $W/magisk.apk" | sha256sum -c -
  unzip -o -q "$W/magisk.apk" 'lib/arm64-v8a/*' -d "$W/magisk_x"
  echo "${MAGISK_VERSION}:${MAGISK_SHA256}" > "$MAGISK_STAMP"
fi
for pair in magiskboot:libmagiskboot.so busybox:libbusybox.so magiskpolicy:libmagiskpolicy.so; do
  name=${pair%%:*}
  lib=${pair##*:}
  cp "$W/magisk_x/lib/arm64-v8a/$lib" "$AK/tools/$name"
  chmod +x "$AK/tools/$name"
  if ! file "$AK/tools/$name" | grep -q 'ARM aarch64'; then
    echo "ERROR: $AK/tools/$name is not an arm64 binary" >&2
    file "$AK/tools/$name"
    exit 1
  fi
done
cp "$ROOT/anykernel3/anykernel.sh" "$AK/anykernel.sh"
cp out/arch/arm64/boot/Image "$AK/Image"
NAME="Nothing3aPro-asteroids-KernelSU-SUSFS-$(date +%Y%m%d-%H%M)"
( cd "$AK" && rm -rf .git .github && zip -qr9 "$ROOT/${NAME}.zip" . -x '*.git*' )
echo "==> $ROOT/${NAME}.zip"
