#!/usr/bin/env bash
# Post-process an ImmortalWrt Rockchip (RK3588) image for rk3588-minipc-v11:
#   1. replace the board DTB embedded in the FIT kernel (boot partition kernel.img)
#   2. install the board's rkweb U-Boot (idbloader + minipc-v11-uboot.img) in
#      place of the generic-rk3588 U-Boot from the ImageBuilder base image
# The base image is an unmodified ImageBuilder output for a RK3588 profile
# (default: radxa_rock-5b-plus) which already carries the OpenWrt MBR layout
# (ext4 "kernel" partition 1 with kernel.img/boot.scr + rootfs partition 2),
# so the patched image keeps that layout and only kernel.img + the bootloader
# area are rewritten. The rkweb U-Boot (built for rk3588-minipc-v11) natively
# boots this OpenWrt MBR layout: it loads /kernel.img from mmc 0:1 and patches
# the IWRT DTB (matching "rkweb,iwrt-dtb-rev"), and also provides the web
# flasher / boot menu.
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
echo "[1/7] Decompressing $IMAGE_GZ ..."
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
echo "[2/7] Checking base image layout (MBR + Rockchip bootloader) ..."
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
print('base image OK: Rockchip idbloader/u-boot present at 0x8000 / 0x800000 (will be replaced by rkweb U-Boot)')
PY

# ---------------------------------------------------------------------------
echo "[3/7] Mounting boot partition and repacking FIT kernel ..."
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
echo "[4/7] Installing rkweb U-Boot (rk3588-minipc-v11) ..."
python3 - "$DISK" "$SCRIPT_DIR/minipc-v11-idbloader.img" "$SCRIPT_DIR/minipc-v11-uboot.img" <<'PY'
import hashlib, os, struct, sys

disk, idb_path, uboot_path = sys.argv[1:4]

# Bootloader layout taken from the board's working rkweb boot image:
#   idbloader (RKNS, 389120 B) at 0x8000, mirrored at 512 KiB steps
#   (0x8000 + n * 0x80000, n = 0..4)
#   u-boot FIT (minipc-v11-uboot.img, 4 MiB = two copies 2 MiB apart) at 0x800000
# The MBR sits in the first 512 bytes and partition 1 starts far above
# 0xC00000, so only the old generic-rk3588 U-Boot area is overwritten.
IDB_OFF = 0x8000
IDB_LEN = 389120
IDB_COPIES = 5
IDB_STRIDE = 0x80000
UBOOT_OFF = 0x800000
UBOOT_LEN = 4 * 1024 * 1024
BOOTLOADER_END = UBOOT_OFF + UBOOT_LEN

IDB_SHA256 = "79f4bcdb084c78b5d0676ca0123cf50666a627d9b80b111d4b98b75ee48f496a"
UBOOT_SHA256 = "b444fc34c8a21a10f069ab1d38f5cf7e288a88208c52a4298961368c8252d77b"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


idb = open(idb_path, "rb").read()
uboot = open(uboot_path, "rb").read()

if len(idb) != IDB_LEN or idb[:4] != b"RKNS":
    sys.exit("ERROR: %s is not the rk3588-minipc-v11 idbloader (RKNS magic)" % idb_path)
if sha256(idb) != IDB_SHA256:
    sys.exit("ERROR: idbloader sha256 mismatch (%s)" % sha256(idb))
if len(uboot) != UBOOT_LEN or uboot[:4] != b"\xd0\x0d\xfe\xed":
    sys.exit("ERROR: %s is not the rk3588-minipc-v11 U-Boot FIT" % uboot_path)
if sha256(uboot) != UBOOT_SHA256:
    sys.exit("ERROR: U-Boot sha256 mismatch (%s)" % sha256(uboot))
if b"rk3588-minipc-v11" not in uboot[:0x1000]:
    sys.exit("ERROR: U-Boot FIT is not configured for rk3588-minipc-v11")

with open(disk, "r+b") as fh:
    fh.seek(0)
    mbr = fh.read(512)
    if mbr[510:512] != b"\x55\xaa":
        sys.exit("ERROR: disk image has no MBR signature")
    p1_lba = struct.unpack("<I", mbr[446 + 8:446 + 12])[0]
    if p1_lba * 512 < BOOTLOADER_END:
        sys.exit("ERROR: partition 1 at %d MiB overlaps the bootloader area (%d MiB)"
                 % (p1_lba * 512 // 1048576, BOOTLOADER_END // 1048576))
    for n in range(IDB_COPIES):
        fh.seek(IDB_OFF + n * IDB_STRIDE)
        fh.write(idb)
    fh.seek(UBOOT_OFF)
    fh.write(uboot)
    fh.flush()
    os.fsync(fh.fileno())
    for n in range(IDB_COPIES):
        fh.seek(IDB_OFF + n * IDB_STRIDE)
        if fh.read(IDB_LEN) != idb:
            sys.exit("ERROR: idbloader copy %d write-back mismatch" % n)
    fh.seek(UBOOT_OFF)
    if fh.read(UBOOT_LEN) != uboot:
        sys.exit("ERROR: U-Boot write-back mismatch")
    fh.seek(0)
    if fh.read(512) != mbr:
        sys.exit("ERROR: MBR was modified")
print("rkweb U-Boot installed: idbloader x%d @0x8000+0x80000*n, U-Boot FIT @0x800000" % IDB_COPIES)
PY

# ---------------------------------------------------------------------------
echo "[5/7] Compressing patched image ..."
BASE_NAME="$(basename "$IMAGE_GZ")"
NEW_NAME="$(printf '%s' "$BASE_NAME" | sed -E 's/^(.*-rockchip-armv8-).*-(squashfs|ext4)-(sysupgrade\.img\.gz)$/\1rk3588-minipc-v11-\2-\3/')"
if [ "$NEW_NAME" = "$BASE_NAME" ] || [ -z "$NEW_NAME" ]; then
    echo "WARN: unexpected base image name '$BASE_NAME', falling back to suffix rename" >&2
    NEW_NAME="rk3588-minipc-v11-${BASE_NAME}"
fi
# ImmortalWrt snapshot 镜像文件名不带版本号，这里补上前缀以免与正式版 release 资产重名
if [ "$VERSION" = "snapshot" ]; then
    NEW_NAME="$(printf '%s' "$NEW_NAME" | sed -E 's/^immortalwrt-/immortalwrt-snapshot-6.18-/')"
fi
OUT_IMAGE="$OUT_DIR/$NEW_NAME"
if command -v pigz >/dev/null 2>&1; then
    pigz -c -6 "$DISK" > "$OUT_IMAGE.tmp"
else
    gzip -c -6 "$DISK" > "$OUT_IMAGE.tmp"
fi
mv "$OUT_IMAGE.tmp" "$OUT_IMAGE"

echo "[6/7] Done: $OUT_IMAGE"
ls -lh "$OUT_IMAGE"
sha256sum "$OUT_IMAGE"
echo "[7/7] rk3588-minipc-v11 image is ready."
