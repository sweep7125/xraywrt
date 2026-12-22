'use strict';
'require view';
'require poll';
'require uci';
'require ui';
'require xraywrt.api as api';

function balancerState(balancer) {
	if (balancer.error === 'timeout')
		return _('Not checked: the time limit was reached.');
	if (balancer.error)
		return _('Cannot read server choice from Xray.');
	const selected = balancer.selected?.filter(tag => tag && tag !== balancer.fallback && balancer.targets.includes(tag)).join(', ');
	return !balancer.override && selected ? _('Currently in use: %s').format(selected) : '';
}

function canChoose(b) {
	return b.targets?.length > 1 && b.settable !== false;
}

function balancerRow(b, index, rows) {
	const controls = [];
	let select;
	const apply = (control, target) => api.busy(control, async () => {
		try {
			await api.balancerSet(b.tag, target);
		}
		catch (e) {
			if (select)
				select.value = b.override || '';
			throw e;
		}
		api.reloadWithNotice(_('Server choice saved.'));
	});
	const id = 'mw-server-' + index;
	const children = [];
	if (canChoose(b)) {
		const state = balancerState(b);
		if (state)
			children.push(E('div', { class: 'cbi-value-description' }, text(state)));
		select = E('select', { id, class: 'cbi-input-select', disabled: api.readOnly() || null,
			'aria-describedby': 'server-choice-hint' }, [
			E('option', { value: '' }, text(_('Automatic'))),
			...b.targets.map(tag => E('option', { value: tag }, text(tag)))
		]);
		select.value = b.override || '';
		select.addEventListener('change', () => apply(select, select.value));
		controls.push(select);
	}
	if (b.stale)
		children.push(E('div', { class: 'cbi-value-description' }, text(_('Saved choice %s is not applied.').format(b.saved ?? '—'))));
	else if (!select && b.saved)
		children.push(E('div', { class: 'cbi-value-description' }, text(_('Currently in use: %s').format(b.saved))));
	if ((b.stale || (!select && b.saved)) && !api.readOnly()) {
		const reset = api.button(_('Reset'), 'cbi-button-remove', () => apply(reset, ''));
		reset.setAttribute('aria-label', _('Reset server choice for %s').format(b.tag));
		controls.push(reset);
	}
	if (controls.length)
		children.push(E('div', { class: 'mw-row mw-picker' }, controls));
	const title = rows.length > 1 || !select ? _('Group: %s').format(b.tag) : _('Server');
	return E('div', { class: 'cbi-value' }, [
		E(select ? 'label' : 'span', { class: 'cbi-value-title', for: select ? id : null }, text(title)),
		E('div', { class: 'cbi-value-field' }, children)
	]);
}

// Xray's API can take 10 s, so the list is read only when the block is opened.
function balancersSection(profile) {
	const content = E('div', {});
	const open = () => {
		content.replaceChildren(E('p', { class: 'spinning' }, text(_('Loading…'))));
		api.balancers().then(data => {
			const rows = (data.balancers || []).filter(b => canChoose(b) || b.stale || (b.saved && b.saved === b.override));
			for (const entry of data.stale || [])
				rows.push({ tag: entry.tag, saved: entry.target, stale: true });
			if (!rows.length)
				return (profile ? disclosure : section).remove();
			content.replaceChildren(E('div', { class: 'mw-balancers' }, [
				...rows.map(balancerRow),
				rows.some(canChoose) ? E('p', { class: 'cbi-value-description', id: 'server-choice-hint' }, text(_('Automatic: the subscription chooses the server. Pick one to always use it.'))) : ''
			]));
		}).catch(() => content.replaceChildren(E('div', { class: 'alert-message warning' }, text(_('Cannot read server choice from Xray.')))));
	};
	const disclosure = api.toggle(_('Choose server'), _('Hide server selection'), content, open);
	const section = E('section', { class: 'cbi-section mw-balancers-section' }, [ profile, disclosure ]);
	return section;
}


function pageLink(page, label) {
	return E('a', { href: L.url('admin/services/xraywrt/' + page) }, text(label));
}

function firstRunCard() {
	return E('div', { class: 'cbi-section' }, [
		E('h3', text(_('Connect a subscription'))),
		E('p', text(_('Paste the subscription link from your VPN provider. It starts with https://. vless:// links do not work: ask the provider for an Xray subscription in JSON format. The VPN turns on by itself.'))),
		E('label', { for: 'mw-sub-url' }, text(_('Subscription link'))),
		api.linkForm('mw-sub-url', _('Connect'), 'cbi-button-action important', link => api.connect(link))
	]);
}

