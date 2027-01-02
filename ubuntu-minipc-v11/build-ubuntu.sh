#!/usr/bin/env bash
# Build an Ubuntu 24.04 (noble) arm64 XFCE desktop image for rk3588-minipc-v11.
#
# Layout (same boot chain as ImmortalWrt for this board):
#   0x000000          protective MBR
#   0x000800          primary GPT + entries
#   0x008000          idbloader (RKNS) x5, stride 0x80000
#   0x800000          rkweb U-Boot FIT (minipc-v11-uboot.img, 4 MiB)
#   0x01000000        32 MiB: single GPT partition "ubuntu-root" (ext4, LegacyBIOSBootable)
#     /boot/vmlinuz-$KV, /boot/initrd.img-$KV, /boot/dtb/rockchip/rk3588-minipc-v11.dtb,
#     /boot/extlinux/extlinux.conf  -> rkweb U-Boot bootflow (extlinux)
#
# Kernel / modules / firmware come from the working 6.18.71 ImmortalWrt image
# (rk3588-minipc-v11, mainline 6.18 flippy kernel); userspace is Ubuntu base +
# XFCE + fcitx5 (Chinese) + Docker, with user root / password 123456.
# Board assets are taken from rk3588-minipc-v11/ (kept in sync there):
#   rk3588-minipc-v11-immortalwrt-618.dtb (20270102-mainline618-5),
#   minipc-v11-uboot.img + minipc-v11-idbloader.img (rkweb U-Boot, Jan 02 2027).
#
# Run as root:
#   KERNEL_IMG_GZ=... UBUNTU_BASE_TAR=... OUTPUT_DIR=... bash build-ubuntu.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

WORK_DIR="${WORK_DIR:-/tmp/ubuntu-minipc-v11-work}"
KERNEL_IMG_GZ="${KERNEL_IMG_GZ:-}"
UBUNTU_BASE_TAR="${UBUNTU_BASE_TAR:-}"
OUTPUT_DIR="${OUTPUT_DIR:-$WORK_DIR/out}"
DTB_SRC="${DTB_SRC:-$REPO_ROOT/rk3588-minipc-v11/rk3588-minipc-v11-immortalwrt-618.dtb}"
IDBLOADER="${IDBLOADER:-$REPO_ROOT/rk3588-minipc-v11/minipc-v11-idbloader.img}"
UBOOT="${UBOOT:-$REPO_ROOT/rk3588-minipc-v11/minipc-v11-uboot.img}"
BRCM_MOD="${BRCM_MOD:-$SCRIPT_DIR/brcmfmac-pcie2.ko}"
IMAGE_NAME="${IMAGE_NAME:-ubuntu-24.04.5-xfce-arm64-minipc-v11-rkweb.img}"
PART_SPLIT_MIB="${PART_SPLIT_MIB:-1800}"

