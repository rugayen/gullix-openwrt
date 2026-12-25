-- LuCI controller: /admin/gullix/*
local sys = require "luci.sys"
local json = require "luci.jsonc"
local http = require "luci.http"
local uci = require "luci.model.uci".cursor()

local api_base = "http://127.0.0.1:8787/api"

local function api_fetch(path)
	local out = sys.exec(string.format(
		"wget -q -O- --timeout=2 %s/%s", api_base, path))
	if not out or #out == 0 then
		return nil
	end
	return json.parse(out)
end

local function render_page(template)
	http.prepare_content("text/html")
	http.include(string.format("gullix/%s", template))
end

local function json_response(data)
	http.prepare_content("application/json")
	http.write(json.stringify(data))
end

local function require_auth()
	if not http.auth_user or not http.auth_user:match("^root$") and not http.auth_user:match("^admin$") then
		http.status(403)
		http.write("Forbidden")
		return false
	end
	return true
end

local api = {}
api.status = function()
	local d = api_fetch("status") or { error = "core unreachable" }
	json_response(d)
end
api.devices = function()
	local d = api_fetch("devices") or { error = "core unreachable" }
	json_response(d)
end
api.services = function()
	local d = api_fetch("services") or { error = "core unreachable" }
	json_response(d)
end

-- service control: /admin/gullix/service/<start|stop|restart|toggle-autostart>
local function service_action(action)
	if not require_auth() then return end
	local ok, err = pcall(function()
		if action == "toggle-autostart" then
			local cur = uci:get("gullix", "gullix", "enabled") or "0"
			uci:set("gullix", "gullix", "enabled", (cur == "1") and "0" or "1")
			uci:commit("gullix")
			if cur == "1" then
				sys.call("/etc/init.d/gullix disable >/dev/null 2>&1")
			else
				sys.call("/etc/init.d/gullix enable >/dev/null 2>&1")
			end
		else
			sys.call(string.format("/etc/init.d/gullix %s >/dev/null 2>&1", action))
		end
	end)
	http.redirect(luci.dispatcher.build_url("admin/gullix/status"))
end

-- firewall include management (mirrors package post/pre-install scripts)
local function firewall_action(action)
	if not require_auth() then return end
	local out, err
	if action == "remove" then
		out = sys.exec([[for s in $(uci show firewall 2>/dev/null | grep 'path=/etc/firewall.d/gullix.include' | cut -d. -f2); do uci delete firewall.$s; done; uci commit firewall; rm -f /etc/firewall.d/gullix.include; /etc/init.d/firewall reload 2>/dev/null]])
	elseif action == "add" then
		out = sys.exec([[uci -q del firewall.gullix; uci add firewall include >/dev/null 2>&1; uci set firewall.@include[-1].name='gullix'; uci set firewall.@include[-1].path='/etc/firewall.d/gullix.include'; uci set firewall.@include[-1].enabled='1'; uci commit firewall; /etc/init.d/firewall reload 2>/dev/null]])
	end
	http.redirect(luci.dispatcher.build_url("admin/gullix/settings"))
end

m = SimpleForm("gullix", "Gullix", "Gullix P2P network core control")
m.sysauth = "root"
m.sysauth_authenticator = "cbi"

-- pages
entry({"admin", "gullix"}, call("gullix_status"), _("Gullix"), 60).dependent = false
entry({"admin", "gullix", "status"}, call("gullix_status"), _("Dashboard"), 1)
entry({"admin", "gullix", "devices"}, call("gullix_devices"), _("Devices"), 2)
entry({"admin", "gullix", "services"}, call("gullix_services"), _("Services"), 3)
entry({"admin", "gullix", "settings"}, cbi("gullix/settings"), _("Settings"), 4)

-- service control endpoints (buttons on dashboard)
entry({"admin", "gullix", "service", "start"}, call("service_start"), _("Start"), 11)
entry({"admin", "gullix", "service", "stop"}, call("service_stop"), _("Stop"), 12)
entry({"admin", "gullix", "service", "restart"}, call("service_restart"), _("Restart"), 13)
entry({"admin", "gullix", "service", "toggle-autostart"}, call("service_toggle_autostart"), _("Toggle Auto-start"), 14)

-- firewall include endpoints (buttons on settings)
entry({"admin", "gullix", "firewall", "add"}, call("firewall_add"), _("Add Firewall Rules"), 21)
entry({"admin", "gullix", "firewall", "remove"}, call("firewall_remove"), _("Remove Firewall Rules"), 22)

function gullix_status()
	render_page("status")
end

function gullix_devices()
	render_page("devices")
end

function gullix_services()
	render_page("services")
end

function service_start() service_action("start") end
function service_stop() service_action("stop") end
function service_restart() service_action("restart") end
function service_toggle_autostart() service_action("toggle-autostart") end
function firewall_add() firewall_action("add") end
function firewall_remove() firewall_action("remove") end
