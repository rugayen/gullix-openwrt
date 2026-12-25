-- CBI model: /admin/gullix/settings
local m = Map("gullix", "Gullix", "Gullix core service settings")

s = m:section(NamedSection, "gullix", "gullix", "Core")
s.addremove = false

enabled = s:option(Flag, "enabled", "Enable Gullix core")
enabled.default = 0

core_port = s:option(Value, "core_port", "Core gRPC port")
core_port.datatype = "port"
core_port.default = "9000"

bridge_port = s:option(Value, "bridge_port", "Bridge HTTP port (LuCI)")
bridge_port.datatype = "port"
bridge_port.default = "8787"

data_dir = s:option(Directory, "data_dir", "Data directory")
data_dir.default = "/var/lib/gullix"

portal_url = s:option(Value, "portal_url", "Account portal URL")
portal_url.default = "https://2t2t.top"

log_level = s:option(ListValue, "log_level", "Log level")
log_level:value("debug")
log_level:value("info")
log_level:value("warn")
log_level:value("error")
log_level.default = "info"

return m
