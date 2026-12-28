// Run with node tests/dpi-users.mjs. The input matches createUsageViews().
import assert from 'node:assert/strict';
import { groupUsers, userMac, volume } from '../htdocs/luci-static/resources/natflow/dpi-users.mjs';

const mac = '02:AB:CD:00:00:01', other = '02:AB:CD:00:00:02';
const ip = '192.0.2.1', v6 = '2001:db8::1', remote = '198.51.100.8';
const clients = [
	{ mac: mac.toLowerCase(), hostname: 'desk', ip: [ip, ip], ip6: ['2001:0DB8:0:0:0:0:0:1'] },
	{ mac: other, hostname: 'desk', ip: [remote] }
];
const app = (app_id, state, up, down) => ({
	app_id, state, total: { upload_bytes: String(up), download_bytes: String(down) }
});
const large = 2n ** 54n + 1n;
const view = {
	userApps: new Map([
		[ip, [app(7, 'matched', large, 5), app(0, 'pending', 1, 0)]],
		[v6, [app(7, 'matched', 3, 11), app(0, 'unknown', 2, 0)]],
		[remote, [app(7, 'matched', 2, 6)]],
		['192.0.2.9', [app(1, 'matched', 30, 0)]]
	]),
	connections: [
		{ user_ip: v6, original: { src: remote }, upload_dir: 1 },
		{ user_ip: null }, { user_ip: remote }, { user_ip: ip, dpi_state: 'untracked' }
	]
};
const prev = structuredClone(view);
const result = groupUsers(view, clients);
const device = result.users.get(mac);
assert.equal(result.users.size, 4);
assert.deepEqual(device.ips, [ip, '2001:0DB8:0:0:0:0:0:1']);
assert.deepEqual(device.connections, [view.connections[0], view.connections[3]]);
assert.equal(result.byIp.get(v6), device);
assert.equal(device.apps.length, 3);
assert.deepEqual(device.apps[0].total, { upload_bytes: large + 3n, download_bytes: 16n });
assert.equal(volume(device), large + 22n);
assert.deepEqual(result.ranked.map(r => r.key), [mac, '192.0.2.9', other]);
assert.deepEqual(result.byApp.get('7/matched').map(r => r.key), [mac, other]);
assert.equal(result.byApp.get('0/pending').length, 1);
assert.equal(result.byApp.get('0/unknown').length, 1);
assert.deepEqual(result.users.get('-').connections, [view.connections[1]]);
assert.equal(result.users.get('192.0.2.9').connections.length, 0);

for (const bad of ['00:00:00:00:00:00', 'ff:ff:ff:ff:ff:ff', '01:00:5e:00:00:01', '', null])
	assert.equal(userMac(bad), null);
const conflict = { mac: other, ip: [ip] };
for (const rows of [[...clients, conflict], [conflict, ...clients]]) {
	const index = groupUsers(view, rows, { getHostnameByMACAddr: m => m === mac ? 'laptop' : '' });
	assert.equal(index.users.get(mac).name, 'laptop');
	assert.equal(index.byIp.get(ip).key, ip);
	assert.deepEqual(index.users.get(mac).connections, [view.connections[0]]);
	assert.equal(index.users.get(other).ips.includes(ip), false);
}
const byIp = groupUsers(view, []);
assert.equal(byIp.byIp.get(ip).key, ip);
assert.equal(byIp.byIp.get(v6).key, v6);
assert.equal(byIp.ranked.reduce((n, r) => n + volume(r), 0n), large + 60n);
assert.deepEqual(view, prev);
console.log('PASS MAC grouping, dual-stack DNAT, duplicate names, conflicts, missing users and 64-bit totals');
