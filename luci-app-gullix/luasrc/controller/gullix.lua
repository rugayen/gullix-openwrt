-- LuCI controller: /admin/gullix/*
local sys = require "luci.sys"
local json = require "luci.jsonc"
local http = require "luci.http"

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

m = SimpleForm("gullix", "Gullix", "Gullix P2P network core control")
m.sysauth = "root"
m.sysauth_authenticator = "cbi"

-- main dashboard
s = m:section(SimpleSection)
s.template = "gullix/status"

-- pages
entry({"admin", "gullix"}, call("gullix_status"), _("Gullix"), 60).dependent = false
entry({"admin", "gullix", "status"}, call("gullix_status"), _("Dashboard"), 1)
entry({"admin", "gullix", "devices"}, call("gullix_devices"), _("Devices"), 2)
entry({"admin", "gullix", "services"}, call("gullix_services"), _("Services"), 3)
entry({"admin", "gullix", "settings"}, call("luci.controller.gullix.settings"), _("Settings"), 4)

function gullix_status()
	render_page("status")
end

function gullix_devices()
	render_page("devices")
end

function gullix_services()
	render_page("services")
end

function gullix_api(section)
	if section == "status" then api.status() end
	if section == "devices" then api.devices() end
	if section == "services" then api.services() end
end
