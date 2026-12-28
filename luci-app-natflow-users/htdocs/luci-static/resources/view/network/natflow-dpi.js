'use strict';
'require view';
'require form';
'require fs';
'require ui';
'require uci';
'require rpc';
'require network';

const callMacUsers = rpc.declare({
	object: 'luci.natflow',
	method: 'get_mac_users',
	expect: { result: [] },
	reject: true
});

const PAGE_SIZE = 20;
const protocolNames = { 1: 'ICMP', 6: 'TCP', 17: 'UDP', 33: 'DCCP', 47: 'GRE', 58: 'ICMPv6', 132: 'SCTP', 136: 'UDP-Lite' };
const states = {
	matched: _('Recognized'), unknown: _('Unknown'), pending: _('Pending'), untracked: _('Untracked')
};

function text(value) {
	return document.createTextNode(String(value ?? '—'));
}

function bytes(value) {
	if (value == null)
		return '—';
	const n = BigInt(value);
	let div = 1n, unit = 0;
	while (n >= div * 1024n && unit < 6) {
		div *= 1024n;
		unit++;
	}
	const amount = unit ? (Number((n * 100n + div / 2n) / div) / 100).toFixed(2) : n.toString();
	return amount + ' ' + ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'][unit];
}

function percent(part, total) {
	if (part > 0n && part * 1000n < total)
		return '<0.1%';
	return total ? (Number(part * 1000n / total) / 10).toFixed(1) + '%' : '—';
}

function recognitionStatus(meta) {
	if (!meta.enable)
		return _('Recognition off');
	if (meta.library_loaded === 0)
		return _('Recognition paused because the DPI library is unavailable');
	return _('Recognition on');
}

function appName(r) {
	return r.app_name || (r.app_id ? '#' + r.app_id : states[r.state ?? r.dpi_state]);
}

function protocol(n) {
	return protocolNames[n] || 'IP ' + n;
}

function connectionProtocol(c) {
	const name = protocol(c.protocol);
	return c.dpi_hint ? name + ' · ' + _('%s (inferred)').format(c.dpi_hint) : name;
}

function endpoint(tuple, source) {
	const ip = source ? tuple.src : tuple.dst;
	const port = source ? tuple.sport : tuple.dport;
	if (!ip || port == null)
		return ip || '—';
	return (ip.includes(':') ? '[' + ip + ']' : ip) + ':' + port;
}

function sum(rows, field) {
	return rows.reduce((n, r) => n + BigInt(r.total[field]), 0n);
}

function button(label, handler, style) {
	return E('button', { 'type': 'button', 'class': style || 'btn cbi-button', 'click': handler }, text(label));
}

function select(label, change) {
	return E('select', { 'class': 'cbi-input-select', 'aria-label': label, 'change': change });
}

function options(el, label, values) {
	const previous = el.value;
	el.replaceChildren(new Option(label, ''));
	for (const [key, name] of values)
		el.add(new Option(name, key));
	el.value = previous;
	if (el.selectedIndex < 0)
		el.selectedIndex = 0;
}

function deviceLabel(u) {
	return u.key === '-' ? _('No user') : [u.name, u.key].filter(Boolean).join(' · ');
}

function deviceInfo(u, ip) {
	const label = deviceLabel(u);
	return E('span', { 'class': 'nf-device', 'title': label }, [
		text(u.name || label),
		...(u.name ? [E('small', {}, text(u.key))] : []),
		...(ip && ip !== u.key ? [E('small', {}, text(ip))] : [])
	]);
}

function tableHeader(headers) {
	return E('thead', {}, [E('tr', {}, headers.map(h => E('th', {}, text(h))))]);
}

