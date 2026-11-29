'use strict';
'require form';
'require fs';
'require poll';
'require uci';
'require view';

function readStatus() {
	return L.resolveDefault(fs.exec_direct('/bin/cat', [ '/dev/natflow_ctl' ]), '').then(function(text) {
		return {
			forwarding: text.match(/^disabled=([01])$/m)?.[1],
			hardware: text.match(/^(?:#\s+)?hwnat=([01])$/m)?.[1],
			wed: text.match(/^(?:#\s+)?hwnat_wed_disabled=([01])$/m)?.[1]
		};
	});
}

function statusFields(status) {
	var forwarding = status.forwarding === '0';
	var hardware = forwarding && status.hardware === '1';
	return [
		[ _('Fast Forwarding'), status.forwarding == null ? _('Unavailable') : forwarding ? _('Enabled') : _('Disabled') ],
		[ _('Hardware Flow Offload'), status.hardware == null ? _('Unavailable') : hardware ? _('Enabled') : _('Disabled') ],
		[ _('WED Hardware Offload'), status.wed == null ? _('Unavailable') : hardware && status.wed === '0' ? _('Enabled') : _('Disabled') ]
	].map(function(row) {
		return E('tr', { 'class': 'tr' }, [ E('th', { 'class': 'th', 'scope': 'row' }, row[0]), E('td', { 'class': 'td' }, row[1]) ]);
	});
}

return view.extend({
	load: function() {
		return Promise.all([ uci.load('natflow'), readStatus() ]);
	},

	render: function(data) {
		var status = data[1];
		var table = E('tbody', {}, statusFields(status));
		var m = new form.Map('natflow', _('NATflow Forwarding'));
		var s = m.section(form.NamedSection, 'main', 'natflow', _('Forwarding Settings'));
		var o;

		o = s.option(form.Flag, 'enabled', _('Enable NATflow Fast Forwarding'));
		o.rmempty = false;

		if (status.hardware != null) {
			o = s.option(form.Flag, 'hwnat', _('Enable Hardware Flow Offload'));
			o.rmempty = false;
			o.retain = true;
			o.depends('enabled', '1');
		}

		if (status.wed != null) {
			o = s.option(form.Flag, 'hwnat_wed', _('Enable WED Hardware Offload'),
				_('A reboot may be required for the wireless driver to apply this setting.'));
			o.rmempty = false;
			o.retain = true;
			o.depends({ enabled: '1', hwnat: '1' });
		}

		poll.add(function() {
			return readStatus().then(function(current) {
				table.replaceChildren.apply(table, statusFields(current));
			});
		});

		return m.render().then(function(formNode) {
			return E('div', {}, [ E('h3', {}, _('Forwarding Status')), E('table', { 'class': 'table' }, table), formNode ]);
		});
	}
});
