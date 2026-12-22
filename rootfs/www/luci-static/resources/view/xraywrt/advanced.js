'use strict';
'require view';
'require form';
'require rpc';
'require xraywrt.configuration as configuration';
'require uci';
'require tools.widgets as widgets';
'require xraywrt.api as api';

// Provider overrides and router-specific UCI settings.
const text = api.text;

// Boot start is the init script's, not UCI: read by the standard LuCI call.
const callInitList = rpc.declare({ object: 'luci', method: 'getInitList', params: [ 'name' ], expect: { '': {} } });

return view.extend(api.guardView({
	load: () => Promise.all([
		api.read('profile-json', '--compact'),
		callInitList('xraywrt').catch(() => ({})),
		// providerScalar reads the overrides while render builds the form, before form.Map loads UCI.
		api.readOnly() ? null : uci.load('xraywrt')
	]),

	addFooter: () => E([]),

	render: function([ profile, init = {} ]) {
		if (api.readOnly())
			return api.deniedPage(_('Advanced'));
		this.profile = profile || {};
		const description = _('Settings marked ‘From subscription’ can be changed for the current subscription. Applying changes may restart Xray.');
		const note = api.lockedNote(this.profile, [ 'disable_quic', 'dns_hijack', 'core_log_level',
			...(this.profile.mode === 'fake-ip' ? [ 'block_client_ipv6', 'discord_voice' ] : []) ]);
		const m = new form.Map('xraywrt', _('Advanced'), note ? [ description, note ] : description);
		const s = m.section(form.NamedSection, 'settings', 'settings', _('Router'));

		let o;
		// Written by Save & Apply like the other options, but through the init script.
		// Unknown boot state (failed read): no checkbox, so a save cannot flip it.
		if (typeof init.xraywrt?.enabled === 'boolean') {
			let boot = init.xraywrt.enabled;
			o = s.option(form.Flag, '_boot', _('Start on boot'));
			o.rmempty = false;
			o.cfgvalue = () => boot ? '1' : '0';
			// LuCI writes a flag on every save: act only on a real change.
			o.write = (sid, value) => (value === '1') === boot ? null
				: (value === '1' ? api.service('enable') : api.service('disable')).then(() => {
					boot = value === '1';
					api.notify(_('The “Start on boot” setting is saved.'));
				});
		}

		o = s.option(widgets.DeviceSelect, 'source_network_interfaces', _('Device interfaces'), _('Devices on these networks go through XrayWRT. Usually br-lan. If you remove a network, its devices lose the VPN.'));
		o.multiple = true;
		o.noaliases = true;

		o = s.option(form.Flag, 'update_channel', _('Get beta versions'), _('Beta versions come out earlier than regular ones and may have bugs, including loss of internet access. After turning this on, open Updates and press “Check for updates”. If automatic installation is on, beta versions are installed automatically too. When the next stable version is released, the router returns to stable updates and this turns off. If you turn it off earlier, the installed version stays until a newer stable one is released.'));
		o.enabled = 'beta';
		// beta_since is the updater's record of one beta term: it ends with the term.
		o.remove = (sid) => [ 'update_channel', 'beta_since' ].forEach(name => uci.unset('xraywrt', sid, name));

		// A second NamedSection for settings would duplicate LuCI's section ID.
		s.option(form.DummyValue, '_connection').render = () => Promise.resolve(E('div', { class: 'mw-connection' }, [
			E('hr'), E('h3', text(_('Connection')))
		]));

		// Flags with a default must stay in UCI: form.Flag removes empty values.
		const flag = (name, title, description, defaultValue = '0') => api.providerScalar(this.profile, form.ListValue, name, (Type = form.Flag) => {
			const f = s.option(Type, name, title, description);
			if (Type === form.ListValue) {
				f.value('1', _('Enabled'));
				f.value('0', _('Disabled'));
			}
			f.default = defaultValue;
			f.rmempty = false;
			return f;
		});

		if (this.profile.mode === 'fake-ip') {
			flag('block_client_ipv6', _('Block external IPv6 from clients'), _('Keep external IPv6 of client devices from reaching the internet without the VPN.'), '1');
			flag('discord_voice', _('Discord calls via VPN'), _('In Fake-IP mode, routes detected Discord calls through the VPN. Requires conntrack accounting.'));
		}
		const quic = flag('disable_quic', _('Block QUIC for VPN traffic'), _('Best left on: QUIC often works worse through a VPN. Sites open without it, over a regular connection. Also applies to sites that Xray then sends directly.'), '1');
		const providerQuic = this.profile.provider?.disable_quic;
		const writeQuic = quic?.write;
		if (quic) quic.write = function(sid, value) {
			if (value !== 'provider' && value !== (providerQuic ?? this.default))
				return writeQuic.call(this, sid, value);
			uci.unset('xraywrt', sid, 'disable_quic');
			if (providerQuic != null)
				return writeQuic.call(this, sid, 'provider');
		};
		flag('dns_hijack', _('Hijack DNS'), _('Best left on: otherwise some sites may bypass the VPN. Send DNS queries over UDP port 53 to the router. TCP and encrypted DNS (DoH/DoT) are not redirected.'), '1');

		// Core
		const labels = { none: _('Off'), error: _('Errors'), warning: _('Warnings'), info: _('Information'), debug: _('Debug') };
		api.providerScalar(this.profile, form.ListValue, 'core_log_level', () => {
			const o = s.option(form.ListValue, 'core_log_level', _('Xray log level'));
			const levels = 'core_log_level' in (this.profile.provider || {})
				? [ 'debug', 'info', 'warning', 'error', 'none' ] : [ 'none', 'error', 'warning', 'info', 'debug' ];
			for (const level of levels)
				o.value(level, labels[level]);
			o.default = 'warning';
			o.rmempty = false;
			return o;
		}, this.profile.provider?.core_log_level ? null : // Without log.loglevel the core logs warnings.
			_('From subscription: %s').format(labels.warning));

		this.map = m;
		// The editor acts at once with its own button; the form above is saved by the LuCI footer.
		// The footer belongs under the form, not under the editor: build it here
		// and keep the loader's own call (addFooter below) empty.
		return m.render().then((node) => E('div', { class: 'mw-settings' }, [ api.style(), api.jobNotice(), node, view.prototype.addFooter.call(this), configuration.render(this.profile.subscription || {}, 'editor') ]));
	}
}, _('Advanced')));