function details(c, device) {
	const headers = [_('Tuple'), _('Direction'), _('Source'), _('Destination'), _('Packets'), _('Bytes')];
	const rows = [c.original, c.reply].map((t, i) => {
		const dir = c.upload_dir == null ? '—' : (i == c.upload_dir ? _('Upload') : _('Download'));
		return E('tr', {}, [i ? _('Reply') : _('Original'), dir, endpoint(t, true),
			endpoint(t, false), t.packets, t.bytes].map((value, n) => E('td', { 'data-title': headers[n] }, text(value))));
	});
	const flags = [c.transport_state, c.unreplied && 'UNREPLIED', c.assured && 'ASSURED'].filter(Boolean);
	ui.showModal(_('Connection details'), [
		E('p', { 'class': 'nf-detail-label' }, text([deviceLabel(device), c.user_ip !== device.key && c.user_ip, appName(c), c.app_id && states[c.dpi_state],
			connectionProtocol(c), ...flags].filter(Boolean).join(' · '))),
		...(c.dpi_hint ? [E('p', {}, text(_('Inferred from TLS and the original destination port. Traffic remains in the unknown group.')))] : []),
		E('p', {}, text(_('Application ID') + ' ' + c.app_id + ' · ' + _('Category ID') + ' ' +
			c.category_id + ' · Mark ' + (c.mark ?? '—') + ' · ' + _('Timeout') + ' ' + c.timeout + ' s')),
		E('div', { 'class': 'nf-scroll nf-tuples' }, [
			E('table', { 'class': 'table' }, [tableHeader(headers), E('tbody', {}, rows)])
		]),
		E('div', { 'class': 'right nf-close' }, [button(_('Close'), ui.hideModal)])
	]);
}

