#!/bin/sh
# ============================================================================
# 构建 OpenWrt 25.12 原生 .apk 软件包（apk-tools v3 / ADB 格式，文件头 "ADBd"）
#
# 用法:
#   VER=26.3 APK_BIN=/path/to/apk ./scripts/build-apk.sh
#
# 环境变量:
#   VER           上游 node 包版本（tag 去 v），默认 26.3
#                用于下载上游核心 Gullix-node-<VER>-linux-<arch>.tar.gz
#   PRODUCT_VER   上游产品完整版本（如 26.3.0），默认等于 VER
#                用于发布文件名（<版本>）、apk 内部版本与页面展示
#   PKG_RELEASE   包 release 号，默认按内容哈希派生
#   ARCHS         架构列表（与上游 node 包命名一致），默认 "amd64 arm64 armv7 x86"
#   UPSTREAM_TAG  上游 release tag，默认 v$VER
#   UPSTREAM_REPO 上游仓库，默认 Gullix-Development-Team/Gullix
#   APK_BIN       带 mkpkg 子命令的 apk 可执行文件（必填）
#   OUT           输出目录，默认 release
#   WORK          中间目录，默认 .build
# ============================================================================
set -e

# 上游 node 包版本（tag 去 v）。上游资产命名：
#   Gullix-node-26.3-linux-arm64.tar.gz   ← node 包用两段版本
#   Gullix-26.3.0-linux-amd64.tar.gz      ← 桌面/产品包用完整版本
VER="${VER:-26.3}"
# 上游产品完整版本（如 26.3.0）。CI 会从上游 release 资产名里解析出来。
PRODUCT_VER="${PRODUCT_VER:-$VER}"
# ---------------------------------------------------------------------------
# 包修订号（PKG_RELEASE）按「我们自研内容 + 上游版本」的哈希派生
#
#   为什么要派生而不是写死：
#     apk 只在「包版本发生变化」时才执行包内的 .post-install / .pre-deinstall。
#     上游版本号不变但包内容改了（修 bug）时，如果修订号也不变，apk 会跳过
#     安装脚本，防火墙规则就加不上、旧的规则也删不掉。
#
#   派生规则：
#     内容不变 -> 修订号不变（每 2 小时的定时重建不会刷版本号）
#     内容变了 -> 修订号变化（apk 视为升级，正常执行安装脚本）
#
#   还可以用环境变量 PKG_RELEASE 强制指定。
# ---------------------------------------------------------------------------
calc_release() {
	( cd "$ROOT" && find bridge files luci-app-gullix scripts -type f 2>/dev/null \
		| LC_ALL=C sort \
		| while IFS= read -r f; do
			printf '%s ' "$f"
			sha256sum "$f" 2>/dev/null | cut -d' ' -f1
		  done
	  printf 'ver=%s\nproduct=%s\n' "$VER" "$PRODUCT_VER"
	) | sha256sum | cut -c1-6
}

if [ -z "$PKG_RELEASE" ]; then
	: # 实际计算放在 ROOT 设定之后（见下）
fi
ARCHS="${ARCHS:-amd64 arm64 armv7 x86}"
UPSTREAM_TAG="${UPSTREAM_TAG:-v$VER}"
UPSTREAM_REPO="${UPSTREAM_REPO:-Gullix-Development-Team/Gullix}"
OUT="${OUT:-release}"
WORK="${WORK:-.build}"

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"

# 包修订号：按内容哈希派生（内容不变则修订号不变；内容变了 apk 才会当升级跑安装脚本）
if [ -z "$PKG_RELEASE" ]; then
	HASH=$(calc_release)
	# 4 位十六进制 -> 1..999 的十进制修订号
	PKG_RELEASE=$(( 0x$(printf '%s' "$HASH" | cut -c1-4) % 999 + 1 ))
	# 若上一次发布的修订号更大，取「上次 + 1」，保证修订号只增不减。
	# 否则内容更新后修订号反而变小，apk 会提示 Downgrading，容易被误认为装错包。
	if [ -n "${PREV_PKGREL:-}" ] && [ "${PREV_PKGREL}" -gt "${PKG_RELEASE}" ] 2>/dev/null; then
		PKG_RELEASE=$(( PREV_PKGREL + 1 ))
		echo "==> 内容哈希 $HASH -> 包修订号 r$PKG_RELEASE（上次 r$PREV_PKGREL，只增不减）"
	else
		echo "==> 内容哈希 $HASH -> 包修订号 r$PKG_RELEASE"
	fi