// Updating the subscription helps only with a configuration error; other errors name their own step.
const CONFIG_ERROR = /\[E:(config_(rejected|invalid|json|share|web_page|yaml|outbounds|empty|large)|profile_invalid)[|\]]/;

function coreMissingCard() {
	const install = api.jobButton(_('Install Xray core'), 'cbi-button-action important', async () => {
		const res = await api.coreUpdate();
		api.reloadWithNotice(_('Xray core %s installed.').format(res.core || ''));
	});
	return E('div', { class: 'cbi-section' }, [
		E('h3', text(_('Xray core is not installed'))),
		E('p', text(_('XrayWRT needs the Xray core. Download it once from GitHub: about 17 MB on the router with the default core.'))),
		E('div', { class: 'mw-row' }, [ !api.readOnly() ? install : '' ]),
		api.toggle(_('Install manually'), _('Hide instructions'), E('div', [
			E('p', text(_('If the router cannot reach GitHub, copy xraywrt-core_*.apk from the xraywrt-core release to the router and install it over SSH. The service restarts by itself.'))),
			E('p', [ E('code', {}, text('apk add --allow-untrusted xraywrt-core_*.apk')) ])
		]))
	]);
}

// Where the traffic goes now: 'vpn', 'direct', 'blocked' or 'unknown'.
// The nft table alone rejects traffic while the core is down (fail-closed): that is blocked, not direct.
function trafficState(status) {
	if (status.pollError || typeof status.nft_active !== 'boolean')
		return 'unknown';
	if (!status.nft_active)
		return 'direct';
	return status.policy_active && status.running && status.state !== 'starting' ? 'vpn' : 'blocked';
}

// What the status box says: [ headline, what happens to the traffic and what to do, alert class ].
// working: the button pressed on this page that is still at work, 'restart' or 'stop'.
function describe(status, working) {
	const state = status.state || (status.running ? 'running' : 'stopped');
	const up = state === 'running' || state === 'degraded';
	const traffic = trafficState(status), blocked = traffic === 'blocked';
	const direct = _('All traffic goes without the VPN.');
	// Another operation disables Restart: no advice to press it.
	const advice = api.jobRunning ? _('Wait until the operation finishes, or press Stop: the internet will work without the VPN.')
		: _('Press Restart. If that does not help, press Stop: the internet will work without the VPN.');
	const stopped = blocked ? _('VPN traffic is blocked.') + ' ' + advice : direct;
	// The first row that applies wins.
	return [
		[ traffic === 'unknown', _('The current state is unknown'),
			status.pollError || _('Reload the page. If sites do not open, press Stop: the internet will work without the VPN.'), 'warning' ],
		[ working === 'stop', _('Stopping…'),
			blocked ? _('VPN traffic is blocked until XrayWRT stops. After that the internet will work without the VPN.') : '' ],
		[ working === 'restart', _('Restarting…'),
			_('VPN traffic may be blocked until the restart finishes. If you need the internet now, press Stop: it will work without the VPN.') ],
		[ blocked && !status.core_installed, _('The Xray core is not installed, so VPN traffic is blocked.'),
			_('Install the core, or press Stop: the internet will work without the VPN.'), 'warning' ],
		[ state === 'starting', _('Starting…'), blocked
			? _('VPN traffic is blocked until XrayWRT starts. If you need the internet now, press Stop: it will work without the VPN.')
			: _('Until XrayWRT starts, all traffic goes without the VPN.') ],
		[ up && blocked, _('XrayWRT is running, but VPN traffic is blocked.'), advice, 'warning' ],
		[ up && traffic === 'direct', _('XrayWRT is running, but all traffic goes without the VPN.'), api.jobRunning ? '' : _('Press Restart.'), 'warning' ],
		[ state === 'degraded', status.degraded_reason === 'observatory' ? _('The VPN server is not responding')
			: _('VPN is not responding: site addresses cannot be resolved (DNS)'),
			_('Some sites may not open. Update the subscription or choose another server. If that does not help, press Stop: the internet will work without the VPN.'), 'warning' ],
		[ up && status.dns_ok === false, _('XrayWRT is running, but sites may not open: DNS does not answer'), '', 'warning' ],
		[ up, _('XrayWRT is running'), status.subscription_configured ? _('Traffic goes through the VPN according to your rules.')
			: [ _('There is no subscription. Unless you set your own configuration on the Advanced page, traffic goes without the VPN.'), ' ',
				pageLink('subscription', _('Connect a subscription')) ] ],
		[ api.configValid(status.config_valid, status.config_error) === false, _('Xray did not accept the configuration.'), stopped, 'error' ],
		[ state === 'failed', _('XrayWRT stopped because of an error.'), stopped, 'error' ],
		[ blocked, _('XrayWRT is not running'), stopped, 'warning' ],
		[ true, _('Stopped'), status.subscription_configured || !status.core_installed ? direct
			: direct + ' ' + _('There is no subscription. If you start XrayWRT now, the VPN will not work: all traffic goes direct, unless you have set your own configuration.') ]
	].find(([ applies ]) => applies).slice(1);
}

