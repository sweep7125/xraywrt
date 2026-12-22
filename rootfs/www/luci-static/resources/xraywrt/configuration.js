'use strict';
'require baseclass';
'require ui';
'require xraywrt.api as api';

const text = api.text;

const configNotice = action => action === 'unchanged' ? _('Configuration is unchanged.')
	: action === 'restarted' ? _('Configuration checked and applied; Xray restarted.')
	: action === 'hot_reloaded' ? _('Configuration checked and applied without restarting Xray.') : _('Configuration checked and saved.');
const CONFIG_MAX_BYTES = 8388608;
// One-line JSON is hard to edit. Pretty-print it unless that could change meaning:
// 16+ digit integers lose precision in JSON.parse. Anything else is shown as stored.
const prettyIfSafe = stored => {
	if (/[\r\n]|\d{16}/.test(stored))
		return stored;
	try {
		return JSON.stringify(JSON.parse(stored), null, 2);
	}
	catch (_) { return stored; }
};

const loadingState = box => {
	box.setAttribute('aria-busy', 'true');
	box.replaceChildren(E('p', { class: 'spinning' }, text(_('Loading…'))));
};
const readConfig = async cmd => {
	const reply = await api.readLarge(cmd);
	if (typeof reply?.content !== 'string')
		throw new Error(_('Unexpected response from the router.'));
	// runtime-config arrives pretty-printed with exact numbers; JSON.parse would damage them.
	return reply;
};

function codeArea(content, options) {
	const widget = new ui.Textarea(content, { monospace: true, wrap: false, rows: 24, ...options }).render();
	const area = widget.querySelector('textarea');
	area.classList.add('mw-code');
	area.setAttribute('spellcheck', 'false');
	return [ widget, area ];
}