log() { echo ">>> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root (use sudo -E)"
for f in "$KERNEL_IMG_GZ" "$UBUNTU_BASE_TAR" "$DTB_SRC" "$IDBLOADER" "$UBOOT" "$BRCM_MOD" \
         "$SCRIPT_DIR/provision.sh" "$SCRIPT_DIR/make-rkweb-img.py"; do
    [ -f "$f" ] || die "missing required input: $f"
done

ROOTFS="$WORK_DIR/rootfs"
EXT4_IMG="$WORK_DIR/rootfs.ext4"
OUT_IMG="$WORK_DIR/$IMAGE_NAME"
mkdir -p "$WORK_DIR" "$OUTPUT_DIR"
rm -rf "$ROOTFS" "$EXT4_IMG" "$OUT_IMG"

# Keep track of what needs to be torn down on exit.
MOUNTED=()
LOOPS=()
cleanup() {
    set +e
    for m in "${MOUNTED[@]:-}"; do
        [ -n "$m" ] && mountpoint -q "$m" && umount "$m"
    done
    for l in "${LOOPS[@]:-}"; do
        [ -n "$l" ] && losetup -d "$l" 2>/dev/null
    done
}
trap cleanup EXIT

log "[1/10] Extract Ubuntu base rootfs"
mkdir -p "$ROOTFS"
tar -xzf "$UBUNTU_BASE_TAR" -C "$ROOTFS"
for p in usr/bin usr/sbin usr/lib/modules usr/lib/firmware etc/apt boot tmp; do
    mkdir -p "$ROOTFS/$p"
done
# Ubuntu 24.04 is usrmerged: /lib -> usr/lib
if [ ! -e "$ROOTFS/lib" ]; then ln -s usr/lib "$ROOTFS/lib"; fi

log "[2/10] Extract kernel, modules and firmware from ImmortalWrt 6.18 image"
IMG_RAW="$WORK_DIR/immortalwrt-kernel.img"
python3 - "$KERNEL_IMG_GZ" "$IMG_RAW" <<'PY'
import os, shutil, sys, zlib
src, dst = sys.argv[1], sys.argv[2]
with open(src, 'rb') as f:
    if f.read(2) != b'\x1f\x8b':
        shutil.copyfile(src, dst)
        sys.exit(0)
dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
with open(src, 'rb') as f, open(dst, 'wb') as o:
    while not dec.eof:
        chunk = f.read(4 * 1024 * 1024)
        if not chunk:
            break
        o.write(dec.decompress(chunk))
print('decompressed kernel source image: %d bytes' % os.path.getsize(dst))
PY

modprobe btrfs 2>/dev/null || true
LOOPK="$(losetup -f --show -P "$IMG_RAW")"
LOOPS+=("$LOOPK")
for _ in $(seq 1 30); do
    if [ -b "${LOOPK}p1" ] && [ -b "${LOOPK}p2" ]; then break; fi
    partx -a "$LOOPK" >/dev/null 2>&1 || true
    sleep 0.5
done
[ -b "${LOOPK}p1" ] || die "kernel image partition 1 not found"
[ -b "${LOOPK}p2" ] || die "kernel image partition 2 not found"
mkdir -p "$WORK_DIR/mnt-boot" "$WORK_DIR/mnt-root"
mount -o ro "${LOOPK}p1" "$WORK_DIR/mnt-boot"; MOUNTED+=("$WORK_DIR/mnt-boot")
if ! mount -o ro "${LOOPK}p2" "$WORK_DIR/mnt-root"; then
    die "failed to mount ImmortalWrt rootfs partition (btrfs)"
fi
MOUNTED+=("$WORK_DIR/mnt-root")

VMLINUZ="$(ls "$WORK_DIR/mnt-boot"/vmlinuz-* | head -n1)"
KV="${VMLINUZ##*/vmlinuz-}"
log "detected kernel version: $KV"
[ -n "$KV" ] || die "could not detect kernel version in ImmortalWrt boot partition"

cp -a "$VMLINUZ" "$ROOTFS/boot/"
[ -f "$WORK_DIR/mnt-boot/config-$KV" ] && cp -a "$WORK_DIR/mnt-boot/config-$KV" "$ROOTFS/boot/"
[ -f "$WORK_DIR/mnt-boot/System.map-$KV" ] && cp -a "$WORK_DIR/mnt-boot/System.map-$KV" "$ROOTFS/boot/"
[ -d "$WORK_DIR/mnt-root/lib/modules/$KV" ] || die "kernel modules $KV not found in ImmortalWrt rootfs"
cp -a "$WORK_DIR/mnt-root/lib/modules/$KV" "$ROOTFS/usr/lib/modules/"
# -n: keep Ubuntu's linux-firmware files on conflicts (same as BUILD.md)
cp -an "$WORK_DIR/mnt-root/lib/firmware/." "$ROOTFS/usr/lib/firmware/"
# dns for chroot apt
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$ROOTFS/etc/resolv.conf"

# WiFi: replace stock brcmfmac (no PCIe support) with the PCIe build used by ImmortalWrt
BRCM_DIR="$ROOTFS/usr/lib/modules/$KV/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac"
if [ -d "$BRCM_DIR" ]; then
    install -m 0644 "$BRCM_MOD" "$BRCM_DIR/brcmfmac.ko"
    log "replaced brcmfmac.ko with PCIe-enabled build"
else
    log "WARNING: brcmfmac module dir not found under $KV; WiFi patch skipped"
fi
NVRAM="$ROOTFS/usr/lib/firmware/brcm/brcmfmac43752-pcie.txt"
if [ -f "$NVRAM" ]; then
    sed -i 's/^boardflags3=0x40002180$/boardflags3=0x44002180/' "$NVRAM"
fi

umount "$WORK_DIR/mnt-root"; umount "$WORK_DIR/mnt-boot"
losetup -d "$LOOPK"
rm -f "$IMG_RAW"

log "[3/10] Write board config files into rootfs"
cat > "$ROOTFS/etc/fstab" <<'EOT'
PARTLABEL=ubuntu-root / ext4 errors=remount-ro 0 1
EOT

mkdir -p "$ROOTFS/etc/systemd/system"
cat > "$ROOTFS/etc/systemd/system/firstboot-grow.service" <<'EOT'
[Unit]
Description=Grow root partition and filesystem to fill the disk (first boot)
ConditionPathExists=!/var/lib/.root-grown

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/firstboot-grow

[Install]
WantedBy=multi-user.target
EOT
mkdir -p "$ROOTFS/usr/local/sbin"
cat > "$ROOTFS/usr/local/sbin/firstboot-grow" <<'EOT'
#!/bin/bash
# First boot: the image is smaller than the eMMC, so move the backup GPT to the
# end of the disk, then grow partition 1 and the root filesystem.
src=$(findmnt -n -o SOURCE /)           # e.g. /dev/mmcblk0p1
[[ $src =~ ^(.*[0-9])p?([0-9]+)$ ]] || exit 0
disk=${BASH_REMATCH[1]}
part=${BASH_REMATCH[2]}
rc=0
sfdisk --relocate gpt-bak-std "$disk" || rc=1
growpart "$disk" "$part"
grc=$?
[ "$grc" -eq 2 ] && rc=1
resize2fs "$src" || rc=1
[ "$rc" -eq 0 ] && touch /var/lib/.root-grown
exit "$rc"
EOT
chmod 0755 "$ROOTFS/usr/local/sbin/firstboot-grow"

# QEMU fallback when the build host is not arm64 (native arm64 runners need nothing)
if [ "$(uname -m)" != "aarch64" ]; then
    log "host is $(uname -m); installing qemu-user-static for arm64 chroot"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends qemu-user-static binfmt-support
    install -m 0755 /usr/bin/qemu-aarch64-static "$ROOTFS/usr/bin/qemu-aarch64-static"
    update-binfmts --enable qemu-aarch64 || true
fi

log "[4/10] Chroot provision (XFCE, fcitx5, Docker, root/123456, DHCP, zh_CN)"
printf '#!/bin/sh\nexit 101\n' > "$ROOTFS/usr/sbin/policy-rc.d"
chmod +x "$ROOTFS/usr/sbin/policy-rc.d"
cp "$SCRIPT_DIR/provision.sh" "$ROOTFS/tmp/provision.sh"
chmod +x "$ROOTFS/tmp/provision.sh"
mkdir -p "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev" "$ROOTFS/dev/pts" "$ROOTFS/run" "$ROOTFS/tmp"
mount --bind /proc "$ROOTFS/proc"; MOUNTED+=("$ROOTFS/proc")
mount --bind /sys  "$ROOTFS/sys";  MOUNTED+=("$ROOTFS/sys")
mount --bind /dev  "$ROOTFS/dev";  MOUNTED+=("$ROOTFS/dev")
mount --bind /dev/pts "$ROOTFS/dev/pts"; MOUNTED+=("$ROOTFS/dev/pts")
mount -t tmpfs -o size=256m tmpfs "$ROOTFS/run"; MOUNTED+=("$ROOTFS/run")

set +e
chroot "$ROOTFS" /usr/bin/env -i \
    HOME=/root TERM=xterm \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive \
    KV="$KV" \
    /bin/bash /tmp/provision.sh > "$WORK_DIR/provision.log" 2>&1
RC=$?
set -e
if [ "$RC" -ne 0 ]; then
    echo "---- provision.log (tail 120) ----"
    tail -n 120 "$WORK_DIR/provision.log"
    die "chroot provision failed with exit code $RC"
fi
tail -n 15 "$WORK_DIR/provision.log"

# tear down chroot mounts
for m in "$ROOTFS/run" "$ROOTFS/dev/pts" "$ROOTFS/dev" "$ROOTFS/sys" "$ROOTFS/proc"; do
    mountpoint -q "$m" && umount "$m"
done
rm -f "$ROOTFS/usr/sbin/policy-rc.d" "$ROOTFS/tmp/provision.sh" "$ROOTFS/usr/bin/qemu-aarch64-static"
rm -rf "$ROOTFS/var/lib/apt/lists"/*

log "[5/10] Verify rootfs essentials and boot files"
for f in "$ROOTFS/boot/vmlinuz-$KV" "$ROOTFS/boot/initrd.img-$KV" \
         "$ROOTFS/usr/bin/Xorg" "$ROOTFS/usr/sbin/lightdm" \
         "$ROOTFS/usr/bin/xfce4-session" "$ROOTFS/usr/bin/fcitx5" \
         "$ROOTFS/usr/bin/docker"; do
    [ -e "$f" ] || die "expected file missing after provision: $f"
done
python3 - "$ROOTFS/boot/initrd.img-$KV" <<'PY'
import sys, zlib
data = open(sys.argv[1], 'rb').read()
# initramfs from initramfs-tools on Ubuntu contains an uncompressed early cpio
# followed by a gzip-compressed main archive (and possibly more gzip members).
first = data.find(b'\x1f\x8b\x08')
assert first >= 0, 'no gzip stream found in initrd'
d = zlib.decompressobj(16 + zlib.MAX_WBITS)
out = d.decompress(data[first:])
assert d.eof, 'initrd gzip stream is truncated'
print('initrd OK: %d bytes total, gzip payload starts at %d, %d bytes decompressed' % (len(data), first, len(out)))
PY

# extlinux config + board DTB (only in the image, not needed in /rootfs/boot)
mkdir -p "$ROOTFS/boot/extlinux" "$ROOTFS/boot/dtb/rockchip"
cp "$DTB_SRC" "$ROOTFS/boot/dtb/rockchip/rk3588-minipc-v11.dtb"
cat > "$ROOTFS/boot/extlinux/extlinux.conf" <<EOT
DEFAULT ubuntu
TIMEOUT 3
PROMPT 0

LABEL ubuntu
  KERNEL /boot/vmlinuz-$KV
  INITRD /boot/initrd.img-$KV
  FDT /boot/dtb/rockchip/rk3588-minipc-v11.dtb
  APPEND root=PARTLABEL=ubuntu-root rootwait rw console=ttyS2,1500000 console=tty1 loglevel=4 cma=256M panic=10
EOT

log "[6/10] Create ext4 root filesystem"
USED_KB="$(du -sk "$ROOTFS" | awk '{print $1}')"
# Initial fs: used space + 2 GiB headroom, rounded up to 512 MiB (shrunk afterwards)
SIZE_MB=$(( USED_KB / 1024 + 2048 ))
SIZE_MB=$(( (SIZE_MB + 511) / 512 * 512 ))
log "rootfs usage: $((USED_KB/1024)) MiB, creating ${SIZE_MB} MiB ext4 filesystem"
truncate -s "${SIZE_MB}M" "$EXT4_IMG"
mkfs.ext4 -q -F -m 1 -L ubuntu-root "$EXT4_IMG"
LOOPE="$(losetup -f --show "$EXT4_IMG")"
LOOPS+=("$LOOPE")
mkdir -p "$WORK_DIR/img-mnt"
mount "$LOOPE" "$WORK_DIR/img-mnt"
cp -a "$ROOTFS/." "$WORK_DIR/img-mnt/"
sync
umount "$WORK_DIR/img-mnt"
e2fsck -f -y "$LOOPE" >/dev/null
resize2fs -M "$LOOPE" >/dev/null
FS_BLOCKS="$(dumpe2fs -h "$LOOPE" 2>/dev/null | awk -F: '/^Block count:/{gsub(/ /,"",$2); print $2}')"
FS_BS="$(dumpe2fs -h "$LOOPE" 2>/dev/null | awk -F: '/^Block size:/{gsub(/ /,"",$2); print $2}')"
losetup -d "$LOOPE"
[ -n "$FS_BLOCKS" ] && [ -n "$FS_BS" ] || die "could not read ext4 geometry"
log "minimized ext4: blocks=$FS_BLOCKS block_size=$FS_BS ($((FS_BLOCKS * FS_BS / 1024 / 1024)) MiB)"
rm -rf "$ROOTFS"

log "[7/10] Assemble rkweb eMMC image (rkweb U-Boot + GPT + ext4)"
python3 "$SCRIPT_DIR/make-rkweb-img.py" \
    --ext4 "$EXT4_IMG" \
    --idbloader "$IDBLOADER" \
    --uboot "$UBOOT" \
    --out "$OUT_IMG"
rm -f "$EXT4_IMG"

log "[8/10] Verify image"
sfdisk --verify "$OUT_IMG"
sfdisk -l "$OUT_IMG" | grep -E "Disklabel|ubuntu-root|Start|Sector" || true
LOOPV="$(losetup -f --show -o $((65536*512)) "$OUT_IMG")"
LOOPS+=("$LOOPV")
e2fsck -fn "$LOOPV" >/dev/null && log "e2fsck -fn OK"
losetup -d "$LOOPV"

log "[9/10] Compress and split (for GitHub Release 2 GiB asset limit)"
GZ="$OUT_IMG.gz"
pigz -1 -p "$(nproc)" -c "$OUT_IMG" > "$GZ"
IMG_SHA="$(sha256sum "$OUT_IMG" | awk '{print $1}')"
GZ_SHA="$(sha256sum "$GZ" | awk '{print $1}')"
rm -f "$OUT_IMG"

BASE_GZ="$OUTPUT_DIR/${IMAGE_NAME}.gz"
mv "$GZ" "$BASE_GZ"
{
    echo "# sha256 of complete uncompressed image and of re-assembled .img.gz"
    echo "$IMG_SHA  $IMAGE_NAME"
    echo "$GZ_SHA  ${IMAGE_NAME}.gz"
} > "$OUTPUT_DIR/SHA256SUMS"

LIMIT=$(( PART_SPLIT_MIB * 1024 * 1024 ))
GZ_SIZE="$(stat -c%s "$BASE_GZ")"
if [ "$GZ_SIZE" -le "$LIMIT" ]; then
    log "compressed image is $GZ_SIZE bytes (single file, no split)"
else
    log "compressed image is $GZ_SIZE bytes; splitting into ${PART_SPLIT_MIB} MiB parts"
    split -b "$LIMIT" -d -a 2 "$BASE_GZ" "${BASE_GZ}.part"
    rm -f "$BASE_GZ"
    sha256sum "${BASE_GZ}".part* >> "$OUTPUT_DIR/SHA256SUMS"
fi

log "[10/10] Write build info"
{
    echo "image: $IMAGE_NAME"
    echo "kernel: $KV (extracted from ImmortalWrt 6.18 image)"
    echo "dtb: rk3588-minipc-v11-immortalwrt-618.dtb (rev $(grep -aoE '20[0-9]{6}-mainline618-[0-9]+' "$DTB_SRC" | head -n1), sha256 $(sha256sum "$DTB_SRC" | awk '{print $1}'))"
    echo "uboot: minipc-v11-uboot.img (sha256 $(sha256sum "$UBOOT" | awk '{print $1}'))"
    echo "idbloader: minipc-v11-idbloader.img (sha256 $(sha256sum "$IDBLOADER" | awk '{print $1}'))"
    echo "ext4: blocks=$FS_BLOCKS block_size=$FS_BS size=$((FS_BLOCKS * FS_BS)) bytes"
    echo "image_size_bytes: $(( (65536 + FS_BLOCKS * FS_BS / 512 + 33) * 512 ))"
    echo "compressed_size_bytes: $GZ_SIZE"
    echo "uncompressed_sha256: $IMG_SHA"
    echo "compressed_sha256: $GZ_SHA"
    echo "built_at_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ -n "${GITHUB_SERVER_URL:-}" ] && echo "run: ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
} > "$OUTPUT_DIR/BUILD_INFO.txt"

ls -lh "$OUTPUT_DIR"
log "DONE"
