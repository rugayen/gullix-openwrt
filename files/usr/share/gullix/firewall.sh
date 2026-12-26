#!/bin/sh
# Gullix 防火墙规则管理
#
# 用法：
#   firewall.sh add       添加规则（幂等：先删同名段再建）
#   firewall.sh remove    删除规则
#   firewall.sh status    查看规则状态（installed / not-installed）
#   firewall.sh cleanup   清理历史遗留的 iptables 风格 include 段
#
# 说明：OpenWrt 25.12 默认使用 fw4（nftables），/etc/firewall.d/*.include 这类
# iptables 语法的 include 段 fw4 不识别（报 "specifies unknown option 'name'"），
# 因此这里统一使用 UCI rule 段，fw4 / firewall3 都能正常生成规则。
# 规则里引用的区域必须真实存在，否则 fw4 会整条跳过，因此先探测再创建。

RULE_BRIDGE="gullix_bridge"      # LAN -> 桥 HTTP 端口
RULE_P2P="gullix_p2p"             # WAN -> 核心 P2P 监听端口
RULE_CONTROL="gullix_control"     # WAN -> 核心 gRPC 控制端口（拒绝）
LEGACY_INCLUDE="/etc/firewall.d/gullix.include"

# ---------------------------------------------------------------------------
# 配置读取
# ---------------------------------------------------------------------------

num_opt() {
	# num_opt <uci 路径> <默认值>
	local v
	v=$(uci -q get "$1" 2>/dev/null)
	case "$v" in
		''|*[!0-9]*) echo "$2" ;;
		*) echo "$v" ;;
	esac
}

bridge_port() { num_opt gullix.@gullix[0].bridge_port 8787; }
core_port()   { num_opt gullix.@gullix[0].core_port 9000; }
listen_port() { num_opt gullix.@gullix[0].listen_port 5502; }

zone_exists() {
	# zone_exists <区域名>
	local want="$1" s n
	for s in $(uci -q show firewall 2>/dev/null |
		sed -n "s/^firewall\.\(@zone\[[0-9]\{1,\}\]\)=zone$/\1/p"); do
		n=$(uci -q get "firewall.$s.name" 2>/dev/null)
		[ "$n" = "$want" ] && return 0
	done
	return 1
}

reload_firewall() {
	/etc/init.d/firewall reload >/dev/null 2>&1 ||
		/etc/init.d/firewall restart >/dev/null 2>&1 ||
		true
}

# ---------------------------------------------------------------------------
# 清理旧版本遗留的 iptables 风格 include 段
# ---------------------------------------------------------------------------

cleanup_legacy() {
	local list s
	list=$(uci -q show firewall 2>/dev/null | grep "gullix.include" | cut -d. -f2 | sort -r)
	for s in $list; do
		case "$s" in
			@*) uci -q delete "firewall.$s" 2>/dev/null ;;
		esac
	done
	rm -f "$LEGACY_INCLUDE"
}

# ---------------------------------------------------------------------------
# 规则增删
# ---------------------------------------------------------------------------

add_rules() {
	cleanup_legacy
	# 上一版本用的段名（gullix_core），一并清掉
	uci -q delete "firewall.gullix_core" 2>/dev/null

	# 1) LAN 访问桥（LuCI 前端 / 排障用）
	uci -q delete "firewall.$RULE_BRIDGE" 2>/dev/null
	if zone_exists lan; then
		uci set "firewall.$RULE_BRIDGE=rule"
		uci set "firewall.$RULE_BRIDGE.name=Allow-Gullix-Bridge-LAN"
		uci set "firewall.$RULE_BRIDGE.src=lan"
		uci set "firewall.$RULE_BRIDGE.proto=tcp"
		uci set "firewall.$RULE_BRIDGE.dest_port=$(bridge_port)"
		uci set "firewall.$RULE_BRIDGE.target=ACCEPT"
		uci set "firewall.$RULE_BRIDGE.enabled=1"
	fi

	# 2) WAN 放行核心 P2P 监听端口（QUIC + TCP）
	uci -q delete "firewall.$RULE_P2P" 2>/dev/null
	if zone_exists wan; then
		uci set "firewall.$RULE_P2P=rule"
		uci set "firewall.$RULE_P2P.name=Allow-Gullix-P2P-WAN"
		uci set "firewall.$RULE_P2P.src=wan"
		uci set "firewall.$RULE_P2P.proto=tcp udp"
		uci set "firewall.$RULE_P2P.dest_port=$(listen_port)"
		uci set "firewall.$RULE_P2P.target=ACCEPT"
		uci set "firewall.$RULE_P2P.enabled=1"
	fi

	# 3) WAN 拒绝核心 gRPC 控制端口（只允许本机访问）
	uci -q delete "firewall.$RULE_CONTROL" 2>/dev/null
	if zone_exists wan; then
		uci set "firewall.$RULE_CONTROL=rule"
		uci set "firewall.$RULE_CONTROL.name=Block-Gullix-Control-WAN"
		uci set "firewall.$RULE_CONTROL.src=wan"
		uci set "firewall.$RULE_CONTROL.proto=tcp"
		uci set "firewall.$RULE_CONTROL.dest_port=$(core_port)"
		uci set "firewall.$RULE_CONTROL.target=REJECT"
		uci set "firewall.$RULE_CONTROL.enabled=1"
	fi

	uci commit firewall
	reload_firewall
}

remove_rules() {
	uci -q delete "firewall.$RULE_BRIDGE" 2>/dev/null
	uci -q delete "firewall.$RULE_P2P" 2>/dev/null
	uci -q delete "firewall.$RULE_CONTROL" 2>/dev/null
	uci -q delete "firewall.gullix_core" 2>/dev/null
	cleanup_legacy
	uci commit firewall
	reload_firewall
}

status_rules() {
	if uci -q show "firewall.$RULE_BRIDGE" >/dev/null 2>&1 ||
	   uci -q show "firewall.$RULE_P2P" >/dev/null 2>&1 ||
	   uci -q show "firewall.$RULE_CONTROL" >/dev/null 2>&1; then
		echo "installed"
	else
		echo "not-installed"
	fi
}

case "${1:-}" in
	add) add_rules ;;
	remove) remove_rules ;;
	status) status_rules ;;
	cleanup) cleanup_legacy; uci commit firewall ;;
	*) echo "usage: $0 {add|remove|status|cleanup}" >&2; exit 1 ;;
esac

exit 0
