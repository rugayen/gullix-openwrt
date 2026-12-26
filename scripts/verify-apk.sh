#!/bin/sh
# ============================================================================
# 用「OpenWrt 25.12 官方自带的 apk」校验 .apk 包是否真机能装
#
# 做法：下载 OpenWrt 25.12 x86/64 rootfs（真实文件系统 + 真实 apk 数据库），
#       从里面取出 /usr/bin/apk（apk-tools 3.0.5，musl 动态链接，用它自带的
#       ld-musl 运行），然后把待测包装进这个 root 里 add 一遍，装得上才算合格。
#
# 环境变量:
#   OW_VER    OpenWrt 版本，默认 25.12.7
#   OW_TARGET OpenWrt target，默认 x86/64
#   OUT       待校验包目录，默认 release
#   WORK      中间目录，默认 .build/verify
# ============================================================================
set -e

OW_VER="${OW_VER:-25.12.7}"
OW_TARGET="${OW_TARGET:-x86/64}"
OUT="${OUT:-release}"
WORK="${WORK:-.build/verify}"

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"
mkdir -p "$WORK"

RFS="$WORK/rootfs"
if [ ! -x "$RFS/usr/bin/apk" ]; then
	echo "==> 下载 OpenWrt $OW_VER ($OW_TARGET) rootfs（约 5MB，取官方 apk 与真实 db）"
	rm -rf "$RFS" 2>/dev/null || sudo rm -rf "$RFS" 2>/dev/null || true
	mkdir -p "$RFS"
	# 目录名是 x86/64，但压缩包名里是 x86-64
	OW_TARGET_FILE=$(echo "$OW_TARGET" | tr '/' '-')
	curl -fsSL --retry 3 --retry-all-errors \
		"https://downloads.openwrt.org/releases/$OW_VER/targets/$OW_TARGET/openwrt-$OW_VER-$OW_TARGET_FILE-rootfs.tar.gz" \
		-o "$WORK/rootfs.tar.gz"
	tar xzf "$WORK/rootfs.tar.gz" -C "$RFS"
fi

LOADER=$(find "$RFS/lib" -maxdepth 1 -name 'ld-musl-*.so.1' | head -1)
[ -x "$LOADER" ] || { echo "!! 找不到 musl loader（$RFS/lib/ld-musl-*.so.1）" >&2; exit 1; }

LIBPATH="$RFS/lib:$RFS/usr/lib"
[ -d "$RFS/usr/lib/x86_64-linux-musl" ] && LIBPATH="$LIBPATH:$RFS/usr/lib/x86_64-linux-musl"

# 必须以 root 运行官方 apk：
# 非 root 身份解包时无法 chown，解出来的文件属主会变成「安装者本人」(CI 上是 uid 1001)，
# 这样「包内文件属主必须是 root」的校验就失去意义（真机上 apk 始终以 root 运行）。
SUDO=""
if [ "$(id -u)" != "0" ]; then
	if command -v sudo >/dev/null 2>&1; then
		SUDO="sudo"
	else
		echo "!! 需要 root（或免密 sudo）才能做属主校验" >&2
		exit 1
	fi
fi

owapk() {
	$SUDO "$LOADER" --library-path "$LIBPATH" "$RFS/usr/bin/apk" "$@"
}

echo "==> OpenWrt 官方 apk 版本："
owapk --version

