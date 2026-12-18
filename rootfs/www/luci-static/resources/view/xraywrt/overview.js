'use strict';
'require view';
'require poll';
'require uci';
'require ui';
'require xraywrt.api as api';

// Pin, reset and stale removal: one request at a time per row.
function balancerAction(tag, setBusy, restore) {
	let pending = false;
	return (control, target) => {
		if (api.readOnly() || pending)
			return;
		return api.busy(control, async () => {
			pending = true;
			setBusy(true);
			try {
				await api.balancerSet(tag, target);
				api.reloadWithNotice(_('Server choice saved.'));
			}
			catch (e) {
				restore?.();
				throw e;
			}
			finally {
				pending = false;
				setBusy(false);
			}
		});
	};
}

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
	const apply = balancerAction(b.tag, busy => controls.forEach(el => el.disabled = busy || api.readOnly()),
		() => { if (select) select.value = b.override || ''; });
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
		const reset = E('button', { class: 'cbi-button cbi-button-remove', type: 'button',
			'aria-label': _('Reset server choice for %s').format(b.tag) }, text(_('Reset')));
		reset.addEventListener('click', () => apply(reset, ''));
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
	let request = 0;
	const open = () => {
		const mine = ++request;
		content.replaceChildren(E('p', { class: 'spinning' }, text(_('Loading…'))));
		api.balancers().then(data => {
			const rows = (data.balancers || []).filter(b => canChoose(b) || b.stale || (b.saved && b.saved === b.override));
			for (const entry of data.stale || [])
				rows.push({ tag: entry.tag, saved: entry.target, stale: true });
			if (!rows.length) {
				if (mine === request) (profile ? disclosure : section).remove();
				return;
			}
			return E('div', { class: 'mw-balancers' }, [
				...rows.map(balancerRow),
				rows.some(canChoose) ? E('p', { class: 'cbi-value-description', id: 'server-choice-hint' }, text(_('Automatic: the subscription chooses the server. Pick one to always use it.'))) : ''
			]);
		}).catch(() => E('div', { class: 'alert-message warning' }, text(_('Cannot read server choice from Xray.'))))
			.then(node => { if (mine === request && node) content.replaceChildren(node); });
	};
	const disclosure = api.toggle(_('Choose server'), _('Hide server selection'), content, open);
	const section = E('section', { class: 'cbi-section mw-balancers-section' }, [ profile, disclosure ]);
	return section;
}


function pageLink(page, label) {
	return E('a', { href: L.url('admin/services/xraywrt/' + page) }, text(label));
}

function firstRunCard() {
	const url = E('input', {
		// type=text: some themes (openwrt-2020) style only text inputs.
		id: 'mw-sub-url', type: 'text', inputmode: 'url', autocomplete: 'off', spellcheck: 'false',
		class: 'cbi-input-text', style: 'flex: 1 1 16em; min-width: 0; width: auto',
		placeholder: 'https://provider.example/sub/…', 'aria-label': _('Subscription link')
	});
	const connect = E('button', { 'data-mw-job': '', type: 'button', disabled: api.jobRunning || null, class: 'cbi-button cbi-button-action important' }, text(_('Connect')));
	// A form makes Enter (and "Go" on a phone keyboard) connect.
	const form = E('form', { action: '', class: 'mw-row' }, [ url, !api.readOnly() ? connect : '' ]);
	form.addEventListener('submit', e => {
		e.preventDefault();
		if (!api.readOnly())
			connect.click();
	});

	connect.addEventListener('click', () => api.busy(connect, async () => {
		await api.connect(url.value.trim());
	}));

	return E('div', { class: 'cbi-section' }, [
		E('h3', text(_('Connect a subscription'))),
		E('p', text(_('Paste your subscription link. Settings are applied automatically.'))),
		E('label', { for: 'mw-sub-url' }, text(_('Subscription link'))),
		form
	]);
}

// Running on a configuration entered by hand: no big card, just a pointer.
function subscriptionHint() {
	return E('div', { class: 'cbi-section' }, [
		E('p', { class: 'mw-muted' }, [
			text(_('No subscription: XrayWRT uses the configuration entered on the Advanced page.'))[0], ' ',
			pageLink('subscription', _('Connect a subscription'))
		])
	]);
}

// Updating the subscription helps only with a configuration error; other errors name their own step.
const CONFIG_ERROR = /\[E:(config_(rejected|invalid|json|share|yaml|outbounds|empty|large)|profile_invalid)[|\]]/;

