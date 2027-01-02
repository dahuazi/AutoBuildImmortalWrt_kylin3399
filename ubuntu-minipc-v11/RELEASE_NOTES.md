# Ubuntu 24.04.5 LTS (noble) XFCE — RK3588 MINI PC V11 (rkweb eMMC 镜像)

适用于 rk3588-minipc-v11（RK3588，64G eMMC，HDMI，双有线网口），复用板载 rkweb U-Boot。

## 系统内容

- 内核：6.18.71-flippy-95+（提取自 rk3588-minipc-v11 的 ImmortalWrt 6.18.71 固件）
- 设备树：rk3588-minipc-v11-immortalwrt-618.dtb（`rkweb,iwrt-dtb-rev = 20270102-mainline618-5`，启用 M.2 B-key/4G 供电）
- 引导：rkweb U-Boot（`minipc-v11-idbloader.img` + `minipc-v11-uboot.img`，Jan 02 2027 15:22:19 同批构建）+ extlinux bootflow + gzip initramfs
- 桌面：Xubuntu/XFCE（LightDM，root 自动登录）
- 中文：`zh_CN.UTF-8`，时区 `Asia/Shanghai`，预装 fcitx5 + 拼音输入法、Noto CJK 字体
- 账号：`root` / `123456`（SSH 已允许 root 密码登录）
- 网络：DHCP（NetworkManager）；`eth0` = 板载 GMAC fe1b0000（RTL8211F），`eth1` = PCIe RTL8168（固定 MAC `00:20:18:e4:c3:d3`），命名与 DTB/OpenWrt 一致
- 预装：Docker（`docker.service` / `docker.socket` 已启用）
- 主机名：`minipc-v11`；串口调试：`ttyS2` 1500000 8N1
- 首次开机自动执行 `firstboot-grow.service`：迁移备份 GPT → 扩展分区 → 在线扩展 ext4 到整块 eMMC（约 59 GiB）

## 烧录到 eMMC

1. 设备进入 rkweb 网页刷机界面（U-Boot 启动时提示的 `http://<设备IP>/`）
2. 上传本页的 `ubuntu-24.04.5-xfce-arm64-minipc-v11-rkweb.img`（若只有分卷，见下）
3. **取消勾选“保留引导”**（整盘覆盖，会清掉现有系统与分区）
4. 等待写入完成设备自动重启；首次开机约 1~2 分钟自动扩容后进入 XFCE 桌面

> 如之前刷过 GPT 布局镜像（ImmortalWrt 等），建议先整盘擦除（RKDevTool「擦除Flash」或 `rkdeveloptool ef`），再用 rkweb 写入。

## 分卷合并

若下载的是 `...img.gz.part00`、`...img.gz.part01` …（GitHub Release 单文件 2 GiB 限制）：

```bash
cat ubuntu-24.04.5-xfce-arm64-minipc-v11-rkweb.img.gz.part* > ubuntu-24.04.5-xfce-arm64-minipc-v11-rkweb.img.gz
sha256sum -c SHA256SUMS   # 校验合并后的 .gz
gzip -d ubuntu-24.04.5-xfce-arm64-minipc-v11-rkweb.img.gz
```

## 校验

`SHA256SUMS` 同时给出完整 `.img` 与 `.img.gz` 的 SHA256，以及各分卷的 SHA256。

## 说明与待验证

- 首版镜像由 Actions 自动构建；HDMI 显示、GPU 加速（Mesa panfrost/panthor）、WiFi（AP6275P，已替换 PCIe 版 brcmfmac 驱动）、Docker 拉起均需上机确认
- XFCE 使用 Xorg + modesetting；若 GPU GL 驱动不可用会自动回退软件渲染
- 未预装浏览器（Ubuntu 24.04 下 Firefox/Chromium 默认走 snap，镜像不带 snapd），可在系统内自行 `apt install` 其他浏览器或启用 snap