// The reason of a failure and the next step.
function errorDetails(status) {
	const error = status.last_error || status.config_error || '';
	const fixConfig = CONFIG_ERROR.test(error) || (status.config_valid === false && !/\[E:/.test(error));
	return [
		error ? E('div', { class: 'mw-muted' }, text(_('Details: %s').format(api.errorText(api.coreError(error))))) : '',
		fixConfig ? E('div', text(_('What to do: update the subscription, correct your rules on the Rules page or fix the configuration.'))) : ''
	];
}

function statusSection(status) {
	let working = '';
	const canStop = () => working === 'stop' || status.running || [ 'failed', 'starting' ].includes(status.state) || trafficState(status) !== 'direct';

	const refresh = async () => {
		try {
			update({ ...await api.read('service-state-json'), pollError: '' });
		}
		catch (e) {
			update({ pollError: api.errorText(e) });
		}
	};
	const serviceJob = async (action, notice) => {
		let error;
		try {
			const job = api.job('service', action);
			update();
			await job;
		}
		catch (e) {
			error = e;
		}
		// Stop was pressed meanwhile: only its result counts.
		if (working === 'stop')
			return;
		working = '';
		await refresh();
		if (error)
			throw error;
		// The job also ends well when the core refused to start.
		if (status.state !== 'failed')
			api.reloadWithNotice(notice);
	};
	const start = api.jobButton(_('Start'), status.subscription_configured ? 'cbi-button-action' : '', async () => {
		if (!status.enabled)
			await api.service('enable');
		await serviceJob('start', _('XrayWRT started.'));
	});
	const restart = api.jobButton(_('Restart'), '', () => {
		working = 'restart';
		return serviceJob('restart', _('XrayWRT restarted.'));
	});
	// Not a job: a slow download must not hold the internet.
	const stop = api.button(_('Stop'), 'cbi-button-reset', () => api.busy(stop, async () => {
		working = 'stop';
		update();
		try {
			await api.write('stop-now');
			// The traffic rules may outlive the core while a slow Restart finishes.
			for (let i = 0; i < 60; i++) {
				await refresh();
				if (!status.running && trafficState(status) === 'direct')
					return api.reloadWithNotice(status.enabled
						? _('XrayWRT stopped. All traffic bypasses the VPN. Starts again after a router reboot.')
						: _('XrayWRT stopped. All traffic bypasses the VPN.'));
				await new Promise(r => setTimeout(r, 2000));
			}
			throw new Error(_('XrayWRT did not stop. Try again.'));
		}
		catch (e) {
			working = '';
			update();
			throw e;
		}
	}));

	const headline = E('strong', { 'aria-live': 'polite' });
	const details = E('div', {});
	const statusBox = E('div', {}, [ headline, details ]);
	const applyWarning = E('div', { role: 'status', class: 'alert-message warning', style: 'white-space: pre-line' });
	const boot = E('div', { class: 'mw-muted' });
	const update = fresh => {
		status = Object.assign({}, status, fresh);
		const [ label, explanation, alertClass ] = describe(status, working);
		// Announced by screen readers: only when it changes.
		if (headline.textContent !== label)
			headline.textContent = label;
		details.replaceChildren(
			E('div', [].concat(explanation)),
			...(alertClass === 'error' ? errorDetails(status) : []),
			...(alertClass ? [ pageLink('help', _('Open Help')) ] : []));
		statusBox.setAttribute('class', 'mw-status' + (alertClass ? ' alert-message ' + alertClass : ''));
		applyWarning.textContent = api.applyWarningText(status);
		applyWarning.hidden = !status.apply_warning;
		boot.textContent = status.enabled ? _('Starts on boot') : _('Does not start on boot');
		stop.hidden = !canStop();
		start.hidden = canStop() || !status.core_installed;
		restart.hidden = working === 'stop' || !canStop() || !status.core_installed;
	};
	update();
	// LuCI runs a new poll entry at once when it starts polling; status is that fresh already.
	const shownAt = Date.now();
	poll.add(async () => {
		if (!document.hidden && Date.now() - shownAt >= 5000)
			await refresh();
	}, 10);
	return { update, block: E('div', { class: 'cbi-section' }, [
		statusBox, applyWarning, boot,
		api.readOnly() ? '' : E('div', { class: 'mw-row' }, [ start, restart, stop ])
	]) };
}

const APP_OUTDATED = / \[E:app_outdated\|/;
// Shown on Home in its own notice, or only on Help.
const NOT_LISTED = / \[E:(?:app_outdated|dns_localhost)\|/;

// The provider wants a newer app: a notice that leads to the update, not a configuration problem.
function appOutdatedNotice(status) {
	const line = (status.warnings || []).find(w => APP_OUTDATED.test(w));
	return line ? E('div', { class: 'alert-message notice' }, [ pageLink('updates', api.errorText(line)) ]) : '';
}

function warningsSection(status) {
	const warnings = (status.warnings || []).filter(w => !NOT_LISTED.test(w));
	if (!warnings.length)
		return '';
	return E('div', { class: 'alert-message warning' }, [
		E('strong', text(_('Notes on the subscription settings'))),
		E('ul', { class: 'mw-warnings' }, warnings.map(line => E('li', text(api.errorText(line)))))
	]);
}

// The profile (element of a configuration array) is a UCI option of the active subscription: changing it
// is a normal Save & Apply, and the reload restarts Xray with the new profile.
function profileSection(status, profiles, sub) {
	if (status.profile?.pinned) {
		const selected = status.profile.selected ?? '';
		if (!status.has_balancers)
			return E('p', { class: 'mw-pinned-server' }, text(_('Server: %s (from subscription)').format(selected)));
		return E('div', { class: 'cbi-value' }, [
			E('div', { class: 'cbi-value-title' }, text(_('Connection option'))),
			E('div', { class: 'cbi-value-field mw-pinned-server' }, text(selected))
		]);
	}
	if (!Array.isArray(profiles) || profiles.length < 2)
		return '';
	// selected is the running profile with control bytes shown as spaces;
	// name is the original UCI choice, which may have been rejected.
	const running = status.profile?.selected;
	const shown = p => String(p).replace(/[\x00-\x1f\x7f]/g, ' ');
	const name = status.profile?.name;
	const current = profiles.includes(name) && (running == null || shown(name) === running) ? name :
		(profiles.find(p => shown(p) === running) || profiles[0]);
	const select = E('select', { id: 'mw-profile', class: 'cbi-input-select', disabled: api.readOnly() || api.jobRunning || null },
		profiles.map(name => E('option', { value: name, selected: name === current ? '' : null }, text(name))));
	select.value = current;
	select.addEventListener('change', async () => {
		const name = select.value;
		if (name === current)
			return;
		const title = status.has_balancers ? _('Change the connection option') : _('Change the server');
		if (!await api.confirm(title, _('Switching to "%s" restarts Xray and interrupts the connection for a few seconds.').format(name), _('Change'))) {
			select.value = current;
			return;
		}
		return api.busy(null, async () => {
			// Each subscription keeps its own choice; without one it stays in settings.
			uci.set('xraywrt', sub?.active || 'settings', 'profile', name);
			await uci.save();
			return ui.changes.apply(true);
		});
	});
	return E('div', { class: 'cbi-value' }, [
		E('label', { class: 'cbi-value-title', for: 'mw-profile' }, text(status.has_balancers ? _('Connection option') : _('Server'))),
		E('div', { class: 'cbi-value-field' }, [ E('div', { class: 'mw-row mw-picker' }, [ select ]) ])
	]);
}

// Provider text stays text; only http(s) runs become safe links.
function announce(value) {
	return String(value).split(/(https?:\/\/\S+)/i).map((part, i) =>
		(i % 2) ? (api.safeLink(part, part) || part) : part).filter((part) => part !== '');
}

// Expiry within 3 days or 90 % of the traffic used: the provider's limits
// are the usual reason a working router suddenly stops proxying.
function subscriptionWarnings(sub, error) {
	const now = Date.now() / 1000;
	const expire = Number(sub.expire);
	const total = Number(sub.total);
	const used = (Number(sub.upload) || 0) + (Number(sub.download) || 0);
	const expired = expire > 0 && expire < now, usedUp = total > 0 && used >= total;
	const limit = expired ? _('Subscription expired. Renew it with the service.')
		: expire > 0 && expire - now < 3 * 86400 ? _('Subscription expires on %s. Renew it with the service.').format(api.formatDate(expire))
		: usedUp ? _('The subscription traffic is used up.')
		: total > 0 && used >= total * 0.9 ? _('Over 90% of the subscription traffic is used.') : '';
	// An expired subscription or used-up traffic already says why a scheduled update fails.
	const failed = error && !expired && !usedUp ? _('The last subscription update failed: %s').format(api.errorText(error)) : '';
	return [ limit, failed ].filter(Boolean);
}

function subscriptionSection(sub, error) {
	const update = api.jobButton(_('Update subscription'), 'cbi-button-action', async () => {
		const res = await api.job('update-subscription');
		api.reloadResult(res, api.actionNotice(res.action));
	});
	const [ trafficText, expireText ] = api.subscriptionTexts(sub);
	const refill = Number(sub.refill_date);
	const refillText = Number(sub.total) > 0 && refill > Date.now() / 1000 ? _('Traffic resets on %s.').format(api.formatDate(refill)) : '';
	const autoUpdateText = sub.effective_interval > 0 ? api.intervalLabel(sub.effective_interval)
		: sub.auto_update !== false ? _('The subscription sets no update interval, so it is not updated automatically.') : _('Never');
	const rows = [
		[ _('Used', 'Subscription traffic'), refillText ? trafficText + ' · ' + refillText : trafficText ],
		[ _('Subscription expiry'), expireText ],
		[ _('Last update'), sub.last_update ? api.formatDate(sub.last_update) : _('Not yet') ],
		[ _('Auto-update'), autoUpdateText ]
	];
	const links = [ api.linkButton(sub.support_url, _('Support')), api.linkButton(sub.web_page_url, _('Website')) ].filter(Boolean);
	const warnings = subscriptionWarnings(sub, error);

	return E('div', { class: 'cbi-section' }, [
		E('h3', text(sub.profile_title || _('Subscription'))),
		warnings.length ? E('div', { class: 'alert-message warning' }, warnings.map(line => E('p', {}, text(line)))) : '',
		sub.announce ? E('p', { class: 'mw-announce' }, announce(sub.announce)) : '',
		api.infoGrid(rows),
		E('div', { class: 'mw-row mw-actions' }, (!api.readOnly() ? [ update ] : []).concat(links))
	]);
}

const text = api.text;

return view.extend(api.guardView({
	load: () => Promise.all([
		api.status(),
		api.read('subscription-json').catch(() => ({})),
		api.profiles().catch(() => []),
		// The profile select writes UCI; read-only accounts have no UCI access.
		api.readOnly() ? null : uci.load('xraywrt')
	]),

	render: ([ status, sub, profiles ]) => {
		const live = statusSection(status);
		const body = [ api.jobNotice(status.subscription_error, () => live.update()) ];
		// Without the core nothing else can work yet.
		if (!status.core_installed)
			return api.page(_('XrayWRT'), ...body, live.block, coreMissingCard());
		if (!status.subscription_configured && !status.running && !api.readOnly())
			body.push(firstRunCard());
		body.push(live.block);
		const result = status.updates?.last_result;
		if (result?.changes && !result.updated)
			body.push(E('div', { class: result.revoked ? 'alert-message warning' : 'alert-message notice' }, [
				...(result.revoked ? [ _('Installed version revoked.'), ' ' ] : []), pageLink('updates', _('XrayWRT update available'))
			]));
		body.push(appOutdatedNotice(status));
		body.push(warningsSection(status));
		if (status.overrides > 0)
			body.push(E('p', {}, [ pageLink('advanced', _('You changed settings that come from the subscription: %d. View').format(status.overrides)) ]));
		if (status.subscription_configured)
			body.push(subscriptionSection(sub, status.subscription_error));
		const profile = profileSection(status, profiles, sub);
		if (status.has_balancers)
			body.push(balancersSection(profile));
		else if (profile)
			body.push(E('div', { class: 'cbi-section' }, [ profile ]));
		return api.page(_('XrayWRT'), ...body);
	},

	...api.NO_FOOTER
}, _('XrayWRT')));
