#!/bin/sh
# ============================================================================
# Gullix OpenWrt 25.12 一键在线安装脚本
#
# 用法（路由器上执行）：
#   curl -fsSL https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
# 或：
#   wget -qO- https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
#
# 可选环境变量（管道用法：REPO=x VER=y sh install.sh）：
#   REPO        GitHub 仓库（默认 rugayen/gullix-openwrt）
#   VER         指定版本号（默认自动取最新 release，跟随上游）
#   注意：官网地址是固定的（https://2t2t.top），不再通过环境变量或 UCI 配置。
#
# 行为：
#   1. 预检（OpenWrt + apk + uci）
#   2. 架构自动映射（amd64/arm64/armv7/x86，与上游 node 包命名一致）
#   3. 解析最新 release（跟随上游版本）
#   4. 下载 gullix-bridge + luci-app-gullix 并 apk add --allow-untrusted
#      （luci 包自带 .post-install：自动注册防火墙规则）
#   5. 已装过则升级（保留 UCI 配置）；全新安装则写默认配置
#   6. 检查/补装 luci-lua-runtime（LuCI 26.x 兼容层）
#   7. 启用自启动并启动服务
#   8. 校验安装结果并输出摘要
# ============================================================================

set -e

REPO="${REPO:-rugayen/gullix-openwrt}"
TMP=/tmp/gullix-install.$$     # 带进程号，避免并发冲突

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM
mkdir -p "$TMP"

log()  { echo "==> $*"; }
fail() { echo "!! $*" >&2; exit 1; }

# ----------------------------------------------------------------------------
# 1) 预检
# ----------------------------------------------------------------------------
log "预检环境..."
[ -x /bin/uci ] || [ -x /sbin/uci ] || command -v uci >/dev/null 2>&1 \
    || fail "未找到 uci —— 本脚本仅适用于 OpenWrt"
command -v apk >/dev/null 2>&1 \
    || fail "未找到 apk —— OpenWrt 25.12 起使用 apk-tools（opkg 系统请先升级）"
command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 \
    || fail "未找到 wget/curl —— 先安装：apk add wget"

fetch() {  # fetch <url> <outfile> [extra-header] — 双工具 + 证书回退 + 3 次重试
    url="$1"; out="$2"; hdr="$3"; i=
    for i in 1 2 3; do
        if command -v curl >/dev/null 2>&1; then
            if [ -n "$hdr" ]; then
                curl -fsSL -H "$hdr" -o "$out" "$url" && return 0
                curl -fsSLk -H "$hdr" -o "$out" "$url" && return 0
            else
                curl -fsSL -o "$out" "$url" && return 0
                curl -fsSLk -o "$out" "$url" && return 0
            fi
        elif command -v wget >/dev/null 2>&1; then
            if [ -n "$hdr" ]; then
                wget -q --header="$hdr" -O "$out" "$url" && return 0
                wget -q --no-check-certificate --header="$hdr" -O "$out" "$url" 2>/dev/null && return 0
            else
                wget -qO "$out" "$url" && return 0
                wget --no-check-certificate -qO "$out" "$url" 2>/dev/null && return 0
            fi
        fi
        echo "    下载失败（第 $i 次）：$url"
        sleep 2
    done
    return 1
}

# 下载 release 资产：按「直链 → GitHub API 资产接口 → 叠加本机代理」逐个尝试。
# 原因：部分网络（尤其是挂了 openclash / clash 的路由器）能通 api.github.com
# 但 github.com/releases/download 会超时，API 通道（302 到 objects.githubusercontent.com）
# 反而是通的；再叠加本机混合代理端口作为最后一档兜底。
fetch_asset() {  # fetch_asset <tag> <asset_name> <asset_id> <outfile>
    tag="$1"; name="$2"; id="$3"; out="$4"
    url_direct="https://github.com/$REPO/releases/download/$tag/$name"
    url_api="https://api.github.com/repos/$REPO/releases/assets/$id"
    for proxy in "" "http://127.0.0.1:7893" "http://127.0.0.1:7890" "http://127.0.0.1:7891"; do
        if [ -n "$proxy" ]; then
            https_proxy="$proxy"; http_proxy="$proxy"
            export https_proxy http_proxy
            echo "    尝试走代理 $proxy ..."
        else
            unset https_proxy http_proxy 2>/dev/null || true
        fi
        fetch "$url_direct" "$out" && { unset https_proxy http_proxy 2>/dev/null || true; return 0; }
        [ -n "$id" ] && fetch "$url_api" "$out" "Accept: application/octet-stream" \
            && { unset https_proxy http_proxy 2>/dev/null || true; return 0; }
    done
    unset https_proxy http_proxy 2>/dev/null || true
    return 1
}

