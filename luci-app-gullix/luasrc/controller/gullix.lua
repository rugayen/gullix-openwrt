-- LuCI controller: Gullix P2P core (OpenWrt 25.12 / LuCI 26.x)
--
-- 界面仿照官方 Gullix Linux/Windows 客户端（Flutter）的布局、配色与信息层级，
-- 全部文案使用简体中文。
--
-- 兼容层要点（实测 ImmortalWrt 25.12.2 + LuCI 26.x / luci-lua-runtime）：
--   1) 控制器必须声明 module("luci.controller.gullix", package.seeall) 并提供
--      index()；entry() 只能在 index() 内注册，顶层调用不会生效。
--   2) SimpleForm / Map / NamedSection 等 CBI 类不是全局，需要 require "luci.cbi"。
--   3) luci.http 没有 include()，模板渲染用 require("luci.template").render(name, scope)。
--   4) luci.sys.exec 可用（内部是 io.popen）。子进程访问本机 HTTP 必须关闭代理
--      （uclient-fetch -Y off），否则会走 http_proxy 而失败。
--   5) 写操作一律用 POST + LuCI CSRF token（post(...) 动作）。
--   6) LuCI 26.x 模板里 <%= %> 是「原样输出」，需要转义时显式用 pcdata()。
module("luci.controller.gullix", package.seeall)

local BASE = "admin/services/gullix"
local INITD = "/etc/init.d/gullix"
local FWSCRIPT = "/usr/share/gullix/firewall.sh"
local CONF = "gullix"

-- ---------------------------------------------------------------------------
-- 基础工具
-- ---------------------------------------------------------------------------

local function sh(cmd)
	local sys = require "luci.sys"
	local out = sys.exec(cmd)
	if out == nil then return "" end
	out = out:gsub("^[ \t\r\n]+", ""):gsub("[ \t\r\n]+$", "")
	return out
end

local function cfg_get(opt, default)
	local v = sh(string.format("uci -q get %s.@%s[0].%s 2>/dev/null", CONF, CONF, opt))
	if v == "" or v == nil then return default end
	return v
end

local function cfg_set(opt, value)
	value = tostring(value):gsub("'", "")
	sh(string.format("uci set %s.@%s[0].%s='%s' 2>/dev/null", CONF, CONF, opt, value))
	sh("uci commit " .. CONF)
end

-- 生成 LuCI 节点的绝对 URL（形如 /cgi-bin/luci/admin/services/gullix/settings）。
-- LuCI 26.x 的 http.redirect 不会自动补 /cgi-bin/luci/ 前缀，
-- 传相对路径会跳到错误的地址，所以统一走 dispatcher.build_url。
local function luci_url(path)
	local ok, disp = pcall(require, "luci.dispatcher")
	if ok and disp and type(disp.build_url) == "function" then
		local ok2, url = pcall(disp.build_url, path)
		if ok2 and type(url) == "string" and url ~= "" then
			return url
		end
	end
	return "/cgi-bin/luci/" .. path
end

local function http_redirect(path)
	local http = require "luci.http"
	http.redirect(luci_url(path))
end

-- ---------------------------------------------------------------------------
-- 操作结果提示
--
-- LuCI 26.x 的 lua-runtime 兼容层没有 session 支持（luci.http 里没有 session），
-- 所以把一次操作的结果放在重定向的查询串里，设置页读出来展示。
-- 比临时文件可靠：不会因为并发请求互相覆盖，也不会被中途清理掉。
-- ---------------------------------------------------------------------------

local MSG_OK = "ok"
local MSG_ERR = "error"

local function http_redirect_msg(path, kind, message)
	local http = require "luci.http"

	-- build_querystring 返回的字符串自带 "?" 或 "&" 前缀，不能再手动加 "?".
	local url = luci_url(path)
	if kind and kind ~= "" then
		url = url .. http.build_querystring({ gx_msg = kind, gx_text = message or "" })
	end
	http.redirect(url)
end

local function bridge_port()
	local p = tonumber(cfg_get("bridge_port", "8787"))
	if p == nil or p < 1 or p > 65535 then return 8787 end
	return p