fi

[ -n "$APK_BIN" ] || { echo "!! 缺少环境变量 APK_BIN" >&2; exit 1; }
[ -x "$APK_BIN" ] || { echo "!! APK_BIN 不可执行：$APK_BIN" >&2; exit 1; }

PKGVER="$PRODUCT_VER-r$PKG_RELEASE"   # apk 版本格式：数字.数字[.数字]-r数字（26.3.0-r1）
# 发布用的文件名直接用上游产品版本号，例如 gullix-bridge_26.3.0_amd64.apk。
# 上游发新版后这里的版本号自动跟着变（26.3.1 / 26.4.1 / 27.0 ...）。
# 注意区分两个 r：
#   文件名里没有 r，写的是纯上游版本号（26.3.0）；
#   apk 内部版本里的 -rN 是「包修订号」，与上游版本无关，只写在包内、不进文件名
#   （修订号每次内容变化都会变，写进文件名会让「同一个版本的下载链接」不停失效）。
FILEVER="$PRODUCT_VER"
UPSTREAM_URL="https://github.com/$UPSTREAM_REPO/releases/download/$UPSTREAM_TAG"

mkdir -p "$OUT" "$WORK"

# 供 CI 读取的修订号（发布文件名用产品版本 26.3.0，不带修订号 rN；
# 修订号只在这里与 apk 内部版本里）
printf 'PKG_RELEASE=%s\n' "$PKG_RELEASE" > "$WORK/pkgrel"
printf 'PRODUCT_VER=%s\n' "$PRODUCT_VER" >> "$WORK/pkgrel"
echo "==> 上游产品版本：$PRODUCT_VER（发布文件名用 $PRODUCT_VER）"

# 包内文件的属主必须归 root:root，否则装到设备上会变成 nobody:nogroup
# （apk v3 的 ADB 格式会记录文件 uid/gid；CI 上以 runner 身份打包时会记成 runner）
own_root() {
	if [ "$(id -u)" = "0" ]; then
		chown -R 0:0 "$@"
	elif command -v sudo >/dev/null 2>&1; then
		sudo chown -R 0:0 "$@"
	else
		echo "!! 无法把包内文件属主改成 root（uid=$(id -u)，无 sudo）" >&2
		return 1
	fi
}

# 打包完把 staging 目录的属主还回当前用户：
# 否则目录变成 root:root 之后，后续 rm -rf / 换构建器重打包会 Permission denied。
restore_owner() {
	[ "$(id -u)" = "0" ] && return 0
	command -v sudo >/dev/null 2>&1 || return 0
	sudo chown -R "$(id -u):$(id -g)" "$@" 2>/dev/null || true
}

# 删 staging 目录（可能残留 root 属主，需要 sudo）
clean_stage() {
	rm -rf "$1" 2>/dev/null || {
		command -v sudo >/dev/null 2>&1 && sudo rm -rf "$1"
	}
}

# ----------------------------------------------------------------------------
# 1) 取上游核心二进制（静态 Go 链接，OpenWrt/musl 可直接运行）
# ----------------------------------------------------------------------------
for a in $ARCHS; do
	core="$WORK/gullix-core-$a"
	initbin="$WORK/gullix-init-$a"
	if [ ! -s "$core" ] || [ ! -s "$initbin" ]; then
		tb="$WORK/gullix-node-$a.tar.gz"
		echo "==> 下载上游核心 Gullix-node-$VER-linux-$a.tar.gz"
		curl -fsSL --retry 3 --retry-all-errors \
			"$UPSTREAM_URL/Gullix-node-$VER-linux-$a.tar.gz" -o "$tb"
		rm -rf "$WORK/node-$a"; mkdir -p "$WORK/node-$a"
		tar xzf "$tb" -C "$WORK/node-$a"
		src=$(find "$WORK/node-$a" -type f -name gullix-core | head -1)
		[ -n "$src" ] || { echo "!! 上游包里没有 gullix-core：$tb" >&2; exit 1; }
		cp "$src" "$core"
		chmod +x "$core"
		src=$(find "$WORK/node-$a" -type f -name gullix-init | head -1)
		if [ -n "$src" ]; then
			cp "$src" "$initbin"
			chmod +x "$initbin"
		fi
	fi
done

