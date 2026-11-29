local m = Map("oneclick_vpn", translate("One-click VPN"),
	translate("Enable NATCAPD if you want a VPN domain assigned automatically."))
local s = m:section(NamedSection, "main", "vpn", translate("VPN Settings"))
local o

if nixio.fs.access("/lib/netifd/proto/openvpn.sh") and nixio.fs.access("/usr/sbin/openvpn") then
	local domain = require("luci.sys").exec("sh /usr/share/oneclick-vpn/openvpn.sh domain"):match("%S+")
	o = s:option(Flag, "openvpn", translate("Enable OpenVPN Server"))
	o.rmempty = false

	o = s:option(Value, "endpoint", translate("OpenVPN Client Endpoint"),
		domain and translate("Leave this blank to use the automatically assigned VPN domain.")
			or translate("Enter the IP address or DNS name that clients can use to reach this router."))
	o.datatype = "host"
	o.placeholder = domain
	o.rmempty = domain ~= nil
	o:depends("openvpn", "1")

	o = s:option(Value, "subnet", translate("OpenVPN Server Subnet"),
		translate("The TCP server uses this /24 subnet. The UDP server uses the next /24 subnet."))
	o.datatype = "cidr4"
	o.default = "10.8.9.0/24"
	o.rmempty = false
	o:depends("openvpn", "1")
	function o.validate(self, value, section)
		value = Value.validate(self, value, section)
		local octet = value and value:match("^%d+%.%d+%.(%d+)%.0/24$")
		if not octet or tonumber(octet) > 254 then
			return nil, translate("Enter a /24 network address followed by an available /24 subnet.")
		end
		return value
	end

	o = s:option(Flag, "tap", translate("OpenVPN TAP Mode"))
	o.rmempty = false
	o:depends("openvpn", "1")

	o = s:option(Flag, "ipv6", translate("Enable OpenVPN IPv6 Server"))
	o.rmempty = false
	o:depends("openvpn", "1")

	local cursor = require "luci.model.uci".cursor()
	if cursor:get("oneclick_vpn", "main", "openvpn") == "1" and
	   nixio.fs.access("/etc/oneclick-vpn/tls-auth.key") then
		m:section(SimpleSection).template = "oneclick_vpn/download"
	end
else
	o = s:option(DummyValue, "_openvpn", translate("OpenVPN Server"))
	o.default = translate("Install OpenVPN to configure the server.")
end

if nixio.fs.access("/etc/init.d/pptpd") then
	o = s:option(Flag, "pptpd", translate("Enable PPTP Server"))
	o.rmempty = false

	local users = m:section(TypedSection, "pptpuser", translate("PPTP Users"))
	users.addremove = true
	users.anonymous = true
	users.template = "cbi/tblsection"

	o = users:option(Value, "username", translate("PPTP Username"))
	o.rmempty = false
	function o.validate(self, value, section)
		if not value:match("^[%w_.@-]+$") then
			return nil, translate("Unsupported characters in PPTP username.")
		end
		return value
	end

	o = users:option(Value, "password", translate("Password"))
	o.password = true
	o.rmempty = false
	function o.validate(self, value, section)
		if value:find('[%c"\\]') then
			return nil, translate("Unsupported characters in PPTP password.")
		end
		return value
	end
end

return m