end

-- 调本地桥（HTTP/JSON -> gRPC）。桥始终返回 200，错误放在 ok/error 字段里。
local function api_get(path)
	local json = require "luci.jsonc"
	local url = string.format("http://127.0.0.1:%d/api/%s", bridge_port(), path)
	local out = sh(string.format("wget -q -O- -T 5 -Y off %s 2>/dev/null", url))
	if out == "" then return nil, "本地桥未响应（127.0.0.1:" .. bridge_port() .. "）" end
	local ok, data = pcall(json.parse, out)
	if not ok or type(data) ~= "table" then return nil, "本地桥返回数据异常" end
	if data.ok == false or (data.error and data.error ~= "") then
		return nil, data.error or "本地桥返回错误"
	end
	return data, nil
end

-- 调本地桥的 POST 接口（激活 Key 导入等耗时较长的操作）。
-- body 形如 {"key":"..."}，用单引号包住，避免 shell 展开。
local function api_post(path, body, timeout)
	local json = require "luci.jsonc"
	local url = string.format("http://127.0.0.1:%d/api/%s", bridge_port(), path)
	local cmd = string.format("wget -q -O- -T %d -Y off --header='Content-Type: application/json' --post-data='%s' %s 2>/dev/null",
		timeout or 60, body, url)
	local out = sh(cmd)
	if out == "" then return nil, "本地桥未响应或请求超时（127.0.0.1:" .. bridge_port() .. "）" end
	local ok, data = pcall(json.parse, out)
	if not ok or type(data) ~= "table" then return nil, "本地桥返回数据异常" end
	if data.ok == false then
		return nil, data.error or "本地桥返回错误"
	end
	return data, nil
end

local function process_alive(name)
	return sh("pidof " .. name) ~= ""
end

