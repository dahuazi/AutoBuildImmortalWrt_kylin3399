#!/usr/bin/env bash
# Post-process an ImmortalWrt Rockchip (RK3588) image for rk3588-minipc-v11:
#   1. replace the board DTB embedded in the FIT kernel (boot partition kernel.img)
# The base image is an unmodified ImageBuilder output for a RK3588 profile
# (default: radxa_rock-5b-plus) which already carries the generic-rk3588
# U-Boot (idbloader @0x8000 + u-boot.itb @0x800000) and the pine64-img layout,
# so only the DTB inside kernel.img and the output filename change.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

IMAGE_GZ=""
OUT_DIR=""
VERSION=""
DTB=""

usage() {
    cat <<EOF
Usage: $0 --image-gz <base.img.gz> --out-dir <dir> --version <luci_version> \\
          --dtb <rk3588-minipc-v11.dtb>
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --image-gz) IMAGE_GZ="$2"; shift 2 ;;
        --out-dir) OUT_DIR="$2"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        --dtb) DTB="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

for f in "$IMAGE_GZ" "$DTB"; do
    if [ -z "$f" ] || [ ! -f "$f" ]; then
        echo "ERROR: required file missing: '$f'" >&2
        exit 1
    fi
done
[ -n "$OUT_DIR" ] || { echo "ERROR: --out-dir is required" >&2; exit 1; }
mkdir -p "$OUT_DIR"

# ---------------------------------------------------------------------------
# sanity check on the DTB asset
# ---------------------------------------------------------------------------
python3 - "$DTB" <<'PY'
import struct, sys
dtb = sys.argv[1]
blob = open(dtb, 'rb').read()
if struct.unpack('>I', blob[:4])[0] != 0xD00DFEED:
    sys.exit('ERROR: %s is not a valid DTB (FDT magic missing)' % dtb)
if b'rockchip,php-grf' not in blob:
    sys.exit('ERROR: %s does not look like the mainline-fixed DTB '
             '(run fix_dtb.py first)' % dtb)
if b'rockchip,rk3568-pcie' not in blob:
    sys.exit('ERROR: %s missing rockchip,rk3568-pcie compatible' % dtb)