# ----------------------------------------------------------------------------
# 2) 架构映射（与上游 Gullix-node-*-linux-<arch>.tar.gz 命名保持一致）
# ----------------------------------------------------------------------------
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)                  APKARCH=amd64 ;;
    aarch64|arm64|armv8l)    APKARCH=arm64 ;;
    armv7l|armv7hl|armv6l|armv5tel|armv5tejl) APKARCH=armv7 ;;
    i386|i486|i586|i686)     APKARCH=x86 ;;
    *) fail "不支持的架构：$ARCH（支持 x86_64/aarch64/armv7/i386）" ;;
esac
log "架构：$ARCH -> 包架构：$APKARCH"

# ----------------------------------------------------------------------------
# 3) 解析版本（跟随上游；VER 环境变量可覆盖）
# ----------------------------------------------------------------------------
if [ -z "$VER" ]; then
    log "查询最新 release 版本..."
    # 用 /releases?per_page=1（无 302 重定向）+ sed 正则捕获，
    # 兼容压缩单行与多行 JSON；不依赖字段序号
    TAG=$(fetch "https://api.github.com/repos/$REPO/releases?per_page=1" "$TMP/meta" \
        && sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/meta" | head -1) || true
    case "$TAG" in
        v[0-9]*) ;;
        *) fail "无法解析 release tag（网络或 GitHub API 限流）；可指定版本重试：VER=26.3 sh install.sh" ;;
    esac
    VER=${TAG#v}
else
    TAG="v$VER"
fi
log "版本：$TAG"

# ----------------------------------------------------------------------------
# 4) 下载并安装
# ----------------------------------------------------------------------------
BASE="https://github.com/$REPO/releases/download/$TAG"   # 直链前缀（取不到时自动走 API / 代理兜底）

# 从 release 资产清单里取真实包名：包文件名带上游产品版本号（r<版本>），
# 但仍以清单为准，避免上游改命名后下载不到。
log "解析 release 资产包名..."
fetch "https://api.github.com/repos/$REPO/releases/tags/$TAG" "$TMP/rel" >/dev/null 2>&1 || true
BRIDGE_APK=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\(gullix-bridge_[^"]*_'"$APKARCH"'\.apk\)".*/\1/p' "$TMP/rel" 2>/dev/null | head -1)
LUCI_APK=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\(luci-app-gullix_[^"]*_all\.apk\)".*/\1/p' "$TMP/rel" 2>/dev/null | head -1)

# 从包名里取出上游产品版本（gullix-bridge_r26.3.0_amd64.apk -> 26.3.0），
# 取不到就退回 release tag 版本。
PRODUCT_VER=$(printf '%s' "$BRIDGE_APK" | sed -n 's/^gullix-bridge_r\([0-9][0-9.]*\)_.*/\1/p')
[ -n "$PRODUCT_VER" ] || PRODUCT_VER="$VER"

[ -n "$BRIDGE_APK" ] || BRIDGE_APK="gullix-bridge_r${PRODUCT_VER}_${APKARCH}.apk"
[ -n "$LUCI_APK" ]  || LUCI_APK="luci-app-gullix_r${PRODUCT_VER}_all.apk"
log "上游产品版本：$PRODUCT_VER"

# 资产 id（用于 GitHub API 资产接口兜底下载）
asset_id() {  # asset_id <资产名>
    sed -n 's/.*"id":\([0-9]\{1,\}\),[^}]*"name"[[:space:]]*:[[:space:]]*"'"$1"'".*/\1/p' "$TMP/rel" 2>/dev/null | head -1
}
BRIDGE_ID=$(asset_id "$BRIDGE_APK")
LUCI_ID=$(asset_id "$LUCI_APK")
log "包名：$BRIDGE_APK / $LUCI_APK"

log "下载安装包..."
fetch_asset "$TAG" "$BRIDGE_APK" "$BRIDGE_ID" "$TMP/bridge.apk" \
    || fail "bridge 包下载失败：$BRIDGE_APK"
fetch_asset "$TAG" "$LUCI_APK" "$LUCI_ID" "$TMP/luci.apk" \
    || fail "luci 包下载失败：$LUCI_APK"

is_installed() {  # 兼容 apk-tools v3 的已装检测
    apk info -e "$1" >/dev/null 2>&1
}

UPGRADE=0
is_installed luci-app-gullix && UPGRADE=1

MODE="全新安装"; [ "$UPGRADE" = 1 ] && MODE="升级"
log "apk add（$MODE）..."
# 本项目包未签名且来自本地文件，必须 --allow-untrusted（+ --force-non-repository）
apk add --allow-untrusted --force-non-repository --force-missing-repositories "$TMP/bridge.apk" "$TMP/luci.apk" \
    || apk add --allow-untrusted --force-non-repository "$TMP/bridge.apk" "$TMP/luci.apk" \
    || apk add --allow-untrusted --force-non-repository --force-broken-world "$TMP/bridge.apk" "$TMP/luci.apk" \
    || fail "apk 安装失败（检查网络、剩余空间，以及 /etc/apk/arch 与包架构是否匹配）"

# apk 只在「包版本发生变化」时才执行包内的 post-install 脚本；
# 同版本覆盖安装（例如上游版本号不变但包内容更新了）不会跑，
# 所以这里显式补一次防火墙规则（幂等），保证「安装即加规则」始终成立。
if [ -x /usr/share/gullix/firewall.sh ]; then
    /usr/share/gullix/firewall.sh add >/dev/null 2>&1 || true
    log "防火墙规则：$(/usr/share/gullix/firewall.sh status 2>/dev/null || echo 未知)"
fi

# ----------------------------------------------------------------------------
# 5) 配置（升级保留既有配置；全新安装写默认值）
# ----------------------------------------------------------------------------
if [ "$UPGRADE" = 1 ]; then
    log "升级：保留既有 UCI 配置"
else
    log "写入默认 UCI 配置"
    uci -q get gullix >/dev/null || uci -q set gullix=gullix || true
    # 若包内默认 section 不存在则补齐
    uci -q get gullix.@gullix[0] >/dev/null 2>&1 || {
        uci add gullix gullix >/dev/null
        uci set gullix.@gullix[0].enabled='1'
    }
fi
uci -q set gullix.@gullix[0].enabled='1' 2>/dev/null || true
uci commit gullix

# /etc 是 apk 的受保护目录：包内默认配置有变化时，apk 会把新版本写成
# /etc/config/gullix.apk-new 而不是覆盖用户配置。这里把「新增的选项」补进
# 现行配置（已有的一律保留），然后清掉 .apk-new，避免留下半更新状态。
if [ -f /etc/config/gullix.apk-new ]; then
    log "合并 /etc/config/gullix.apk-new 中的新增配置项..."
    sed -n "s/^[[:space:]]*option[[:space:]][[:space:]]*\([a-z_][a-z_0-9]*\)[[:space:]][[:space:]]*['\"]\(.*\)['\"].*/\1|\2/p" \
        /etc/config/gullix.apk-new | while IFS='|' read -r k v; do
            [ -n "$k" ] || continue
            uci -q get "gullix.@gullix[0].$k" >/dev/null 2>&1 || \
                uci -q set "gullix.@gullix[0].$k=$v"
        done
    uci commit gullix
    rm -f /etc/config/gullix.apk-new
    log "已合并并清理 .apk-new"
fi

# ----------------------------------------------------------------------------
# 6) LuCI 运行时（LuCI 26.x 的 lua-runtime 兼容层）
# ----------------------------------------------------------------------------
if [ ! -f /usr/lib/lua/luci/dispatcher.lua ]; then
    log "未检测到 luci-lua-runtime，尝试安装..."
    apk add --allow-untrusted --force-non-repository --force-missing-repositories \
        luci-lua-runtime luci-compat >/dev/null 2>&1 || true
fi
if [ -f /usr/lib/lua/luci/dispatcher.lua ]; then
    log "LuCI 运行时：已就绪 ✓"
else
    log "LuCI 运行时：缺失 ✗ —— LuCI 页面将不可用，请执行：apk add luci-lua-runtime luci-compat"
fi

# ----------------------------------------------------------------------------
# 6) 启用自启动并启动服务
# ----------------------------------------------------------------------------
/etc/init.d/gullix enable
if [ "$UPGRADE" = 1 ] && /etc/init.d/gullix running >/dev/null 2>&1; then
    log "服务运行中，重启以加载新版本..."
    /etc/init.d/gullix restart
else
    /etc/init.d/gullix start
fi

# ----------------------------------------------------------------------------
# 7) 结果校验与摘要
# ----------------------------------------------------------------------------
sleep 2
log "---------------- 安装摘要 ----------------"
log "bridge：$(is_installed gullix-bridge && echo 已安装 || echo 未安装)（包架构=$APKARCH）"
log "luci  ：$(is_installed luci-app-gullix && echo 已安装 || echo 未安装)"
if /etc/init.d/gullix running >/dev/null 2>&1; then
    log "服务  ：运行中 ✓"
else
    log "服务  ：未运行 ✗ —— 排查：logread | grep -i gullix"
fi
log "自启  ：$(/etc/init.d/gullix enabled >/dev/null 2>&1 && echo 已启用 ✓ || echo 未启用 ✗)"
log "LuCI  ：服务 → Gullix（仪表盘含启动/停止/重启与自启开关）"
log "防火墙：UCI rule 段 gullix_bridge / gullix_p2p / gullix_control（安装加、卸载删）"
log "版本  ：$PRODUCT_VER（上游 Gullix-Development-Team/Gullix，发布包名 r$PRODUCT_VER）"
log "-------------------------------------------"
log "卸载：apk del luci-app-gullix gullix-bridge"
