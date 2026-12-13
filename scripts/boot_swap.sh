#!/usr/bin/env bash
# scripts/boot_swap.sh
set -euo pipefail

# Default variables
BOOT_IMG=""
IMAGE_FILE=""
MAGISKBOOT=""
OUTDIR=""
OUTNAME="swapped-boot.img"
WORKDIR="work/repack-tmp"

# Parse arguments
while [ "$#" -gt 0 ]; do
  case "$1" in
    --boot) BOOT_IMG="$(realpath "$2")"; shift 2 ;;
    --image) IMAGE_FILE="$(realpath "$2")"; shift 2 ;;
    --magiskboot) MAGISKBOOT="$(realpath "$2")"; shift 2 ;;
    --outdir) OUTDIR="$(realpath "$2")"; shift 2 ;;
    --outname) OUTNAME="$2"; shift 2 ;;
    --workdir) WORKDIR="$(realpath "$2")"; shift 2 ;;
    *) echo "[-] Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[ -n "$BOOT_IMG" ] && [ -n "$IMAGE_FILE" ] && [ -n "$MAGISKBOOT" ] && [ -n "$OUTDIR" ] || \
  { echo "[-] Missing required arguments" >&2; exit 1; }

echo ">>> Setting up workspace..."
mkdir -p "$WORKDIR" "$OUTDIR"
cd "$WORKDIR"

echo ">>> Unpacking stock boot image..."
cp -f "$BOOT_IMG" boot.img
UNPACK_OUT=$("$MAGISKBOOT" unpack boot.img 2>&1) || {
  echo "$UNPACK_OUT" >&2
  echo "[-] Magiskboot unpack failed" >&2
  exit 1
}
echo "$UNPACK_OUT"

AVB_META=$(python3 - boot.img 2>/dev/null <<'EOF' || true
import struct, sys
with open(sys.argv[1], "rb") as f:
    f.seek(0, 2)
    sz = f.tell()
    if sz >= 64:
        f.seek(sz - 64)
        ft = f.read(64)
        if ft[:4] == b"AVBf":
            off, ln = struct.unpack(">QQ", ft[20:36])
            if off + ln <= sz:
                f.seek(off)
                b = f.read(ln)
                for k in ("os_version", "security_patch", "fingerprint"):
                    p = f"com.android.build.boot.{k}\x00".encode()
                    i = b.find(p)
                    if i != -1:
                        s = i + len(p)
                        e = b.find(b"\x00", s)
                        if e != -1:
                            print(f"{k}={b[s:e].decode('utf-8', 'replace')}")
EOF
)

BOOT_OS_VER=$(awk -F= '$1=="os_version"{print substr($0, index($0,"=")+1); exit}' <<< "$AVB_META")
BOOT_SPL=$(awk -F= '$1=="security_patch"{print substr($0, index($0,"=")+1); exit}' <<< "$AVB_META")
BOOT_FP=$(awk -F= '$1=="fingerprint"{print substr($0, index($0,"=")+1); exit}' <<< "$AVB_META")

: "${BOOT_OS_VER:=$(sed -nE '/OS_VERSION/{s/.*\[([^]]+)\].*/\1/p; q}' <<< "$UNPACK_OUT")}"
: "${BOOT_SPL:=$(sed -nE '/OS_PATCH_LEVEL/{s/.*\[([^]]+)\].*/\1/p; q}' <<< "$UNPACK_OUT")}"

echo ">>> Stock Boot Metadata: OS_VERSION=${BOOT_OS_VER:-unknown} | OS_PATCH_LEVEL=${BOOT_SPL:-unknown}${BOOT_FP:+ | FP=${BOOT_FP}}"

if [ -n "${GITHUB_ACTIONS:-}" ]; then
  echo "::notice title=Repack Boot Header::OS_VERSION=${BOOT_OS_VER:-unknown}, OS_PATCH_LEVEL=${BOOT_SPL:-unknown}${BOOT_FP:+, FP=${BOOT_FP}}"
fi

[ -f kernel ] || { echo "[-] Unpacked kernel not found" >&2; exit 1; }

echo ">>> Hot-swapping stock kernel with custom Image..."
cp -f "$IMAGE_FILE" kernel

echo ">>> Repacking new boot image..."
"$MAGISKBOOT" repack boot.img || { echo "[-] Magiskboot repack failed" >&2; exit 1; }

[ -f new-boot.img ] || { echo "[-] new-boot.img was not produced" >&2; exit 1; }

echo ">>> Saving final artifact..."
cp -f new-boot.img "$OUTDIR/$OUTNAME"

echo ">>> Boot swap complete! Artifact saved to: $OUTDIR/$OUTNAME"
