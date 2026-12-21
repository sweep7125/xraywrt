'use strict';
'require view';
'require uci';
'require ui';
'require xraywrt.api as api';

const text = api.text;
const geodataNameError = () => _('The name must end with .dat and contain only letters, digits, dot, dash and underscore.');

// The browser's own file control is hidden: its button and "No file chosen" text are not ours to style or translate.
function fileInput(id, label) {
	const input = E('input', { id, type: 'file', hidden: '' });
	const name = E('span', { class: 'mw-file-name mw-muted', 'aria-live': 'polite' }, text(_('No file chosen')));
	const choose = E('button', { type: 'button', 'data-mw-job': '', class: 'cbi-button', 'aria-label': label + ': ' + _('Choose file'), disabled: api.jobRunning || null }, text(_('Choose file')));
	choose.addEventListener('click', () => input.click());
	input.addEventListener('change', () => { name.textContent = input.files?.[0]?.name || _('No file chosen'); });
	return { input, row: E('div', { class: 'mw-row' }, [ input, choose, name ]) };
}

// The provider's cron text as the selector's words; anything else is shown as written.
function cronLabel(cron) {
	const [ minute, hour, day, , week ] = (cron || '').split(/\s+/);
	return !cron ? null : !/^\d+$/.test(minute) || !/^\d+$/.test(hour) ? cron
		: day === '*/3' ? _('Every 3 days') : week === '*' && day === '*' ? _('Daily')
		: day === '*' && /^[0-7]$/.test(week) ? _('Weekly') : cron;
}

// afterApply runs once the change is applied, before the page reloads.
async function applyChanges(afterApply) {
	await uci.save();
	document.addEventListener('uci-applied', async () => {
		await afterApply?.();
		api.reloadWithNotice(_('Changes applied.'));
	}, { once: true });
	ui.changes.apply(true);
}

function schedule(key, current, provider, locked) {
	const lists = key === 'lists_interval';
	const choices = [];
	if (key !== 'package_update_interval') choices.push(['provider', _('From subscription: %s').format(provider || _('Never'))]);
	choices.push([lists ? '0' : 'never', _('Never')]);
	choices.push([lists ? '24' : 'daily', _('Daily')], [lists ? '72' : '3days', _('Every 3 days')], [lists ? '168' : 'weekly', _('Weekly')]);
	if (locked) return [];
	if (lists && !choices.some(([ value ]) => value === current)) choices.push([current, api.intervalLabel(current)]);
	const id = 'mw-' + key;
	const select = E('select', { id, class: 'cbi-input-select', disabled: api.readOnly() || null },
		choices.map(([ value, label ]) => E('option', { value, selected: value === current ? '' : null }, text(label))));
	select.value = current;
	select.addEventListener('change', () => api.busy(select, async () => {
		const value = select.value;
		select.value = current;
		if (lists) api.setProviderOverride('settings', key, value !== 'provider');
		if (!lists || value !== 'provider') uci.set('xraywrt', 'settings', key, value);
		await applyChanges();
	}));
	return [ E('div', { class: 'mw-row' }, [ E('label', { for: id }, text(_('Schedule'))), select ]) ];
}

// Shown only on beta, as the way back: beta is entered only with the install command.
// Only the next check reads the stable manifest: nothing is installed or downgraded here.
function channelSelect() {
	const id = 'mw-update_channel';
	const select = E('select', { id, class: 'cbi-input-select', disabled: api.readOnly() || null },
		[ [ 'stable', _('Stable') ], [ 'beta', _('Beta') ] ].map(([ value, label ]) =>
			E('option', { value, selected: value === 'beta' ? '' : null }, text(label))));
	select.value = 'beta';
	select.addEventListener('change', () => api.busy(select, async () => {
		select.value = 'beta';
		// Stable is the default: no option stored; beta_since is the updater's record of the beta term.
		uci.unset('xraywrt', 'settings', 'update_channel');
		uci.unset('xraywrt', 'settings', 'beta_since');
		// The shown check belongs to the old channel.
		await applyChanges(() => api.job('update-check').catch(() => {}));
	}));
	return [ E('div', { class: 'mw-row' }, [ E('label', { for: id }, text(_('Update channel'))), select ]),
		E('p', { class: 'cbi-value-description' }, text(_('After a stable release the router returns to stable updates by itself.'))) ];
}

