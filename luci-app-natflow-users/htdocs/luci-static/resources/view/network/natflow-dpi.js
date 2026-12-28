'use strict';
'require view';
'require form';
'require fs';
'require ui';
'require uci';

const PAGE_SIZE = 20;
const NO_USER = '-';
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
	return total ? (Number(part * 1000n / total) / 10).toFixed(1) + '%' : '—';
}

function appKey(r) {
	return r.app_id + '/' + (r.state ?? r.dpi_state);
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

function volume(r) {
	return BigInt(r.total.upload_bytes) + BigInt(r.total.download_bytes);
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

function details(c) {
	const rows = [c.original, c.reply].map((t, i) => {
		const dir = c.upload_dir == null ? '—' : (i == c.upload_dir ? _('Upload') : _('Download'));
		return E('tr', {}, [i ? _('Reply') : _('Original'), dir, endpoint(t, true),
			endpoint(t, false), t.packets, t.bytes].map(value => E('td', {}, text(value))));
	});
	const flags = [c.transport_state, c.unreplied && 'UNREPLIED', c.assured && 'ASSURED'].filter(Boolean);
	ui.showModal(_('Connection details'), [
		E('p', {}, text([c.user_ip || _('No user'), appName(c), c.app_id && states[c.dpi_state],
			connectionProtocol(c), ...flags].filter(Boolean).join(' · '))),
		...(c.dpi_hint ? [E('p', {}, text(_('Inferred from TLS and the original destination port. Traffic remains in the unknown group.')))] : []),
		E('p', {}, text(_('Application ID') + ' ' + c.app_id + ' · ' + _('Category ID') + ' ' +
			c.category_id + ' · Mark ' + (c.mark ?? '—') + ' · ' + _('Timeout') + ' ' + c.timeout + ' s')),
		E('div', { 'style': 'overflow-x:auto' }, [
			E('table', { 'class': 'table' }, [
				E('thead', {}, [E('tr', {}, [_('Tuple'), _('Direction'), _('Source'), _('Destination'),
					_('Packets'), _('Bytes')].map(h => E('th', {}, text(h))))]),
				E('tbody', {}, rows)
			])
		]),
		E('div', { 'class': 'right' }, [button(_('Close'), ui.hideModal)])
	]);
}

// Keep selectors for all connections, including those excluded from accounting.
function indexSnapshot(raw, createUsageViews) {
	const view = createUsageViews(raw);
	const ips = new Set(view.userApps.keys()), apps = new Map(), protocols = new Map();
	const users = [], byApp = new Map();
	for (const app of view.apps)
		apps.set(appKey(app), appName(app));

	for (const [ip, rows] of view.userApps) {
		users.push({ ip, total: { upload_bytes: sum(rows, 'upload_bytes'), download_bytes: sum(rows, 'download_bytes') } });
		for (const row of rows) {
			const key = appKey(row);
			if (!byApp.has(key))
				byApp.set(key, []);
			byApp.get(key).push(row);
		}
	}

	for (const c of view.connections) {
		ips.add(c.user_ip ?? NO_USER);
		apps.set(appKey(c), appName(c));
		protocols.set(c.protocol, protocol(c.protocol));
	}

	for (const list of [users, ...byApp.values()])
		list.sort((a, b) => Number(volume(b) - volume(a)) || a.ip.localeCompare(b.ip));

	const userOptions = Array.from(ips).sort((a, b) => a.localeCompare(b, 'en', { numeric: true }))
		.map(ip => [ip, ip == NO_USER ? _('No user') : ip]);
	return { view, users, byApp, userOptions, apps, protocols };
}

function ranking(el, rows, user, selection, change) {
	const key = row => user ? row.ip : appKey(row);
	const total = rows.reduce((n, r) => n + volume(r), 0n);
	const maximum = rows.length ? volume(rows[0]) : 0n;
	el.replaceChildren();
	if (!rows.length) {
		el.appendChild(E('em', {}, text(_('No attributable traffic'))));
		return;
	}

	for (const [i, r] of rows.entries()) {
		const size = volume(r);
		const b = button('', () => change(selection == key(r) ? '' : key(r)), 'nf-rank-row');
		b.setAttribute('aria-pressed', selection == key(r));
		b.title = (user ? r.ip : appName(r)) + ' · ' + _('Upload') + ' ' + bytes(r.total.upload_bytes) + ' · ' + _('Download') + ' ' + bytes(r.total.download_bytes);
		b.replaceChildren(E('small', {}, text(i + 1)), E('span', {}, text(user ? r.ip : appName(r))),
			E('i', {}, [E('b', { 'style': 'width:' + (maximum ? percent(size, maximum) : '0%') })]),
			E('span', {}, text(bytes(size))), E('small', {}, text(percent(size, total))));
		el.appendChild(b);
	}
}

function traffic(createUsageViews) {
	let data, rows = [], page = 0, timer, loading = false;
	const status = E('div', { 'class': 'nf-status', 'aria-live': 'polite' });
	const notice = E('div', { 'class': 'nf-notice', 'role': 'status' });
	const error = E('div', { 'class': 'nf-notice', 'role': 'alert' });
	const totals = E('div', { 'class': 'nf-totals' });
	const apps = E('div', { 'class': 'nf-rank' }), users = E('div', { 'class': 'nf-rank' });
	const appTitle = E('h4'), userTitle = E('h4');
	const user = select(_('User IP'), filter), app = select(_('Application'), filter);
	const proto = select(_('Protocol'), filterConnections), order = select(_('Sort order'), filterConnections);
	const search = E('input', {
		'type': 'search', 'class': 'cbi-input-text', 'placeholder': _('Search IP, port or inferred protocol'),
		'aria-label': _('Search IP, port or inferred protocol'), 'input': () => {
			clearTimeout(timer);
			timer = setTimeout(filterConnections, 180);
		}
	});
	const prev = button(_('Previous'), () => renderPage(page - 1));
	const next = button(_('Next'), () => renderPage(page + 1));
	const range = E('span'), count = E('span'), body = E('tbody');
	const refresh = button(_('Refresh data'), fetchData, 'btn cbi-button cbi-button-action');
	options(order, _('Scan order'), [['bytes', _('Most traffic first')], ['timeout', _('Shortest timeout first')]]);

	function renderPage(index) {
		page = index;
		const start = page * PAGE_SIZE, end = Math.min(start + PAGE_SIZE, rows.length);
		range.textContent = (end ? start + 1 : 0) + ' – ' + end + ' / ' + rows.length;
		prev.disabled = !page;
		next.disabled = end >= rows.length;
		body.replaceChildren();
		if (!rows.length)
			body.appendChild(E('tr', {}, [E('td', { 'colspan': 9 }, text(_('No matching connections')))]));
		for (const c of rows.slice(start, end)) {
			const up = c.upload_dir == null ? null : (c.upload_dir === 0 ? c.original : c.reply);
			const down = c.upload_dir == null ? null : (c.upload_dir === 0 ? c.reply : c.original);
			const cells = [c.user_ip, appName(c), connectionProtocol(c), endpoint(c.original, true), endpoint(c.original, false),
				bytes(up?.bytes), bytes(down?.bytes), c.timeout + ' s'].map(t => E('td', {}, text(t)));
			cells.push(E('td', {}, [button(_('Details'), () => details(c), 'btn cbi-button cbi-button-neutral')]));
			body.appendChild(E('tr', {}, cells));
		}
	}

	function filterConnections() {
		clearTimeout(timer);
		const [id, state] = app.value.split('/');
		const q = search.value.trim().toLowerCase();
		rows = data.view.selectConnections({
			ip: user.value == NO_USER ? null : (user.value || undefined),
			app_id: id ? Number(id) : undefined, state,
			protocol: proto.value ? Number(proto.value) : undefined
		});
		if (q)
			rows = rows.filter(c => (c.user_ip || '').includes(q) || c.dpi_hint?.toLowerCase().includes(q) ||
				[c.original, c.reply].some(t => endpoint(t, true).includes(q) || endpoint(t, false).includes(q)));

		// Unfiltered rows can be the shared connection array or an indexed user list.
		if (order.value == 'bytes') {
			const size = c => c.original.bytes == null ? -1n : BigInt(c.original.bytes) + BigInt(c.reply.bytes);
			rows = rows.map(c => [c, size(c)]).sort((a, b) => Number(b[1] - a[1])).map(pair => pair[0]);
		}
		else if (order.value == 'timeout')
			rows = rows.slice().sort((a, b) => a.timeout - b.timeout);

		count.textContent = rows.length.toLocaleString();
		renderPage(0);
	}

	function filter() {
		const v = data.view;
		const appRows = user.value ? v.userApps.get(user.value) || [] : v.apps;
		const userRows = app.value ? data.byApp.get(app.value) || [] : data.users;
		appTitle.textContent = user.value ? _('Applications') + ' · ' + user.selectedOptions[0].text : _('Network applications');
		userTitle.textContent = app.value ? _('Users') + ' · ' + app.selectedOptions[0].text : _('All users');
		ranking(apps, appRows, false, app.value, value => { app.value = value; filter(); });
		ranking(users, userRows, true, user.value, value => { user.value = value; filter(); });
		filterConnections();
	}

	function reset() {
		user.value = app.value = proto.value = search.value = order.value = '';
		filter();
	}

	function showSnapshot() {
		const { view, userOptions } = data;
		const { meta } = view;
		const history = {
			active: _('Recording history'), paused: _('History paused'), disabled: _('History off'),
			unavailable: _('Current connections only')
		};
		const up = sum(view.apps, 'upload_bytes'), down = sum(view.apps, 'download_bytes');
		const matched = view.apps.reduce((s, r) => r.state == 'matched' ? s + volume(r) : s, 0n);
		const items = [
			[_('Total traffic'), bytes(up + down)], [_('Upload'), bytes(up)], [_('Download'), bytes(down)],
			[_('Recognized traffic'), percent(matched, up + down)], [_('Current connections'), view.connections.length.toLocaleString()]
		];
		totals.replaceChildren(...items.map(([title, value]) => E('div', {}, [
			E('small', {}, text(title)), E('strong', {}, text(value))
		])));
		status.textContent = [
			recognitionStatus(meta),
			meta.library_loaded ? _('DPI library v%d, %d entries').format(meta.library_version, meta.catalog_apps) : '',
			history[meta.history_mode],
			meta.history_allocated ? _('History entries') + ' ' + meta.history_entries + ' / ' + meta.history_capacity : '',
			_('Last updated') + ' ' + new Date().toLocaleTimeString()
		].filter(Boolean).join(' · ');

		const notes = [];
		if (!meta.history_available)
			notes.push(_('This kernel has no history support. Only current connections are included.'));
		if (meta.history_allocated && Number(uci.get('natflow', 'dpi', 'history_capacity') || 4096) != meta.history_capacity)
			notes.push(_('The configured capacity takes effect after reboot. Existing records are retained.'));
		if (BigInt(meta.history_insert_failed || 0))
			notes.push(_('Some history entries could not be recorded. Totals may be incomplete.'));
		const included = view.apps.reduce((n, r) => n + Number(r.live.connections), 0);
		if (included < view.connections.length)
			notes.push(_('%d connections are shown only in details due to missing user, direction, classification or counters.').format(view.connections.length - included));
		notice.textContent = notes.join(' ');
		options(user, _('All users'), userOptions);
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
			const raw = await fs.exec_direct('/usr/sbin/natflow-dpi-usage', ['--raw'], 'json');
			if (!raw?.meta || !Array.isArray(raw.history) || !Array.isArray(raw.connections))
				throw new Error(_('Invalid traffic data'));
			data = indexSnapshot(raw, createUsageViews);
			showSnapshot();
			content.hidden = false;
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

	const headers = [_('User IP'), _('Application'), _('Protocol'), _('Source'), _('Destination'),
		_('Upload'), _('Download'), _('Timeout'), ''];
	const content = E('div', { 'hidden': '' }, [
		totals, notice,
		E('div', { 'class': 'nf-toolbar' }, [user, app, button(_('Clear filters'), reset)]),
		E('div', { 'class': 'nf-charts' }, [
			E('div', {}, [appTitle, apps]), E('div', {}, [userTitle, users])
		]),
		E('small', {}, text(_('Rankings combine history and current traffic. Select an application or user to filter the other ranking and current connections.'))),
		E('div', { 'class': 'nf-toolbar' }, [
			E('h3', {}, [text(_('Current connections') + ' · '), count]), proto, search, order
		]),
		E('div', { 'class': 'nf-scroll' }, [
			E('table', { 'class': 'table' }, [E('thead', {}, [E('tr', {}, headers.map(h => E('th', {}, text(h))))]), body])
		]),
		E('div', { 'class': 'nf-pages' }, [prev, range, next])
	]);
	const panel = E('div', { 'class': 'cbi-section nf-traffic' }, [
		E('div', { 'class': 'nf-toolbar' }, [E('h3', {}, text(_('Traffic overview'))), status, refresh]),
		error, content
	]);
	fetchData();
	return panel;
}

return view.extend({
	load() {
		return Promise.all([
			uci.load('natflow'),
			import(L.resource('natflow/dpi-usage.js') + '?v=' + encodeURIComponent(L.env.resource_version || ''))
		]);
	},

	async render([, usage]) {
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
			E('h2', {}, text(_('Application Recognition'))), settings, traffic(usage.createUsageViews)
		]);
	}
});
