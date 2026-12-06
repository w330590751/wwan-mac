# wwan-mac — VoCat 原生 macOS 移植版

> 本项目基于开源项目 **[MengMengCode/VoCat](https://github.com/MengMengCode/VoCat)** 移植而来，为其增加了原生 macOS（Darwin）支持，无需 Linux 虚拟机即可在 macOS 上运行完整 VoCat（已在 macOS 15 x86_64 + Sierra Wireless EM7430 + XESIM 实测打通完整 VoWiFi 注册与 IMS 短信）。

## macOS 原生适配层

- `internal/modem/darwin_libusb.go`：基于 `libusb-1.0` 纯用户态直接访问 USB 模组 AT 接口（无需 kext 或串口驱动，内置 Sierra EM7430 `1199:9077`、EM7455 `1199:9071`、Quectel EC25 `2c7c:0125` 发现）
- `internal/vowifi/ike/userspace_darwin.go`：基于 macOS 原生 `utun` + `ifconfig`/`route` 实现纯用户态 ESP VoWiFi 隧道
- `internal/vowifi/ims/security_darwin.go`：基于 macOS 原生 `/usr/sbin/setkey`（PF_KEY v2）实现 IMS `ipsec-3gpp` Transport Mode ESP SA 与 SPD 策略

## 从源码编译

前置依赖：Xcode Command Line Tools、`libusb`、`pkg-config`、Go 1.25+、Node.js 22+。

```bash
# 1. 编译前端
cd web
npm ci
npm run build
cd ..

# 2. 编译 macOS 二进制
CGO_ENABLED=1 go build -o vocat ./cmd/vocat
```

## 初始化与运行

```bash
# 初始化管理员账号
mkdir -p ./data
printf "your_password\n" | ./vocat bootstrap-admin --database ./data/vocat.db --username admin

# 启动服务（开启 VoWiFi 创建 utun 隧道和 setkey SA 需要 sudo 权限）
sudo VOCAT_ADDR="127.0.0.1:7575" \
  VOCAT_DATABASE_PATH="$PWD/data/vocat.db" \
  VOCAT_SECURE_COOKIES="false" \
  ./vocat serve
```

启动后在浏览器访问：`http://127.0.0.1:7575`
