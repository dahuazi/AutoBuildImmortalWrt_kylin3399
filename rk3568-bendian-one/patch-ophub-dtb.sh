#!/usr/bin/env bash
# Replace the board DTB inside the ext4 boot partition of an ophub-built
# Rockchip image (e.g. immortalwrt-24.10.6-rk3568-bendian-one-btrfs-*.img.gz).
#
# The ophub chain packs the kernel package's own dtb into bootfs; for
# rk3568-bendian-one we use the repo DTB with the correct aliases
# (ethernet0 = fe2a0000 RTL8367S CPU port, ethernet1 = fe010000
# RTL8211F WAN) and root-node order (fe2a0000 before fe010000) so Linux
# probes the fixed-link CPU port first and deterministically names
# eth0 = fe2a0000, eth1 = fe010000 without any rename init script.
set -euo pipefail

IMAGE_GZ=""
DTB=""

usage() {
    echo "Usage: $0 --image-gz <img.gz> --dtb <rk3568-bd-one.dtb>"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --image-gz) IMAGE_GZ="$2"; shift 2 ;;
        --dtb) DTB="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

for f in "$IMAGE_GZ" "$DTB"; do
    [ -n "$f" ] && [ -f "$f" ] || { echo "ERROR: required file missing: '$f'" >&2; exit 1; }
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

python3 - "$DTB" "$SCRIPT_DIR" <<'PY'
import hashlib, struct, sys
dtb, script_dir = sys.argv[1:3]
blob = open(dtb, 'rb').read()
if struct.unpack('>I', blob[:4])[0] != 0xD00DFEED:
    sys.exit('ERROR: %s is not a valid DTB (FDT magic missing)' % dtb)
sys.path.insert(0, script_dir)
from fit_repack import parse_fdt, prop_str
nodes = parse_fdt(blob)
order = [p for p in nodes if p.count('/') == 1]
if '/ethernet@fe2a0000' not in order or '/ethernet@fe010000' not in order:
    sys.exit('ERROR: DTB is missing ethernet@fe2a0000 / ethernet@fe010000')
if order.index('/ethernet@fe2a0000') > order.index('/ethernet@fe010000'):
    sys.exit('ERROR: DTB must list ethernet@fe2a0000 before ethernet@fe010000 (eth0/eth1 naming)')
if prop_str(nodes['/aliases'], 'ethernet0') != '/ethernet@fe2a0000' or \
   prop_str(nodes['/aliases'], 'ethernet1') != '/ethernet@fe010000':
    sys.exit('ERROR: DTB ethernet aliases must be ethernet0=/ethernet@fe2a0000, ethernet1=/ethernet@fe010000')
print('DTB OK: %s sha256=%s (eth0=fe2a0000, eth1=fe010000 by DT order)'
      % (dtb, hashlib.sha256(blob).hexdigest()))
PY

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bendian-ophub-dtb.XXXXXX")"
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

echo "[1/4] Decompressing $IMAGE_GZ ..."
python3 - "$IMAGE_GZ" "$DISK" <<'PY'
import os, shutil, sys, zlib
src, dst = sys.argv[1:3]
with open(src, 'rb') as f:
    head = f.read(2)
if head != b'\x1f\x8b':
    shutil.copyfile(src, dst)
else:
    # Stop at the end of the first gzip member (image may carry trailing data)
    dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
    with open(src, 'rb') as f, open(dst, 'wb') as o:
        while not dec.eof:
            chunk = f.read(4 * 1024 * 1024)
            if not chunk:
                break
            o.write(dec.decompress(chunk))
print('decompressed image size: %d bytes' % os.path.getsize(dst))
PY

echo "[2/4] Mounting boot partition and replacing rk3568-bd-one.dtb ..."
LOOPDEV="$(sudo losetup -f --show -P "$DISK")"
echo "loop device: $LOOPDEV"
for _ in $(seq 1 20); do
    [ -b "${LOOPDEV}p1" ] && break
    sleep 0.5
done
if [ ! -b "${LOOPDEV}p1" ]; then
    sudo partx -a "$LOOPDEV" || true
    sleep 1
fi
[ -b "${LOOPDEV}p1" ] || { echo "ERROR: ${LOOPDEV}p1 unavailable" >&2; exit 1; }

mkdir -p "$WORK/boot"
sudo mount -t ext4 -o rw "${LOOPDEV}p1" "$WORK/boot"

mapfile -t targets < <(sudo find "$WORK/boot" -type f -name 'rk3568-bd-one.dtb')
if [ "${#targets[@]}" -eq 0 ]; then
    echo "ERROR: rk3568-bd-one.dtb not found in boot partition; contents:" >&2
    sudo find "$WORK/boot" -maxdepth 4 -type f | head -60 >&2 || true
    exit 1
fi

for t in "${targets[@]}"; do
    echo "Replacing: $t"
    sudo cp "$DTB" "$t"
    sudo chown 0:0 "$t"
    sudo chmod 644 "$t"
    sudo sync
    cmp -s "$t" "$DTB" || { echo "ERROR: write-back mismatch for $t" >&2; exit 1; }
done
echo "Verified ${#targets[@]} DTB file(s) byte-identical to source."

sudo umount "$WORK/boot"
sudo losetup -d "$LOOPDEV"
LOOPDEV=""

echo "[3/4] Recompressing patched image ..."
if command -v pigz >/dev/null 2>&1; then
    pigz -c -6 "$DISK" > "$IMAGE_GZ.tmp"
else
    gzip -c -6 "$DISK" > "$IMAGE_GZ.tmp"
fi
mv -f "$IMAGE_GZ.tmp" "$IMAGE_GZ"

echo "[4/4] Done: $IMAGE_GZ"
ls -lh "$IMAGE_GZ"
sha256sum "$IMAGE_GZ"
