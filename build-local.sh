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
CLANG_URL=https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/android14-release/clang-r487747c.tar.gz
SUSFS_REPO=https://gitlab.com/simonpunk/susfs4ksu
SUSFS_BRANCH=gki-android14-6.1-dev
SUSFS_COMMIT=70a5e44087316611021e9cc355e6c19d5c01a1d2   # 2026-12-18 sync (SUSFS v2.4.0), keep in sync with build.yml
BBGUARD_REPO=https://github.com/vc-teahouse/Baseband-guard
ANYKERNEL_REPO=https://github.com/osm0sis/AnyKernel3
KSU_REPO=https://github.com/pershoot/KernelSU-Next
KSU_BRANCH=ca03c0f9b08dbf74694f3f5480bb39c9df3c43f2  # dev-susfs commit (CONFIG_KSU_SUSFS), same as build.yml default

W="$ROOT/build"                 # all working files live here
[ "${CLEAN:-0}" = "1" ] && rm -rf "$W"
mkdir -p "$W"

# --- deps (idempotent) -------------------------------------------------------
sudo apt-get update -qq
sudo apt-get install -y -qq --no-install-recommends \
  bc bison flex libssl-dev make gcc git zip curl python3 python-is-python3 \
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
  git clone --depth=1 -b "$KERNEL_BRANCH" "$KERNEL_REPO" "$K"
  cd "$K"
  # KernelSU-Next (skipped when KSU=0 -> plain stock-config baseline)
  if [ "${KSU:-1}" = 1 ]; then
    KSU_RAW=$(echo "$KSU_REPO" | sed 's#https://github.com/#https://raw.githubusercontent.com/#')
    curl -fLSs "$KSU_RAW/${KSU_BRANCH}/kernel/setup.sh" -o "$W/ksu-setup.sh"
    head -1 "$W/ksu-setup.sh" | grep -q '^#!' || { echo "setup.sh is not a shell script"; exit 1; }
    bash "$W/ksu-setup.sh" "$KSU_BRANCH"
    # Strip system_server execmem from the answer app UIDs get (PR #1795 approach)
    python3 "$ROOT/scripts/patch_ksu_execmem_deny.py" "$K"
  fi
  # SUSFS (skipped when SUSFS=0 so CLEAN=1 SUSFS=0 gives a patch-free tree)
  if [ "${SUSFS:-1}" = 1 ]; then
    git clone -b "$SUSFS_BRANCH" "$SUSFS_REPO" "$W/susfs4ksu"
    git -C "$W/susfs4ksu" checkout "$SUSFS_COMMIT"
    cp "$W"/susfs4ksu/kernel_patches/fs/* fs/
    cp "$W"/susfs4ksu/kernel_patches/include/linux/* include/linux/
    if [ "${KSU:-1}" = 1 ] && echo "$KSU_REPO" | grep -q 'tiann/KernelSU'; then
      # KernelSU-side SUSFS enablement (adds CONFIG_KSU_SUSFS*, replaces sucompat).
      # KernelSU-Next carries its own SUSFS support, so this is tiann-only.
      cp "$W/susfs4ksu/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch" KernelSU/
      ( cd KernelSU && patch -p1 < 10_enable_susfs_for_ksu.patch )
    fi
    if ! patch -p1 --forward < "$W/susfs4ksu/kernel_patches/50_add_susfs_in_gki-android14-6.1.patch"; then
      echo "WARN: SUSFS patch returned non-zero (hunk #1 is fixed below; .rej check is authoritative)"
    fi
    # sm7635/c/mr dropped <trace/hooks/blk.h> from fs/namespace.c -> fix hunk #1.
    python3 "$ROOT/scripts/fix_susfs_namespace.py"
    # Protected-exports lists make stock vendor modules (WiFi) refuse to load.
    rm -f android/abi_gki_protected_exports_aarch64 android/abi_gki_protected_exports_x86_64
    # A half-applied SUSFS patch builds a kernel that reports SUSFS but hooks nothing.
    if find . -name '*.rej' | grep -q .; then
      echo "ERROR: SUSFS patch rejects:"
      find . -name '*.rej' | head -20
      exit 1
    fi
  fi
  # Baseband-guard (skipped when BBG=0)
  if [ "${BBG:-1}" = 1 ]; then
    git clone --depth=1 "$BBGUARD_REPO" "$W/Baseband-guard"
    [ -f "$W/Baseband-guard/setup.sh" ] && bash "$W/Baseband-guard/setup.sh" || echo "WARN: bbg setup"
  fi
fi
cd "$K"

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
esac
# Stock release has no -g<sha> suffix; CONFIG_LOCALVERSION_AUTO appends one
# from the kernel git checkout and changes the vermagic.
./scripts/config --file out/.config -d LOCALVERSION_AUTO
# Bisect toggles (config-only; works on the cached tree). Default on.
#   BBG=0   -> drop baseband_guard LSM         (prime bootloop suspect)
#   SUSFS=0 -> drop SUSFS hooks
[ "${KSU:-1}" = 1 ]   || ./scripts/config --file out/.config -d KSU -d KSU_SUSFS
[ "${BBG:-1}" = 1 ]   || ./scripts/config --file out/.config -d BBG
[ "${SUSFS:-1}" = 1 ] || ./scripts/config --file out/.config -d KSU_SUSFS
make O=out ARCH=arm64 LLVM=1 olddefconfig
CUR_LSM=$(sed -n 's/^CONFIG_LSM="\(.*\)"$/\1/p' out/.config)
if [ "${BBG:-1}" = 1 ] && [ -n "$CUR_LSM" ] && ! echo "$CUR_LSM" | grep -qw baseband_guard; then
  ./scripts/config --file out/.config --set-str LSM "${CUR_LSM},baseband_guard"
fi
make O=out ARCH=arm64 LLVM=1 olddefconfig
echo "toggles: BBG=${BBG:-1} SUSFS=${SUSFS:-1} | $(grep -E '^CONFIG_(BBG|KSU_SUSFS)=' out/.config | tr '\n' ' ')"
if [ "${KSU:-1}" = 1 ]; then
  grep -qx 'CONFIG_KSU=y' out/.config || { echo 'ERROR: CONFIG_KSU=y missing'; exit 1; }
  if [ "${SUSFS:-1}" = 1 ]; then
    grep -qx 'CONFIG_KSU_SUSFS=y' out/.config || { echo 'ERROR: CONFIG_KSU_SUSFS=y missing'; exit 1; }
  fi
fi
if [ "${BBG:-1}" = 1 ]; then
  grep -qx 'CONFIG_BBG=y' out/.config || { echo 'ERROR: CONFIG_BBG=y missing'; exit 1; }
fi

# --- build -------------------------------------------------------------------
# Match the stock uname suffix exactly so stock vendor modules accept this
# kernel (vermagic). Strip the -dirty tag from our patches too.
sed -i "s/printf '%s' -dirty/printf '%s' ''/" scripts/setlocalversion
# In-tree libbpf breaks under modern host GCC (-Werror on a const discard).
python3 "$ROOT/scripts/fix_libbpf.py"
make -j"$(nproc)" O=out ARCH=arm64 LLVM=1 WERROR=0 CC="ccache clang" \
  LOCALVERSION="-android14-11-g4538f521463f-ab16467005" \
  CROSS_COMPILE=aarch64-linux-gnu- Image
ls -lh out/arch/arm64/boot/Image

# --- package -----------------------------------------------------------------
AK="$W/ak3"
[ -d "$AK" ] || git clone --depth=1 "$ANYKERNEL_REPO" "$AK"
# Swap AnyKernel3's 32-bit tools for arm64 ones (the 3a Pro has no 32-bit
# userspace -> "busybox setup failed"). Official binaries from Magisk.
if ! file "$AK/tools/busybox" | grep -q aarch64; then
  MAGISK_URL=$(curl -fsSL https://api.github.com/repos/topjohnwu/Magisk/releases/latest | grep -o 'https://[^"]*\.apk' | head -1)
  curl -fLSs "$MAGISK_URL" -o "$W/magisk.apk"
  unzip -o -q "$W/magisk.apk" 'lib/arm64-v8a/*' -d "$W/magisk_x"
  cp "$W"/magisk_x/lib/arm64-v8a/libmagiskboot.so   "$AK/tools/magiskboot"
  cp "$W"/magisk_x/lib/arm64-v8a/libbusybox.so      "$AK/tools/busybox"
  cp "$W"/magisk_x/lib/arm64-v8a/libmagiskpolicy.so "$AK/tools/magiskpolicy" 2>/dev/null || true
  chmod +x "$AK"/tools/magiskboot "$AK"/tools/busybox "$AK"/tools/magiskpolicy
fi
cp "$ROOT/anykernel3/anykernel.sh" "$AK/anykernel.sh"
cp out/arch/arm64/boot/Image "$AK/Image"
NAME="Nothing3aPro-asteroids-KernelSU-SUSFS-$(date +%Y%m%d-%H%M)"
( cd "$AK" && rm -rf .git .github && zip -qr9 "$ROOT/${NAME}.zip" . -x '*.git*' )
echo "==> $ROOT/${NAME}.zip"