-- LuCI 26.x 兼容层的 http.formvalue 只保证能读 POST 体，
-- GET 查询串要自己解析（设备页的筛选/搜索走 GET）。
local function urldecode(s)
	s = s:gsub("+", " ")
	return (s:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

local function query_get(name)
	local http = require "luci.http"
	local qs = http.getenv("QUERY_STRING")
	if not qs or qs == "" then return nil end
	for kv in qs:gmatch("[^&]+") do
		local k, v = kv:match("^([^=]*)=?(.*)$")
		if k and urldecode(k) == name then
			return urldecode(v)
		end
	end
	return nil
end

local function firewall_installed()
	return sh("uci -q show firewall.gullix_bridge 2>/dev/null | head -1") ~= ""
end

-- ---------------------------------------------------------------------------
-- 数据装配（把桥的原始字段整理成界面直接可用的中文结构）
-- ---------------------------------------------------------------------------

local function short(text, len)
	text = tostring(text or "")
	if text == "" then return "—" end
	if #text <= (len or 12) then return text end
	return text:sub(1, (len or 12)) .. "…"
end

local function device_icon(name)
	local n = string.lower(tostring(name or ""))
	if n:find("nas") or n:find("存储") then return "nas" end
	if n:find("节点") or n:find("router") or n:find("路由") then return "router" end
	return "pc"
end

local function device_status_text(d)
	if d.online then return "已连接" end
	if d.status == "unconnected" or d.status == "" or d.status == nil then return "未连接" end
	return "离线"
end

local function trust_text(d)
	if d.trust == "trusted" then return "已信任" end
	if d.trust == "pending" then return "待确认" end
	return "未信任"
end

local function decorate_devices(items)
	local list = {}
	for i, d in ipairs(items or {}) do
		local name = d.name
		if name == nil or name == "" then name = "未知设备" end
		list[i] = {
			name = name,
			addr = (d.addr ~= "" and d.addr ~= nil) and d.addr or short(d.remote, 18),
			remote = d.remote or "",
			trust = d.trust or "none",
			trust_text = trust_text(d),
			online = (d.online == true),
			status = d.status or "",
			status_text = device_status_text(d),
			master = d.master or "",
			delay = d.delay or "",
			forward = tonumber(d.forward) or 0,
			icon = device_icon(name),
		}
	end
	return list
end

-- 服务名形如 "协议|目标|端口"，取后两段做展示标签
local function service_label(name)
	local parts = {}
	for p in string.gmatch(tostring(name or ""), "([^|]+)") do parts[#parts + 1] = p end
	if #parts >= 3 then
		return string.upper(parts[#parts]) .. " · " .. parts[#parts - 1]
	end
	if name == nil or name == "" then return "未命名服务" end
	return (string.gsub(name, "_", " · "))
end

local function decorate_services(items)
	local list = {}
	for i, s in ipairs(items or {}) do
		local published = (s.master == true)
		list[i] = {
			name = s.name or "",
			label = service_label(s.name),
			notice = s.notice or "",
			proto = string.upper(tostring(s.proto or "")),
			local_addr = s.local_addr or "",
			remote = s.remote or "",
			target = s.target or "",
			published = published,
			dir = published and "本机发布" or "正在访问",
		}
	end
	return list
end

-- 一次性收集总览所需数据
local function collect()
	local status, err = api_get("status")
	local devices = api_get("devices")
	local services = api_get("services")
	local peers_raw = api_get("account/peers")

	local dlist = decorate_devices(devices and devices.items)
	local slist = decorate_services(services and services.items)

	-- 同账号设备：官网 /api/device/account-peers 拉到的其它设备，
	-- 在线状态与「设备」列表交叉比对（没连上时设备列表里是没有的）。
	local peerlist = {}
	for _, p in ipairs((peers_raw and peers_raw.peers) or {}) do
		local online = false
		local addr, delay = "", ""
		for _, d in ipairs(dlist) do
			if d.remote == p.public_key then
				online = d.online
				addr = d.addr
				delay = d.delay
				break
			end
		end
		peerlist[#peerlist + 1] = {
			public_key = p.public_key or "",
			name = (p.name ~= nil and p.name ~= "") and p.name or "未命名设备",
			online = online,
			addr = addr or "",
			delay = delay or "",
			short = short(p.public_key or "", 18),
		}
	end

	local online, published, accessing = 0, 0, 0
	for _, d in ipairs(dlist) do
		if d.online then online = online + 1 end
	end
	for _, s in ipairs(slist) do
		if s.published then published = published + 1 else accessing = accessing + 1 end
	end

	local st = status or {}
	return {
		status = {
			node = st.node or "",
			node_id = st.node_id or "",
			running = (st.running == true),
			links = tonumber(st.links) or 0,
			forwards = tonumber(st.forwards) or 0,
			version = st.version or "",
			core_version = st.core_version or "",
			platform = st.platform or "",
			product_version = st.product_version or "",
			network = st.network or "",
			updated_at = st.updated_at or "",
		},
		devices = dlist,
		services = slist,
		peers = peerlist,
		peer_count = #peerlist,
		dev_count = #dlist,
		svc_count = #slist,
		online_count = online,
		published_count = published,
		accessing_count = accessing,
		core_running = process_alive("gullix-core"),
		bridge_running = process_alive("gullix-bridge"),
		autostart = cfg_get("enabled", "0"),
		firewall = firewall_installed(),
		err = err,
		base = BASE,
	}
end

-- ---------------------------------------------------------------------------
-- 菜单注册
-- ---------------------------------------------------------------------------

function index()
	local page

	page = entry({ "admin", "services", "gullix" },
		alias("admin", "services", "gullix", "status"), _("Gullix 点对点网络"), 60)

	entry({ "admin", "services", "gullix", "status" },
		call("gullix_status"), _("总览"), 10).leaf = true
	entry({ "admin", "services", "gullix", "devices" },
		call("gullix_devices"), _("设备"), 20).leaf = true
	entry({ "admin", "services", "gullix", "services" },
		call("gullix_services"), _("服务"), 30).leaf = true
	entry({ "admin", "services", "gullix", "settings" },
		call("gullix_settings"), _("设置"), 40).leaf = true

	-- JSON 接口（页面自动刷新）
	entry({ "admin", "services", "gullix", "api", "status" },
		call("api_status")).leaf = true

	-- 服务控制（POST + CSRF token）
	entry({ "admin", "services", "gullix", "service", "start" },
		post("service_start")).leaf = true
	entry({ "admin", "services", "gullix", "service", "stop" },
		post("service_stop")).leaf = true
	entry({ "admin", "services", "gullix", "service", "restart" },
		post("service_restart")).leaf = true
	entry({ "admin", "services", "gullix", "service", "autostart" },
		post("service_autostart")).leaf = true

	-- 防火墙规则（安装 / 卸载）
	entry({ "admin", "services", "gullix", "firewall", "add" },
		post("firewall_add")).leaf = true
	entry({ "admin", "services", "gullix", "firewall", "remove" },
		post("firewall_remove")).leaf = true

	-- 设置保存
	entry({ "admin", "services", "gullix", "settings", "save" },
		post("settings_save")).leaf = true

	-- 账号激活（导入官网 GX1- 专属 Key / 验证绑定 / 退出并解绑）
	entry({ "admin", "services", "gullix", "account", "activate" },
		post("account_activate")).leaf = true
	entry({ "admin", "services", "gullix", "account", "verify" },
		post("account_verify")).leaf = true
	entry({ "admin", "services", "gullix", "account", "deactivate" },
		post("account_deactivate")).leaf = true

	-- 节点名称（写入 core.ini）
	entry({ "admin", "services", "gullix", "node", "name" },
		post("node_rename")).leaf = true

	-- 服务发布 / 停止 / 删除
	entry({ "admin", "services", "gullix", "service", "publish" },
		post("service_publish")).leaf = true
	entry({ "admin", "services", "gullix", "service", "stop" },
		post("service_stop")).leaf = true
	entry({ "admin", "services", "gullix", "service", "delete" },
		post("service_delete")).leaf = true
end

-- ---------------------------------------------------------------------------
-- 页面
-- ---------------------------------------------------------------------------

-- 总览
function gullix_status()
	local http = require "luci.http"

	local scope = collect()
	scope.nav_current = "status"

	http.prepare_content("text/html")
	require("luci.template").render("gullix/status", scope)
end

-- 设备
function gullix_devices()
	local http = require "luci.http"

	local scope = collect()

	scope.nav_current = "devices"

	-- 过滤：全部 / 在线 / 离线 + 关键字
	local filter = query_get("filter") or "all"
	if filter ~= "online" and filter ~= "offline" then filter = "all" end
	local keyword = (query_get("q") or ""):lower()

	local shown = {}
	for _, d in ipairs(scope.devices) do
		local keep = true
		if filter == "online" then keep = d.online
		elseif filter == "offline" then keep = not d.online end
		if keep and keyword ~= "" then
			local hay = string.lower(d.name .. " " .. d.addr .. " " .. d.remote)
			keep = hay:find(keyword) ~= nil
		end
		if keep then shown[#shown + 1] = d end
	end
	scope.dev_filter = filter
	scope.keyword = keyword
	scope.shown = shown
	scope.shown_count = #shown

	http.prepare_content("text/html")
	require("luci.template").render("gullix/devices", scope)
end

-- 服务
function gullix_services()
	local http = require "luci.http"

	local scope = collect()
	scope.nav_current = "services"

	local accessing, published = {}, {}
	for _, s in ipairs(scope.services) do
		if s.published then published[#published + 1] = s else accessing[#accessing + 1] = s end
	end
	scope.accessing = accessing
	scope.published = published

	http.prepare_content("text/html")
	require("luci.template").render("gullix/services", scope)
end

-- 设置
function gullix_settings()
	local http = require "luci.http"

	local scope = collect()
	scope.nav_current = "settings"

	local cfg, cerr = api_get("config")
	scope.cfg = cfg or {}
	scope.cfg_err = cerr

	scope.core_port = cfg_get("core_port", "9000")
	scope.bridge_port = cfg_get("bridge_port", "8787")
	scope.data_dir = cfg_get("data_dir", "/etc/gullix")
	scope.log_level = cfg_get("log_level", "info")
	scope.listen_port = cfg_get("listen_port", "5502")

	-- 官网地址：固定常量，只读展示，页面不提供修改框
	-- （与 init.d 里的 PORTAL_URL_DEFAULT 保持一致）
	local PORTAL_URL = "https://2t2t.top"
	scope.portal_url = PORTAL_URL

	-- 节点名称：核心实际生效的名字（写在 core.ini 里，激活后带 #账号 后缀）
	scope.node_name = cfg_get("node_name", "openwrt")
	if scope.status and scope.status.node ~= "" then
		scope.node_name = scope.status.node
	elseif scope.account and scope.account.name and scope.account.name ~= "" then
		scope.node_name = scope.account.name
	end
	-- 输入框里只放基础名（去掉 #账号 后缀），避免用户自己再带一遍
	scope.node_name_base = (scope.node_name:gsub("#.*$", ""))

	-- 账号激活状态
	local acct, aerr = api_get("account")
	scope.account = acct or {}
	scope.account_err = aerr

	-- 上一次操作的结果（重定向时带在查询串里）
	scope.msg_kind = query_get("gx_msg")
	scope.msg_text = query_get("gx_text")

	http.prepare_content("text/html")
	require("luci.template").render("gullix/settings", scope)
end

-- JSON 接口：给页面做自动刷新用
function api_status()
	local http = require "luci.http"
	local json = require "luci.jsonc"

	local status, err = api_get("status")
	local devices = api_get("devices")
	local services = api_get("services")

	local dlist = decorate_devices(devices and devices.items)
	local slist = decorate_services(services and services.items)

	local online, published, accessing = 0, 0, 0
	for _, d in ipairs(dlist) do
		if d.online then online = online + 1 end
	end
	for _, s in ipairs(slist) do
		if s.published then published = published + 1 else accessing = accessing + 1 end
	end

	local payload = {
		ok = (err == nil),
		error = err,
		status = status,
		dev_count = #dlist,
		svc_count = #slist,
		online_count = online,
		published_count = published,
		accessing_count = accessing,
		core_running = process_alive("gullix-core"),
		bridge_running = process_alive("gullix-bridge"),
		autostart = cfg_get("enabled", "0"),
		firewall = firewall_installed(),
		updated_at = os.date("%Y-%m-%dT%H:%M:%S"),
	}

	http.prepare_content("application/json")
	http.write(json.stringify(payload))
end

-- ---------------------------------------------------------------------------
-- 动作（全部 POST）
-- ---------------------------------------------------------------------------

local function service_cmd(action)
	sh(string.format("%s %s >/dev/null 2>&1", INITD, action))
	sh("sleep 2")
	http_redirect(BASE .. "/status")
end

function service_start()   service_cmd("start") end
function service_stop()    service_cmd("stop") end
function service_restart() service_cmd("restart") end

function service_autostart()
	local http = require "luci.http"
	local want = (http.formvalue("enabled") == "1") and "1" or "0"

	cfg_set("enabled", want)
	if want == "1" then
		sh(INITD .. " enable >/dev/null 2>&1")
	else
		sh(INITD .. " disable >/dev/null 2>&1")
	end
	http_redirect(BASE .. "/status")
end

local function firewall(enable)
	if enable then
		sh(FWSCRIPT .. " add >/dev/null 2>&1")
	else
		sh(FWSCRIPT .. " remove >/dev/null 2>&1")
	end
	http_redirect(BASE .. "/status")
end

function firewall_add()    firewall(true) end
function firewall_remove() firewall(false) end

function settings_save()
	local http = require "luci.http"

	local numeric = { core_port = true, bridge_port = true, listen_port = true }
	local fields = { "core_port", "bridge_port", "listen_port", "log_level" }
	local warn = ""

	for _, f in ipairs(fields) do
		local v = http.formvalue(f)
		if v ~= nil and v ~= "" then
			if numeric[f] then
				local n = tonumber(v)
				if n and n >= 1 and n <= 65535 then
					cfg_set(f, tostring(n))
				end
			else
				cfg_set(f, v)
			end
		end
	end

	-- 数据目录单独处理：/var 与 /tmp 在 OpenWrt 上是内存盘，
	-- 节点身份与账号凭据放那里会在重启后丢失。
	local dd = http.formvalue("data_dir")
	if dd ~= nil and dd ~= "" then
		if dd:match("^/var/") or dd:match("^/tmp/") or dd:match("^/run/") then
			warn = "数据目录 " .. dd .. " 位于内存盘，重启后节点身份与账号绑定会丢失，已保留原设置"
		else
			cfg_set("data_dir", dd)
		end
	end

	-- 节点名称：真正生效靠写 core.ini（上游把显示名存在那里），
	-- 只改 UCI 的话核心读到的还是旧名字。
	local node_name = http.formvalue("node_name")
	if node_name ~= nil and node_name ~= "" then
		node_name = node_name:gsub("^%s+", ""):gsub("%s+$", "")
		if node_name == "" then
			warn = "节点名称不能为空，已保留原设置"
		elseif node_name:find("[|=\\[\\];]") or #node_name > 64 then
			warn = "节点名称含非法字符或过长（最多 64 个字符，不能包含 | = [ ] ;），已保留原设置"
		else
			local data, err = api_post("node/name", string.format('{"name":"%s"}', node_name), 30)
			if data then
				cfg_set("node_name", node_name)
			else
				warn = "节点名称保存失败：" .. (err or "未知错误")
			end
		end
	end

	local en = http.formvalue("enabled")
	if en ~= nil then
		cfg_set("enabled", (en == "1") and "1" or "0")
	end

	sh(INITD .. " restart >/dev/null 2>&1")
	sh("sleep 2")

	if warn ~= "" then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, warn)
	else
		http_redirect_msg(BASE .. "/settings", MSG_OK, "设置已保存并生效")
	end
end

-- 节点改名（单独入口：只改 core.ini 里的显示名，核心重启后生效）
function node_rename()
	local http = require "luci.http"

	local name = (http.formvalue("name") or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if name == "" then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, "节点名称不能为空")
		return
	end

	local data, err = api_post("node/name", string.format('{"name":"%s"}', name), 30)
	if not data then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, err or "改名失败")
		return
	end

	cfg_set("node_name", name)
	sh(INITD .. " restart >/dev/null 2>&1")
	sh("sleep 2")
	http_redirect_msg(BASE .. "/settings", MSG_OK, "节点名称已更新为 " .. (data.name or name))
end

-- ---------------------------------------------------------------------------
-- 账号激活（导入官网 GX1- 专属 Key）
-- ---------------------------------------------------------------------------

-- 校验 Key 格式：GX1- 前缀 + 64 位十六进制 = 68 字符（与上游 account.Activate 一致）
local function valid_activation_key(key)
	if type(key) ~= "string" then return false end
	key = key:gsub("%s+", "")
	if #key ~= 68 or key:sub(1, 4) ~= "GX1-" then return false end
	return key:sub(5):match("^%x+$") ~= nil
end

function account_activate()
	local http = require "luci.http"

	local key = http.formvalue("key") or ""
	key = key:gsub("%s+", "")

	if not valid_activation_key(key) then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, "激活 Key 格式无效，应为 GX1- 开头的 68 位字符串")
		return
	end

	local data, err = api_post("account/activate", string.format('{"key":"%s"}', key), 90)
	if not data then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, err or "激活失败")
		return
	end

	-- 激活后核心需要重载身份与账号凭据
	sh(INITD .. " restart >/dev/null 2>&1")
	sh("sleep 2")

	local text = string.format("激活成功，账号 %s 已绑定本机", data.username or "未知")
	if data.warning and data.warning ~= "" then
		text = text .. "（" .. data.warning .. "）"
	end
	http_redirect_msg(BASE .. "/settings", MSG_OK, text)
end

function account_verify()
	local data, err = api_post("account/verify", "{}", 60)
	if not data then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, err or "验证失败")
		return
	end
	local text = string.format("绑定有效，账号 %s · 激活于 %s",
		data.username or "未知", data.activated_at or "未知")
	-- 官网那边登记的名字可能是首次激活时的旧名；本机名优先，这里提示一下差异
	if data.portal_name and data.portal_name ~= "" and data.name and data.portal_name ~= data.name then
		text = text .. string.format("；官网记录的设备名为「%s」，本机保留「%s」",
			data.portal_name, data.name)
	end
	http_redirect_msg(BASE .. "/settings", MSG_OK, text)
end

-- 退出并解绑：删除本机的账号凭据，设备名恢复成未激活时的样子
function account_deactivate()
	local data, err = api_post("account/deactivate", "{}", 30)
	if not data then
		http_redirect_msg(BASE .. "/settings", MSG_ERR, err or "解绑失败")
		return
	end

	-- 核心需要重新加载身份与账号状态
	sh(INITD .. " restart >/dev/null 2>&1")
	sh("sleep 2")

	http_redirect_msg(BASE .. "/settings", MSG_OK,
		string.format("已退出并解绑账号 %s，本机不再与该账号关联", data.username or "未知"))
end

-- ---------------------------------------------------------------------------
-- 服务发布 / 停止 / 删除
-- ---------------------------------------------------------------------------

function service_publish()
	local http = require "luci.http"
	local forward_name = http.formvalue("forward_name"):gsub("^%s+", ""):gsub("%s+$", "")
	local listen_addr = http.formvalue("listen_addr"):gsub("^%s+", ""):gsub("%s+$", "")
	local target_name = http.formvalue("target_name"):gsub("^%s+", ""):gsub("%s+$", "")
	local notice = http.formvalue("notice"):gsub("^%s+", ""):gsub("%s+$", "")

	if forward_name == "" or listen_addr == "" then
		http_redirect_msg(BASE .. "/services", MSG_ERR, "服务名与监听地址不能为空")
		return
	end

	local body = string.format(
		'{"forward_name":"%s","listen_addr":"%s","target_name":"%s","notice":"%s"}',
		luci.jsonc.stringify(forward_name),
		luci.jsonc.stringify(listen_addr),
		luci.jsonc.stringify(target_name),
		luci.jsonc.stringify(notice))

	local data, err = api_post("services/publish", body, 30)
	if not data then
		http_redirect_msg(BASE .. "/services", MSG_ERR, err or "发布失败")
		return
	end
	http_redirect_msg(BASE .. "/services", MSG_OK, "服务「" .. forward_name .. "」已发布")
end

function service_stop()
	local http = require "luci.http"
	local info_name = http.formvalue("info_name"):gsub("^%s+", ""):gsub("%s+$", "")
	local forward_name = http.formvalue("forward_name"):gsub("^%s+", ""):gsub("%s+$", "")

	if info_name == "" or forward_name == "" then
		http_redirect_msg(BASE .. "/services", MSG_ERR, "服务标识不能为空")
		return
	end

	local body = string.format(
		'{"info_name":"%s","forward_name":"%s"}',
		luci.jsonc.stringify(info_name),
		luci.jsonc.stringify(forward_name))

	local data, err = api_post("services/stop", body, 30)
	if not data then
		http_redirect_msg(BASE .. "/services", MSG_ERR, err or "停止失败")
		return
	end
	http_redirect_msg(BASE .. "/services", MSG_OK, "服务「" .. forward_name .. "」已停止")
end

function service_delete()
	local http = require "luci.http"
	local forward_name = http.formvalue("forward_name"):gsub("^%s+", ""):gsub("%s+$", "")

	if forward_name == "" then
		http_redirect_msg(BASE .. "/services", MSG_ERR, "服务名不能为空")
		return
	end

	local body = string.format('{"forward_name":"%s"}', luci.jsonc.stringify(forward_name))
	local data, err = api_post("services/delete", body, 30)
	if not data then
		http_redirect_msg(BASE .. "/services", MSG_ERR, err or "删除失败")
		return
	end
	http_redirect_msg(BASE .. "/services", MSG_OK, "服务「" .. forward_name .. "」已删除")
end
