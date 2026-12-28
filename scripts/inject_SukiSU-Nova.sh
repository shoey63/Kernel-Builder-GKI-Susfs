#!/usr/bin/env bash
# scripts/inject_SukiSU-Nova.sh
# Dynamic/Stable SuSFS integration module for SukiSU-Nova

echo ">>> Executing Integration Module for SukiSU-Nova..."

FORGEJO_GIT_URL="https://git.nya.shirkneko.top:20003/shirkneko/SukiSU.git"
FORK_GIT_URL="https://github.com/shoey63/SukiSU-Nova.git"
GITHUB_GIT_URL="https://github.com/${UPSTREAM_REPO}.git"

git_forgejo() {
    local attempt
    for attempt in 1 2 3; do
        if timeout 90 git -c http.version=HTTP/1.1 "$@"; then
            return 0
        fi
        echo "  [!] Forgejo git attempt ${attempt}/3 failed..." >&2
        [ "$attempt" -lt 3 ] && sleep 5
    done
    return 1
}

# Seed-clone from GitHub fork when targeting Forgejo so 99.9% of git objects transfer over GitHub's backbone
CLONE_URL="${KSU_VARIANT_REPO_URL}"
if [ "${KSU_VARIANT_REPO_URL}" = "${FORGEJO_GIT_URL}" ]; then
    CLONE_URL="${FORK_GIT_URL}"
    echo ">>> 1. Seed-cloning branch (${KSU_VARIANT_REF}) from GitHub fork (${FORK_GIT_URL})..."
else
    echo ">>> 1. Cloning target branch (${KSU_VARIANT_REF}) from ${CLONE_URL}..."
fi

if ! git clone -b "${KSU_VARIANT_REF}" "${CLONE_URL}" "${MANAGER_DIR}"; then
    echo "  [!] Primary clone failed; falling back to ${GITHUB_GIT_URL}..."
    rm -rf "${MANAGER_DIR}"
    git clone -b "${KSU_VARIANT_REF}" "${GITHUB_GIT_URL}" "${MANAGER_DIR}"
fi

ln -sfn "../${MANAGER_DIR}" "common/${MANAGER_DIR}"
cd common
bash "${MANAGER_DIR}/kernel/setup.sh" "${KSU_VARIANT_REF}"
cd ..

cd "${MANAGER_DIR}"

echo ">>> Configuring dummy Git identity for transplant and hotfix operations..."
git config --global user.email "runner@github.actions"
git config --global user.name "GitHub Actions Canary"

echo ">>> 2. Fetching Forgejo delta (${TARGET_BRANCH} + builtin) over HTTP/1.1..."
UPSTREAM_BUILTIN_REF=""
if git_forgejo fetch --quiet --tags --force "${FORGEJO_GIT_URL}" \
    "+refs/heads/${TARGET_BRANCH}:refs/remotes/forgejo/${TARGET_BRANCH}" \
    "+refs/heads/builtin:refs/remotes/forgejo/builtin"; then
    UPSTREAM_MAIN_HEAD=$(git rev-parse "refs/remotes/forgejo/${TARGET_BRANCH}")
    UPSTREAM_BUILTIN_REF="refs/remotes/forgejo/builtin"
    echo "  -> Synced Forgejo delta: main=${UPSTREAM_MAIN_HEAD:0:7}, builtin=$(git rev-parse --short "${UPSTREAM_BUILTIN_REF}")"
else
    echo "  [!] Forgejo delta fetch failed after 3 attempts; falling back to fork (${FORK_GIT_URL})."
    UPSTREAM_MAIN_HEAD=$(git rev-parse "origin/${TARGET_BRANCH}" 2>/dev/null || git rev-parse HEAD)
    UPSTREAM_BUILTIN_REF="origin/stable"
fi

