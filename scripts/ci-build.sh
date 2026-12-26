#!/bin/sh
# ============================================================================
# 完整构建流程：产出 .apk 包 + 用 OpenWrt 官方 apk 校验
#
# 会依次尝试两种 apk-tools 构建器：
#   1. source —— 源码编译 apk-tools v3.0.5（与 OpenWrt 25.12 内置版本一致）
#   2. alpine —— Alpine edge 预编译静态 apk-tools（免编译兜底）
# 每个构建器产出的包都要通过「OpenWrt 官方 apk 装一遍」的校验才被采用，
# 全部失败则退出码非 0，不发布任何产物。
#
# 环境变量:
#   VER / PRODUCT_VER / ARCHS / OUT / WORK / UPSTREAM_TAG  见 build-apk.sh
# ============================================================================
set -e

VER="${VER:-26.3}"
# 上游产品完整版本（如 26.3.0）：用于发布文件名 r<版本> 与 apk 内部版本
PRODUCT_VER="${PRODUCT_VER:-$VER}"
ARCHS="${ARCHS:-amd64 arm64 armv7 x86}"
OUT="${OUT:-release}"
WORK="${WORK:-.build}"
export VER PRODUCT_VER ARCHS OUT WORK

cd "$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)"
chmod +x scripts/*.sh 2>/dev/null || true

for builder in source alpine; do
	echo "###############################################################"
	echo "# 构建器：$builder"
	echo "###############################################################"

	apk_bin=$(./scripts/apk-tools.sh "$builder") || {
		echo "!! $builder 获取 apk-tools 失败" >&2
		continue
	}
	[ -n "$apk_bin" ] && [ -x "$apk_bin" ] || {
		echo "!! $builder 返回的 apk 不可用：$apk_bin" >&2
		continue
	}
	echo "==> 使用 apk：$apk_bin"
	"$apk_bin" --version || true

	rm -rf "$OUT"; mkdir -p "$OUT"
	if ! APK_BIN="$apk_bin" ./scripts/build-apk.sh; then
		echo "!! $builder 打包失败" >&2
		continue
	fi

	if ./scripts/verify-apk.sh; then
		echo "==> 采用 $builder 产出的包（已通过 OpenWrt 官方 apk 校验）"
		exit 0
	fi
	echo "!! $builder 产出的包未通过校验，尝试下一个构建器" >&2
done

echo "!! 所有构建器均失败" >&2
exit 1
