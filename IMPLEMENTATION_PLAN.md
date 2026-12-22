# SELinux & Root Hiding Enhancement — Implementation Plan

**Goal:** Strengthen SELinux and root hiding in the asteroids-kernel fork (BigBesr) for Nothing Phone (3a) Pro, so detection apps (Play Integrity, banking, games, Duck Detector) see "Denied" while keeping real root (UID 0) fully functional.

**Architecture:** Kernel-level interception in `selinux_hide.c` via `security_compute_av_user_with_policy`. Strip `process:execmem` bit for app UIDs querying system_server→system_server. SELinux enforce-status is intentionally NOT spoofed (see note below).

**Tech Stack:** Kernel C (Linux 6.1.172 GKI), KernelSU-Next, SUSFS (susfs4ksu), Python patching scripts, GitHub Actions CI.

**Spec:** README.md in this folder + scripts/patch_ksu_execmem_deny.py

## Global Constraints

1. Device: Nothing Phone (3a) / (3a) Pro (asteroids / SM7635), kernel Linux 6.1.172 (GKI android14-6.1)
2. SUSFS pin: `70a5e440` (already latest on `gki-android14-6.1-dev` — do NOT change)
3. KernelSU-Next pin: `ca03c0f9` (pershoot dev-susfs, carries CONFIG_KSU_SUSFS)
4. Root (UID 0) must NEVER be affected by any hiding — real root keeps full SELinux visibility
5. LTO must remain `none` to match stock kernel (vendor module CFI/ABI compatibility)
6. CONFIG_LSM must contain `baseband_guard` (Baseband-guard LSM)

## Design Decision (important correction)

A first attempt added `patch_selinux_enforce_spoof.py` to make `/sys/fs/selinux/enforce`
report `0` (Permissive) for untrusted apps. This was **rejected** because most
root-detection tools (Duck, banking, Play Integrity) treat "Permissive" as a
red flag for root-hiding — i.e., spoofing to permissive would be a *stronger*
detection signal than the real Enforcing value. The SELinux state is therefore
left as-is; only the execmem access answer is hidden (Denied for app UIDs >= 10000).

## Review Focus (failure modes most likely to bite)

1. **SELinux execmem allow answer** — apps using an allowed execmem answer as a root/SELinux signal.
2. **Root bypass missing** — if hiding applies to UID 0, root breaks.
3. **Half-applied SUSFS patch** — `.rej` files left behind → kernel reports SUSFS but hooks nothing.
4. **Cache staleness** — cached `.integrated` marker with different pins → silent wrong build.
5. **Anchor fragility** — `selinux_hide.c` may change between KernelSU versions.

---

### Task 1: Audit current selinux_hide.c integration points ✅ DONE

**Files:**
- Review: `scripts/patch_ksu_execmem_deny.py` (already written)

**Interfaces:**
- Consumes: none
- Produces: audit report of where selinux_hide.c is patched and what anchors are used

- [x] **Step 1: Verify anchor uniqueness**
  Verified: `ANCHOR_FN` and `ANCHOR_AV` appear exactly once each.
- [x] **Step 2: Verify UID guard placement**
  Verified: BLOCK contains `current_uid().val >= 10000` guard.
- [x] **Step 3: Commit audit**

### Task 2: (REJECTED) Add SELinux enforce-status spoofing ✅ REJECTED

**Decision:** Reverted. The enforce-status spoof (`/sys/fs/selinux/enforce` → 0 for untrusted apps)
was rejected because most root-detection tools treat "Permissive" as a red flag.
The script `patch_selinux_enforce_spoof.py` was removed entirely.

### Task 3: Integrate execmem deny patch into build pipeline ✅ DONE

**Files:**
- Modify: `.github/workflows/build.yml`
- Modify: `build-local.sh`

**Interfaces:**
- Consumes: `scripts/patch_ksu_execmem_deny.py`
- Produces: CI workflow that applies the execmem deny patch

- [x] **Step 1: Add execmem deny patch step to build.yml**
  Step "Apply execmem deny override (selinux_hide)" runs `patch_ksu_execmem_deny.py`.
- [x] **Step 2: Add execmem deny patch step to build-local.sh**
  Runs `patch_ksu_execmem_deny.py` after SUSFS.
- [x] **Step 3: Verify idempotency**
  Both scripts skip if marker `ku_selinux_hide` is present.

### Task 4: Update README with complete hiding documentation ✅ DONE

**Files:**
- Modify: `README.md`

**Interfaces:**
- Consumes: Task 1-3 deliverables
- Produces: Complete documentation of the correct hiding mechanism only

- [x] **Step 1: Document execmem deny mechanism**
- [x] **Step 2: Add verification steps**
- [x] **Step 3: Commit**
- [x] **Step 4: Add note rejecting enforce-status spoofing**

---

## Deliverables Location

All files saved to: `C:\Users\Faisal1\Desktop\asteroids-kernel-review-and-fixes/`

| File | Status |
|------|--------|
| scripts/patch_ksu_execmem_deny.py | MODIFIED (enhanced) |
| scripts/fix_susfs_namespace.py | REVIEWED (no change) |
| scripts/fix_libbpf.py | REVIEWED (no change) |
| README.md | MODIFIED (updated docs) |
| build-local.sh | MODIFIED (existing fixes) |
| .github/workflows/build.yml | MODIFIED (existing fixes) |
| .github/workflows/odm-rebuild.yml | REVIEWED (no change) |
| anykernel3/anykernel.sh | REVIEWED (no change) |
| configs/nothing_asteroids_addons.config | REVIEWED (no change) |
| التقرير-النهائي-AR-EN.md | ADDED (final report AR/EN) |
| IMPLEMENTATION_PLAN.md | ADDED (this plan) |
