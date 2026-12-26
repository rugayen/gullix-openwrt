#!/bin/sh
# ============================================================================
# 获取一个带 "mkpkg" 子命令的 apk-tools v3 可执行文件（OpenWrt 25.12 原生包格式）
#
# 用法:
#   APK_BIN=$(./scripts/apk-tools.sh source)     # 源码编译 apk-tools v3.0.5
#   APK_BIN=$(./scripts/apk-tools.sh alpine)     # 取 Alpine edge 预编译静态版
#
# 说明:
#   OpenWrt 25.12 内置的 apk 是 apk-tools 3.0.5（已核实），其软件包是 ADB 格式
#   （文件头 "ADBd"），不是老式 tar+.PKGINFO 格式。apk-tools v3 的 `apk mkpkg`
#   正好产出这种格式。优先用同版本源码编译保证 schema 完全一致。
# ============================================================================
set -e

MODE="${1:-source}"
WORK="${APK_TOOLS_WORK:-.build/apk-tools}"
SRC_VERSION="${APK_TOOLS_SRC_VERSION:-v3.0.5}"
ALPINE_VERSION="${APK_TOOLS_ALPINE_VERSION:-3.0.15}"

mkdir -p "$WORK"

# ---- 策略 A：源码编译 apk-tools v3.0.5（与 OpenWrt 25.12 内置版本一致）-----
build_from_source() {
	echo "==> 尝试源码构建 apk-tools $SRC_VERSION ..." >&2
	command -v meson >/dev/null 2>&1 || { echo "    缺少 meson" >&2; return 1; }
	command -v ninja >/dev/null 2>&1 || { echo "    缺少 ninja" >&2; return 1; }

	src="$WORK/src"
	rm -rf "$src" "$WORK/build"
	mkdir -p "$src"
	curl -fsSL --retry 3 --retry-all-errors \
		"https://github.com/alpinelinux/apk-tools/archive/refs/tags/$SRC_VERSION.tar.gz" \
		-o "$WORK/src.tar.gz"
	tar xzf "$WORK/src.tar.gz" -C "$src" --strip-components=1

	if [ ! -f "$src/meson.build" ]; then
		echo "    $SRC_VERSION 无 meson 构建，改用 make" >&2
		make -C "$src/src" -j2 >/dev/null 2>&1 || return 1
		bin=$(find "$src/src" -maxdepth 1 -type f -name apk -perm -u+x | head -1)
		[ -n "$bin" ] || return 1
		echo "$bin"
		return 0
	fi

	# lua / help / python 绑定全部关掉，避免 lua 开发头文件依赖
	meson setup "$WORK/build" "$src" \
		--prefix=/usr \
		-Dlua=disabled \
		-Dhelp=disabled \
		-Dpython=disabled \
		-Dtests=disabled \
		-Ddocs=disabled >"$WORK/meson-setup.log" 2>&1 \
		|| { echo "    meson setup 失败，见 $WORK/meson-setup.log" >&2; return 1; }
	ninja -C "$WORK/build" >"$WORK/ninja.log" 2>&1 \
		|| { echo "    ninja 失败，见 $WORK/ninja.log" >&2; return 1; }

	bin=$(find "$WORK/build" -type f -name apk -perm -u+x | head -1)
	[ -n "$bin" ] || { echo "    未生成 apk 可执行文件" >&2; return 1; }
	echo "$bin"
}

# ---- 策略 B：Alpine edge 预编译静态 apk（免编译兜底）------------------------
fetch_alpine_static() {
	echo "==> 尝试 Alpine edge 预编译 apk-tools-static ..." >&2
	apkfile="$WORK/apk-tools-static.apk"
	url="https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/apk-tools-static-${ALPINE_VERSION}-r0.apk"
	curl -fsSL --retry 3 --retry-all-errors "$url" -o "$apkfile" || return 1
	rm -rf "$WORK/alpine"; mkdir -p "$WORK/alpine"
	tar xzf "$apkfile" -C "$WORK/alpine" 2>/dev/null || return 1
	bin=$(find "$WORK/alpine" -type f -name "apk.static" | head -1)
	[ -n "$bin" ] || return 1
	chmod +x "$bin"
	echo "$bin"
}

case "$MODE" in
	source)
		build_from_source
		;;
	alpine)
		fetch_alpine_static
		;;
	*)
		# 自动：先源码，后预编译
		build_from_source && exit 0
		fetch_alpine_static
		;;
esac