if [ "${USE_DYNAMIC_TRANSPLANT}" == "true" ]; then
    echo ">>> 3. Dynamic mode active: Anchoring clone to Upstream Hash (${UPSTREAM_HASH:0:7})..."
    if git cat-file -e "${UPSTREAM_HASH}^{commit}" 2>/dev/null; then
        git reset --hard "${UPSTREAM_HASH}"
    else
        echo "  [!] Upstream hash ${UPSTREAM_HASH:0:7} not present; anchoring to ${UPSTREAM_MAIN_HEAD:0:7}."
        git reset --hard "${UPSTREAM_MAIN_HEAD}"
        UPSTREAM_HASH=$(git rev-parse HEAD)
    fi

    echo ">>> 4. Transplanting built-in SuSFS kernel/ tree from ${UPSTREAM_BUILTIN_REF}..."
    git rm -rf --quiet kernel/
    git checkout "${UPSTREAM_BUILTIN_REF}" -- kernel/

    # Materialize kernel/include/uapi symlink from builtin:uapi/ for Kleaf sandbox
    if [ -L "kernel/include/uapi" ]; then
        rm -f "kernel/include/uapi"
        if git cat-file -e "${UPSTREAM_BUILTIN_REF}:uapi" 2>/dev/null; then
            mkdir -p "kernel/include"
            git archive "${UPSTREAM_BUILTIN_REF}" uapi | tar -x -C "kernel/include"
            echo "  [+] Materialized kernel/include/uapi from ${UPSTREAM_BUILTIN_REF}:uapi/ for Kleaf sandbox."
        elif [ -d "uapi" ]; then
            cp -r "uapi" "kernel/include/uapi"
            echo "  [+] Materialized kernel/include/uapi from repo uapi/ for Kleaf sandbox."
        fi
    fi

    git add kernel/
    if ! git diff --cached --quiet; then
        git commit -m "chore: transplant built-in SuSFS kernel tree from upstream/builtin"
    fi
    UPSTREAM_BRANCH="${TARGET_BRANCH}"
else
    if [ "${BUILD_CHANNEL:-}" = "main" ]; then
        echo ">>> 3. Main channel active: Anchoring to HEAD..."
        UPSTREAM_HASH=$(git rev-parse HEAD)
    else
        echo ">>> 3. Stable mode active: Resolving true upstream anchor via HEAD~1..."
        UPSTREAM_HASH=$(git rev-parse HEAD~1)
    fi

    echo "UPSTREAM_HASH=${UPSTREAM_HASH}" >> "$GITHUB_ENV"
    UPSTREAM_BRANCH="${KSU_VARIANT_REF}"

    if [ -L "kernel/include/uapi" ] && [ -d "uapi" ]; then
        rm -f "kernel/include/uapi"
        cp -r "uapi" "kernel/include/uapi"
        echo "  [+] Materialized kernel/include/uapi from repo uapi/ for Kleaf sandbox."
    fi
fi

# Audit KERNEL_SU_UAPI_VERSION parity between live upstream/main (Manager) and kernel's builtin uapi
UAPI_MAIN_REF="${UPSTREAM_MAIN_HEAD:-$UPSTREAM_HASH}"
MAIN_UAPI=$(git show "${UAPI_MAIN_REF}:uapi/supercall.h" 2>/dev/null \
    | sed -nE '/^[[:space:]]*(\/\/|\/\*|\*)/d; s/.*KERNEL_SU_UAPI_VERSION([[:space:]]*[,=][[:space:]]*|[[:space:]]+)([0-9]+).*/\2/p' \
    | head -n 1)
BUILTIN_UAPI=$(sed -nE '/^[[:space:]]*(\/\/|\/\*|\*)/d; s/.*KERNEL_SU_UAPI_VERSION([[:space:]]*[,=][[:space:]]*|[[:space:]]+)([0-9]+).*/\2/p' \
    kernel/include/uapi/supercall.h 2>/dev/null \
    | head -n 1)

if [ -z "$MAIN_UAPI" ] || [ -z "$BUILTIN_UAPI" ]; then
    echo "  [!] WARNING: Could not parse KERNEL_SU_UAPI_VERSION (main=${MAIN_UAPI:-missing}, builtin=${BUILTIN_UAPI:-missing})."
elif [ "$MAIN_UAPI" != "$BUILTIN_UAPI" ]; then
    echo "  [!] WARNING: UAPI drift detected! main=v${MAIN_UAPI} vs builtin=v${BUILTIN_UAPI} — Manager may prompt 'upgrade kernel' until builtin catches up."
else
    echo "  [+] UAPI parity verified: KERNEL_SU_UAPI_VERSION=${BUILTIN_UAPI}"
fi

# ==========================================
# KPM OVERRIDES & UNIVERSAL HOTFIXES
# ==========================================
echo ">>> Applying KPM & SuSFS Kconfig overrides..."
sed -i '/config KPM/,/help/ s/default n/default y/' kernel/Kconfig 2>/dev/null || true
sed -i '/select KALLSYMS/d' kernel/Kconfig 2>/dev/null || true
if [ "${INTEGRATE_SUSFS:-true}" = "true" ]; then
    sed -i '/^config KSU_SUSFS[[:space:]]*$/,/[[:space:]]help/ s/default n/default y/' kernel/Kconfig 2>/dev/null || true
    echo "  [+] Enabled CONFIG_KSU_SUSFS=y default in kernel/Kconfig"
