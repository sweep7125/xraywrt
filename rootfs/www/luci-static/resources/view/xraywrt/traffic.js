'use strict';
'require view';
'require form';
'require ui';
'require rpc';
'require uci';
'require xraywrt.api as api';

const text = api.text;
// Upload order matches lists_install.
const LIST_KINDS = [ 'rules', 'src', 'direct_src' ];

const callLeases = rpc.declare({ object: 'luci-rpc', method: 'getDHCPLeases', expect: { '': {} } });

const LIST_HELP = _('One IP address or subnet per line, or a link to a list.');
// Targets listed in the hint before the rest hides behind a button.
const TARGETS_SHOWN = 6;

// The arrow shows the state to the eye only, not in the button's name.
const arrowLabel = (label, arrow) => [ label, E('span', { 'aria-hidden': 'true' }, text(' ' + arrow)) ];

return view.extend(api.guardView({
	lists: {},
	edited: {},

	load: function() {
		return Promise.all([
			api.readLarge('lists-json').then((lists) => {
				if (!LIST_KINDS.every((kind) => typeof lists?.[kind] === 'string'))
					throw new Error(_('Unexpected response from the router.'));
				return lists;
			}).catch((e) => ({ error: api.errorText(e) })),
			api.read('profile-json'),
			callLeases().catch(() => null),
			api.read('service-state-json').catch(() => ({}))
		]);
	},

	// Lists are files, not UCI: buffer edits and upload them on save.
	listOption: function(s, kind, title, description) {
		const o = s.option(form.TextValue, '_' + kind, title, description ?? LIST_HELP);
		o.rows = kind === 'rules' ? 6 : 3;
		o.monospace = true;
		o.readonly = !!this.listsError;
		o.cfgvalue = () => this.lists[kind];
		o.write = (sid, value) => {
			if (!this.listsError)
				this.edited[kind] = value;
		};
		// Hidden (provider list only): keep the list. Visible and empty: cleared.
		o.remove = (sid) => {
			if (!this.listsError && o.isActive(sid))
				this.edited[kind] = '';
		};
		return o;
	},

	// As on Home. The service stores the reason when a saved change cannot be used.
	showApplyWarning: function(state) {
		this.applyWarning.textContent = api.applyWarningText(state);
		this.applyWarning.hidden = !state.apply_warning;
	},

	render: function([ lists, profile, leases, state = {} ]) {
		if (api.readOnly())
			return api.deniedPage(_('Rules'));
		this.listsError = lists.error;
		this.lists = this.listsError ? { rules: '', src: '', direct_src: '' } : lists;
		this.edited = {};
		this.profile = profile || {};
		const modeKnown = ['core', 'fake-ip'].includes(this.profile.mode);
		const recognizesSites = /(?:^|,)(?:http|tls|quic)(?:,|$)/.test(this.profile.sniff || '');
		const ports = E('div'), warning = E('div');
		const updateGuidance = mode => {
			ports.replaceChildren(...(mode === 'fake-ip' ? [ E('p', text(_('Site rules with ports or a protocol apply to traffic Xray already sees. Use an IP or subnet to capture it.'))) ] : []));
			warning.replaceChildren();
			if (mode === 'core') {
				warning.appendChild(E('p', text(_('In this mode, traffic already follows the subscription rules. Lines with core or no target change little. Use direct for exceptions.'))));
				// The notice about skipped direct lines already says it.
				if (!recognizesSites && !(this.profile.site_tag_warnings || []).some(line => /\[E:(rules_direct_tags|direct_missing)\]/.test(line)))
					warning.appendChild(E('p', { class: 'alert-message warning' }, text(_('Rules like “example.com direct” do not work now: site recognition is not enabled in the configuration. If the configuration came from your subscription, contact your VPN provider. Rules for IP addresses and devices work. Site rules with ports or a protocol also need recognition.'))));
			}
		};
		updateGuidance(this.profile.mode);
		const description = _('Choose which sites and devices connect through your subscription’s server (VPN) and which connect directly. These rules apply to the current subscription.') + ' ' + _('Changes take effect after you save them with the button at the bottom of the page.');
		const note = api.lockedNote(this.profile, [ 'mode', 'rules' ]);
		const m = new form.Map('xraywrt', _('Rules'), note ? [ description, note ] : description);
		const s = m.section(form.NamedSection, 'settings', 'settings');

		const modeLocked = this.profile.locked?.includes('mode');
		// The mode the configuration gives. An overridden mode hides it unless it sets it.
		const own = this.profile.mode_source === 'user' ? this.profile.provider?.mode : this.profile.mode;
		let o;
		this.titles = api.LIST_TITLES();
		// VPN devices apply in fake-ip; direct devices apply in both modes.
		if (!this.profile.locked?.includes('rules') && (!modeLocked || own === 'fake-ip')) {
			o = this.devicesOption(s, 'src', '', leases);
			if (modeKnown && !modeLocked) {
				o.depends('mode', 'fake-ip');
				if (own === 'fake-ip') o.depends('mode', 'provider');
			}
		}

		this.devicesOption(s, 'direct_src', _('These devices connect directly. IPv6 blocking still applies.'), leases);

		this.rulesOption(s, ports, warning);

		// Last: a risky setting that rarely needs a change.
		if (!modeKnown && !modeLocked) {
			o = s.option(form.DummyValue, '_mode', _('Traffic mode'));
			o.cfgvalue = () => api.modeLabel(this.profile.mode) + ' ' + _('(could not read the configuration)');
		}
		else if (!modeLocked) {
			const meaning = mode => _('You usually do not need to change this. An unsuitable mode can break access to sites.') + ' ' + (
				mode === 'core' ? _('Xray handles all traffic except the exclusions below.')
				: mode === 'fake-ip' ? _('Xray handles fake IPs, selected addresses and devices. Requires FakeDNS and a regular DNS server.')
				: _('The subscription does not specify a traffic mode.'));
			const modeOption = api.providerScalar(this.profile, form.ListValue, 'mode', (Type) => {
				const mode = s.option(Type, 'mode', _('Traffic mode'), meaning(this.profile.mode));
				mode.value('core', api.modeLabel('core'));
				mode.value('fake-ip', api.modeLabel('fake-ip'));
				mode.default = this.profile.mode;
				return mode;
			}, _('From subscription: %s').format(api.modeLabel(own || 'core')));
			modeOption.onchange = (event, sid, value) => {
				const mode = value === 'provider' ? own || 'core' : value;
				updateGuidance(mode);
				modeOption.description = meaning(mode);
				event.target.closest('.cbi-value').querySelector('.cbi-value-description').textContent = modeOption.description;
			};
		}

		this.map = m;
		return m.render().then((node) => {
			// Right after the heading and description, like on the other pages.
			this.applyWarning = E('div', { role: 'status', class: 'alert-message warning', style: 'white-space: pre-line' });
			this.showApplyWarning(state);
			const notice = E('div', [ api.jobNotice(), this.applyWarning ]);
			const heading = node.querySelector?.('.cbi-map-descr') || node.querySelector?.('h2');
			if (heading?.after)
				heading.after(notice);
			return E('div', { class: 'mw-settings' }, [
				api.style(), heading?.after ? null : notice,
				this.listsError ? E('div', { class: 'alert-message error' }, text(
					_('Cannot load the lists: %s').format(this.listsError) + ' ' + _('Reload the page to try again.'))) : null,
				node
			].filter(Boolean));
		});
	},

	// Sites and IP addresses: one ordered list of sites and addresses, each with an optional target.
	rulesOption: function(s, ports, warning) {
		const o = this.listOption(s, 'rules', this.titles.rules, '');
		// Only fixed tag names, so shown also when the configuration is hidden.
		const siteTagNotes = (this.profile.site_tag_warnings || []).map(line => E('p', { class: 'alert-message warning' }, text(api.errorText(line))));
		if (this.profile.locked?.includes('rules')) {
			o.description = _('This subscription allows only direct rules and direct devices.') + ' ' + _('Example: %s').format('example.org direct');
			this.extendWidget(o, (node) => E('div', {}, [ ...siteTagNotes, node ]));
			return;
		}
		const hidden = this.profile.subscription?.hide_config;
		const targets = hidden ? [] : this.profile.targets || [];
		const reserved = hidden ? [] : this.profile.reserved || [];
		this.extendWidget(o, (node) => {
			const tags = E('p', text(targets.join(', ')));
			const where = [
				...(hidden ? [] : this.profile.sniff_skipped_targets || []).map(target => E('p', { class: 'alert-message warning' }, text(_('Rules for %s stay saved but some are not applied because Xray may replace their destination IP with a site name.').format(target)))),
				...siteTagNotes,
				...(targets.length && targets.length <= TARGETS_SHOWN ? [ E('strong', text(_('Servers and groups'))), tags ] : []),
				...(reserved.length ? [ E('p', text(_('The tags %s of the configuration cannot be used here: "direct" means straight to the internet and "core" means that the rules of the subscription decide.').format(reserved.join(', ')))) ] : []),
				warning
			];
			const format = E('div', { class: 'cbi-value-description' }, [
				E('p', text(_('One rule per line: a site, an IP address or subnet, or a link to a list of sites and addresses, optionally followed by a space and a target. If several lines match a site, the first one wins, but a line with core or without a target gives way to a later line with another target. Write a site as its name, not its IP address.'))),
				E('p', [ E('code', text('direct')), ' — ', _('straight to the internet'), '; ',
					E('code', text('core')), ' — ', _('the rules of your subscription decide'),
					'.' ].flat()),
				...(hidden ? [ E('p', text(_('Other targets are configuration tags. Ask your provider for them.'))) ] : []),

				E('ul', [
					[ 'google.com direct', _('Site and subdomains, direct') ],
					[ 'geosite:youtube', _('Site category, follow the subscription') ],
					...(hidden ? [] : [[ 'full:www.example.com my-server', _('Exact name, via a server or server group') ]]),
					[ '1.2.3.0/24 direct', _('IP address or subnet') ],
					[ 'https://example.com/list.txt direct', _('Link to a list of sites and addresses') ]
				].map(([ example, meaning ]) => E('li', [ E('code', text(example)), ' — ', meaning ]))),
				E('p', text(_('A list has one site or address per line, without ports, geosite: and ext:; the ports and protocol of the link apply to every line. Hosts files and ad-blocker lists are not read. For a big list of sites, use a rule database: geosite:.'))),
				E('p', text(_('Overlapping site rules can still apply after core. Avoid overlaps to let the subscription decide.'))),
				E('p', text(_('Add ;443;tcp for TCP port 443 or ;;udp for any UDP port. For sites with a port or protocol, use direct or a named target. In regexp:, semicolons are part of the pattern.'))),
				ports,
				E('p', text(_('Other site forms: keyword:video, regexp:^cdn[0-9]+\\.example\\.com$, ext:custom.dat:tag. Comments start with #. Saving is refused until every line is valid.')))
			]);
			return E('div', {}, [ node, E('div', { class: 'cbi-value-description' }, text([
					_('One rule per line. To open a site without the VPN, write its name, a space and the word direct, for example: example.com direct.'),
					// No list of names to point at when it is hidden or empty.
					...(targets.length ? [ _('To send a site through a particular server, use a name from “Servers and groups” instead of direct.') ] : []),
					_('Without a second word, the subscription rules decide.')
				].join(' '))),
				E('div', { class: 'mw-row' }, [
					...(targets.length > TARGETS_SHOWN ? [ api.toggle(arrowLabel(_('Servers and groups'), '▾'), arrowLabel(_('Servers and groups'), '▴'), tags) ] : []),
					api.toggle(arrowLabel(_('Rule examples and syntax'), '▾'), arrowLabel(_('Rule examples and syntax'), '▴'), format)
				]),
				...where
			]);
		});
		return o;
	},

	// A device list with the lease picker. The picker carries the description
	// itself, so its notes come after it and not above it. Both lists share
	// the MAC advice; `own` is what is specific to the list.
	devicesOption: function(s, kind, own, leases) {
		const description = (own ? own + ' ' : '') + _('Use a MAC address: it covers IPv4 and IPv6.');
		const o = this.listOption(s, kind, this.titles[kind], description);
		this.extendWidget(o, (node) => {
			const picker = this.listsError ? node : this.addLeasePicker(node, leases, description);
			o.description = picker === node ? description : '';
			return picker;
		});
		return o;
	},

	// LuCI re-renders the form after saving: extras are added inside the
	// option's widget so they survive that (with any theme).
	extendWidget: function(o, extra) {
		const render = o.renderWidget;
		o.renderWidget = function() {
			return extra(render.apply(this, arguments));
		};
	},

	// A MAC covers both address families. DHCPv6 leases may have no MAC.
	addLeasePicker: function(node, leases, description) {
		const area = node.querySelector('textarea');
		if (!area || leases == null)
			return node;
		const address = (lease) => lease.ipaddr || [...(lease.ip6addrs || []), lease.ip6addr]
			.find((addr) => addr && (!addr.includes('/') || /\/128$/.test(addr)))?.replace(/\/128$/, '') || '';
		const all = (leases.dhcp_leases || []).concat(leases.dhcp6_leases || [])
			.filter((lease) => lease.macaddr || address(lease));
		const entries = () => area.value.split('\n').map((line) => line.split('#')[0].trim().toLowerCase()).filter(Boolean);
		const connected = new Set(all.flatMap((lease) => [ lease.macaddr?.toLowerCase(), lease.ipaddr ].filter(Boolean)));
		// Locally administered (randomized) Wi-Fi MAC. Marked statically: a
		// message that appears after adding would shift the layout.
		const isPrivate = (lease) => /^[0-9a-f][26ae]:/i.test(lease.macaddr || '');
		const missing = E('div', { class: 'cbi-value-description', 'aria-live': 'polite' });
		const updateMissing = () => {
			const absent = [...new Set(entries())].filter((entry) =>
				(/^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(entry) || /^\d+\.\d+\.\d+\.\d+$/.test(entry)) && !connected.has(entry));
			missing.textContent = absent.length ? _('Not connected now: %s').format(absent.join(', ')) : '';
		};
		// input: a note that first appears on change (blur) moves Save between mouse down and mouse up.
		area.addEventListener('input', updateMissing);
		// change: the picker adds lines from code.
		area.addEventListener('change', updateMissing);
		updateMissing();

		// No visible labels: the first option says what the picker does.
		const select = E('select', { class: 'cbi-input-select', 'aria-label': _('Add a device') }, [
			E('option', { value: '' }, text(_('Add a device…')))
		].concat(all.map((lease, index) => E('option', { value: String(index) },
			text((isPrivate(lease) ? _('%s (%s, private MAC)') : '%s (%s)')
				.format(lease.hostname || _('unknown'), address(lease) || lease.macaddr || ''))))));
		select.value = '';
		const addAs = E('select', { class: 'cbi-input-select', 'aria-label': _('Add as') }, [
			E('option', { value: 'mac' }, text(_('MAC address (recommended)'))),
			E('option', { value: 'ip' }, text(_('IP address')))
		]);
		addAs.value = 'mac';
		const feedback = E('div', { class: 'cbi-value-description', 'aria-live': 'polite' });
		select.addEventListener('change', () => {
			const lease = select.value === '' ? null : all[select.value];
			select.value = '';
			if (!lease)
				return;
			const byMac = addAs.value === 'mac' && !!lease.macaddr;
			const entry = byMac ? lease.macaddr.toLowerCase() : address(lease);
			feedback.textContent = entry ? '' : _('IP address unavailable.');
			if (!entry || entries().includes(entry.toLowerCase()))
				return;
			// Keep a hostname on one comment line, never as list syntax.
			const hostname = (lease.hostname || '').replace(/[\r\n]+/g, ' ');
			area.value = (area.value.replace(/\s*$/, '') + '\n' + entry + (hostname ? ' # ' + hostname : '')).replace(/^\n/, '') + '\n';
			if (addAs.value === 'mac' && !byMac)
				feedback.textContent = _('MAC address unavailable. Added the IP address instead.');
			area.dispatchEvent(new Event('change', { bubbles: true }));
		});
		const pickerRow = all.length
			? E('div', { class: 'mw-row mw-picker mw-device-picker' }, [ addAs, select ])
			: E('div', { class: 'cbi-value-description' }, text(_('No devices found in DHCP. Enter a MAC address, e.g. aa:bb:cc:dd:ee:ff.')));
		return E('div', {}, [ pickerRow, node, feedback,
			E('div', { class: 'cbi-value-description' }, text(description + (all.some(isPrivate) ? ' ' + _('Keep the device’s private MAC address fixed for this network, or the rule will stop working.') : ''))), missing ]);
	},

	// No Save & Apply / Reset under the access-denied notice.
	addFooter: function() {
		return api.readOnly() ? E([]) : view.prototype.addFooter.apply(this, arguments);
	},

	handleSave: null,

	// Lists first: a rejected list must not save or re-render the form.
	handleSaveApply: async function(ev, mode) {
		if (api.jobRunning)
			return api.notify(_('Another operation is running. Wait until it finishes.'));
		if (this.saving)
			return;
		this.saving = true;
		let listResult;
		try {
			this.edited = {};
			await this.map.parse();
			const edited = this.listsError ? [] : LIST_KINDS.filter((kind) =>
				kind in this.edited && this.edited[kind] !== this.lists[kind]);
			if (edited.length) {
				const paths = await Promise.all(LIST_KINDS.map((kind) => edited.includes(kind)
					? api.upload('xraywrt-policy-list', this.edited[kind]) : '-'));
				listResult = await api.job('apply-lists', ...paths);
				for (const kind of edited)
					this.lists[kind] = this.edited[kind];
			}
			try {
				await this.map.save(null, true);
			}
			catch (e) {
				if (edited.length)
					throw new Error(_('Lists were saved, but settings could not be saved: %s. Review the settings and try Save & Apply again.').format(api.errorText(e)));
				throw e;
			}
			const changes = await uci.changes();
			if (Object.keys(changes).some((config) => changes[config].length)) {
				// The reloaded page shows a stored warning itself.
				if (listResult?.skipped) api.keepResult({ skipped: listResult.skipped });
				return ui.changes.apply(mode == '0');
			}
			api.notifyResult(listResult, _('Changes applied.'));
			// The notice has the reason already.
			this.showApplyWarning(listResult?.warnings?.length ? {} : await api.read('service-state-json').catch(() => ({})));
		}
		catch (e) {
			api.notify(api.errorText(e), 'error');
		}
		finally {
			this.saving = false;
		}
	}
}, _('Rules')));
