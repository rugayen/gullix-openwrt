#!/bin/sh
# Gullix OpenWrt 25.12 在线安装脚本
# 用法：curl -fsSL https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
# 自动识别架构、拉取最新发布包、apk 安装、启用自启并启动服务。

set -e

REPO=rugayen/gullix-openwrt
TMP=/tmp/gullix-install
mkdir -p "$TMP"

# 1) 识别架构（OpenWrt 25.12 apk 体系）
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)        APKARCH=amd64 ;;
    aarch64|arm64) APKARCH=arm64 ;;
    armv7l|armv6l|armv5tel) APKARCH=arm ;;
    mips*|*mips*)  APKARCH=mips ;;
    *) echo "unsupported arch: $ARCH"; exit 1 ;;
esac
echo "==> arch: $ARCH -> apk arch $APKARCH"

# 2) 取最新发布版本（跟随上游）
TAG=$(wget -qO- https://api.github.com/repos/$REPO/releases/latest \
    | grep '"tag_name"' | head -1 | cut -d'"' -f4)
[ -z "$TAG" ] && { echo "failed to fetch release tag"; exit 1; }
VER=${TAG#v}
echo "==> latest release: $TAG (pkgver $VER-1)"

BASE="https://github.com/$REPO/releases/download/$TAG"
BRIDGE="$BASE/gullix-bridge_${VER}-1_${APKARCH}.apk"
LUCI="$BASE/luci-app-gullix_${VER}-1_all.apk"

# 3) 下载并安装
echo "==> downloading packages..."
wget -qO "$TMP/bridge.apk" "$BRIDGE" || { echo "download failed: $BRIDGE"; exit 1; }
wget -qO "$TMP/luci.apk" "$LUCI" || { echo "download failed: $LUCI"; exit 1; }

echo "==> apk add ..."
apk add "$TMP/bridge.apk" "$TMP/luci.apk"

# 4) 启用自启并启动（防火墙规则由 luci 包 .post-install 自动注册）
uci set gullix.@gullix[0].enabled='1'
uci set gullix.@gullix[0].portal_url='https://2t2t.top'
uci commit gullix
/etc/init.d/gullix enable
/etc/init.d/gullix start

# 5) 状态
sleep 1
if /etc/init.d/gullix running >/dev/null 2>&1; then
    echo "==> installed & running: Gullix OpenWrt $VER"
else
    echo "==> installed, service start failed - check: logread | grep gullix"
fi
echo "==> LuCI: 服务 → Gullix（仪表盘 / 设备信任 / 服务共享 / 设置）"

rm -rf "$TMP"