fi

# Fix #1: Version-aware LSM Hook compatibility using BASE_VER (${BASE_VER})
echo ">>> Auditing LSM hook compatibility for BASE_VER: ${BASE_VER}..."
LSM_HOOK_FILE=$(grep -rl 'security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");' kernel/hook/ 2>/dev/null | head -n 1 || true)

if [ -n "$LSM_HOOK_FILE" ] && [ -f "$LSM_HOOK_FILE" ]; then
    if [ "${BASE_VER}" = "6.12" ]; then
        echo "  -> BASE_VER is 6.12. Bypassing security_add_hooks() in ${LSM_HOOK_FILE} to prevent 'Too many LSMs registered' panic..."

        # Mark ksu_hooks[] as __maybe_unused so Clang -Werror doesn't trip when security_add_hooks is disabled
        sed -i 's/static struct security_hook_list ksu_hooks\[\]/static struct security_hook_list __maybe_unused ksu_hooks[]/' "$LSM_HOOK_FILE"

        # Comment out security_add_hooks() completely so it cannot be re-matched or compiled on 6.12
        sed -i 's/security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");/\/\* bypassed on 6.12: security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu"); \*\//' "$LSM_HOOK_FILE"

        echo "  [+] APPLIED Fix #1: Disabled security_add_hooks() and marked ksu_hooks __maybe_unused for BASE_VER 6.12."
    else
        echo "  -> BASE_VER is ${BASE_VER}. Standard dynamic runtime LSM registration is compatible. Skipping bypass."
    fi
else
    echo "  [i] SKIPPED Fix #1: security_add_hooks() call site not present in kernel/hook/."
fi

# Fix #2: Restore AVC Spoofing from upstream/main only on older builtin trees that omit it
if [ -f "kernel/feature/avc_spoof.c" ]; then
    echo ">>> Native AVC Spoofing detected in builtin tree; skipping legacy Fix #2."
else
    echo ">>> Restoring AVC Spoofing feature from upstream/main (${UPSTREAM_HASH:0:7})..."
    git checkout "${UPSTREAM_HASH}" -- \
        kernel/feature/avc_spoof.c \
        kernel/feature/avc_spoof.h \
        kernel/runtime/ksud_boot.h 2>/dev/null || true

    # 1. Inject AVC spoofing directly into the amalgamation wrapper
    if [ -f "kernel/ksu_main.c" ] && ! grep -q 'avc_spoof.c' "kernel/ksu_main.c"; then
        echo '#include "feature/avc_spoof.c"' >> kernel/ksu_main.c
        echo "  [+] Injected avc_spoof.c into ksu_main.c amalgamation."
    fi

    # 2. Restore the AVC Spoofing enum that older builtin trees omit
    for f in include/uapi/feature.h kernel/include/uapi/feature.h uapi/feature.h; do
        if [ -f "$f" ] && ! grep -q 'KSU_FEATURE_AVC_SPOOF' "$f"; then
            sed -i '/KSU_FEATURE_MOUNT_HIDE = 16,/a \    KSU_FEATURE_AVC_SPOOF = 10003,' "$f"
            echo "  [+] Restored KSU_FEATURE_AVC_SPOOF (10003) enum in $f"
        fi
    done

    # 3. Fix namespace collision exposed by the 10003 enum in the amalgamation wrapper
    if [ -f "kernel/policy/feature.c" ] && ! grep -q 'feat_forced_mask' "kernel/policy/feature.c"; then
        sed -i 's/forced_mask/feat_forced_mask/g' kernel/policy/feature.c
        sed -i 's/forced_pending/feat_forced_pending/g' kernel/policy/feature.c
        echo "  [+] Decoupled namespace collisions in feature.c"
    fi

    # 4. Restore AVC Spoofing boot sequence directly into the amalgamation file
    if [ -f "kernel/ksu_main.c" ] && ! grep -q 'ksu_avc_spoof_init();' "kernel/ksu_main.c"; then
        sed -i '/ksu_selinux_hide_init();/i \    extern void ksu_avc_spoof_init(void);' kernel/ksu_main.c
        sed -i '/ksu_selinux_hide_init();/a \    ksu_avc_spoof_init();' kernel/ksu_main.c

        sed -i '/ksu_selinux_hide_exit();/i \    extern void ksu_avc_spoof_exit(void);' kernel/ksu_main.c
        sed -i '/ksu_selinux_hide_exit();/a \    ksu_avc_spoof_exit();' kernel/ksu_main.c

        sed -i '/ksu_feature_apply_forced();/i \    extern void ksu_avc_spoof_late_init(void);' kernel/ksu_main.c
        sed -i '/ksu_feature_apply_forced();/i \    ksu_avc_spoof_late_init();' kernel/ksu_main.c

        echo "  [+] Restored AVC Spoofing ignition switches in ksu_main.c"
    fi
