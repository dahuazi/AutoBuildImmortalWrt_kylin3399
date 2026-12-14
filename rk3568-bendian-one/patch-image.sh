#!/usr/bin/env bash
# Post-process an ImmortalWrt Rockchip image for rk3568-bendian-one (BenDian One):
#   1. replace the board DTB embedded in the FIT kernel (kernel.img)
#   2. inject the original-machine bootloader (idbloader.img + u-boot.itb)
# The base image is an unmodified ImageBuilder output for a rk3568 profile
# (default: friendlyarm_nanopi-r5s); only DTB / bootloader / filename change.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

IMAGE_GZ=""
OUT_DIR=""
VERSION=""
DTB=""
UBOOT_ITB=""
IDBLOADER=""

usage() {
    cat <<EOF
Usage: $0 --image-gz <base.img.gz> --out-dir <dir> --version <luci_version> \\
          --dtb <rk3568-bd-one.dtb> --uboot-itb <u-boot-rk3568-bd-one.itb> \\
          --idbloader <idbloader-rk3568-bd-one.img>
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --image-gz) IMAGE_GZ="$2"; shift 2 ;;
        --out-dir) OUT_DIR="$2"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        --dtb) DTB="$2"; shift 2 ;;
        --uboot-itb) UBOOT_ITB="$2"; shift 2 ;;
        --idbloader) IDBLOADER="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

for f in "$IMAGE_GZ" "$DTB" "$UBOOT_ITB" "$IDBLOADER"; do
    if [ -z "$f" ] || [ ! -f "$f" ]; then
        echo "ERROR: required file missing: '$f'" >&2
        exit 1
    fi
done
[ -n "$OUT_DIR" ] || { echo "ERROR: --out-dir is required" >&2; exit 1; }
mkdir -p "$OUT_DIR"

# ---------------------------------------------------------------------------
# sanity checks on the downloaded device assets
# ---------------------------------------------------------------------------
python3 - "$DTB" "$UBOOT_ITB" "$IDBLOADER" <<'PY'
import struct, sys
dtb, itb, idb = sys.argv[1:4]
def magic(p):
    with open(p, 'rb') as f:
        return f.read(8)
if struct.unpack('>I', magic(dtb)[:4])[0] != 0xD00DFEED:
    sys.exit('ERROR: %s is not a valid DTB (FDT magic missing)' % dtb)
if struct.unpack('>I', magic(itb)[:4])[0] != 0xD00DFEED:
    sys.exit('ERROR: %s is not a valid FIT image (FDT magic missing)' % itb)
if magic(idb)[:4] != b'RKNS':
    sys.exit('ERROR: %s is not a Rockchip idbloader (RKNS magic missing)' % idb)
print('Assets OK: DTB=%s U-Boot ITB=%s idbloader=%s' % (dtb, itb, idb))
PY

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rk3568-bendian-one.XXXXXX")"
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
import shutil, sys, zlib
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
print('decompressed image size: %d bytes' % __import__('os').path.getsize(dst))
PY

# ---------------------------------------------------------------------------
echo "[2/6] Mounting kernel/boot partition and repacking FIT kernel ..."
# Safety: partition 1 must start after the 16MiB bootloader area we overwrite.
python3 - "$DISK" <<'PY'
import struct, sys
with open(sys.argv[1], 'rb') as f:
    mbr = f.read(512)
if mbr[510:512] != b'\x55\xaa':
    sys.exit('ERROR: base image has no MBR boot signature')
start = struct.unpack('<I', mbr[446 + 8:446 + 12])[0]
print('MBR partition 1 starts at sector %d (%d MiB)' % (start, start * 512 // 1048576))
if start < 32768:
    sys.exit('ERROR: partition 1 starts before 16MiB, refusing to clear bootloader area')
PY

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
echo "[3/6] Injecting original-machine bootloader (idbloader + u-boot.itb) ..."
# Rockchip boot flow for rk3568: idbloader at sector 0x40 (64), u-boot.itb at
# sector 0x4000 (16384). Clear the old bootloader area first so nothing of the
# base profile's U-Boot remains.
dd if=/dev/zero of="$DISK" bs=512 seek=64 count=32704 conv=notrunc status=none
dd if="$IDBLOADER" of="$DISK" bs=512 seek=64 conv=notrunc status=none
dd if="$UBOOT_ITB" of="$DISK" bs=512 seek=16384 conv=notrunc status=none

python3 - "$DISK" "$IDBLOADER" "$UBOOT_ITB" <<'PY'
import os, sys
disk, idb, itb = sys.argv[1:4]
size = os.path.getsize(disk)
with open(disk, 'rb') as f:
    f.seek(64 * 512); head = f.read(4)
    f.seek(16384 * 512); t = f.read(8)
    f.seek(16384 * 512 + os.path.getsize(itb) - 4); tail = f.read(4)
with open(itb, 'rb') as f:
    itb_tail = f.read()[-4:]
if head != b'RKNS':
    sys.exit('ERROR: idbloader magic not found at sector 64')
if t[:4] != b'\xd0\x0d\xfe\xed' or tail != itb_tail:
    sys.exit('ERROR: u-boot.itb not found at sector 16384')
print('bootloader verified: idbloader @0x%x, u-boot.itb @0x%x' % (64 * 512, 16384 * 512))
PY

# ---------------------------------------------------------------------------
echo "[4/6] Compressing patched image ..."
BASE_NAME="$(basename "$IMAGE_GZ")"
NEW_NAME="$(printf '%s' "$BASE_NAME" | sed -e 's/friendlyarm_nanopi-r5s/rk3568-bendian-one/')"
if [ -n "$VERSION" ] && [[ "$NEW_NAME" != "immortalwrt-${VERSION}-"* ]]; then
    NEW_NAME="$(printf '%s' "$NEW_NAME" | sed -e "s/^immortalwrt-/immortalwrt-${VERSION}-/")"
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
echo "[6/6] rk3568-bendian-one image is ready."
