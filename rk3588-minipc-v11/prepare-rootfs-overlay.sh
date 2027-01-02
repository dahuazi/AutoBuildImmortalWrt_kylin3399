#!/bin/sh
# 生成 rk3588-minipc-v11 的 rootfs 覆盖目录 (供 ImageBuilder 的 FILES 注入)
#
# 内容:
#   etc/modules.d/45-ata-ahci   : 开机自动加载 ahci 驱动 (PCIe SATA 转接卡)
#   etc/init.d/pcie-rescan      : 开机后重试 PCIe rescan, 解决 dw-pcie 链路训练偶发超时
#   etc/rc.d/S99pcie-rescan     : 开机启动链接 (在构建机生成, 避免 Windows checkout 丢失符号链接)
#
# 用法: prepare-rootfs-overlay.sh <输出目录>
set -e

OUT="${1:?usage: prepare-rootfs-overlay.sh <output-dir>}"
SRC="$(cd "$(dirname "$0")" && pwd)/overlay"

mkdir -p "$OUT/etc/modules.d" "$OUT/etc/init.d" "$OUT/etc/rc.d"
cp -f "$SRC/etc/modules.d/45-ata-ahci" "$OUT/etc/modules.d/45-ata-ahci"
cp -f "$SRC/etc/init.d/pcie-rescan" "$OUT/etc/init.d/pcie-rescan"
chmod 755 "$OUT/etc/init.d/pcie-rescan"
ln -sf ../init.d/pcie-rescan "$OUT/etc/rc.d/S99pcie-rescan"

echo "✅ rk3588-minipc-v11 rootfs overlay 已准备到: $OUT"
find "$OUT" -mindepth 1 | sort