fi

# ==========================================
# VERSION & METADATA RESOLUTION (PRE-STAGED APK -> LOCAL GIT MATH)
# ==========================================
echo ">>> Resolving SukiSU-Nova version metadata..."

CALCULATED_TAG=$(git describe --tags --abbrev=0 --match "v[0-9]*" "${UPSTREAM_HASH}" 2>/dev/null | sed 's/^v//' || git tag --list "v[0-9]*" --sort=-v:refname | head -n 1 | sed 's/^v//' || echo "3.0.0")
CALCULATED_TAG="${CALCULATED_TAG:-3.0.0}"

APK_FILENAME=""
PRESTAGED_DIR="${GITHUB_WORKSPACE:-../..}/manager_apk"
if [ -n "${SUKISU_APK_PATH:-}" ] && [ -f "${GITHUB_WORKSPACE:-../..}/${SUKISU_APK_PATH}" ]; then
    APK_FILENAME=$(basename "${SUKISU_APK_PATH}")
    echo "  -> Using pre-staged Manager APK: ${APK_FILENAME}"
else
    PRESTAGED_APK=$(find "$PRESTAGED_DIR" -maxdepth 1 -type f -name '*.apk' 2>/dev/null | head -n 1 || true)
    if [ -n "$PRESTAGED_APK" ]; then
        APK_FILENAME=$(basename "$PRESTAGED_APK")
        echo "  -> Found pre-staged Manager APK: ${APK_FILENAME}"
    else
        echo "  [i] No pre-staged APK found; falling back to local Git commit math."
    fi
fi

# Extract version code and tag (works with or without -arm64-v8a in the filename)
APK_VER_CODE=$(echo "$APK_FILENAME" | sed -nE 's/.*_([0-9]+)(-[^.]*)?\.apk$/\1/p')
APK_VER_TAG=$(echo "$APK_FILENAME" | sed -nE 's/^SukiSU(_Nova)?_v?([^_]+)_[0-9]+.*\.apk$/\2/p')

if [ -n "$APK_VER_TAG" ]; then
    CALCULATED_TAG="$APK_VER_TAG"
fi

if [ -n "$APK_VER_CODE" ]; then
    TARGET_KSU_VER="$APK_VER_CODE"
    # Back-calculate count using SukiSU-Nova main formula: 30000 + COUNT + 996
    CALCULATED_COUNT=$((TARGET_KSU_VER - 30000 - 996))
    echo "  -> Matched Manager APK (${APK_FILENAME}): Version=${TARGET_KSU_VER}, Count=${CALCULATED_COUNT}, Tag=${CALCULATED_TAG}"
else
    # Pure local Git fallback using main's formula (30000 + count + 996)
    CALCULATED_COUNT=$(git rev-list --count "${UPSTREAM_HASH}" 2>/dev/null || echo "4002")
    TARGET_KSU_VER=$((30000 + CALCULATED_COUNT + 996))
    echo "  -> Fallback local Git math: Version=${TARGET_KSU_VER}, Count=${CALCULATED_COUNT}, Tag=${CALCULATED_TAG}"
fi

# Fix #3: Lock version metadata in version.mk (or legacy Makefile) for Kleaf sandbox
VER_MK=""
if [ -f "kernel/kbuild-config/version.mk" ]; then
    VER_MK="kernel/kbuild-config/version.mk"
elif [ -f "kernel/Makefile" ]; then
    VER_MK="kernel/Makefile"
fi