function traffic(createUsageViews, { groupUsers, userMac, appKey, volume }, hosts) {
	function indexSnapshot(raw, macUsers) {
		const view = createUsageViews(raw);
		const groups = groupUsers(view, macUsers, hosts);
		const apps = new Map(), protocols = new Map();
		for (const app of view.apps)
			apps.set(appKey(app), appName(app));
		// Keep filters for connections excluded from the traffic rankings.
		for (const c of view.connections) {
			apps.set(appKey(c), appName(c));
			protocols.set(c.protocol, protocol(c.protocol));
		}
		const userOptions = Array.from(groups.users.values(), u => [u.key, deviceLabel(u)])
			.sort((a, b) => a[1].localeCompare(b[1], undefined, { numeric: true }));
		return { ...groups, meta: view.meta, applications: view.apps, connections: view.connections,
			userOptions, apps, protocols };
	}

	function ranking(el, rows, user, selection, change) {
		const key = row => user ? row.key : appKey(row);
		const total = rows.reduce((n, r) => n + volume(r), 0n);
		const maximum = rows.length ? volume(rows[0]) : 0n;
		el.replaceChildren();
		if (!rows.length) {
			el.appendChild(E('em', {}, text(_('No attributable traffic'))));
			return;
		}

		for (const [i, r] of rows.entries()) {
			const size = volume(r);
			const device = user && data.users.get(r.key);
			const width = maximum ? Number(size * 1000n / maximum) / 10 : 0;
			const b = button('', () => {
				const focused = document.activeElement === b;
				change(selection == key(r) ? '' : key(r));
				// Filtering rebuilds this ranking but only narrows the opposite one.
				if (focused && !tabs.offsetWidth)
					el.children[i]?.focus({ preventScroll: true });
			}, 'nf-rank-row');
			b.setAttribute('aria-pressed', selection == key(r));
			b.title = (user ? deviceLabel(device) : appName(r)) + ' · ' + _('Upload') + ' ' + bytes(r.total.upload_bytes) + ' · ' + _('Download') + ' ' + bytes(r.total.download_bytes);
			b.replaceChildren(E('small', {}, text(i + 1)), user ? deviceInfo(device) : E('span', {}, text(appName(r))),
				E('i', {}, [E('b', { 'style': 'width:' + (size ? 'max(2px, ' + width + '%)' : '0') })]),
				E('span', {}, text(bytes(size))), E('small', {}, text(percent(size, total))));
			el.appendChild(b);
		}
	}

	let data, selectedRows = [], rows = [], page = 0, timer, loading = false;
	const linkedMac = userMac(new URLSearchParams(location.hash.slice(1)).get('mac'));
	const scope = E('div', { 'class': 'nf-scope', 'aria-live': 'polite' });
	const status = E('summary', { 'class': 'nf-status' });
	const statistics = E('div'), excluded = E('div');
	const notice = E('div', { 'class': 'nf-notice', 'role': 'status' });
	const error = E('div', { 'class': 'nf-notice', 'role': 'alert' });
	const totals = E('div', { 'class': 'nf-totals' });
	const apps = E('div', { 'class': 'nf-rank' }), users = E('div', { 'class': 'nf-rank nf-devices' });
	const appTitle = E('h4'), userTitle = E('h4');
	const user = select(_('User device'), filter), app = select(_('Application'), filter);
	const proto = select(_('Protocol'), filterConnections), order = select(_('Sort order'), filterConnections);
	const search = E('input', {
		'type': 'search', 'class': 'cbi-input-text', 'placeholder': _('Device, MAC, IP, port or protocol'),
		'aria-label': _('Device, MAC, IP, port or protocol'), 'input': () => {
			clearTimeout(timer);
			timer = setTimeout(filterConnections, 180);
		}
	});
	const count = E('span', { 'aria-live': 'polite' }), body = E('tbody');
	const connectionTitle = E('h3', { 'tabindex': -1 }, [text(_('Current connections') + ' · '), count]);
	const clear = button(_('Clear filters'), reset);
	const filters = E('div', { 'class': 'nf-toolbar nf-filters' }, [
		user, app, clear, E('small', {}, text(_('Select a ranking row to filter. Select it again to clear.')))
	]);
	const panels = [
		['apps', _('Applications')], ['users', _('Users')], ['connections', _('Connections')]
	];
	const tabs = E('div', { 'class': 'nf-tabs', 'role': 'group', 'aria-label': _('Traffic overview') },
		panels.map(([id, label]) => {
			const tab = button(label, () => switchPanel(id), 'nf-tab');
			tab.setAttribute('aria-controls', 'nf-' + id);
			tab.setAttribute('aria-pressed', id === 'apps');
			return tab;
		}));
	const pages = [pager(), pager()];
	const refresh = button(_('Refresh data'), fetchData, 'btn cbi-button cbi-button-action');
	options(order, _('Scan order'), [['bytes', _('Most traffic first')], ['timeout', _('Shortest timeout first')]]);

	function switchPanel(id, fromRanking = false) {
		content.dataset.panel = id;
		panels.forEach(([name], i) => tabs.children[i].setAttribute('aria-pressed', name === id));
		if (fromRanking)
			tabs.querySelector('[aria-pressed=true]').focus({ preventScroll: true });
		if (fromRanking || filters.getBoundingClientRect().top < 0)
			filters.scrollIntoView({ block: 'start' });
	}

	function choose(select, value) {
		select.value = value;
		filter();
		// A ranking tap narrows the other ranking, then opens the matching flows.
		if (tabs.offsetWidth && value)
			switchPanel(user.value && app.value ? 'connections' : select === user ? 'apps' : 'users', true);
	}

	function pager() {
		const prev = button(_('Previous'), () => renderPage(page - 1, true));
		const next = button(_('Next'), () => renderPage(page + 1, true));
		const range = E('span', { 'aria-live': 'polite' });
		return { prev, next, range, el: E('div', { 'class': 'nf-pages' }, [prev, range, next]) };
	}

	function showConnections() {
		connectionTitle.focus({ preventScroll: true });
		connectionTitle.parentElement.scrollIntoView({ block: 'start' });
	}

	function renderPage(index, jump = false) {
		page = index;
		const start = page * PAGE_SIZE, end = Math.min(start + PAGE_SIZE, rows.length);
		for (const p of pages) {
			p.range.textContent = (end ? start + 1 : 0) + ' – ' + end + ' / ' + rows.length;
			p.prev.disabled = !page;
			p.next.disabled = end >= rows.length;
		}
		body.replaceChildren();
		if (!rows.length)
			body.appendChild(E('tr', {}, [E('td', { 'colspan': 9 }, text(_('No matching connections')))]));
		for (const c of rows.slice(start, end)) {
			const up = c.upload_dir == null ? null : (c.upload_dir === 0 ? c.original : c.reply);
			const down = c.upload_dir == null ? null : (c.upload_dir === 0 ? c.reply : c.original);
			const device = data.byIp.get(c.user_ip);
			const upload = bytes(up?.bytes), download = bytes(down?.bytes);
			const open = button(_('Details'), () => details(c, device), 'btn cbi-button cbi-button-neutral');
			open.setAttribute('aria-label', [_('Details'), appName(c), deviceLabel(device), endpoint(c.original, false)].join(' · '));
			body.appendChild(E('tr', { 'class': 'nf-flow' }, [
				E('td', { 'class': 'nf-owner' }, [deviceInfo(device, c.user_ip)]),
				E('td', { 'class': 'nf-name' }, text(appName(c))),
				E('td', { 'class': 'nf-proto' }, text(connectionProtocol(c))),
				E('td', { 'class': 'nf-src', 'data-label': _('Source') }, text(endpoint(c.original, true))),
				E('td', { 'class': 'nf-dst', 'data-label': _('Destination') }, text(endpoint(c.original, false))),
				E('td', { 'class': 'nf-up', 'aria-label': _('Upload') + ' ' + upload }, text(upload)),
				E('td', { 'class': 'nf-down', 'aria-label': _('Download') + ' ' + download }, text(download)),
				E('td', { 'class': 'nf-timeout' }, text(c.timeout + ' s')),
				E('td', { 'class': 'nf-action' }, [open])
			]));
		}
		if (jump) {
			if (tabs.offsetWidth)
				pages[0].el.scrollIntoView({ block: 'start' });
			else
				showConnections();
		}
	}

	function filterConnections() {
		clearTimeout(timer);
		const q = search.value.trim().toLowerCase();
		rows = proto.value ? selectedRows.filter(c => c.protocol === Number(proto.value)) : selectedRows;
		if (q) {
			const matches = new Set(), protocols = new Set();
			for (const u of data.users.values())
				if (deviceLabel(u).toLowerCase().includes(q))
					matches.add(u);
			for (const [id, name] of data.protocols)
				if (name.toLowerCase().includes(q))
					protocols.add(id);
			rows = rows.filter(c => matches.has(data.byIp.get(c.user_ip)) || protocols.has(c.protocol) ||
				c.user_ip?.toLowerCase().includes(q) || c.dpi_hint?.toLowerCase().includes(q) ||
				[c.original, c.reply].some(t => endpoint(t, true).includes(q) || endpoint(t, false).includes(q)));
		}

		// Unfiltered rows can be the shared connection array or an indexed user list.
		if (order.value == 'bytes') {
			const size = c => c.original.bytes == null ? -1n : BigInt(c.original.bytes) + BigInt(c.reply.bytes);
			rows = rows.map(c => [c, size(c)]).sort((a, b) => Number(b[1] - a[1])).map(pair => pair[0]);
		}
		else if (order.value == 'timeout')
			rows = rows.slice().sort((a, b) => a.timeout - b.timeout);

		count.textContent = rows.length.toLocaleString();
		tabs.lastElementChild.textContent = _('Connections') + ' ' + count.textContent;
		clear.disabled = !(user.value || app.value || search.value || proto.value || order.value);
		renderPage(0);
	}

	function renderTotals(appRows) {
		const up = sum(appRows, 'upload_bytes'), down = sum(appRows, 'download_bytes');
		const matched = appRows.reduce((s, r) => r.state == 'matched' ? s + volume(r) : s, 0n);
		const items = [
			[_('Total traffic'), bytes(up + down)], [_('Upload'), bytes(up)], [_('Download'), bytes(down)],
			[_('Recognized traffic'), percent(matched, up + down)]
		];
		const jump = E('button', { 'class': 'nf-jump', 'type': 'button', 'aria-controls': 'nf-connections', 'click': showConnections }, [
			E('small', {}, text(_('Current connections'))), E('strong', {}, text(selectedRows.length.toLocaleString()))
		]);
		totals.replaceChildren(...items.map(([title, value]) => E('div', {}, [
			E('small', {}, text(title)), E('strong', {}, text(value))
		])), jump);
	}

	function filter() {
		const device = data.users.get(user.value);
		if (linkedMac && user.value !== linkedMac && location.hash.startsWith('#mac='))
			history.replaceState(history.state, '', location.pathname + location.search);
		const appRows = user.value ? device?.apps || [] : data.applications;
		const userRows = app.value ? data.byApp.get(app.value) || [] : data.ranked;
		const connections = user.value ? device?.connections || [] : data.connections;
		selectedRows = app.value ? connections.filter(c => appKey(c) === app.value) : connections;
		renderTotals(app.value ? appRows.filter(r => appKey(r) === app.value) : appRows);
		scope.replaceChildren();
		if (user.value || app.value) {
			const selection = [user.value && user.selectedOptions[0].text, app.value && app.selectedOptions[0].text];
			scope.appendChild(E('strong', {}, text(selection.filter(Boolean).join(' · '))));
			if (device?.ips.length) {
				const addresses = E('span', {}, text(device.ips.join(' · ')));
				scope.appendChild(device.ips.length > 2 ? E('details', {}, [
					E('summary', {}, text(_('IP addresses (%d)').format(device.ips.length))), addresses
				]) : addresses);
			}
			if (user.value && !device)
				scope.appendChild(E('span', {}, text(_('This user is missing from the current snapshot.'))));
		}
		const appLabel = user.value ? _('Applications') + ' · ' + (device?.name || user.selectedOptions[0].text) : _('Network applications');
		const userLabel = app.value ? _('Users') + ' · ' + app.selectedOptions[0].text : _('All users');
		appTitle.textContent = appLabel + ' (' + appRows.length.toLocaleString() + ')';
		userTitle.textContent = userLabel + ' (' + userRows.length.toLocaleString() + ')';
		ranking(apps, appRows, false, app.value, value => choose(app, value));
		ranking(users, userRows, true, user.value, value => choose(user, value));
		filterConnections();
	}

	function reset() {
		user.value = app.value = proto.value = search.value = order.value = '';
		filter();
	}

	function showSnapshot(macUsers) {
		const { meta, userOptions } = data;
		const history = {
			active: _('Recording history'), paused: _('History paused'), disabled: _('History off'),
			unavailable: _('Current connections only')
		};
		const time = new Date().toLocaleTimeString();
		status.textContent = [recognitionStatus(meta), history[meta.history_mode], time].filter(Boolean).join(' · ');
		status.title = _('Last updated') + ' ' + time;
		statistics.textContent = [
			meta.library_loaded ? _('DPI library v%d, %d entries').format(meta.library_version, meta.catalog_apps) : '',
			meta.history_allocated ? _('History entries') + ' ' + meta.history_entries + ' / ' + meta.history_capacity : ''
		].filter(Boolean).join(' · ');

		const notes = [];
		if (!macUsers)
			notes.push(_('Unable to load MAC users. Traffic is grouped by IP address.'));
		if (!meta.history_available)
			notes.push(_('This kernel has no history support. Only current connections are included.'));
		if (meta.history_allocated && Number(uci.get('natflow', 'dpi', 'history_capacity') || 4096) != meta.history_capacity)
			notes.push(_('The configured capacity takes effect after reboot. Existing records are retained.'));
		if (BigInt(meta.history_insert_failed || 0))
			notes.push(_('Some history entries could not be recorded. Totals may be incomplete.'));
		const included = data.applications.reduce((n, r) => n + Number(r.live.connections), 0);
		excluded.textContent = included < data.connections.length
			? _('%d connections are shown only in details due to missing user, direction, classification or counters.').format(data.connections.length - included)
			: '';
		notice.textContent = notes.join(' ');
		const key = user.options.length ? user.value : (linkedMac || '');
		if (key && !data.users.has(key))
			userOptions.push([key, key]);
		options(user, _('All users'), userOptions);
		user.value = key;
		options(app, _('All applications'), data.apps);
		options(proto, _('All protocols'), data.protocols);
		filter();
	}

	async function fetchData() {
		if (loading)
			return;
		loading = refresh.disabled = true;
		refresh.textContent = _('Loading…');
		error.textContent = '';
		try {
			const [raw, devices] = await Promise.all([
				fs.exec_direct('/usr/sbin/natflow-dpi-usage', ['--raw'], 'json'),
				L.resolveDefault(callMacUsers(), null)
			]);
			if (!raw?.meta || !Array.isArray(raw.history) || !Array.isArray(raw.connections))
				throw new Error(_('Invalid traffic data'));
			const macUsers = Array.isArray(devices) ? devices : null;
			data = indexSnapshot(raw, macUsers || []);
			showSnapshot(macUsers);
			info.hidden = content.hidden = false;
		}
		catch (err) {
			error.textContent = (data ? _('Refresh failed. Showing the previous data.') : _('Unable to load traffic data.')) +
				' ' + (err.message || err);
		}
		finally {
			loading = refresh.disabled = false;
			refresh.textContent = _('Refresh data');
		}
	}

	const headers = [_('User device'), _('Application'), _('Protocol'), _('Source'), _('Destination'),
		_('Upload'), _('Download'), _('Timeout'), ''];
	const info = E('details', { 'class': 'nf-info', 'hidden': '' }, [
		status, statistics, excluded,
		E('div', {}, text(_('Select a user or application to filter traffic and connections. History uses current MAC assignments. Reassigned IPs may include previous users’ traffic. Unmapped IPs are listed separately.')))
	]);
	const content = E('div', { 'hidden': '', 'data-panel': 'apps' }, [
		notice, filters, scope, totals, tabs,
		E('div', { 'class': 'nf-charts' }, [
			E('div', { 'id': 'nf-apps' }, [appTitle, apps]),
			E('div', { 'id': 'nf-users' }, [userTitle, users])
		]),
		E('div', { 'id': 'nf-connections' }, [
			E('div', { 'class': 'nf-toolbar nf-tools' }, [
				connectionTitle, proto, search, order
			]),
			pages[0].el,
			E('div', { 'class': 'nf-scroll nf-list' }, [
				E('table', { 'class': 'table' }, [tableHeader(headers), body])
			]),
			pages[1].el
		])
	]);
	const panel = E('div', { 'class': 'cbi-section nf-traffic' }, [
		E('div', { 'class': 'nf-toolbar nf-head' }, [E('h3', {}, text(_('Traffic overview'))), info, refresh]),
		error, content
	]);
	fetchData();
	return panel;
}