function renderEditor(sub) {
	const readOnly = api.readOnly();
	// Xray's own answer to Validate; announced, kept until the text is edited.
	const checkResult = E('div', { 'aria-live': 'polite' });
	let edits = 0;
	// The config (up to 8 MiB) loads on the first opening of the editor.
	const editorBody = E('div', {});
	const editor = E('div', {}, [
		(sub.configured ?? !!sub.url) ? E('div', { class: 'alert-message warning' }, text(_('Subscription updates, including automatic ones, replace your edits.'))) : '',
		E('p', { class: 'mw-muted' }, text(_('Use Xray JSON with outbounds. For several profiles, use an array and choose by remarks on Home. XrayWRT adds router rules. Put router settings under xraywrt.'))),
		editorBody
	]);
	let configArea = null, original = null, loading = null;

	const onBeforeUnload = e => {
		if (configArea && configArea.value !== original) {
			e.preventDefault();
			e.returnValue = '';
		}
	};
	window.addEventListener('beforeunload', onBeforeUnload);
	const dropGuard = () => window.removeEventListener('beforeunload', onBeforeUnload);
	const uploadEdited = async () => {
		if (new Blob([configArea.value]).size > CONFIG_MAX_BYTES)
			throw new Error(_('The configuration is larger than 8 MiB.'));
		return api.upload('xraywrt-config', configArea.value);
	};
	const apply = api.jobButton(_('Save configuration'), 'cbi-button-apply', async () => {
		if (configArea.value === original)
			return api.notify(configNotice('unchanged'));
		const res = await api.job('save-config', await uploadEdited());
		dropGuard();
		api.reloadResult(res, configNotice(res.action));
	});
	// config-check tests the edited config; missing geodata may be installed.
	const validate = api.jobButton(_('Validate'), '', async () => {
		checkResult.replaceChildren(E('p', { class: 'spinning' }, text(_('Checking…'))));
		const checked = edits;
		let res;
		try {
			res = await api.configCheck(await uploadEdited());
			if (!res)
				throw new Error(_('The check gave no result. Try again.'));
		}
		catch (e) {
			checkResult.replaceChildren();
			throw e;
		}
		if (checked !== edits)
			return checkResult.replaceChildren(E('p', { class: 'mw-muted' }, text(_('The text was changed during the check. Press Validate again.'))));
		const output = api.coreError(res.output || '');
		checkResult.replaceChildren(res.ok
			? E('div', { class: 'alert-message success' }, text(_('The configuration is valid: Xray accepts it.')))
			: E('div', { class: 'alert-message error', role: 'alert' }, [
				E('p', text(api.errorText(res.error || _('The configuration is invalid.')))),
				...(output ? [ E('pre', { class: 'mw-log' }, text(output)) ] : [])
			]));
	});
	const restore = api.jobButton(_('Restore previous configuration'), 'cbi-button-reset', async () => {
		const res = await api.job('restore-config');
		dropGuard();
		api.reloadResult(res, configNotice(res.action));
	}, () => api.confirm(_('Restore previous configuration'), _('Restore the previous configuration?'), _('Restore previous configuration'), { danger: true }));
	const restoreNote = E('div', { class: 'cbi-value-description' },
		text(_('Automatic updates will replace the restored configuration again.')));
	// A locked interval updates even when the user chose Never.
	restoreNote.hidden = !(sub.effective_interval > 0);
	const openEditor = () => {
		if (configArea || loading)
			return;
		loadingState(editorBody);
		loading = readConfig('read-config').then(config => {
			const [ widget, area ] = codeArea(prettyIfSafe(config.content), { id: 'mw-config' });
			configArea = area;
			area.addEventListener('input', () => { edits++; checkResult.replaceChildren(); });
			// The textarea normalises CRLF; compare against what it holds, not the stored bytes.
			original = configArea.value;
			editorBody.replaceChildren(
				E('label', { class: 'cbi-value-title mw-label', for: 'widget.mw-config' }, text(_('config.json'))),
				widget,
				...(readOnly ? [] : [ E('p', { class: 'cbi-value-description' }, text(_('Use “Save configuration” to apply editor changes.'))),
					E('div', { class: 'mw-row' }, [ validate, apply, ...(sub.config_backup ? [ restore ] : []) ]), checkResult ]),
				...(sub.config_backup && !readOnly ? [ restoreNote ] : []));
		}).catch(e => {
			editorBody.replaceChildren(api.loadError(e, openEditor, _('Cannot load the configuration: %s')));
		}).finally(() => {
			editorBody.removeAttribute('aria-busy');
			loading = null;
		});
	};


	return E('div', { class: 'mw-page' }, [ api.style(), E('div', { class: 'cbi-section' }, [
		...(!readOnly ? [ E('h3', text(_('Xray configuration'))),
			api.toggle(_('Open editor'), _('Hide config editor'), editor, openEditor) ] : [])
	]) ]);
}

