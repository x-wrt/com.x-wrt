module("luci.controller.oneclick_vpn", package.seeall)

local fs = require "nixio.fs"
local http = require "luci.http"
local sys = require "luci.sys"
local util = require "luci.util"

function index()
	if not fs.access("/etc/config/oneclick_vpn") then
		return
	end

	local page = entry({"admin", "vpn", "oneclick_vpn"}, cbi("oneclick_vpn"), _("One-click VPN"))
	page.i18n = "oneclick-vpn"
	page.acl_depends = { "luci-app-oneclick-vpn" }

	page = entry({"admin", "vpn", "oneclick_vpn", "download"}, call("download"))
	page.leaf = true
	page.acl_depends = { "luci-app-oneclick-vpn" }
end

function download()
	local access = util.ubus("session", "access", {
		ubus_rpc_session = luci.dispatcher.context.authsession,
		scope = "uci",
		object = "oneclick_vpn",
		["function"] = "write"
	})
	if type(access) ~= "table" or not access.access then
		http.status(403, "Forbidden")
		return
	end

	local proto = http.formvalue("proto")
	local suffix = { tcp4 = "tcp", udp4 = "udp", tcp6 = "tcp6", udp6 = "udp6" }
	if not suffix[proto] then
		http.status(400, "Bad Request")
		return
	end

	local config = sys.exec("sh /usr/share/oneclick-vpn/openvpn.sh client " .. proto)
	if not config or not config:match("</tls%-auth>%s*$") then
		http.status(404, "Not Found")
		return
	end
	http.header("Cache-Control", "no-store")
	http.header("Content-Disposition", 'attachment; filename="natcap-client-' .. suffix[proto] .. '.ovpn"')
	http.prepare_content("application/x-openvpn-profile")
	http.write(config)
end