// The subscription has one interval, its own: on or off. Without a valid one
// (a whole number of hours, 1..8760, as the backend accepts) nothing updates and there is nothing to switch.
function subscriptionSchedule(auto, interval, locked) {
	if (locked) return [];
	if (!(Number.isInteger(interval) && interval >= 1 && interval <= 8760))
		return [ E('div', { class: 'mw-row mw-muted' }, text(_('The subscription sets no update interval, so it is not updated automatically.'))) ];
	const id = 'mw-subscription_interval';
	const box = E('input', { id, type: 'checkbox', checked: auto ? '' : null, disabled: api.readOnly() || null });
	box.addEventListener('change', () => api.busy(box, async () => {
		const value = box.checked ? 'provider' : 'never';
		box.checked = auto;
		uci.set('xraywrt', 'settings', 'subscription_interval', value);
		await applyChanges();
	}));
	return [ E('div', { class: 'mw-row' }, [ box, E('label', { for: id }, text(_('Update automatically'))),
		E('span', { class: 'mw-muted' }, text(_('From subscription: %s').format(api.intervalLabel(interval)))) ]) ];
}

function refreshSection(title, selector, updated, op) {
	const button = E('button', { 'data-mw-job': '', class: 'cbi-button', disabled: api.jobRunning || null }, text(_('Update now')));
	button.addEventListener('click', () => api.busy(button, async () => {
		const result = await api.job(op);
		api.reloadResult(result, _('Update finished.'));
	}));
	return E('div', { class: 'cbi-section' }, [ E('h3', text(title)), ...selector,
		E('div', { class: 'mw-row' }, text(_('Last update') + ': ' + (updated ? api.formatDate(updated) : _('Not yet')))),
		...(api.readOnly() ? [] : [ E('div', { class: 'mw-row' }, [ button ]) ]) ]);
}

function packageSection(status) {
	const state = status.updates || {}, readOnly = api.readOnly();
	const line = E('p', { 'aria-live': 'polite' });
	const checked = E('p', { class: 'mw-muted' });
	const actions = E('div', { class: 'mw-row' });
	const check = E('button', { 'data-mw-job': '', class: 'cbi-button cbi-button-action', disabled: api.jobRunning || null }, text(_('Check for updates')));
	const update = E('button', { 'data-mw-job': '', class: 'cbi-button cbi-button-action', disabled: api.jobRunning || null }, text(_('Install update')));
	function show(result, time) {
		const changes = (result?.changes || '').trim();
		const message = api.updateResultText(result);
		line.setAttribute('class', result?.error ? 'alert-message warning' : '');
		line.textContent = message;
		checked.hidden = !time;
		checked.textContent = time ? _('Last checked: %s').format(api.formatDate(time)) : '';
		actions.replaceChildren(check, ...(changes && !result.updated ? [ update ] : []));
	}
	show(state.last_result, state.last_check);
	check.addEventListener('click', () => api.busy(check, async () => {
		try { show(await api.job('update-check'), Date.now() / 1000); }
		catch (e) { show({ error: e.message }, Date.now() / 1000); }
	}));
	update.addEventListener('click', () => api.busy(update, async () => {
		try { api.reloadResult(await api.job('update'), _('Update finished.')); }
		catch (e) { show({ error: e.message }, Date.now() / 1000); }
	}));
	return E('div', { class: 'cbi-section' }, [
		E('h3', text(_('XrayWRT %s · Xray %s').format(status.version || '—', status.core || '—'))),
		line, checked, ...(readOnly ? [] : [ actions ]),
		...schedule('package_update_interval', state.interval || 'never'),
		// The select shows the saved value until the applied change re-renders the page.
		...((state.interval || 'never') === 'never' ? [] : [ E('p', { class: 'cbi-value-description' }, text(_('Installs in the 04:00 hour, router time.'))) ]),
		...(state.channel === 'beta' ? channelSelect() : [])
	]);
}