return baseclass.extend({
	load: () => api.read('subscription-json').catch(e => ({ error: e })),

	render: function(sub, section) {
		if (sub?.error) {
			return E('div', { class: 'mw-page' }, [
				api.style(),
				api.loadError(sub.error, () => location.reload(), _('Cannot load subscription settings: %s'))
			]);
		}
		if (sub?.hide_config && (section === 'editor' || section === 'runtime'))
			return E('p', { class: 'mw-muted' }, text(_('The provider has hidden the configuration.')));
		if (section === 'editor')
			return renderEditor(sub);
		if (section === 'runtime') {
			// Read-only: what Xray actually runs with, re-read on every opening.
			// The backend hides secrets (spec 15).
			const runtime = E('div', {});
			const openRuntime = () => {
				loadingState(runtime);
				readConfig('runtime-config').then(config => {
					const [ widget, area ] = codeArea(config.content, { id: 'mw-runtime', readonly: true });
					area.setAttribute('aria-label', _('Configuration passed to Xray'));
					runtime.replaceChildren(
						E('p', { class: 'mw-muted' }, text(_('Config passed to Xray, with router rules added. Secrets are masked with ***.'))),
						...(config.generated === true ? [ E('p', { class: 'mw-muted' }, text(_('XrayWRT is not running; this is what it would pass at start.'))) ] : []),
						widget);
				}).catch(e => {
					runtime.replaceChildren(api.loadError(e, openRuntime, _('Cannot load the configuration: %s')));
				}).finally(() => runtime.removeAttribute('aria-busy'));
			};

			return api.toggle(_('Running Xray configuration'), _('Hide running config'), runtime, openRuntime);
		}
		const readOnly = api.readOnly();
		// Saved subscriptions; without any, the page is the first-link form. The backend keeps an active
		// subscription exactly while the list is not empty, so sub.url is set only together with items.
		const items = Array.isArray(sub.subscriptions) ? sub.subscriptions : [];
		const update = api.jobButton(_('Update the subscription in use'), 'cbi-button-action important', async () => {
			const res = await api.job('update-subscription');
			api.reloadResult(res, api.actionNotice(res.action));
		});
		const labels = [ _('Name'), _('Status'), _('Data used'), _('Subscription expiry'), _('Updated') ];
		if (!readOnly) labels.push(_('Actions'));
		const subscriptionRow = item => {
			const data = item.meta || {};
			const [ traffic, expires ] = api.subscriptionTexts(data);
			const actions = [];
			if (!item.active)
				actions.push(api.jobButton(_('Use'), 'cbi-button-action', async () => {
					const res = await api.job('use-subscription', item.id);
					api.reloadResult(res, _('Subscription "%s" is now in use.').format(item.name));
				}));
			if (!item.active || items.length === 1)
				actions.push(api.jobButton(_('Delete'), 'cbi-button-remove', async () => {
					const res = await api.job('delete-subscription', item.id);
					api.reloadResult(res, _('Subscription deleted.'));
				}, () => api.confirm(_('Delete the subscription?'), (items.length === 1
					? _('“%s” is the only subscription. After you delete it, the VPN stops working and all traffic goes direct. The subscription settings, its configuration and rule databases are deleted too. To get the VPN back you will need a subscription link.')
					: _('"%s" is removed from the router with its saved configuration and rule databases.')).format(item.name), _('Delete'), { danger: true })));
			const values = [ item.name, item.active ? _('In use') : '', traffic, expires, item.updated ? api.formatDate(item.updated) : '—' ];
			const cells = values.map((value, i) => E('td', { class: 'td', 'data-title': value ? labels[i] : null }, text(value)));
			if (!readOnly)
				cells.push(E('td', { class: 'td cbi-section-actions', 'data-title': labels[5] }, actions.length ? [ E('div', { class: 'mw-row' }, actions) ] : []));
			return E('tr', { class: 'tr' }, cells);
		};
		const subscriptionTable = api.dataTable(labels, E('tbody', { class: 'tbody' }, items.map(subscriptionRow)));
		const linkRow = (id, form, ...note) => E('div', { class: 'cbi-value' }, [
			E('label', { class: 'cbi-value-title', for: id }, text(_('Subscription link'))),
			E('div', { class: 'cbi-value-field' }, [ form, ...note ])
		]);
		const add = async link => {
			if (!link)
				throw new Error(_('Enter the subscription link.'));
			const res = await api.job('add-subscription', link);
			api.reloadResult(res, res.action === 'exists' ? _('This subscription is already in the list.')
				: res.action === 'added' ? _('Subscription added. Press "Use" to switch to it.') : api.actionNotice(res.action));
		};
		const content = items.length ? [ subscriptionTable ] : [];
		if (!readOnly && items.length > 1)
			content.push(E('p', { class: 'cbi-value-description' }, text(_('To delete the subscription in use, switch to another one first.'))));
		if (!readOnly && items.length)
			content.push(E('div', { class: 'mw-row' }, [ update ]), linkRow('mw-add-url', api.linkForm('mw-add-url', _('Add'), 'cbi-button-add', add)));
		// The same job as Connect on Home (download, check, enable and start).
		else if (!readOnly)
			content.push(linkRow('mw-url', api.linkForm('mw-url', _('Connect'), 'cbi-button-save', link => api.connect(link)),
				E('div', { class: 'cbi-value-description' }, text(_('Paste the subscription link from your VPN provider. It starts with https://. vless:// links do not work: ask the provider for an Xray subscription in JSON format. The VPN turns on by itself. The link is not needed if you use your own configuration.')))));

		return E('div', { class: 'mw-page' }, [ api.style(), E('div', { class: 'cbi-section' }, content) ]);
	}
});
