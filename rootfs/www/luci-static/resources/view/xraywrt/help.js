'use strict';
'require view';
'require xraywrt.configuration as configuration';
'require xraywrt.api as api';

const text = api.text;

// Each check: passed? (null = unknown), label, hint shown when it fails.
function checks(st, diagnostics) {
	const state = st.state || (st.running ? 'running' : 'stopped');
	const up = state === 'running' || state === 'degraded';
	const configValid = api.configValid(st.config_valid, st.config_error);
	const serviceHint = state === 'failed'
		? _('Press Restart on Home. If it stops again, check the log below.') +
			(st.last_error ? '\n' + _('Last error: %s').format(api.errorText(st.last_error)) : '')
		: _('Press Start on Home.');
	const coreOk = !!st.core_installed;
	const list = [
		[ coreOk, coreOk ? _('Xray core installed') + (st.core ? ' (%s)'.format(st.core) : '') : _('Xray core is not installed'),
			_('Open the Home page and install the core.') ],
		(!coreOk || configValid == null)
			? [ null, _('The configuration will be checked at startup'), '' ]
			: [ configValid, configValid ? _('Xray accepted the configuration') : _('The configuration has errors'),
				// This error names its own remedy.
				/\[E:geodata_missing\|/.test(st.config_error) ? api.errorText(st.config_error) :
				_('If you use a subscription, update it. If you changed the rules, correct them on the Rules page. If you edited the configuration by hand, fix it on the Advanced page.') +
				(st.config_error ? '\n' + _('Xray says: %s').format(api.coreError(st.config_error)) : '') ],
		state === 'starting' ? [ null, _('Starting…'), '' ]
			// A missing core or a rejected config already explains why it is not running.
			: !up && (!coreOk || configValid === false) ? [ null, _('XrayWRT is not running'), '' ]
			: [ up, up ? _('Service is running') : _('XrayWRT is not running'), serviceHint ]
	];
	list.push(...api.networkChecks(st, diagnostics));
	return list;
}

function checklist(st, diagnostics) {
	const items = checks(st, diagnostics);
	const problems = items.filter(([ ok ]) => ok === false).length;
	const summary = problems === 0
		? E('p', [ E('strong', text(_('No problems found.'))) ])
		: E('div', { class: 'alert-message warning' },
			text(N_(problems, '%d problem found. Start with the first one.', '%d problems found. Start with the first one.').format(problems)));
	return E('div', [
		summary,
		E('div', { class: 'mw-check' }, items.map(([ ok, label, hint ]) => E('div', [
			E('span', { class: 'mw-mark', 'aria-hidden': 'true' }, text(ok == null ? '–' : ok ? '✓' : '✗')),
			E('span', { class: 'mw-sr' }, text(ok == null ? _('Unknown:') : ok ? _('OK:') : _('Problem:'))),
			E('strong', text(label)),
			(ok || ok == null || !hint) ? '' : E('div', { class: 'mw-muted', style: 'margin-left:1.6em; white-space:pre-wrap' }, text(hint))
		])))
	]);
}

const configTestValid = diagnostics => api.configValid(diagnostics?.config_test?.valid, (diagnostics?.config_test?.output || []).join('\n'));

// Spec 15: the last `xray run -test` result; the backend keeps Xray's
// output of a failed check.
function configTest(diagnostics) {
	const test = diagnostics?.config_test;
	if (configTestValid(diagnostics) == null)
		return E('p', { class: 'mw-muted' }, text(_('Xray checks the config at startup.')));
	if (test.valid)
		return E('p', text(_('Xray accepted the configuration')));
	return E('div', [
		E('p', text(_('Xray rejected the config:'))),
		E('pre', { class: 'mw-log' }, text((test.output || []).join('\n')))
	]);
}

async function downloadReport(loaded) {
	// Read again: router time and uptimes must be those of the download.
	const diagnostics = await api.read('diagnostics-json').catch(() => loaded.diagnostics);
	const data = { ...loaded, diagnostics };
	const { status: st, profile } = data;
	const unavailable = _('Not available');
	const section = (title, value) => '\n\n--- ' + title + ' ---\n' + (value ?? unavailable);
	const json = value => value == null ? null : JSON.stringify(value, null, 2);
	const read = (...args) => api.readLarge(...args).catch(() => null);
	const hidden = profile?.subscription?.hide_config;
	const runtime = hidden ? null : await read('report-config');
	const lists = await read('lists-json');
	const logs = await read('report-logs');
	const balancers = await read('balancers');
	const summary = api.reportText(data);
	// The summary above already prints some facts; each is printed once.
	const summarized = new Set(summary.split('\n'));
	const facts = api.reportFacts({ ...data, balancers }, api.reportDate).filter(([ label, value ]) => !summarized.has(label + ': ' + value)).map(([ label, value ]) => label + ': ' + value);
	const report = summary
		+ section(_('System information'), facts.join('\n'))
		+ section(_('Site and device rules'), json(lists))
		+ (hidden ? '' : section(_('Running configuration'), runtime?.content || null))
		+ section(_('Log (up to 1000 recent lines)'), logs?.available ? logs.lines?.join('\n') || _('No XrayWRT log lines yet.') : null)
		// Last: the raw data a developer needs; the subscription stays out (its links can be personal).
		+ section(_('Raw data (JSON)'), json({ status: st, profile, diagnostics: data.diagnostics }));
	const url = URL.createObjectURL(new Blob([report + '\n'], { type: 'text/plain;charset=utf-8' }));
	try {
		E('a', { href: url, download: 'xraywrt-report.txt' }).click();
	}
	finally {
		setTimeout(() => URL.revokeObjectURL(url), 30000);
	}
}

return view.extend(api.guardView({
	load: () => Promise.all([
		api.read('status-json'),
		api.read('profile-json', '--compact'),
		api.read('diagnostics-json').catch((e) => ({ unavailable: api.errorText(e) })),
		// Read-only users go through xraywrt-read, which masks the link itself and takes no flag.
		api.read('subscription-json', ...(api.readOnly() ? [] : [ '--mask' ])).catch(() => null)
	]),

	render: ([ st, profile, diagnostics, subscription ]) => {
		const data = { status: st, profile, diagnostics, subscription };
		const logBox = E('pre', { class: 'mw-log' }, text(_('Loading…')));
		const loadLog = () => api.readLarge('logs-json', '300')
			.then((res) => {
				logBox.textContent = res.available ? (res.lines.join('\n') || _('No XrayWRT log lines yet.')) : _('System log is not available.');
				logBox.scrollTop = logBox.scrollHeight;
			})
			.catch((e) => { logBox.textContent = _('Cannot read the log: %s').format(api.errorText(e)); });
		const refresh = api.button(_('Check again'), '', () => location.reload());
		const copy = api.button(_('Copy summary'), '', () => api.busy(copy, async () => {
			const report = api.reportText(data);
			if (navigator.clipboard)
				await navigator.clipboard.writeText(report);
			else {
				// LuCI is often served over HTTP, where the Clipboard API is unavailable.
				const area = E('textarea', { style: 'position:fixed;opacity:0', 'aria-hidden': 'true', tabindex: '-1', readonly: '' }, text(report));
				document.body.appendChild(area);
				try {
					area.select();
					if (!document.execCommand('copy'))
						throw new Error(_('Could not copy the report. Allow clipboard access and try again.'));
				}
				finally {
					area.remove();
					copy.focus?.();
				}
			}
			api.notify(_('Summary copied.'));
		}));
		const download = !api.readOnly() && api.button(_('Download detailed report'), '', () => api.busy(download, async () => {
			if (await api.confirm(_('Download detailed report'),
				_('Server keys and passwords in the configuration are masked. Server addresses, your rules, device addresses, log lines and Xray error messages are not masked. The file is saved on your device and is not sent anywhere. Give it to your VPN provider’s support if they ask for it. Do not post it publicly.'), _('Download')))
				await downloadReport(data);
		}));

		return api.page(_('Help'),
			api.jobNotice(),
			diagnostics?.unavailable != null ? E('div', { class: 'alert-message warning' }, [
				E('div', text(_('Cannot load diagnostics: %s').format(diagnostics.unavailable))),
				E('div', text(_('Reload the page to try again.'))) ]) : '',
			E('div', { class: 'cbi-section' }, [ checklist(st, diagnostics), E('div', { class: 'mw-row' }, [ refresh, copy, download || '', api.linkButton(subscription?.support_url, _('Support')) || '' ]) ]),
			(st.errors || []).length ? E('div', { class: 'alert-message warning' }, text(st.errors.map(api.errorText).join('; '))) : '',
			E('div', { class: 'cbi-section mw-page' }, [
				E('h3', text(_('Technical details'))),
				configTestValid(diagnostics) === false ? configTest(diagnostics) : '',
				api.toggle(_('System information'), _('Hide details'), E('div', [
					api.infoGrid(api.reportFacts(data)),
					...(st.warnings || []).filter(w => / \[E:dns_localhost\|/.test(w)).map(w => E('div', { class: 'cbi-value-description' }, text(api.errorText(w)))),
					st.observatory_signal ? '' : E('div', { class: 'cbi-value-description' }, text(_('The configuration has no server check, so XrayWRT notices a failed server only when DNS stops answering.'))),
					configTestValid(diagnostics) === false ? '' : configTest(diagnostics)
				])),
				configuration.render(profile?.subscription || {}, 'runtime'),
				api.toggle(_('System log'), _('Hide the log'), logBox, loadLog)
			])
		);
	},

	...api.NO_FOOTER
}, _('Help')));