function coreMissingCard() {
	const install = E('button', { 'data-mw-job': '', disabled: api.jobRunning || null, class: 'cbi-button cbi-button-action important' }, text(_('Install Xray core')));

	install.addEventListener('click', () => api.busy(install, async () => {
		const res = await api.coreUpdate();
		api.reloadWithNotice(_('Xray core %s installed.').format(res.core || ''));
	}));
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

function statusSection(status) {
	// Stop works during any other operation: a slow download must not hold the internet.
	// "starting" also covers a supervisor still building the config, before Xray runs.
	const canStop = () => status.running || status.state === 'failed' || status.state === 'starting';
	const toggle = E('button', canStop() ? { class: 'cbi-button' } : { 'data-mw-job': '', disabled: api.jobRunning || null, class: 'cbi-button' },
		text(canStop() ? _('Stop') : _('Start')));
	const restart = E('button', { 'data-mw-job': '', disabled: api.jobRunning || null, class: 'cbi-button' }, text(_('Restart')));
	const noSubNote = E('div', { class: 'mw-muted' }, text(_('Without a subscription XrayWRT starts with the current configuration; by default all traffic goes direct.')));

	toggle.addEventListener('click', () => api.busy(toggle, async () => {
		// A status poll may replace `status` while the stop waits.
		const wasRunning = canStop();
		if (!wasRunning && !status.enabled)
			await api.service('enable');
		if (wasRunning) {
			let failed = api.jobRunning;
			// A job this page did not see (cron update) also holds the slot: fall back to the direct stop.
			if (!failed) try { await api.job('service', 'stop'); } catch (e) { failed = e; }
			if (failed) {
				await api.write('stop-now');
				let fresh = status;
				for (let i = 0; i < 30 && (fresh = await api.read('service-state-json')).running; i++)
					await new Promise(r => setTimeout(r, 1000));
				if (fresh.running)
					throw new Error(_('XrayWRT did not stop. Try again.'));
			}
		}
		else
			await api.job('service', 'start');
		const stopNotice = status.enabled
			? _('XrayWRT stopped. All traffic bypasses the VPN. Starts again after a router reboot.')
			: _('XrayWRT stopped. All traffic bypasses the VPN.');
		api.reloadWithNotice(wasRunning ? stopNotice : _('XrayWRT started.'));
	}));
	restart.addEventListener('click', () => api.busy(restart, async () => {
		await api.job('service', 'restart');
		api.reloadWithNotice(_('XrayWRT restarted.'));
	}));

	const headline = E('strong', { 'aria-live': 'polite' });
	const boot = E('span', { class: 'mw-muted' });
	const modeSpan = E('span', { class: 'mw-muted' });
	const details = E('div', { class: 'mw-muted' });
	const nextStep = E('div', {});
	const applyWarning = E('div', { role: 'status' });
	const statusBox = E('div', { class: 'mw-status' }, [
		headline,
		details,
		nextStep,
		applyWarning,
		modeSpan,
		boot
	]);
	const block = E('div', { class: 'cbi-section' }, [
		statusBox,
		api.readOnly() ? '' : E('div', { class: 'mw-row' }, [ restart, toggle ]),
		noSubNote
	]);
	const diagnosticsLink = () => [ pageLink('help', _('Open Help')) ];
	const fixHint = () => [ _('What to do: update the subscription or fix the configuration.'), ' ', ...diagnosticsLink() ];
	const update = fresh => {
		status = Object.assign({}, status, fresh);
		applyWarning.textContent = api.errorText(status.apply_warning || '');
		applyWarning.hidden = !status.apply_warning;
		applyWarning.setAttribute('class', status.apply_warning ? 'alert-message warning' : '');
		const state = status.state || (status.running ? 'running' : 'stopped');
		let label = _('Stopped');
		let alertClass = null;
		let detailText = '';
		let nextStepContent = null;

		if (state === 'starting') {
			label = _('Starting…');
		}
		else if (state === 'running') {
			if (status.dns_ok === false) {
				label = _('Running, but DNS does not answer — see Help');
				alertClass = 'warning';
				nextStepContent = diagnosticsLink();
			}
			else {
				label = _('XrayWRT is running');
			}
		}
		else if (state === 'degraded') {
			label = status.degraded_reason === 'observatory' ? _('The VPN server is not responding (provider check)') : _('VPN DNS is not responding');
			detailText = _('VPN traffic may be unavailable until the VPN recovers. Stop XrayWRT to go direct.');
			alertClass = 'warning';
			nextStepContent = diagnosticsLink();
		}
		else if (api.configValid(status.config_valid, status.config_error) === false) {
			// Fail-closed: a failed restart keeps interception, so traffic is blocked, not direct.
			label = status.policy_active
				? _('Xray did not accept the configuration. VPN traffic is blocked; press Stop to go direct.')
				: _('Stopped: Xray did not accept the configuration.');
			alertClass = 'error';
			// The headline already says Xray rejected it: keep only the core's reason.
			detailText = api.coreError(String(status.last_error || status.config_error || '').replace(/(?:^|\n)Xray rejected the configuration \[E:config_rejected\]$/, ''));
			nextStepContent = /\[E:/.test(detailText) && !CONFIG_ERROR.test(detailText) ? diagnosticsLink()
				: fixHint();
		}
		// The backend calls the error state "failed".
		else if (state === 'failed') {
			label = status.policy_active
				? _('Xray stopped because of an error. VPN traffic is blocked until it recovers; press Stop to go direct.')
				: status.last_error ? _('Stopped because of an error.') : _('Stopped');
			alertClass = 'error';
			detailText = status.last_error || '';
			nextStepContent = CONFIG_ERROR.test(detailText) ? fixHint() : diagnosticsLink();
		}

		if (headline.textContent !== label)
			headline.textContent = label;

		if (detailText) {
			details.textContent = state === 'degraded' ? detailText : _('Details: %s').format(api.errorText(detailText));
			details.hidden = false;
		}
		else {
			details.textContent = '';
			details.hidden = true;
		}

		if (nextStepContent) {
			nextStep.replaceChildren(...nextStepContent);
			nextStep.hidden = false;
		}
		else {
			nextStep.replaceChildren();
			nextStep.hidden = true;
		}

		statusBox.setAttribute('class', 'mw-status' + (alertClass ? ' alert-message ' + alertClass : ''));
		modeSpan.textContent = _('Mode: %s').format(api.modeLabel(status.mode));
		boot.textContent = status.enabled ? _('Starts on boot') : _('Does not start on boot');
		toggle.textContent = canStop() ? _('Stop') : _('Start');
		// Start becomes Stop: enable it. A running Stop keeps its busy state.
		if (canStop()) {
			if (toggle.hasAttribute('data-mw-job')) { toggle.removeAttribute('data-mw-job'); toggle.disabled = false; }
		}
		else toggle.setAttribute('data-mw-job', '');
		const noSub = !status.subscription_configured && !status.running;
		// After a failure Start does not mean direct traffic: the box above says what happens.
		noSubNote.hidden = api.readOnly() || !noSub || alertClass === 'error';
		restart.hidden = !canStop();
		toggle.setAttribute('class', 'cbi-button' + (canStop() ? ' cbi-button-reset' : (!status.subscription_configured ? '' : ' cbi-button-action')));
	};
	update(status);
	return { block, update };
}

function liveStatus(status) {
	const section = statusSection(status);
	let pollFailed = false;
	// LuCI runs a new poll entry at once when it starts polling; status is that fresh already.
	const shownAt = Date.now();
	poll.add(async () => {
		if (api.jobRunning || document.hidden || Date.now() - shownAt < 5000)
			return;
		try {
			const fresh = await api.read('service-state-json');
			pollFailed = false;
			if (api.jobRunning)
				return;
			section.update(fresh);
		}
		catch (e) {
			if (!pollFailed)
				api.notify(api.errorText(e), 'error');
			pollFailed = true;
		}
	}, 10);
	return section.block;
}

const APP_OUTDATED = / \[E:app_outdated\|/;

// The provider wants a newer app: a notice that leads to the update, not a configuration problem.
function appOutdatedNotice(status) {
	const line = (status.warnings || []).find(w => APP_OUTDATED.test(w));
	return line ? E('div', { class: 'alert-message notice' }, [ pageLink('updates', api.errorText(line)) ]) : '';
}

function warningsSection(status) {
	const warnings = (status.warnings || []).filter(w => !APP_OUTDATED.test(w));
	if (!warnings.length)
		return '';
	return E('div', { class: 'alert-message warning' }, [
		E('strong', text(_('Configuration warnings'))),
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
			E('div', { class: 'cbi-value-title' }, text(_('Subscription profile'))),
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
		const title = status.has_balancers ? _('Change subscription profile') : _('Change the server');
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
		E('label', { class: 'cbi-value-title', for: 'mw-profile' }, text(status.has_balancers ? _('Subscription profile') : _('Server'))),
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
	const update = E('button', { 'data-mw-job': '', disabled: api.jobRunning || null, class: 'cbi-button cbi-button-action' }, text(_('Update subscription')));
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

	update.addEventListener('click', () => api.busy(update, async () => {
		const res = await api.job('update-subscription');
		api.reloadResult(res, api.actionNotice(res.action));
	}));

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
		const body = [ api.style(), E('h2', text(_('XrayWRT'))), api.jobNotice(status.subscription_error) ];

		// Without the core nothing else can work yet: only the install card.
		if (!status.core_installed) {
			body.push(coreMissingCard());
			return E('div', { class: 'mw-page' }, body);
		}
		if (!status.subscription_configured)
			body.push(status.running ? subscriptionHint() : firstRunCard());
		body.push(liveStatus(status));
		const result = status.updates?.last_result;
		if (result?.changes && !result.updated)
			body.push(E('div', { class: result.revoked ? 'alert-message warning' : 'alert-message notice' }, [
				...(result.revoked ? [ _('Installed version revoked.'), ' ' ] : []), pageLink('updates', _('XrayWRT update available'))
			]));
		body.push(appOutdatedNotice(status));
		body.push(warningsSection(status));
		if (status.overrides > 0)
			body.push(E('p', {}, [ pageLink('advanced', _('Provider settings you changed: %d.').format(status.overrides)) ]));
		if (status.subscription_configured)
			body.push(subscriptionSection(sub, status.subscription_error));
		const profile = profileSection(status, profiles, sub);
		if (status.has_balancers)
			body.push(balancersSection(profile));
		else if (profile)
			body.push(E('div', { class: 'cbi-section' }, [ profile ]));
		return E('div', { class: 'mw-page' }, body.filter(Boolean));
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
}, _('XrayWRT')));
