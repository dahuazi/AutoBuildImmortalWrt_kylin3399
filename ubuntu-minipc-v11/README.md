# ubuntu-minipc-v11 — Ubuntu 24.04 XFCE for RK3588 MINI PC V11

GitHub Actions 构建带 XFCE 桌面的 Ubuntu 24.04.5 LTS arm64 镜像（6.18 内核），
产物为 rkweb eMMC 整盘镜像（`img.gz`，超过 1.8 GiB 自动分卷），发布到 Release `ubuntu-minipc-v11`。

## 文件

| 文件 | 说明 |
| --- | --- |
| `build-ubuntu.sh` | 主构建脚本（root 运行）：解压 Ubuntu base、从 ImmortalWrt 6.18 镜像提取内核/模块/固件、chroot 配置、生成 ext4 + rkweb GPT 镜像、压缩分卷 |
| `provision.sh` | chroot 内执行的系统配置：XFCE、LightDM 自动登录 root、fcitx5 中文、Docker、NetworkManager(DHCP)、root/123456、zh_CN/Asia/Shanghai、initramfs(gzip) |
| `make-rkweb-img.py` | 拼装 rkweb 镜像：16 MiB 引导头（idbloader x5 + rkweb U-Boot）、32 MiB 起单分区 `ubuntu-root`（LegacyBIOSBootable）、保护 MBR + 主/备 GPT |
| `brcmfmac-pcie2.ko` | 带 PCIe 支持的 brcmfmac 模块（6.18.71-flippy-95+，AP6275P WiFi 用） |
| `RELEASE_NOTES.md` | Release 首次创建时的说明 |

复用仓库 `rk3588-minipc-v11/` 下的 `minipc-v11-idbloader.img`、`minipc-v11-uboot.img`、
`rk3588-minipc-v11-immortalwrt-618.dtb` 作为引导与设备树（当前：DTB `20270102-mainline618-5`，
idbloader/U-Boot 为 Jan 02 2027 15:22:19 同批构建，随该目录更新自动生效）。

## 触发构建

Actions → **Build Ubuntu 24.04 XFCE (rk3588-minipc-v11)** → Run workflow：

- `ubuntu_base_url`：默认 `ubuntu-base-24.04.5-base-arm64.tar.gz`
- `kernel_image_url`：默认 ophub Release 的 `immortalwrt-24.10.6-rk3588-minipc-v11-btrfs-k6.18.71.img.gz`（提供 6.18 内核/模块/固件）
- `release_tag`：默认 `ubuntu-minipc-v11`

Runner 为 `ubuntu-24.04-arm`（原生 arm64，chroot 无需 qemu；公共仓库免费）。

## 镜像布局

```
LBA 0                protective MBR
LBA 1..33            主 GPT（128 项）
0x8000               idbloader x5（步长 0x80000）
0x800000             rkweb U-Boot FIT（4 MiB）
32 MiB (LBA 65536)   分区 1 ubuntu-root（ext4，LegacyBIOSBootable）
  /boot/vmlinuz-6.18.71-flippy-95+
  /boot/initrd.img-6.18.71-flippy-95+   (gzip)
  /boot/dtb/rockchip/rk3588-minipc-v11.dtb
  /boot/extlinux/extlinux.conf          (KERNEL/INITRD/FDT/APPEND)
末尾                 备份 GPT
```

启动链：rkweb U-Boot → bootflow（仅扫描带 bootable 标志的 1 号分区）→ extlinux.conf
→ vmlinuz + initrd + DTB → `root=PARTLABEL=ubuntu-root` → firstboot-grow 扩展至整盘。

## 本地复现

需 root + Linux（arm64 最佳，x86_64 会自动安装 qemu-user-static 以 chroot）：

```bash
sudo KERNEL_IMG_GZ=immortalwrt-24.10.6-rk3588-minipc-v11-btrfs-k6.18.71.img.gz \
     UBUNTU_BASE_TAR=ubuntu-base-24.04.5-base-arm64.tar.gz \
     OUTPUT_DIR=$PWD/out \
     bash ubuntu-minipc-v11/build-ubuntu.sh
```
