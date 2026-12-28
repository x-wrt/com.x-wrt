// The traffic export is keyed by IP. Only get_mac_users supplies address ownership.
// Host hints may supply names, never addresses or traffic counters.
export function userMac(mac) {
	const key = String(mac || '').toUpperCase();
	return /^[0-9A-F][02468ACE](?::[0-9A-F]{2}){5}$/.test(key) && key !== '00:00:00:00:00:00' ? key : null;
}

function addressKey(ip) {
	if (!ip.includes(':'))
		return ip;
	// Both compressed and expanded IPv6 addresses occur in userinfo snapshots.
	try {
		return new URL('http://[' + ip + ']/').hostname;
	}
	catch {
		return ip;
	}
}

export function appKey(r) {
	return r.app_id + '/' + (r.state ?? r.dpi_state);
}

export function volume(r) {
	return BigInt(r.total.upload_bytes) + BigInt(r.total.download_bytes);
}

function byTraffic(a, b) {
	return Number(volume(b) - volume(a)) || a.key.localeCompare(b.key);
}

export function groupUsers(view, macUsers, hosts) {
	const users = new Map(), owners = new Map(), byIp = new Map(), byApp = new Map();
	const empty = () => ({ upload_bytes: 0n, download_bytes: 0n });

	function user(key) {
		if (!users.has(key))
			users.set(key, { key, name: '', ips: [], apps: new Map(), connections: [], total: empty() });
		return users.get(key);
	}

	for (const record of macUsers) {
		const mac = userMac(record.mac);
		if (!mac)
			continue;
		const device = user(mac);
		device.name ||= hosts?.getHostnameByMACAddr(mac) || record.hostname || '';
		for (const list of [record.ip, record.ip6]) {
			for (const ip of Array.isArray(list) ? list : []) {
				if (!ip || typeof ip !== 'string')
					continue;
				const addr = addressKey(ip);
				const old = owners.get(addr);
				// A conflicting address stays separate regardless of record order.
				if (!old)
					owners.set(addr, { ip, device });
				else if (old.device !== device)
					old.device = null;
			}
		}
	}
	for (const { ip, device } of owners.values())
		device?.ips.push(ip);

	function fromIp(ip) {
		if (!byIp.has(ip)) {
			const device = ip && owners.get(addressKey(ip))?.device;
			byIp.set(ip, device || user(ip || '-'));
		}
		return byIp.get(ip);
	}

	// Use the shared helper's totals, including settled, live and pending bytes.
	for (const [ip, rows] of view.userApps) {
		const u = fromIp(ip);
		for (const row of rows) {
			const id = appKey(row);
			if (!u.apps.has(id)) {
				const app = { key: u.key, app_id: row.app_id, app_name: row.app_name, state: row.state, total: empty() };
				u.apps.set(id, app);
				if (!byApp.has(id))
					byApp.set(id, []);
				byApp.get(id).push(app);
			}
			const app = u.apps.get(id);
			for (const field of ['upload_bytes', 'download_bytes']) {
				const value = BigInt(row.total[field]);
				app.total[field] += value;
				u.total[field] += value;
			}
		}
	}

	// Preserve scan order and the original user IP, including DNAT and untracked rows.
	for (const c of view.connections)
		fromIp(c.user_ip).connections.push(c);

	const ranked = [];
	for (const u of users.values()) {
		if (u.apps.size)
			ranked.push(u);
		u.apps = Array.from(u.apps.values()).sort((a, b) =>
			Number(volume(b) - volume(a)) || a.app_id - b.app_id || a.state.localeCompare(b.state));
	}
	for (const rows of byApp.values())
		rows.sort(byTraffic);
	return { users, byIp, byApp, ranked: ranked.sort(byTraffic) };
}
