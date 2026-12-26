#!/bin/sh
# ============================================================================
# 发布前校验：确认源码与产物里没有任何官网激活 Key
#
# 激活 Key 形如 GX1- + 64 位十六进制（共 68 个字符），属于账号凭据，
# 绝不能出现在 GitHub Release 的安装包、发布说明或仓库源码里。
#
# 用法:
#   ./scripts/check-no-activation-key.sh [要检查的目录或文件...]
#
# 不带参数时检查整个仓库（排除 .git / .build / release / bin 等无关目录）。
# 带参数时检查指定目标，且**不再套用那组排除规则**——否则像 `release/`
# 这种目录名恰好在排除列表里时会被整目录跳过，扫描静默失效。
#
# 退出码:
#   0 = 干净
#   1 = 发现激活 Key（并打印具体位置，Key 本身已脱敏）
# ============================================================================
set -e

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"

# 匹配 GX1- 后面跟 64 位十六进制的串
# 用 -E 的量词写法（{64} 不加反斜杠转义，BusyBox/GNU grep 都认）
PATTERN='GX1-[0-9a-fA-F]{64}'

# 把命中的 Key 脱敏后再打印，避免把真 Key 泄漏到 CI 日志里
redact() {
	sed 's/GX1-[0-9a-fA-F]\{64\}/GX1-<REDACTED>/g'
}

# scan <目标> <是否套用排除规则>
scan() {
	target="$1"
	use_excludes="$2"
	[ -e "$target" ] || return 0

	if [ "$use_excludes" = "1" ]; then
		out=$(grep -rInaE "$PATTERN" \
			--exclude-dir=.git \
			--exclude-dir=.build \
			--exclude-dir=release \
			--exclude-dir=bin \
			"$target" 2>/dev/null || true)
	else
		# 显式指定的目标：只排除 .git，其余一律照扫
		out=$(grep -rInaE "$PATTERN" --exclude-dir=.git "$target" 2>/dev/null || true)
	fi

	if [ -n "$out" ]; then
		echo "!! 发现激活 Key，禁止发布：" >&2
		printf '%s\n' "$out" | redact >&2
		return 1
	fi
	return 0
}

found=0

if [ "$#" -gt 0 ]; then
	for t in "$@"; do
		scan "$t" 0 || found=1
	done
else
	scan "." 1 || found=1
fi

# 发布说明单独查（不在仓库里，但会被写进 Release body）
if [ -n "${RELEASE_BODY:-}" ]; then
	body_out=$(printf '%s' "$RELEASE_BODY" | grep -aE "$PATTERN" || true)
	if [ -n "$body_out" ]; then
		echo "!! 发布说明里含激活 Key，禁止发布" >&2
		found=1
	fi
fi

if [ "$found" != "0" ]; then
	exit 1
fi

echo "==> 未发现激活 Key，可以发布"
exit 0