function geodataLinks(saved) {
	const rows = [];
	const body = E('tbody', { class: 'tbody' });
	const labels = [ _('File name'), _('File URL'), _('Actions') ];
	const table = api.dataTable(labels, body);
	// Without rows the table would show only its header.
	const tableBox = E('div', {});
	const showTable = () => tableBox.replaceChildren(...(rows.length ? [ table ] : []));
	const addRow = (entry = '') => {
		const split = entry.indexOf('=');
		const name = E('input', { type: 'text', class: 'cbi-input-text', 'aria-label': _('File name'), value: split < 0 ? entry : entry.slice(0, split), placeholder: 'own.dat', spellcheck: 'false' });
		const url = E('input', { type: 'url', class: 'cbi-input-text', 'aria-label': _('File URL'), value: split < 0 ? '' : entry.slice(split + 1), placeholder: 'https://example.com/own.dat', spellcheck: 'false' });
		const remove = E('button', { type: 'button', class: 'cbi-button cbi-button-remove' }, text(_('Remove')));
		const node = E('tr', { class: 'tr' }, [name, url, remove].map((input, i) => E('td', { class: i === 2 ? 'td cbi-section-actions' : 'td', 'data-title': labels[i] }, [input])));
		const row = { name, url, node };
		remove.addEventListener('click', () => { rows.splice(rows.indexOf(row), 1); body.removeChild(node); showTable(); });
		rows.push(row);
		body.appendChild(node);
		showTable();
	};
	for (const entry of saved) addRow(entry);
	const add = E('button', { type: 'button', class: 'cbi-button' }, text(_('Add file')));
	add.addEventListener('click', () => addRow());
	const save = E('button', { type: 'button', 'data-mw-job': '', class: 'cbi-button cbi-button-apply', disabled: api.jobRunning || null }, text(_('Save links')));
	save.addEventListener('click', () => api.busy(save, async () => {
		const entries = rows.map(row => {
			const name = row.name.value, url = row.url.value;
			if (!api.GEODATA_NAME.test(name)) throw new Error(geodataNameError());
			if (!/^https:\/\/[^\s\x00-\x1f\x7f/?#]+[^\s\x00-\x1f\x7f]*$/.test(url)) throw new Error(_('Use an HTTPS URL without spaces.'));
			return name + '=' + url;
		});
		if (entries.length) uci.set('xraywrt', 'settings', 'geodata_asset', entries);
		else uci.unset('xraywrt', 'settings', 'geodata_asset');
		await uci.save();
		return ui.changes.apply(true);
	}));
	return E('div', {}, [
		E('h4', text(_('By link'))),
		E('p', { class: 'cbi-value-description' }, text(_('Use a unique .dat name. If the subscription has a file with the same name, the subscription\'s file wins.'))),
		tableBox,
		E('div', { class: 'mw-row' }, [ add ]),
		E('div', { class: 'mw-row' }, [ save ])
	]);
}

function geodataSection(status, locked) {
	const readOnly = api.readOnly();
	const files = status.geodata || [];
	const saved = readOnly || locked ? [] : [].concat(uci.get('xraywrt', 'settings', 'geodata_asset') || []);
	const labels = [ _('File'), _('Source'), _('Status'), _('Size'), _('Date') ];
	const table = files.length ? api.dataTable(labels, E('tbody', { class: 'tbody' }, files.map(f => E('tr', { class: 'tr' }, [
		f.file, f.asset ? _('linked file') : f.present ? _('uploaded') : '—', f.present ? _('Available') : _('Missing'),
		f.present ? api.formatBytes(f.size) : '—', f.present ? api.formatDate(f.mtime) : '—'
	].map((value, i) => E('td', { class: 'td', 'data-title': labels[i] }, text(value))))))) : E('p', { class: 'mw-muted' }, text(_('The configuration uses no rule database files.')));

	const refresh = E('button', { 'data-mw-job': '', class: 'cbi-button', disabled: api.jobRunning || null }, text(_('Update rule databases')));
	refresh.addEventListener('click', () => api.busy(refresh, async () => {
		api.reloadResult(await api.geodataUpdate({ force: true }), _('Rule databases updated.'));
	}));
	const name = E('input', { id: 'mw-geo-name', type: 'text', class: 'cbi-input-text', autocomplete: 'off', spellcheck: 'false', placeholder: 'geosite.dat' });
	const { input: file, row: fileRow } = fileInput('mw-geo-file', _('Rule database file'));
	const upload = E('button', { 'data-mw-job': '', class: 'cbi-button', disabled: api.jobRunning || null }, text(_('Upload')));
	upload.addEventListener('click', async () => {
		if (upload.disabled || api.jobRunning) return;
		const chosen = file.files?.[0], target = name.value.trim() || chosen?.name || '';
		const error = !chosen ? _('Choose the .dat file first.')
			: !api.GEODATA_NAME.test(target) ? geodataNameError()
			: chosen.size > api.CORE_ASSET_MAX_BYTES ? _('The file is larger than 64 MB.') : null;
		if (error) return api.notify(error, 'error');
		if (!await api.confirm(_('Upload a file'), _('Files used by your settings are checked before replacement unless another required file is still missing. Unused files cannot be checked now; they will be checked when settings start using them.'), _('Upload'))) return;
		return api.busy(upload, async () => {
			const path = await api.upload('xraywrt-geodata', chosen);
			api.reloadResult(await api.geodataUpdate({ file: path, name: target }), _('Rule databases updated.'));
		});
	});

	return E('div', { class: 'cbi-section' }, [
		E('h3', text(_('Rule databases'))),
		...schedule('geodata_interval', status.updates?.geodata_interval || 'provider', cronLabel(status.updates?.geodata_cron), locked),
		table,
		...(readOnly || !files.length ? [] : [ refresh ]),
		...(readOnly || locked ? [] : [
			// One block for both ways; open when links are already saved.
			api.toggle(_('Add my own rule database'), _('Hide my own rule databases'), E('div', { class: 'mw-page' }, [
				E('p', { class: 'cbi-value-description' }, text(_('For geosite or geoip .dat files not supplied by the subscription. Add it by link (it then updates by itself) or upload it once from this computer.'))),
				geodataLinks(saved),
				E('div', {}, [
					E('h4', text(_('From a file'))),
					// Standard rows: the field column keeps the theme's focus outline inside the card.
					E('div', { class: 'cbi-value' }, [
						E('label', { class: 'cbi-value-title', for: 'mw-geo-file' }, text(_('Rule database file'))),
						E('div', { class: 'cbi-value-field' }, [ fileRow ]) ]),
					E('div', { class: 'cbi-value' }, [
						E('label', { class: 'cbi-value-title', for: 'mw-geo-name' }, text(_('File name'))),
						E('div', { class: 'cbi-value-field' }, [ name,
							E('div', { class: 'cbi-value-description' }, text(_('Name: as the configuration refers to it, for example geosite.dat; empty: the file name.'))) ]) ]),
					upload
				])
			]), undefined, saved.length > 0)
		])
	]);
}

return view.extend(api.guardView({
	load: () => Promise.all([
		api.status(),
		api.readOnly() ? null : uci.load('xraywrt'),
		api.read('profile-json', '--compact'),
		// Updates are the recovery path: a failed read must not take the page down.
		api.read('subscription-json').catch(() => ({}))
	]),

	render: ([ status, , profile = {}, sub = {} ]) => {
		const state = status.updates || {}, locked = profile.locked || [];
		const lists = profile.provider?.lists_interval;
		const note = api.lockedNote(profile, [ 'lists_interval', 'geodata', ...(sub.url ? [ 'subscription_interval' ] : []) ]);
		return E('div', { class: 'mw-page' }, [
			api.style(), E('h2', text(_('Updates'))), ...(note ? [ note ] : []), api.jobNotice(),
			packageSection(status),
			...(sub.url ? [ refreshSection(_('Subscription'), subscriptionSchedule(sub.auto_update !== false, sub.header_interval,
				locked.includes('subscription_interval')), sub.last_update, 'update-subscription') ] : []),
			refreshSection(_('URL lists'), schedule('lists_interval', state.lists_override ? String(state.lists_interval) : 'provider',
				Number(lists) ? api.intervalLabel(lists) : null, locked.includes('lists_interval')), state.lists_updated, 'update-lists'),
			geodataSection(status, locked.includes('geodata'))
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
}, _('Updates')));