# ----------------------------------------------------------------------------
# 2) bridge 包（每个架构一份；arch 统一写 noarch，保证任意 OpenWrt 设备都能装）
# ----------------------------------------------------------------------------
for a in $ARCHS; do
	br="$ROOT/bin/gullix-bridge-$a"
	[ -s "$br" ] || { echo "!! 缺少 bridge 二进制：$br" >&2; exit 1; }

	d="$WORK/stage-bridge-$a"
	clean_stage "$d"
	mkdir -p "$d/usr/bin" "$d/etc/init.d" "$d/etc/config"
	install -m 0755 "$br" "$d/usr/bin/gullix-bridge"
	install -m 0755 "$WORK/gullix-core-$a" "$d/usr/bin/gullix-core"
	[ -s "$WORK/gullix-init-$a" ] && install -m 0755 "$WORK/gullix-init-$a" "$d/usr/bin/gullix-init"
	install -m 0755 "$ROOT/files/etc/init.d/gullix" "$d/etc/init.d/gullix"
	install -m 0644 "$ROOT/files/etc/config/gullix" "$d/etc/config/gullix"
	own_root "$d"

	out="$OUT/gullix-bridge_${FILEVER}_${a}.apk"
	rm -f "$out"
	"$APK_BIN" mkpkg -F "$d" -o "$out" \
		-I name:gullix-bridge \
		-I "version:$PKGVER" \
		-I arch:noarch \
		-I "description:Gullix network core + HTTP/gRPC bridge for LuCI ($a)" \
		-I license:AGPL-3.0-only \
		-I maintainer:rugayen \
		-I "url:https://github.com/$UPSTREAM_REPO" \
		-I origin:gullix-openwrt \
		-s post-install:"$ROOT/files/usr/share/gullix/post-install-bridge"
	restore_owner "$d"
	echo "==> $out ($(wc -c <"$out") 字节)"
done

# ----------------------------------------------------------------------------
# 3) LuCI 包（纯 Lua/HTML，noarch）
#
#    菜单由控制器（/usr/lib/lua/luci/controller/gullix.lua）注册，
#    适配 LuCI 26.x 的 lua-runtime 兼容层，不依赖 menu.d/*.json。
# ----------------------------------------------------------------------------
d="$WORK/stage-luci"
clean_stage "$d"
mkdir -p "$d/usr/lib/lua/luci/controller" \
         "$d/usr/lib/lua/luci/view/gullix" \
         "$d/usr/share/gullix"

install -m 0644 "$ROOT/luci-app-gullix/luasrc/controller/gullix.lua" \
	"$d/usr/lib/lua/luci/controller/gullix.lua"
for v in status devices services settings; do
	install -m 0644 "$ROOT/luci-app-gullix/luasrc/view/gullix/$v.htm" \
		"$d/usr/lib/lua/luci/view/gullix/$v.htm"
done
# 共享片段：样式表（style.inc.htm）与顶部子导航（nav.inc.htm）
install -m 0644 "$ROOT/luci-app-gullix/luasrc/view/gullix/style.inc.htm" \
	"$d/usr/lib/lua/luci/view/gullix/style.inc.htm"
install -m 0644 "$ROOT/luci-app-gullix/luasrc/view/gullix/nav.inc.htm" \
	"$d/usr/lib/lua/luci/view/gullix/nav.inc.htm"
install -m 0755 "$ROOT/files/usr/share/gullix/firewall.sh" "$d/usr/share/gullix/firewall.sh"
install -m 0755 "$ROOT/files/usr/share/gullix/post-install" "$d/usr/share/gullix/post-install"
install -m 0755 "$ROOT/files/usr/share/gullix/pre-deinstall" "$d/usr/share/gullix/pre-deinstall"
own_root "$d"

out="$OUT/luci-app-gullix_${FILEVER}_all.apk"
rm -f "$out"
"$APK_BIN" mkpkg -F "$d" -o "$out" \
	-I name:luci-app-gullix \
	-I "version:$PKGVER" \
	-I arch:noarch \
	-I "description:LuCI web interface for Gullix (service control + autostart + firewall)" \
	-I license:AGPL-3.0-only \
	-I maintainer:rugayen \
	-I "url:https://github.com/$UPSTREAM_REPO" \
	-I origin:gullix-openwrt \
	-s post-install:"$ROOT/files/usr/share/gullix/post-install" \
	-s pre-deinstall:"$ROOT/files/usr/share/gullix/pre-deinstall"
restore_owner "$d"
echo "==> $out ($(wc -c <"$out") 字节)"

echo "==> 全部包生成完毕：$OUT"
