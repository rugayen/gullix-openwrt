-- LuCI controller: Gullix P2P core (OpenWrt 25.12 / LuCI 26.x)
--
-- 兼容层要点（实测 ImmortalWrt 25.12.2 + LuCI 26.298 / luci-lua-runtime）：
--   1) 控制器必须声明 module("luci.controller.gullix", package.seeall) 并提供
--      index()；entry() 只能在 index() 内注册，顶层调用不会生效。
--   2) SimpleForm / Map / NamedSection 等 CBI 类不是全局，需要 require "luci.cbi"。
--   3) luci.http 没有 include()，模板渲染用 require("luci.template").render(name, scope)。
--   4) luci.sys.exec 可用（内部是 io.popen）。子进程访问本机 HTTP 必须关闭代理
--      （uclient-fetch -Y off），否则会走 http_proxy 而失败。
--   5) 写操作一律用 POST + LuCI CSRF token（post(...) 动作）。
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

local function http_redirect(path)
	local http = require "luci.http"
	local disp = require "luci.dispatcher"
	http.redirect(disp.build_url(path))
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
	if out == "" then return nil, "bridge unreachable (127.0.0.1:" .. bridge_port() .. ")" end
	local ok, data = pcall(json.parse, out)
	if not ok or type(data) ~= "table" then return nil, "invalid response from bridge" end
	if data.ok == false or (data.error and data.error ~= "") then
		return nil, data.error or "bridge error"
	end
	return data, nil
end

local function process_alive(name)
	return sh("pidof " .. name) ~= ""
end

local function firewall_installed()
	return sh("uci -q show firewall.gullix_bridge 2>/dev/null | head -1") ~= ""
end

-- ---------------------------------------------------------------------------
-- 菜单注册
-- ---------------------------------------------------------------------------

function index()
	local page

	page = entry({ "admin", "services", "gullix" },
		alias("admin", "services", "gullix", "status"), _("Gullix"), 60)

	entry({ "admin", "services", "gullix", "status" },
		call("gullix_status"), _("Dashboard"), 10).leaf = true
	entry({ "admin", "services", "gullix", "devices" },
		call("gullix_devices"), _("Devices"), 20).leaf = true
	entry({ "admin", "services", "gullix", "services" },
		call("gullix_services"), _("Services"), 30).leaf = true
	entry({ "admin", "services", "gullix", "settings" },
		call("gullix_settings"), _("Settings"), 40).leaf = true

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
end

-- ---------------------------------------------------------------------------
-- 页面
-- ---------------------------------------------------------------------------

function gullix_status()
	local http = require "luci.http"

	local status, err = api_get("status")
	local devices = api_get("devices")
	local services = api_get("services")

	local scope = {
		status = status or {},
		devices = (devices and devices.items) or {},
		services = (services and services.items) or {},
		core_running = process_alive("gullix-core"),
		bridge_running = process_alive("gullix-bridge"),
		autostart = cfg_get("enabled", "0"),
		firewall = firewall_installed(),
		err = err,
		base = BASE,
	}

	http.prepare_content("text/html")
	require("luci.template").render("gullix/status", scope)
end

function gullix_devices()
	local http = require "luci.http"

	local devices, err = api_get("devices")

	local scope = {
		devices = (devices and devices.items) or {},
		err = err,
		base = BASE,
	}

	http.prepare_content("text/html")
	require("luci.template").render("gullix/devices", scope)
end

function gullix_services()
	local http = require "luci.http"

	local services, err = api_get("services")

	local scope = {
		services = (services and services.items) or {},
		err = err,
		base = BASE,
	}

	http.prepare_content("text/html")
	require("luci.template").render("gullix/services", scope)
end

function gullix_settings()
	local http = require "luci.http"

	local scope = {
		core_port = cfg_get("core_port", "9000"),
		bridge_port = cfg_get("bridge_port", "8787"),
		data_dir = cfg_get("data_dir", "/var/lib/gullix"),
		portal_url = cfg_get("portal_url", "https://2t2t.top"),
		log_level = cfg_get("log_level", "info"),
		node_name = cfg_get("node_name", "openwrt"),
		autostart = cfg_get("enabled", "0"),
		firewall = firewall_installed(),
		base = BASE,
	}

	http.prepare_content("text/html")
	require("luci.template").render("gullix/settings", scope)
end

-- JSON 接口：给页面做自动刷新用
function api_status()
	local http = require "luci.http"
	local json = require "luci.jsonc"

	local status, err = api_get("status")
	local payload = {
		ok = (err == nil),
		error = err,
		status = status,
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

	local numeric = { core_port = true, bridge_port = true }
	local fields = { "core_port", "bridge_port", "data_dir", "portal_url", "log_level", "node_name" }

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

	local en = http.formvalue("enabled")
	if en ~= nil then
		cfg_set("enabled", (en == "1") and "1" or "0")
	end

	sh(INITD .. " restart >/dev/null 2>&1")
	sh("sleep 2")
	http_redirect(BASE .. "/settings")
end
