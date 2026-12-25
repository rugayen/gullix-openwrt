#!/bin/sh
# Build gullix-core + luci-app-gullix .apk for the target arch (OpenWrt 25.12 apk).
# Usage: ./scripts/build.sh <openwrt-sdk-path>
# Env:   TARGET_ARCH (arm64|amd64|arm|mips), GOHOST (go binary)

set -e

TARGET_ARCH="${TARGET_ARCH:-arm64}"
SDK="${SDK:-$OPENWRT_SDK}"
OUT=bin
mkdir -p "$OUT"

if [ -z "$SDK" ]; then
	echo "==> set SDK to your OpenWrt 25.12 SDK root, or run inside the SDK" >&2
fi

# 1) cross-compile core + bridge (CGO disabled -> pure static, runs on OpenWrt)
cd "$(dirname "$0")/.."
export CGO_ENABLED=0 GOOS=linux GOARCH="$TARGET_ARCH"
go build -trimpath -o "$OUT/gullix-core" ./bridge
mkdir -p "$OUT/files/usr/bin"
cp "$OUT/gullix-core" "$OUT/files/usr/bin/gullix-bridge"
echo "==> bridge built: $OUT/gullix-bridge"

# 2) package with OpenWrt SDK (if present)
if [ -n "$SDK" ]; then
	export PATH="$SDK/staging_dir/host/bin:$PATH"
	make -C "$SDK" package/gullix-core/compile \
		V=s TARGET_ARCH="$TARGET_ARCH" || true
	make -C "$SDK" package/luci-app-gullix/compile \
		V=s TARGET_ARCH="$TARGET_ARCH" || true
	echo "==> apk in $SDK/bin/"
else
	echo "==> SDK not set; apk step skipped. Place files/ + Makefile at SDK/package/gullix-core and run 'make package/gullix-core/compile V=s'"
fi