# 直接把官方 rootfs 当测试 root：db / world / keys 都是真实设备上的那一份
TESTROOT="$RFS"
fail=0
for f in "$OUT"/*.apk; do
	[ -f "$f" ] || continue
	echo "==> 校验 $f"
	if ! owapk --root "$TESTROOT" --allow-untrusted --no-network --force-no-chroot \
			--force-non-repository add "$f"; then
		echo "!! 安装失败：$f" >&2
		fail=1
		continue
	fi
done

echo "==> 已安装包列表（gullix 相关）："
owapk --root "$TESTROOT" --no-network --force-no-chroot info 2>/dev/null | grep -i gullix || \
	owapk --root "$TESTROOT" --no-network --force-no-chroot info || true

for p in gullix-bridge luci-app-gullix; do
	if owapk --root "$TESTROOT" --no-network --force-no-chroot info -e "$p" >/dev/null 2>&1; then
		echo "==> $p 已装入 OpenWrt rootfs"
	else
		echo "!! $p 未装入 OpenWrt rootfs" >&2
		fail=1
	fi
done

[ -x "$TESTROOT/usr/bin/gullix-bridge" ] || { echo "!! 缺少 /usr/bin/gullix-bridge" >&2; fail=1; }
[ -x "$TESTROOT/usr/bin/gullix-core" ]   || { echo "!! 缺少 /usr/bin/gullix-core" >&2; fail=1; }
[ -f "$TESTROOT/usr/lib/lua/luci/controller/gullix.lua" ] || { echo "!! 缺少 LuCI 控制器" >&2; fail=1; }
for v in status devices services settings; do
	[ -f "$TESTROOT/usr/lib/lua/luci/view/gullix/$v.htm" ] || { echo "!! 缺少 LuCI 视图 $v.htm" >&2; fail=1; }
done
# 共享片段（样式表 + 子导航）
for f in style.inc.htm nav.inc.htm; do
	[ -f "$TESTROOT/usr/lib/lua/luci/view/gullix/$f" ] || { echo "!! 缺少 LuCI 片段 $f" >&2; fail=1; }
done
# 每个视图模板都必须带主题外壳 header/footer，
# 少一个就会渲染成没有 CSS/导航的裸片段（用户看到的就是「页面坏了」）
for v in status devices services settings; do
	p="$TESTROOT/usr/lib/lua/luci/view/gullix/$v.htm"
	[ -f "$p" ] || continue
	grep -q 'include "header"' "$p" || { echo "!! $v.htm 缺少 <%include \"header\"%>（页面会渲染成裸片段）" >&2; fail=1; }
	grep -q 'include "footer"' "$p" || { echo "!! $v.htm 缺少 <%include \"footer\"%>（页面会渲染成裸片段）" >&2; fail=1; }
	grep -q 'include "gullix/style.inc"' "$p" || { echo "!! $v.htm 未引入共享样式表 gullix/style.inc" >&2; fail=1; }
	grep -q 'include "gullix/nav.inc"' "$p" || { echo "!! $v.htm 未引入共享导航 gullix/nav.inc" >&2; fail=1; }
done
[ -x "$TESTROOT/usr/share/gullix/firewall.sh" ] || { echo "!! 缺少防火墙脚本" >&2; fail=1; }
[ -f "$TESTROOT/etc/init.d/gullix" ]      || { echo "!! 缺少 init 脚本" >&2; fail=1; }
[ -f "$TESTROOT/etc/config/gullix" ]      || { echo "!! 缺少 UCI 配置" >&2; fail=1; }
[ -f "$TESTROOT/etc/config/gullix.apk-new" ] && { echo "!! UCI 配置被当成新文件（.apk-new）" >&2; fail=1; }

# 包内文件属主必须是 root:root（uid 0），否则装到设备上会变成 nobody:nogroup
for f in usr/bin/gullix-bridge usr/bin/gullix-core usr/bin/gullix-init \
         etc/init.d/gullix etc/config/gullix \
         usr/lib/lua/luci/controller/gullix.lua \
         usr/lib/lua/luci/view/gullix/status.htm \
         usr/share/gullix/firewall.sh \
         usr/share/gullix/post-install usr/share/gullix/pre-deinstall; do
	p="$TESTROOT/$f"
	[ -e "$p" ] || continue
	u=$(stat -c '%u' "$p" 2>/dev/null || echo "?")
	[ "$u" = "0" ] || { echo "!! $f 属主不是 root（uid=$u）" >&2; fail=1; }
done

# apk 安装记录里记录的属主（a:uid:gid:mode）同样必须是 0:0
DB="$TESTROOT/lib/apk/db/installed"
if [ -f "$DB" ]; then
	for p in gullix-bridge luci-app-gullix; do
		awk -v pkg="$p" '
			$0 == "P:" pkg { inpkg = 1; next }
			/^P:/   { inpkg = 0 }
			inpkg && /^a:/ {
				split(substr($0, 3), a, ":")
				if (a[1] != "0" || a[2] != "0") { print "  " pkg " -> " $0; bad = 1 }
			}
			END { exit bad ? 1 : 0 }
		' "$DB" || { echo "!! $p 在 apk db 里记录的属主不是 root:root" >&2; fail=1; }
	done
fi

if [ "$fail" != 0 ]; then
	echo "!! 校验未通过" >&2
	exit 1
fi
echo "==> 校验通过：OpenWrt $OW_VER 官方 apk 可正常安装本包"
