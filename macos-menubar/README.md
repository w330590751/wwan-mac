# Cellular.app — macOS 菜单栏控制中心（EM7430 / EM7455 + VoCat 联动）

> 本菜单栏应用的底层 MBIM/NCM 数据引擎与打包架构基于开源项目 **[StefanAlMare/macOS-Cellular-EM7455-MC7455](https://github.com/StefanAlMare/macOS-Cellular-EM7455-MC7455)**，在此基础上适配了 **Sierra Wireless EM7430 (`1199:9077`)**，并全面重构了 **macOS 原生毛玻璃 Popover 控制中心 UI**，与 [VoCat macOS 移植版](../docs/README.macos.md) 深度联动。

## 功能特性

- **原生毛玻璃控制中心 UI**：自适应 macOS 深色/浅色模式，彩色状态胶囊（`VoWiFi 在线` / `4G 已连接` / `LTE 漫游` / `未连接`）与实时信号格；
- **运营商 & 本机号码**：实时同步 VoCat 识别到的运营商、信号强度（dBm）及本机号码（点击一键复制）；
- **eSIM 一键切换**：直接读取并切换 XESIM / eUICC 内的已安装 eSIM Profile；
- **四大原生控制开关**：
  - **Wi-Fi 通话 (VoWiFi)** — 实时调用 VoCat API 开关 VoWiFi；
  - **蜂窝数据（4G 上网）** — 通过 EM7430 MBIM 通道建立 `utun` 4G 上网；
  - **数据漫游保护** — 默认关闭并锁定 4G 流量，防止海外卡误跑漫游费；
  - **飞行模式** — 实时开关模组蜂窝射频（不影响 VoWiFi）；
- **一键直达**：快速打开 VoCat Web 控制台（`http://127.0.0.1:7575`）与连接日志。

## 编译与打包

需要 Xcode Command Line Tools 及 `libusb`（可通过 Homebrew 安装或通过环境变量 `USBPREFIX` 指定自定义编译路径）：

```bash
cd macos-menubar/Installer
chmod +x build-pkg.sh
./build-pkg.sh
# 安装生成的 .pkg
sudo installer -pkg Release/Cellular-2.6.2.pkg -target /
```

## 与 VoCat 联动配置

为菜单栏应用创建一个 VoCat API Token 并保存到 `/opt/vocat/data/menubar.token`（或 `~/.vocat/menubar.token`，也可通过 `VOCAT_TOKEN_PATH` 指定）：

```bash
./vocat token create --database /path/to/vocat.db --ttl 87600h cellular-menubar
```