return view.extend({
	load() {
		return Promise.all([
			uci.load('natflow'),
			L.resolveDefault(network.getHostHints(), null),
			import(L.resource('natflow/dpi-users.js') + '?v=' + encodeURIComponent(L.env.resource_version || '')),
			import(L.resource('natflow/dpi-usage.js') + '?v=' + encodeURIComponent(L.env.resource_version || ''))
		]);
	},

	async render([, hosts, groups, usage]) {
		const m = new form.Map('natflow');
		// Existing installations may retain a configuration from before DPI.
		if (!uci.get('natflow', 'dpi'))
			uci.add('natflow', 'dpi', 'dpi');

		const s = m.section(form.NamedSection, 'dpi', 'dpi');
		let o = s.option(form.Flag, 'enabled', _('Enable application recognition'),
			_('Classify new connections for traffic statistics. This does not change access or rate limits.'));
		o.default = '0';
		o.rmempty = false;
		o = s.option(form.Flag, 'history_enabled', _('Record traffic from ended connections'),
			_('Turning this off pauses recording and keeps existing history. Rebooting clears history.'));
		o.default = '0';
		o.rmempty = false;
		o.retain = true;
		o.depends('enabled', '1');
		o = s.option(form.ListValue, 'history_capacity', _('History capacity'),
			_('Number of user and application records. Once allocated, capacity changes take effect after reboot.'));
		for (let n = 64; n <= 32768; n *= 2)
			o.value(String(n), n + ' · ' + bytes(n * 64));
		o.default = '4096';
		o.rmempty = false;
		o.retain = true;
		o.depends({ enabled: '1', history_enabled: '1' });
		o = s.option(form.Value, 'unknown_min_bytes', _('Minimum bytes for unknown connection samples'),
			_('Set 0 to disable or 65536 for 64 KiB. Keep the last 128 ended unknown connections that reach this total in both directions. Changing the threshold or rebooting clears samples.'));
		o.datatype = 'and(uinteger,max(4294967295))';
		o.default = '0';
		o.rmempty = false;
		o.retain = true;
		o.depends('enabled', '1');

		const settings = E('details', { 'class': 'nf-options' }, [
			E('summary', {}, text(_('Recognition settings'))), await m.render()
		]);
		settings.open = uci.get('natflow', 'dpi', 'enabled') !== '1';
		return E('div', { 'class': 'nf-apps' }, [
			E('link', { 'rel': 'stylesheet', 'href': L.resource('natflow/dpi.css') + '?v=' + encodeURIComponent(L.env.resource_version || '') }),
			E('h2', {}, text(_('Application Recognition'))), settings, traffic(usage.createUsageViews, groups, hosts)
		]);
	}
});
