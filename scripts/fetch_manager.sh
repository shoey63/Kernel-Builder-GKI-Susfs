#!/bin/bash
# scripts/fetch_manager.sh

set -euo pipefail

VARIANT="${1}"
GH_TOKEN="${2}"
UPSTREAM_HASH="${3:-}"

REPO="${UPSTREAM_REPO}"

echo ">>> Searching $REPO for a Release Manager..."

# ==========================================
# 0. SUKISU-NOVA FETCH (CACHE -> CODEBERG -> FORK MIRROR -> RESTORED CACHE)
# ==========================================
if [ "$VARIANT" == "SukiSU-Nova" ]; then
    mkdir -p manager_apk

    UA="Custom-GKI-CI/1.0"
    CODEBERG_API_URL="https://codeberg.org/api/v1/repos/zako_nya/SukiSU/releases/tags/manager-ci"
    CODEBERG_DL_BASE="https://codeberg.org/zako_nya/SukiSU/releases/download/manager-ci"
    MIRROR_REPO="shoey63/SukiSU-Nova"
    MIRROR_TAG="manager-ci"

    validate_apk() {
        local f="$1"
        [ -s "$f" ] \
            && unzip -tq "$f" >/dev/null 2>&1 \
            && unzip -l "$f" "assets/kpm/kpimg" >/dev/null 2>&1
    }

    extract_ver_code() {
        basename "$1" | sed -nE 's/.*_([0-9]+)(-[^.]*)?\.apk$/\1/p' || true
    }

    export_apk_env() {
        local apk_path="$1"
        local save_flag="$2"
        local ver_code
        ver_code="$(extract_ver_code "$apk_path")"
        if [ -n "${GITHUB_ENV:-}" ]; then
            echo "SUKISU_APK_PATH=${apk_path}" >> "$GITHUB_ENV"
            echo "SUKISU_APK_VER=${ver_code:-0}" >> "$GITHUB_ENV"
            echo "SUKISU_CACHE_SAVE=${save_flag}" >> "$GITHUB_ENV"
        fi
    }

    mirror_to_fork() {
        local apk_path="$1"
        local apk_name ver_code existing_assets
        apk_name="$(basename "$apk_path")"
        ver_code="$(extract_ver_code "$apk_name")"

        if [ -z "${SUKISU_MIRROR_TOKEN:-}" ]; then
            echo "  [i] SUKISU_MIRROR_TOKEN not set; skipping mirror sync to ${MIRROR_REPO}."
            return 0
        fi
        if ! command -v gh >/dev/null 2>&1; then
            echo "  [i] gh CLI unavailable; skipping mirror sync to ${MIRROR_REPO}."
            return 0
        fi

        echo ">>> Syncing verified APK to rolling mirror (${MIRROR_REPO}@${MIRROR_TAG})..."
        existing_assets=$(GH_TOKEN="$SUKISU_MIRROR_TOKEN" gh release view "$MIRROR_TAG" \
            --repo "$MIRROR_REPO" --json assets --jq '.assets[].name' 2>/dev/null || true)

        if echo "$existing_assets" | grep -Fxq "$apk_name"; then
            echo "  [i] Mirror already hosts ${apk_name}; no upload needed."
            return 0
        fi

        local rel_title="Manager CI (${ver_code:-rolling})"
        local rel_notes="Rolling SukiSU-Nova Manager CI APK mirror (auto-synced from Codeberg). Commit: ${UPSTREAM_HASH:-rolling}"

        if ! GH_TOKEN="$SUKISU_MIRROR_TOKEN" gh release view "$MIRROR_TAG" --repo "$MIRROR_REPO" >/dev/null 2>&1; then
            if GH_TOKEN="$SUKISU_MIRROR_TOKEN" gh release create "$MIRROR_TAG" "$apk_path" \
                --repo "$MIRROR_REPO" --target main --prerelease \
                --title "$rel_title" --notes "$rel_notes"; then
                echo "  [+] Created ${MIRROR_REPO}@${MIRROR_TAG} with ${apk_name}."
            else
                echo "::warning::Failed to create rolling mirror release on ${MIRROR_REPO}."
            fi
            return 0
        fi

        if GH_TOKEN="$SUKISU_MIRROR_TOKEN" gh release upload "$MIRROR_TAG" "$apk_path" \
            --repo "$MIRROR_REPO" --clobber; then
            while IFS= read -r old_asset; do
                [ -z "$old_asset" ] && continue
                [ "$old_asset" = "$apk_name" ] && continue
                GH_TOKEN="$SUKISU_MIRROR_TOKEN" gh release delete-asset "$MIRROR_TAG" "$old_asset" \
                    --repo "$MIRROR_REPO" --yes >/dev/null 2>&1 || true
            done <<< "$existing_assets"

            GH_TOKEN="$SUKISU_MIRROR_TOKEN" gh release edit "$MIRROR_TAG" \
                --repo "$MIRROR_REPO" --title "$rel_title" --notes "$rel_notes" >/dev/null 2>&1 || true
            echo "  [+] Updated ${MIRROR_REPO}@${MIRROR_TAG} -> ${apk_name}."
        else
            echo "::warning::Failed to upload ${apk_name} to ${MIRROR_REPO}@${MIRROR_TAG}."
        fi
    }

    # Inspect any existing APK in manager_apk/ (pre-staged or restored via actions/cache)
    EXISTING_APK=$(find manager_apk -maxdepth 1 -type f -name '*.apk' | head -n 1 || true)
    EXISTING_VER=0
    if [ -n "$EXISTING_APK" ]; then
        if validate_apk "$EXISTING_APK"; then
            EXISTING_VER=$(extract_ver_code "$EXISTING_APK")
            EXISTING_VER="${EXISTING_VER:-0}"
        else
            echo "  [!] Removing invalid cached APK: $(basename "$EXISTING_APK")"
            rm -f "$EXISTING_APK"
            EXISTING_APK=""
        fi
    fi

    # Late workflow invocation: reuse pre-staged APK immediately with zero network calls
    if [ "${SUKISU_PRESTAGE:-false}" != "true" ] && [ -n "$EXISTING_APK" ]; then
        echo ">>> Reusing pre-staged SukiSU-Nova APK: $(basename "$EXISTING_APK")"
        ls -1 manager_apk/
        exit 0
    fi

    # Exact actions/cache hit on a pinned dynamic commit SHA: skip Codeberg entirely
    if [ "${SUKISU_CACHE_HIT:-false}" = "true" ] && [ -n "$EXISTING_APK" ] \
       && [[ "$UPSTREAM_HASH" =~ ^[0-9a-f]{7,40}$ ]]; then
        echo ">>> Exact cache hit for ${UPSTREAM_HASH:0:7}: $(basename "$EXISTING_APK") (skipping Codeberg)."
        export_apk_env "$EXISTING_APK" "false"
        ls -1 manager_apk/
        exit 0
    fi

    # 1. Primary: Codeberg manager-ci (IPv4 + HTTP/1.1, fast fail on TCP timeout)
    echo ">>> Querying Codeberg release API (manager-ci) for arm64-v8a APK..."
    FORGEJO_JSON=""
    for attempt in 1 2; do
        CB_BODY_FILE=$(mktemp)
        CB_CODE=$(curl -4 --http1.1 -sSL -A "$UA" -H "Accept: application/json" \
            --connect-timeout 12 --max-time 25 \
            -w "%{http_code}" -o "$CB_BODY_FILE" "$CODEBERG_API_URL" 2>/dev/null || true)
        CB_CODE="${CB_CODE: -3}"
        CB_CODE="${CB_CODE:-000}"

        CB_ENTRY=$(jq -r '
            [.assets[]? | select(.name | test("\\.apk$")) | select(.name | test("(?i)(debug|armeabi-v7a|x86_64|riscv64)") | not)]
            | (map(select(.name | test("arm64-v8a"))) + .)
            | .[0] | if . then "\(.name)|\(.browser_download_url)" else empty end
        ' "$CB_BODY_FILE" 2>/dev/null || true)
        rm -f "$CB_BODY_FILE"

        APK_NAME=""
        APK_URL=""
        if [ -n "$CB_ENTRY" ]; then
            APK_NAME=$(echo "$CB_ENTRY" | cut -d'|' -f1)
            APK_URL=$(echo "$CB_ENTRY" | cut -d'|' -f2)
        elif [ "$CB_CODE" = "000" ]; then
            echo "  [!] [Attempt ${attempt}/2] Codeberg unreachable (HTTP 000 / connect timeout)."
        else
            echo "  [!] [Attempt ${attempt}/2] Codeberg API returned HTTP ${CB_CODE}; resolving filename from Forgejo title..."
            if [ -z "$FORGEJO_JSON" ]; then
                FORGEJO_JSON=$(curl -4 --http1.1 -sL --connect-timeout 10 --max-time 20 \
                    "https://git.zako.shirkneko.top:20004/api/v1/repos/shirkneko/SukiSU/releases" 2>/dev/null || true)
            fi
            FJ_TITLE=$(echo "$FORGEJO_JSON" | jq -r '.[] | select(.tag_name == "manager-ci") | .name // empty' 2>/dev/null | head -n 1 || true)
            FJ_CODE=$(echo "$FJ_TITLE" | sed -nE 's/.*\(([0-9]+)\).*/\1/p')
            FJ_TAG=$(echo "$FORGEJO_JSON" | jq -r '.[] | select(.tag_name | test("^v[0-9]")) | .tag_name' 2>/dev/null | head -n 1 | sed 's/^v//' || true)
            FJ_TAG="${FJ_TAG:-3.0.0}"

            if [ -n "$FJ_CODE" ]; then
                APK_NAME="SukiSU_Nova_v${FJ_TAG}_${FJ_CODE}-arm64-v8a-release.apk"
                APK_URL="${CODEBERG_DL_BASE}/${APK_NAME}"
            fi
        fi

        if [ -n "$APK_URL" ]; then
            # Avoid re-downloading if restored cache already has this exact filename
            if [ -n "$EXISTING_APK" ] && [ "$(basename "$EXISTING_APK")" = "$APK_NAME" ]; then
                echo ">>> Codeberg latest matches restored cache (${APK_NAME}); skipping redundant download."
                mirror_to_fork "$EXISTING_APK"
                # Save cache under the current SHA key if this was a restore-key hit on dynamic
                SAVE_FLAG="false"
                [[ "$UPSTREAM_HASH" =~ ^[0-9a-f]{7,40}$ ]] && SAVE_FLAG="true"
                export_apk_env "$EXISTING_APK" "$SAVE_FLAG"
                ls -1 manager_apk/
                exit 0
            fi

            echo "  -> [Attempt ${attempt}/2] Downloading Codeberg APK: ${APK_NAME}"
            TMP_APK=$(mktemp)
            CB_DL_CODE=$(curl -4 --http1.1 -sSL -A "$UA" --connect-timeout 12 --max-time 45 \
                -w "%{http_code}" -o "$TMP_APK" "$APK_URL" 2>/dev/null || true)
            CB_DL_CODE="${CB_DL_CODE: -3}"
            CB_DL_CODE="${CB_DL_CODE:-000}"

            if [ "$CB_DL_CODE" = "200" ] && validate_apk "$TMP_APK"; then
                rm -f manager_apk/*.apk
                mv "$TMP_APK" "manager_apk/${APK_NAME}"
                echo ">>> Manager verified and staged from Codeberg: ${APK_NAME}"
                mirror_to_fork "manager_apk/${APK_NAME}"
                export_apk_env "manager_apk/${APK_NAME}" "true"
                ls -1 manager_apk/
                exit 0
            fi
            echo "  [!] Codeberg APK download failed or invalid (HTTP ${CB_DL_CODE})."
            rm -f "$TMP_APK"
        fi

        [ "$attempt" -lt 2 ] && sleep 8
    done

    # 2. Fallback #1: Rolling mirror on shoey63/SukiSU-Nova@manager-ci (GitHub CDN)
    echo "  [!] Codeberg unavailable. Checking rolling mirror (${MIRROR_REPO}@${MIRROR_TAG})..."
    MIRROR_JSON=$(curl -4 -sSL -H "Authorization: token ${GH_TOKEN}" --connect-timeout 10 --max-time 20 \
        "https://api.github.com/repos/${MIRROR_REPO}/releases/tags/${MIRROR_TAG}" 2>/dev/null || true)

    MIRROR_ENTRY=$(echo "$MIRROR_JSON" | jq -r '
        [.assets[]? | select(.name | test("\\.apk$")) | select(.name | test("(?i)(debug|armeabi-v7a|x86_64|riscv64)") | not)]
        | (map(select(.name | test("arm64-v8a"))) + .)
        | .[0] | if . then "\(.name)|\(.browser_download_url)" else empty end
    ' 2>/dev/null || true)

    if [ -n "$MIRROR_ENTRY" ]; then
        MIRROR_NAME=$(echo "$MIRROR_ENTRY" | cut -d'|' -f1)
        MIRROR_URL=$(echo "$MIRROR_ENTRY" | cut -d'|' -f2)
        MIRROR_VER=$(extract_ver_code "$MIRROR_NAME")
        MIRROR_VER="${MIRROR_VER:-0}"

        if [ -n "$EXISTING_APK" ] && [ "$EXISTING_VER" -ge "$MIRROR_VER" ]; then
            echo "::warning::Codeberg unavailable; restored cache ($(basename "$EXISTING_APK")) is >= mirror (${MIRROR_NAME}). Using cache."
            export_apk_env "$EXISTING_APK" "false"
            ls -1 manager_apk/
            exit 0
        fi

        echo "  -> Downloading from rolling mirror: ${MIRROR_NAME}"
        TMP_APK=$(mktemp)
        if curl -4 -sSL -H "Authorization: token ${GH_TOKEN}" --connect-timeout 10 --max-time 45 \
            -o "$TMP_APK" "$MIRROR_URL" && validate_apk "$TMP_APK"; then
            rm -f manager_apk/*.apk
            mv "$TMP_APK" "manager_apk/${MIRROR_NAME}"
            echo "::warning::Codeberg unavailable; staged SukiSU-Nova APK from ${MIRROR_REPO}@${MIRROR_TAG} (${MIRROR_NAME})."
            # Do not save under a new dynamic SHA key so future runs retry Codeberg
            export_apk_env "manager_apk/${MIRROR_NAME}" "false"
            ls -1 manager_apk/
            exit 0
        fi
        rm -f "$TMP_APK"
        echo "  [!] Rolling mirror APK download failed validation."
    else
        echo "  [!] No APK found on ${MIRROR_REPO}@${MIRROR_TAG}."
    fi

    # 3. Fallback #2: Restored actions/cache APK (safety net if mirror isn't seeded yet)
    if [ -n "$EXISTING_APK" ]; then
        echo "::warning::Codeberg and mirror unavailable; using restored actions/cache APK ($(basename "$EXISTING_APK"))."
        export_apk_env "$EXISTING_APK" "false"
        ls -1 manager_apk/
        exit 0
    fi

    echo "[-] FATAL: Failed to obtain a valid SukiSU-Nova APK from Codeberg, ${MIRROR_REPO}@${MIRROR_TAG}, or actions/cache." >&2
    exit 1
fi

# ==========================================
# 1. DETERMINE RUN ID (DYNAMIC VS STABLE)
# ==========================================
if [ -n "${UPSTREAM_RUN_ID:-}" ]; then
    echo ">>> Dynamic Channel: Using pre-resolved YAML Run ID: ${UPSTREAM_RUN_ID}"
    TARGET_RUN_ID="$UPSTREAM_RUN_ID"
else
    echo ">>> Stable Channel: Hunting for exact-match Run ID for hash: ${UPSTREAM_HASH:0:7}..."
    
    EXACT_RUNS=$(curl -s -H "Authorization: token $GH_TOKEN" \
      "https://api.github.com/repos/$REPO/actions/workflows/$WORKFLOW_FILE/runs?head_sha=${UPSTREAM_HASH}&status=success&per_page=5")
    
    TARGET_RUN_ID=$(echo "$EXACT_RUNS" | jq -r '
      .workflow_runs[]? 
      | select(.artifacts_url != null) 
      | .id' | head -n 1)

    if [ -z "$TARGET_RUN_ID" ] || [ "$TARGET_RUN_ID" == "null" ]; then
        echo "[-] FATAL: Could not find a successful upstream run for stable hash ${UPSTREAM_HASH:0:7}."
        exit 1
    fi
    echo "  -> Found exact match Run ID: $TARGET_RUN_ID"
fi

# ==========================================
# 2. DOWNLOAD ARTIFACTS
# ==========================================
echo ">>> Requesting artifacts for Run ID: ${TARGET_RUN_ID}..."
ARTIFACTS_JSON=$(curl -s -H "Authorization: token $GH_TOKEN" \
  "https://api.github.com/repos/$REPO/actions/runs/$TARGET_RUN_ID/artifacts")

# Filter out unneeded architectures, debug/mapping files, and expired artifacts
DOWNLOAD_URLS=$(echo "$ARTIFACTS_JSON" | jq -r '
  .artifacts[]? 
  | select(.name | test("(?i)(manager|kernelsu[_-]v|bakasu|sukisu)"))
  | select(.name | test("(?i)(debug|mappings|gradle)") | not)
  | select(.name | test("(?i)(armeabi-v7a|universal|x86_64|riscv64)") | not)
  | select(.expired == false)
  | "ARTIFACT|\(.name)|\(.archive_download_url)" // empty')

if [ -z "$DOWNLOAD_URLS" ]; then
    echo "[-] Warning: Exhausted search. Failed to locate valid Manager artifacts for Run ID: $TARGET_RUN_ID."
    echo "[-] Continuing CI run to completion without staging Manager APKs."
    exit 0
fi

# ==========================================
# 3. EXTRACTION AND CLEANUP
# ==========================================
mkdir -p manager_apk

IFS=$'\n'
for ENTRY in $DOWNLOAD_URLS; do
  TYPE=$(echo "$ENTRY" | cut -d'|' -f1)
  ART_NAME=$(echo "$ENTRY" | cut -d'|' -f2)
  URL=$(echo "$ENTRY" | cut -d'|' -f3)
  
  if [[ "$TYPE" == *"ZIP"* ]] || [[ "$TYPE" == "ARTIFACT" ]]; then
      echo ">>> Downloading archive: $ART_NAME..."
      curl -s -L \
        -H "Authorization: token $GH_TOKEN" \
        -o "${ART_NAME}.zip" "$URL"
      
      echo ">>> Extracting $ART_NAME..."
      # Extract into an isolated subfolder to prevent APK name collisions
      mkdir -p "manager_apk/${ART_NAME}"
      unzip -q -o "${ART_NAME}.zip" -d "manager_apk/${ART_NAME}/"
      rm "${ART_NAME}.zip"
  fi
done
unset IFS

echo ">>> Cleaning up unnecessary architectures..."
# Only preserve the arm64-v8a files
find manager_apk/ -type f \( -name "*armeabi-v7a*" -o -name "*universal*" -o -name "*x86_64*" -o -name "*riscv64*" \) -exec rm -f {} +

echo ">>> Flattening directory and applying collision-safe naming..."
# Move all APKs to the root of manager_apk/ and prepend their artifact origin name
find manager_apk/ -mindepth 2 -type f -name "*.apk" | while read -r apk_path; do
    parent_dir=$(basename $(dirname "$apk_path"))
    base_name=$(basename "$apk_path")
    mv "$apk_path" "manager_apk/${parent_dir}_${base_name}"
done

# Clean up the empty extraction subdirectories
find manager_apk/ -mindepth 1 -type d -empty -delete

echo ">>> Manager(s) successfully staged for final upload!"
ls -1 manager_apk/
