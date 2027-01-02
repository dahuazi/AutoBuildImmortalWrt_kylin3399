#!/bin/bash
# Provision the Ubuntu 24.04 (noble) arm64 rootfs for rk3588-minipc-v11.
# Runs inside the chroot created by build-ubuntu.sh.
set -euo pipefail
set -x
export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8
export LC_ALL=C.UTF-8
: "${KV:?KV (kernel version) environment variable is required}"

echo "=== [1] apt install packages (kernel $KV) ==="
apt-get update -y
apt-get install -y \
  systemd systemd-sysv systemd-resolved dbus dbus-x11 \
  locales tzdata ca-certificates console-setup keyboard-configuration \
  network-manager net-tools iproute2 iputils-ping ethtool usbutils pciutils \
  openssh-server sudo curl wget nano vim-tiny unzip zip htop \
  initramfs-tools kmod udev e2fsprogs fdisk gdisk cloud-guest-utils rsync \
  xfce4 xfce4-terminal xfce4-taskmanager xfce4-power-manager \
  xfce4-pulseaudio-plugin xfce4-notifyd xfce4-screenshooter \
  xfce4-whiskermenu-plugin xfce4-clipman-plugin mousepad \
  lightdm lightdm-gtk-greeter \
  xserver-xorg xinit xinput x11-xserver-utils \
  mesa-utils libgl1-mesa-dri \
  fonts-noto-cjk fonts-wqy-microhei fonts-dejavu-core \
  fcitx5 fcitx5-chinese-addons fcitx5-config-qt fcitx5-frontend-gtk3 im-config \
  docker.io linux-firmware

# A few useful extras are best-effort: never fail the whole build if one is absent.
for pkg in fcitx5-pinyin fcitx5-frontend-gtk4 fcitx5-frontend-qt5 \
           mesa-vulkan-drivers xserver-xorg-video-fbdev \
           network-manager-gnome wireless-tools wpasupplicant; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1; then
    if ! apt-get install -y "$pkg"; then
      echo "WARN: optional package $pkg could not be installed (ignored)"
    fi
  fi
done

echo "=== [2] hostname / hosts ==="
echo minipc-v11 > /etc/hostname
cat > /etc/hosts <<'EOT'
127.0.0.1	localhost
127.0.1.1	minipc-v11
::1		localhost ip6-localhost ip6-loopback
ff02::1		ip6-allnodes
ff02::2		ip6-allrouters
EOT

echo "=== [3] locale / timezone / keyboard ==="
sed -i -E 's/^# ?(zh_CN\.UTF-8 UTF-8|en_US\.UTF-8 UTF-8)/\1/' /etc/locale.gen
locale-gen
update-locale LANG=zh_CN.UTF-8
echo Asia/Shanghai > /etc/timezone
ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
grep -q '^XKBLAYOUT' /etc/default/keyboard 2>/dev/null || echo 'XKBLAYOUT="us"' >> /etc/default/keyboard

echo "=== [4] root account: root / 123456 ==="
usermod -s /bin/bash root
echo 'root:123456' | chpasswd
passwd -u root >/dev/null 2>&1 || true
mkdir -p /root

echo "=== [5] XFCE + LightDM (autologin root) ==="
mkdir -p /etc/lightdm/lightdm.conf.d /root/.config /root/.cache /root/.local/share /root/Desktop /root/Downloads
cat > /etc/lightdm/lightdm.conf.d/60-minipc-v11.conf <<'EOT'
[Seat:*]
user-session=xfce
greeter-session=lightdm-gtk-greeter
autologin-user=root
autologin-user-timeout=0
autologin-session=xfce
allow-guest=false
EOT
printf '[Desktop]\nSession=xfce\n' > /root/.dmrc

mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/10-rk3588-modesetting.conf <<'EOT'
Section "Device"
    Identifier "Rockchip RK3588"
    Driver "modesetting"
EndSection
EOT

echo "=== [6] Chinese input method: fcitx5 + pinyin ==="
cat > /root/.xinputrc <<'EOT'
run_im fcitx5
EOT
mkdir -p /root/.config/fcitx5 /root/.config/autostart
cat > /root/.config/fcitx5/profile <<'EOT'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=pinyin
Layout=

