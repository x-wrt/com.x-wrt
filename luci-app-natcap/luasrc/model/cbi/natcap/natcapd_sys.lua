-- Copyright 2019 X-WRT <dev@x-wrt.com>

local m = Map("natcapd", translate("Advanced Options"))

local s = m:section(TypedSection, "natcapd", "")
s.addremove = false
s.anonymous = true

s:tab("system", translate("System Settings"))

e = s:taboption("system", Flag, "full_cone_nat", translate("Full-cone NAT"), translate("Usually only needed for gaming or peer-to-peer applications."))
e.default = e.disabled
e.rmempty = false

return m
