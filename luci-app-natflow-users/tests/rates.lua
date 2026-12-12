-- Run with Lua 5.1. Only the userinfo device and router services are mocked.
local dir = arg[0]:match("^(.*)/[^/]+$") or "."
local file = assert(io.open(dir .. "/../root/usr/libexec/rpcd/luci.natflow"))
local source = file:read("*a"):gsub("^#![^\n]*\n", "")
file:close()

local snapshot
local nixio = {
	open_flags = function(mode) assert(mode == "rdonly") end,
	open = function(path)
		assert(path == "/dev/natflow_userinfo_ctl")
		local data = snapshot
		return {
			read = function()
				local chunk = data:sub(1, 71)
				data = data:sub(72)
				return chunk
			end,
			close = function() end
		}
	end
}
local env = setmetatable({
	arg = {},
	io = {open = function() end, popen = function() end},
	require = function(name)
		if name == "nixio" then return nixio end
		if name == "luci.jsonc" then return {} end
		error("unavailable module: " .. name)
	end
}, {__index = _G})
local rpc = setfenv(assert(loadstring(source .. "\nreturn methods")), env)()

local function record(ip, rx, tx)
	return ip .. ",02:00:00:00:00:01,0x1,0x1,1,20,11:123,22:456,1:" .. rx .. ",2:" .. tx .. ",br-lan\n"
end

local max = 4294967295
local v4 = record("192.0.2.2", max, 3000000000)
local v6 = record("2001:db8::2", 12, 2000000000)
for _, data in ipairs({v4 .. v6, v6 .. v4}) do
	snapshot = data
	local addresses = rpc.get_users.call().result
	assert(#addresses == 2)
	for _, user in ipairs(addresses) do
		assert((user.rx_speed_capped == true) == (user.ip == "192.0.2.2"))
		assert(not user.tx_speed_capped)
	end
	local clients = rpc.get_mac_users.call().result
	assert(#clients == 1)
	local client = clients[1]
	assert(client.rx_speed_bytes == max + 12 and client.rx_speed_capped)
	assert(client.tx_speed_bytes == 5000000000 and not client.tx_speed_capped)
	assert(client.rx_bytes == 246 and client.tx_bytes == 912)
end

snapshot = record("192.0.2.2", 0, max)
local user = rpc.get_mac_users.call().result[1]
assert(not user.rx_speed_capped and user.tx_speed_capped)

snapshot = record("192.0.2.2", 0, 0)
user = rpc.get_mac_users.call().result[1]
assert(not user.rx_speed_capped and not user.tx_speed_capped)
print("natflow rate aggregation tests passed")