[GroupOrder]
0=Default
EOT
cat > /root/.config/autostart/fcitx5.desktop <<'EOT'
[Desktop Entry]
Type=Application
Name=Fcitx 5
Exec=fcitx5 -d
Hidden=false
X-GNOME-Autostart-enabled=true
EOT
if [ -f /etc/environment ]; then cp /etc/environment /tmp/environment.orig; fi
cat > /etc/environment <<'EOT'
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games"
GTK_IM_MODULE=fcitx
QT_IM_MODULE=fcitx
XMODIFIERS=@im=fcitx
SDL_IM_MODULE=fcitx
EOT

echo "=== [7] network: NetworkManager (DHCP), fixed eth0/eth1 names ==="
mkdir -p /etc/systemd/network
# Naming matches the DTB (ethernet@fe1b0000 has label = "eth0") and OpenWrt:
#   eth0 = onboard GMAC fe1b0000 (RTL8211F), eth1 = PCIe RTL8111/8168 (domain 4, bus 0x41)
cat > /etc/systemd/network/10-gmac-eth0.link <<'EOT'
# GMAC fe1b0000 (RTL8211F): onboard port, eth0
[Match]
Path=platform-fe1b0000.ethernet

[Link]
Name=eth0
MACAddressPolicy=persistent
EOT
cat > /etc/systemd/network/20-rtl8168-eth1.link <<'EOT'
# PCIe RTL8111/8168 (0004:41:00.0): second port, eth1. Its EEPROM MAC is all-zero, so set one.
[Match]
Path=pci-0004:41:00.0

[Link]
Name=eth1
MACAddressPolicy=none
MACAddress=00:20:18:e4:c3:d3
EOT

systemctl enable NetworkManager.service NetworkManager-dispatcher.service || true
systemctl enable systemd-resolved.service || true
systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service 2>/dev/null || true
systemctl mask systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service 2>/dev/null || true

echo "=== [8] SSH (root login enabled) ==="
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/10-minipc-v11.conf <<'EOT'
PermitRootLogin yes
PasswordAuthentication yes
EOT
if [ -e /lib/systemd/system/ssh.socket ] || [ -e /usr/lib/systemd/system/ssh.socket ]; then
  systemctl enable ssh.socket || true
  systemctl disable ssh.service 2>/dev/null || true
else
  systemctl enable ssh.service || true
fi

echo "=== [9] Docker ==="
systemctl enable docker.service docker.socket || true

echo "=== [10] serial console + first boot grow + timesync ==="
systemctl enable serial-getty@ttyS2.service || true
systemctl enable firstboot-grow.service || true
systemctl enable systemd-timesyncd.service || true
touch /etc/cloud/cloud-init.disabled 2>/dev/null || { mkdir -p /etc/cloud; touch /etc/cloud/cloud-init.disabled; }

echo "=== [11] WiFi module config (brcmfmac) ==="
mkdir -p /etc/modprobe.d /etc/modules-load.d
printf 'options brcmfmac feature_disable=0x282000\n' > /etc/modprobe.d/brcmfmac.conf
printf 'brcmfmac\n' > /etc/modules-load.d/brcmfmac.conf

echo "=== [12] initramfs (gzip; needed for 2017-era BSP U-Boot) ==="
sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf
grep -q '^COMPRESS=gzip' /etc/initramfs-tools/initramfs.conf
# extra modules needed to bring up HDMI/GPU early on RK3588 (only list ones that exist)
depmod -a "$KV"
: > /etc/initramfs-tools/modules
for m in phy-rockchip-samsung-hdptx panthor panfrost; do
  if modinfo -k "$KV" -F filename "$m" >/dev/null 2>&1; then
    echo "$m" >> /etc/initramfs-tools/modules
  else
    echo "NOTE: module $m not found in $KV, skipped from initramfs"
  fi
done
KVERS="$KV" update-initramfs -c -k "$KV"
ls -la "/boot/vmlinuz-$KV" "/boot/initrd.img-$KV"

echo "=== [13] cleanup ==="
rm -f /etc/machine-id
touch /etc/machine-id
rm -f /var/lib/dbus/machine-id
apt-get clean
rm -rf /var/lib/apt/lists/*
ln -sf ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
echo "PROVISION_DONE"