if [ -n "$VER_MK" ]; then
    SHORT_SHA="${UPSTREAM_HASH:0:8}"
    sed -i "s|^CURL_BIN[[:space:]]*:=.*|CURL_BIN := true|" "$VER_MK"
    sed -i "s|^VERSION_OFFSET[[:space:]]*:=.*|VERSION_OFFSET := 996|" "$VER_MK"
    sed -i "s|expr \$(VERSION_BASE) + \$(LOCAL_COUNT) - \$(VERSION_OFFSET)|expr \$(VERSION_BASE) + \$(LOCAL_COUNT) + \$(VERSION_OFFSET)|" "$VER_MK"
    sed -i "s|^KSU_VERSION[[:space:]]*:=.*|KSU_VERSION := ${TARGET_KSU_VER}|" "$VER_MK"
    sed -i "s|^VERSION_TAG[[:space:]]*:=.*|VERSION_TAG := ${CALCULATED_TAG}|" "$VER_MK"
    sed -i "s|^KSU_VERSION_FULL[[:space:]]*:=.*|KSU_VERSION_FULL := v${CALCULATED_TAG}-${SHORT_SHA}@${UPSTREAM_BRANCH}|" "$VER_MK"
    echo "  [+] APPLIED Fix #3: Locked ${VER_MK} to KSU_VERSION=${TARGET_KSU_VER} [v${CALCULATED_TAG}-${SHORT_SHA}@${UPSTREAM_BRANCH}]"
fi

# Fix #4: Fix upstream builtin's KSU_COMPAT_HAS_SELINUX_STATE false positive on Linux 6.4+ (5-arg avc_has_perm)
echo ">>> Auditing avc_has_perm() signature compatibility for BASE_VER: ${BASE_VER}..."
if [ -f "kernel/include/util.h" ] && grep -B1 'avc_has_perm(&selinux_state, __VA_ARGS__)' "kernel/include/util.h" | grep -qE '^#if[[:space:]]+defined\(KSU_COMPAT_HAS_SELINUX_STATE\)[[:space:]]*$'; then
    AVC_PROTO=$(grep -A2 'int avc_has_perm(' "../common/security/selinux/include/avc.h" 2>/dev/null || true)
    if [ -n "$AVC_PROTO" ] && ! echo "$AVC_PROTO" | grep -q 'selinux_state'; then
        sed -i 's|avc_has_perm(&selinux_state, __VA_ARGS__)|avc_has_perm(__VA_ARGS__)|' kernel/include/util.h
        echo "  [+] APPLIED Fix #4: Switched ksu_avc_has_perm_compat to 5-arg avc_has_perm() for BASE_VER ${BASE_VER}."
    else
        echo "  [i] SKIPPED Fix #4: BASE_VER ${BASE_VER} uses 6-arg avc_has_perm() (or prototype not found)."
    fi
else
    echo "  [i] SKIPPED Fix #4: upstream builtin already fixed ksu_avc_has_perm_compat (or util.h not present)."
fi

# Fix #5: Preserve DWARF debug info on Linux 6.12+ (required by CONFIG_GENDWARFKSYMS)
echo ">>> Auditing DWARF debug-flag stripping for BASE_VER: ${BASE_VER}..."
CFLAGS_MK="kernel/kbuild-config/cflags.mk"
if [[ "${BASE_VER}" == "6.12" || "${BASE_VER}" == "6.18" ]] && [ -f "$CFLAGS_MK" ] && grep -qE -- '(-g0|CFLAGS_REMOVE.*-g|-std=gnu(17|23|2y))' "$CFLAGS_MK"; then
    sed -i -E 's/[[:space:]]-g0\b//g; /^CFLAGS_REMOVE.*-g/s/^/# bypassed on 6.12+ (gendwarfksyms): /; /-std=gnu(17|23|2y)/s/^/# bypassed on 6.12+ (BTF dedup): /' "$CFLAGS_MK"
    echo "  [+] APPLIED Fix #5: Preserved DWARF debug flags & pinned -std=gnu11 in ${CFLAGS_MK} for BASE_VER ${BASE_VER}."
elif [[ "${BASE_VER}" == "6.12" || "${BASE_VER}" == "6.18" ]]; then
    echo "  [i] SKIPPED Fix #5: No DWARF stripping found in ${CFLAGS_MK} (already fixed upstream)."
else
    echo "  [i] SKIPPED Fix #5: BASE_VER ${BASE_VER} does not require gendwarfksyms DWARF preservation."
fi

git add -A
if ! git diff --cached --quiet; then
    git commit -m "chore: apply SukiSU-Nova hotfixes"
fi

cd ..

echo "  -> Target Tag: $CALCULATED_TAG"
echo "  -> Target Hash: $UPSTREAM_HASH"
echo "  -> Target Count: $CALCULATED_COUNT"
echo ">>> SukiSU-Nova integration complete."
