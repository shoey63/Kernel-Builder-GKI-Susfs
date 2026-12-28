#!/usr/bin/env bash
# scripts/integrate_susfs.sh
set -euo pipefail

cd kernel_workspace

[ -d common ] || { echo "[-] common/ not found in kernel_workspace" >&2; exit 1; }

echo ">>> Cloning susfs4ksu..."

FALLBACK_REF="${SUSFS_NEXT_REF%-dev}"
COMMUNITY_618_URL="https://github.com/LingLuo17/susfs4ksu.git"

# 1. Primary: target ref on configured upstream/fork (usually -dev)
rm -rf susfs4ksu
if ! git clone --depth=1 -b "${SUSFS_NEXT_REF}" "${SUSFS_NEXT_URL}" susfs4ksu; then
    echo "[-] Branch '${SUSFS_NEXT_REF}' not found on ${SUSFS_NEXT_URL}. Attempting fallback..."
    rm -rf susfs4ksu

    CLONED=false

    # 2. Secondary: strip -dev suffix on the same repo
    if [ "${SUSFS_NEXT_REF}" != "${FALLBACK_REF}" ]; then
        echo ">>> Trying fallback branch: '${FALLBACK_REF}' on ${SUSFS_NEXT_URL}..."
        if git clone --depth=1 -b "${FALLBACK_REF}" "${SUSFS_NEXT_URL}" susfs4ksu; then
            CLONED=true
        else
            rm -rf susfs4ksu
        fi
    fi

    # 3. Tertiary: community Android 17 / 6.18 port until official upstream adds 6.18
    if [ "$CLONED" != "true" ] && [ "${FALLBACK_REF}" = "gki-android17-6.18" ]; then
        echo ">>> Official 6.18 branch unavailable. Trying community port (${COMMUNITY_618_URL} @ ${FALLBACK_REF})..."
        if git clone --depth=1 -b "${FALLBACK_REF}" "${COMMUNITY_618_URL}" susfs4ksu; then
            CLONED=true
        else
            rm -rf susfs4ksu
        fi
    fi

    if [ "$CLONED" != "true" ]; then
        echo "[-] Error: All susfs4ksu clone attempts failed for '${SUSFS_NEXT_REF}'. Exiting." >&2
        exit 1
    fi
fi

COMMON_PATCH_SRC="$(find susfs4ksu/kernel_patches -maxdepth 1 -type f -name '50_add_susfs_in_*.patch' | head -n1)"
[ -n "${COMMON_PATCH_SRC}" ] || { echo "[-] Could not find 50_add_susfs_in_*.patch" >&2; exit 1; }

echo ">>> Copying SUSFS files into common/..."
cp -f "${COMMON_PATCH_SRC}" common/
cp -rf susfs4ksu/kernel_patches/fs/* common/fs/
cp -rf susfs4ksu/kernel_patches/include/linux/* common/include/linux/

echo ">>> Applying common kernel SUSFS patch..."
(cd common && patch -p1 --no-backup-if-mismatch < "$(basename "${COMMON_PATCH_SRC}")") || true

echo ">>> SUSFS common-side integration complete!"