print('DTB asset OK: %s (%d bytes)' % (dtb, len(blob)))
PY

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rk3588-minipc-v11.XXXXXX")"
LOOPDEV=""
cleanup() {
    if mountpoint -q "$WORK/boot" 2>/dev/null; then
        sudo umount "$WORK/boot" || true
    fi
    if [ -n "$LOOPDEV" ]; then
        sudo losetup -d "$LOOPDEV" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

DISK="$WORK/disk.img"

# ---------------------------------------------------------------------------
echo "[1/6] Decompressing $IMAGE_GZ ..."
# The image is gzip (ImmortalWrt appends JSON sysupgrade metadata after the
# gzip stream), so stop at the end of the first gzip member.
python3 - "$IMAGE_GZ" "$DISK" <<'PY'
import os, shutil, sys, zlib
src, dst = sys.argv[1:3]
with open(src, 'rb') as f:
    head = f.read(2)
if head != b'\x1f\x8b':
    shutil.copyfile(src, dst)
else:
    dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
    with open(src, 'rb') as f, open(dst, 'wb') as o:
        while not dec.eof:
            chunk = f.read(4 * 1024 * 1024)
            if not chunk:
                break
            o.write(dec.decompress(chunk))
print('decompressed image size: %d bytes' % os.path.getsize(dst))
PY

# ---------------------------------------------------------------------------
echo "[2/6] Checking base image layout (MBR + generic-rk3588 U-Boot) ..."
python3 - "$DISK" <<'PY'
import struct, sys
disk = sys.argv[1]
with open(disk, 'rb') as f:
    mbr = f.read(512)
    f.seek(0x8000)
    idb = f.read(4)
    f.seek(0x800000)
    itb = f.read(4)
if mbr[510:512] != b'\x55\xaa':
    sys.exit('ERROR: base image has no MBR boot signature')
start = struct.unpack('<I', mbr[446 + 8:446 + 12])[0]
print('MBR partition 1 starts at sector %d (%d MiB)' % (start, start * 512 // 1048576))
if start < 32768:
    sys.exit('ERROR: partition 1 starts before 16MiB, unexpected layout')
if idb != b'RKNS':
    sys.exit('ERROR: no RKNS idbloader magic at 0x8000 (not a Rockchip image?)')
if itb != b'\xd0\x0d\xfe\xed':
    sys.exit('ERROR: no FIT/FDT magic at 0x800000 (generic-rk3588 u-boot.itb missing?)')
print('base U-Boot (generic-rk3588) present at 0x8000 / 0x800000, kept unchanged')
PY

# ---------------------------------------------------------------------------
echo "[3/6] Mounting boot partition and repacking FIT kernel ..."
LOOPDEV="$(sudo losetup -f --show -P "$DISK")"
echo "loop device: $LOOPDEV"
for _ in $(seq 1 20); do
    [ -b "${LOOPDEV}p1" ] && break
    sleep 0.5
done
if [ ! -b "${LOOPDEV}p1" ]; then
    echo "partition node ${LOOPDEV}p1 not found, trying partx ..."
    sudo partx -a "$LOOPDEV" || true
    sleep 1
fi
[ -b "${LOOPDEV}p1" ] || { echo "ERROR: ${LOOPDEV}p1 unavailable" >&2; exit 1; }

mkdir -p "$WORK/boot"
sudo mount -t ext4 -o rw "${LOOPDEV}p1" "$WORK/boot"
ls -la "$WORK/boot"

[ -f "$WORK/boot/kernel.img" ] || { echo "ERROR: kernel.img not found in boot partition" >&2; exit 1; }
[ -f "$WORK/boot/boot.scr" ] || { echo "ERROR: boot.scr not found in boot partition" >&2; exit 1; }

cp "$WORK/boot/kernel.img" "$WORK/kernel-old.img"
python3 "$SCRIPT_DIR/fit_repack.py" "$WORK/kernel-old.img" "$DTB" "$WORK/kernel-new.img" "$WORK/fit-work"

sudo cp "$WORK/kernel-new.img" "$WORK/boot/kernel.img"
sudo sync
# read back and verify
cmp -s "$WORK/boot/kernel.img" "$WORK/kernel-new.img" || { echo "ERROR: kernel.img write-back mismatch" >&2; exit 1; }
sudo umount "$WORK/boot"
sudo losetup -d "$LOOPDEV"
LOOPDEV=""

# ---------------------------------------------------------------------------
echo "[4/6] Compressing patched image ..."
BASE_NAME="$(basename "$IMAGE_GZ")"
NEW_NAME="$(printf '%s' "$BASE_NAME" | sed -E 's/^(.*-rockchip-armv8-).*-(squashfs|ext4)-(sysupgrade\.img\.gz)$/\1rk3588-minipc-v11-\2-\3/')"
if [ "$NEW_NAME" = "$BASE_NAME" ] || [ -z "$NEW_NAME" ]; then
    echo "WARN: unexpected base image name '$BASE_NAME', falling back to suffix rename" >&2
    NEW_NAME="rk3588-minipc-v11-${BASE_NAME}"
fi
OUT_IMAGE="$OUT_DIR/$NEW_NAME"
if command -v pigz >/dev/null 2>&1; then
    pigz -c -6 "$DISK" > "$OUT_IMAGE.tmp"
else
    gzip -c -6 "$DISK" > "$OUT_IMAGE.tmp"
fi
mv "$OUT_IMAGE.tmp" "$OUT_IMAGE"

echo "[5/6] Done: $OUT_IMAGE"
ls -lh "$OUT_IMAGE"
sha256sum "$OUT_IMAGE"
echo "[6/6] rk3588-minipc-v11 image is ready."
