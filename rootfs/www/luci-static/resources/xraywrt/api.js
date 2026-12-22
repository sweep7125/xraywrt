'use strict';
'require baseclass';
'require fs';
'require ui';
'require uci';
'require request';
'require rpc';

// Single bridge between the views and /usr/bin/xraywrt. Read calls go through
// xraywrt-read so the LuCI read ACL can never run a mutating command.
const READ = '/usr/bin/xraywrt-read';
const WRITE = '/usr/bin/xraywrt';
const INIT = '/etc/init.d/xraywrt';
// The package build puts its version-release here; 'dev' turns the version check off.
const APP_VERSION = 'dev';

const CSS = `
#tabmenu > .tabs { max-width: 100%; }
.mw-page { display: flex; flex-direction: column; gap: 16px; }
.mw-toggle > [hidden], .mw-page [hidden], .mw-row[hidden] { display: none; }
.mw-page > h2 { margin-bottom: 0; }
.mw-page > .cbi-section { margin: 0; }
.mw-page > .cbi-section, .mw-settings .cbi-map > .cbi-section { padding-block: 16px; }
.modal:has(> .mw-row) { padding-block: 16px; }
.mw-page h3 { margin: 0 0 8px; overflow-wrap: anywhere; }
.mw-page > h3, .mw-toggle > :last-child, .mw-toggle p:last-child, .modal .mw-row { margin-bottom: 0; }
.mw-page .table { margin-bottom: 0; }
.mw-page .table .td { overflow-wrap: anywhere; }
.mw-page .table .td:empty { padding-block: 0; }
.mw-page .mw-label { display: block; width: auto; text-align: start; margin: 0 0 6px; padding: 0; }
.mw-page .table .td > .cbi-input-text { width: 100%; max-width: 100%; }
.mw-status { display: flex; flex-direction: column; align-items: flex-start; gap: 4px; margin: 0; }
.mw-row { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-top: 12px; }
.mw-row:first-child, .mw-grid .mw-row { margin-top: 0; }
.mw-row > .cbi-button { margin: 0; }
.mw-row > .mw-toggle, .mw-row > .mw-file-name { min-width: 0; overflow-wrap: anywhere; }
.mw-grid { display: grid; grid-template-columns: minmax(0, max-content) minmax(0, 1fr); gap: 8px 16px; align-items: center; }
.mw-grid > * { min-width: 0; overflow-wrap: anywhere; }
.mw-balancers .cbi-value { overflow-wrap: anywhere; }
.mw-pinned-server { text-align: start; margin: 8px 0; overflow-wrap: anywhere; }
.mw-page .cbi-value { display: block; }
.mw-page .cbi-value, .mw-settings .cbi-section-node > .cbi-value { margin: 0; padding-block: 8px; }
.mw-page .cbi-value > .cbi-value-title, .mw-page .cbi-value > .cbi-value-field { display: block; float: none; width: auto; text-align: start; margin: 0; padding: 0; }
.mw-page .cbi-value > .cbi-value-title { margin-bottom: 6px; }
.mw-page .cbi-value:first-child, .mw-settings .cbi-section-node > .cbi-value:first-child, .mw-settings .mw-connection + .cbi-value { padding-top: 0; }
.mw-page .cbi-value:last-child, .mw-settings .cbi-section-node > .cbi-value:last-child { padding-bottom: 0; }
.mw-page .cbi-value + .mw-toggle, .mw-page .cbi-value + .cbi-button { margin-top: 8px; }
.mw-page .cbi-value + .mw-row { margin-top: 4px; }
.mw-page .mw-row + .cbi-value { padding-top: 12px; }
.mw-grid + p, .mw-grid + .cbi-value-description { margin-top: 12px; }
.mw-settings .cbi-value > .cbi-value-title { text-align: start; }
.mw-settings .cbi-section > h3, .mw-connection { margin-bottom: 12px; }
.mw-connection { margin-top: 24px; }
.mw-connection hr { margin-block: 0 16px; }
.mw-warnings { padding-inline-start: 1.5em; }
.alert-message.error a { color: inherit; text-decoration: underline; }
.mw-check > div { padding: 4px 0; }
.mw-mark { display: inline-block; min-width: 1.6em; }
.mw-announce { white-space: pre-wrap; overflow-wrap: anywhere; }
.mw-announce + .mw-grid { margin-top: 12px; }
.mw-toggle > .mw-row + * { margin-top: 12px; }
.mw-row > .mw-toggle { display: contents; }
.mw-row > .mw-toggle > :not(.mw-row) { order: 2; flex-basis: 100%; margin-top: 4px; }
.cbi-section:not(.mw-page) > :not(.cbi-value) + .mw-toggle { margin-top: 12px; }
.mw-job:empty { position: absolute; }
.mw-settings > .mw-page { margin-top: 16px; }
.mw-settings .cbi-value-field select:not(.mw-picker > select) { width: auto; min-width: min-content; max-width: 100%; }
.mw-settings .cbi-value-description { overflow-wrap: anywhere; }
.cbi-value-field .cbi-value-description :not(code, pre, textarea, kbd) { font-family: inherit; }
.mw-device-picker { margin-bottom: 8px; }
.mw-picker > select { flex: 1 1 12em; min-width: 0; max-width: 100%; overflow: hidden; text-overflow: ellipsis; }
.mw-picker + .cbi-value-description { margin-top: 4px; }
.mw-code { width: 100%; min-height: 24em; }
.mw-log { max-height: 30em; overflow: auto; white-space: pre-wrap; }
.mw-sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap; }
@media (max-width: 600px) {
.mw-page .table .td.cbi-section-actions { text-align: start; }
.mw-page .table .td.cbi-section-actions:empty { display: none; }
.mw-settings .cbi-page-actions, .mw-settings + .cbi-page-actions { display: flex; flex-wrap: wrap; justify-content: flex-end; gap: 8px; }
.mw-settings .cbi-value { flex-direction: column; align-items: stretch; gap: 0; }
.mw-settings .cbi-value > .cbi-value-title, .mw-settings .cbi-value > .cbi-value-field { display: block; float: none; width: auto; margin: 0; padding: 0; }
.mw-settings .cbi-value > .cbi-value-title { margin-bottom: 6px; flex: none; }
.mw-grid { grid-template-columns: minmax(0, 1fr); gap: 4px 0; }
.mw-grid > .mw-muted:not(:first-child) { margin-top: 8px; }
.mw-actions { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); align-items: stretch; }
.mw-actions > .cbi-button-action { grid-column: 1 / -1; }
}
`;

const JOB_LABELS = {
	'connect': _('Connecting the subscription'),
	'add-subscription': _('Adding a subscription'),
	'use-subscription': _('Switching the subscription'),
	'delete-subscription': _('Deleting the subscription'),
	'update-check': _('Checking for updates'),
	update: _('App and core update'),
	'core-update': _('Xray core update'),
	'geodata-update': _('Rule database update'),
	'auto-update': _('Automatic update'),
	'update-subscription': _('Subscription update'),
	'update-lists': _('Remote list update'),
	'apply-lists': _('Applying lists and settings'),
	'save-config': _('Checking and applying the configuration'),
	'config-check': _('Checking the configuration'),
	'restore-config': _('Restoring the previous configuration'),
	'service': _('Starting, stopping or restarting XrayWRT')
};

const ACCESS_DENIED = _('Access denied. Log in to LuCI again, or ask for write access.');
const CORE_ASSET_MAX_BYTES = 67108864;
const GEODATA_NAME = /^[A-Za-z0-9_][A-Za-z0-9._-]*\.dat$/;

function jobLabel(op) {
	return JOB_LABELS[op] || op;
}

// Only Xray's own error lines: no version banner, temp paths shortened.
function coreError(raw) {
	const lines = String(raw ?? '').split('\n').filter(l => l.trim() && !/^(?:Xray|ferrum) \S+ \(|^A unified platform|^Xray rejected the configuration$|^\S+ \S+ \[(?:Info|Debug)\] /.test(l));
	// Warnings (deprecations) hide the reason, but a failure that printed only warnings keeps them.
	const reason = lines.filter(l => !/^\S+ \S+ \[Warning\] /.test(l));
	return (reason.length ? reason : lines).map(l => l.replace(/\/tmp\/[^\s"'<>]+/g, '…')).join('\n');
}

// The last config check failed before Xray or the generator judged the config
// (no core, download, memory, storage): report it as unknown, not as a bad config.
// These producers write one coded line; Xray's rejection text may echo provider strings, so only a trailing code counts.
function configValid(valid, error) {
	return valid === false && / \[E:(?:core_missing|config_test_oom|geodata_(?:download|path|size|ram|space))(?:\|[^\]]*)?\]$/.test(String(error ?? '').trim()) ? null : valid;
}

const LIST_TITLES = () => ({
	rules: _('Sites and IP addresses'),
	src: _('Devices via VPN'),
	direct_src: _('Devices always direct')
});

// Several codes may share one text.
const ERRORS = Object.fromEntries(Object.entries({
	apply_lists: _('Lists were saved, but some remote lists could not be fetched.'),
	apply_partial: _('Settings were accepted, but routing could not be applied. Restart XrayWRT to retry; review the system log if it fails again.'),
	apply_rejected: _('The changes are saved but not in use yet. First fix the cause, then press Restart on the Home page. If you restart earlier, VPN traffic will be blocked. Cause:'),
	apply_backup: _('The new configuration was accepted, but its backup could not be saved. Check free storage before making more changes.'),
	config_hidden: _('The provider has hidden the configuration.'),
	config_empty: _('The configuration is empty: nothing was changed.'),
	profile_invalid: _('The subscription contains invalid data and was not applied; the previous settings are kept.'),
	fake_ip_dns: _('Fake-IP mode requires both FakeDNS and a regular DNS server in the configuration.'),
	config_invalid: _('The configuration is invalid: %s'),
	discord_voice_accounting: _('Discord Voice inactive: enable conntrack accounting if needed (nf_conntrack_acct=1) and restart XrayWRT.'),
	config_json: _('The configuration is not valid JSON.'),
	config_large: _('The configuration is larger than 8 MiB.'),
	config_missing: _('Configuration file not found: %s'),
	config_no_previous: _('There is no previous configuration.'),
	config_outbounds: _('The configuration has no outbounds.'),
	config_start: _('The new configuration did not start, so the previous one was put back. The log on the Help page has the reason.'),
	config_rejected: _('Xray rejected the configuration.'),
	'config_share config_yaml': _('This is not an Xray configuration. Ask the service for an Xray JSON subscription link.'),
	config_test_oom: _('Not enough memory to check the configuration. Try again in a minute.'),
	config_web_page: _('This is an ordinary web page, not a configuration. Nothing was changed. Check the link: copy the subscription link from your service account again, or ask the service for an Xray JSON subscription link.'),
	update_schema: _('Unsupported manifest schema. Update manually.'),
	update_manifest: _('Could not retrieve and verify the update list. Try again later.'),
	app_failed_no_rollback: _('The app update failed and no rollback package was available.'),
	app_restore_failed: _('The app update failed and the previous app could not be restored.'),
	app_waits: _('XrayWRT was not updated, because your saved settings are not in use yet. Once they work, you can install the update.'),
	app_restored: _('The app update failed. The previous app was restored.'),
	'update_manual app_no_rollback': _('Update by hand: the router has no copy of the current version to go back to.'),
	core_binary: _('The downloaded core file does not run on this router. Nothing was changed.'),
	core_busy: _('The core is already being updated.'),
	core_check_space: _('Not enough free memory and flash to check the Xray core: %s MiB of memory or %s MiB of flash needed.'),
	core_check_ram: _('Not enough free memory to check the Xray core: %s MiB needed.'),
	core_outdated: _('Update the Xray core to %s or newer.'),
	app_outdated: _('The provider\'s configuration is made for XrayWRT %s or newer. Installed: %s.'),
	core_config: _('The new core does not accept your current configuration; the core was not updated. %s'),
	core_damaged: _('The downloaded core file is damaged. Try again.'),
	core_download: _('Could not download the Xray core. Check the router\'s internet connection, or install the core by hand: apk add --allow-untrusted xraywrt-core_*.apk. Details: %s'),
	core_flash: _('Not enough free flash for the Xray core: %s MiB needed, %s MiB free.'),
	core_start: _('The new core did not start.'),
	core_kept: _('The core was not updated; the current core is kept. Details: %s'),
	pkg_busy: _('Another installation is running on the router. Try again in a few minutes.'),
	core_waits: _('The core was not updated, because XrayWRT cannot safely restart with your saved settings now. Fix the settings or update the rule databases on the Updates page, then try again. Details: %s'),
	storage_full: _('The router\'s storage is full. Free some space and try again.'),
	core_missing: _('The Xray core is not installed. Install it on the Home page.'),
	core_no_backup: _('The core was updated without a backup copy of the previous one.'),
	core_arch: _('The core is not available for this router (%s).'),
	core_ram: _('Not enough free memory to download the Xray core: %s MiB needed, %s MiB available.'),
	core_restore_failed: _('The core update failed, and the previous core is gone. Install a core again on the Home page. Details: %s'),
	direct_missing: _('The configuration has no xwrt-direct outbound: direct rules are not applied, direct devices use the VPN for sites from the lists.'),
	direct_no_sniffing: _('Direct site rules are ignored: the configuration has no site recognition.'),
	dns_forwarders: _('dnsmasq forwards DNS to %s; some queries would bypass the VPN. Remove them: Network → DHCP and DNS → Forwards.'),
	dns_port_busy: _('Port 53 is used by %s; disable it, XrayWRT routes the router DNS itself.'),
	dns_localhost: _('Local DNS was replaced with %s.'),
	metrics_listen: _('Metrics were removed: subscriptions can listen only on loopback.'),
	'inbound_listen inbound_socket inbound_tun': _('Inbound %s of the subscription was removed: it is not allowed on the router.'),
	geodata_collision: _('Geodata file %s is already supplied by the subscription. Rename your file.'),
	geodata_download: _('Could not download the geodata file %s (%s). Check the router\'s internet connection or upload the file on the Updates page.'),
	geodata_changed: _('The settings changed during the download. No rule database was changed. Press “Update rule databases” again.'),
	geodata_duplicate: _('Geodata file %s is listed more than once; the duplicate was skipped.'),
	geodata_entry: _('A geodata link was skipped: use NAME.dat and an HTTPS URL without spaces.'),
	geodata_path: _('The geodata file name or path is unsafe. No files were replaced.'),
	geodata_ram: _('Not enough router memory to check the geodata files. No files were replaced.'),
	geodata_size: _('The geodata file is empty or too large. No files were replaced.'),
	geodata_space: _('Not enough router storage for the geodata update and backup. No files were replaced.'),
	geodata_unverified: _('These files are not used by the current settings, so they cannot be checked now. They will be checked when settings start using them.'),
	geodata_incomplete: _('%s saved. %s is still missing; upload it to finish.'),
	geodata_check: _('The router core rejected the geodata files with your settings. No files were replaced.'),
	geodata_write: _('The geodata update could not be saved. The previous files were kept.'),
	geodata_restart: _('The new geodata could not be applied. The previous files were restored.'),
	geodata_missing: _('The configuration needs %s, but the subscription does not supply it. Upload the file on the Updates page. If one of your lines in “Sites and IP addresses” uses this file, you can remove the line instead.'),
	list_invalid: _('"%s" has invalid lines: %s'),
	list_large: _('The "%s" list is larger than 1 MiB.'),
	lists_core_missing: _('Could not update %s of %s remote lists. The list from %s contains rules that only the Xray core can check, and the core is not installed. An earlier copy, if there is one, stays in use. Install the core on the Home page, then press Update now under URL lists on the Updates page.'),
	lists_download: _('Could not update %s of %s remote lists. The list from %s could not be downloaded. An earlier copy, if there is one, stays in use. Check the link and the router\'s internet connection, then press Update now under URL lists on the Updates page. (%s)'),
	lists_large: _('Could not update %s of %s remote lists: together they are larger than 8 MiB. Earlier copies, if there are any, stay in use. Remove some list links or use smaller lists.'),
	lists_regexp: _('Could not update %s of %s remote lists. The Xray core does not accept a rule in the list from %s, so the new file is not used. An earlier copy, if there is one, stays in use. Use another list or tell its author about the error.'),
	lists_storage: _('Could not update %s of %s remote lists. The list from %s could not be saved on the router. An earlier copy, if there is one, stays in use. Free some storage on the router, then press Update now under URL lists on the Updates page.'),
	lists_unread: _('Could not update %s of %s remote lists. The router could not process the list from %s; it may be short of memory. An earlier copy, if there is one, stays in use. Wait a minute, then press Update now under URL lists on the Updates page. If this repeats, restart the router.'),
	lists_refused: _('Could not update %s of %s remote lists. The file from %s has no valid entries (it may be an error page), so it is not used. An earlier copy, if there is one, stays in use. Check the link.'),
	'master_key_log log_outputs': _('The subscription wanted Xray to write logs or keys to its own files; this was removed.'),
	nft_policy: _('Failed to apply nftables policy: see %s. Restart XrayWRT; if it happens again, see the log on Help.'),
	not_running: _('Xray is not running'),
	operation_busy: _('Another operation is running: "%s". Wait until it finishes.'),
	operation_interrupted: _('The operation was interrupted (for example, by a router reboot). You can run it again.'),
	outbound_reverse: _('Outbound %s asked for a reverse tunnel into the router; it was removed.'),
	outbound_mark: _('Outbounds with their own mark: %s (the first is "%s"). XrayWRT replaced the mark with %s.'),
	rule_ignored: _('Line %s in “Sites and IP addresses” ("%s") is not valid and was ignored.'),
	rules_bad_entry: _('Line %s in “Sites and IP addresses” (%s) is not a site, an IP address, a subnet or a list link optionally followed by one target. Write a site as its bare name, for example example.com.'),
	rules_geodata: _('Line %s in “Sites and IP addresses” (%s) needs the rule database %s, which is not on the router. Upload this file on the Updates page and save again, or remove the line.'),
	rules_https: _('Line %s in “Sites and IP addresses” (%s): the link must start with https://.'),
	rules_direct_tags: _('Rules like “example.com direct” do not work now: the configuration does not support them. If the configuration came from your subscription, contact your VPN provider.'),
	rules_proxy_tags: _('Rules that send a site to a chosen server or group do not work now: the configuration does not support them. If the configuration came from your subscription, contact your VPN provider.'),
	rules_qualified_domain_core: _('Line %s in “Sites and IP addresses” (%s): for a site with ports or a protocol, add direct or a named target.'),
	rules_list_sites_core: _('Line %s in “Sites and IP addresses”: the sites of this list are skipped. For sites with ports or a protocol, add direct or a named target.'),
	rules_list_include: _('The list on line %s (%s) refers to other lists (include:). They are not read, so the list is incomplete.'),
	rules_limit: _('“Sites and IP addresses” has too many sites: the first %s work, the rest is ignored.'),
	rules_target_missing: _('These targets in “Sites and IP addresses” cannot be used, so their lines are skipped: %s. Use a server or group from the subscription, or direct.'),
	rules_sniff_override: _('Address rules with a named target and ports or a protocol were skipped because they conflict with site recognition. Specify a safe protocol or use direct or core.'),
	rules_too_large: _('The rule for "%s" in “Sites and IP addresses” contains more than %s addresses and was skipped. Use fewer or smaller lists.'),
	rules_too_many: _('“Sites and IP addresses” contains more than %s sites.'),
	rules_unknown_target: _('Line %s in “Sites and IP addresses” (%s): there is no target "%s". Use one of: %s.'),
	profile_missing: _('Server "%s" is not in the configuration; "%s" is used.'),
	provider_no_sniffing: _('The configuration has no site recognition: domain rules see only IP addresses.'),
	router_profile_missing: _('The subscription selects server "%s", but it is missing from the configuration.'),
	routing_apply: _('Xray started, but the routing rules could not be applied: %s'),
	runtime_busy: _('The router is busy with another task (process %s). Try again in a minute.'),
	'core_not_ready core_exited core_hung': _('Xray does not work now. XrayWRT keeps starting it again by itself; the VPN does not work until then. If this keeps happening, update the subscription or see the log on the Help page.'),
	service_start: _('XrayWRT could not start. See the log on the Help page.'),
	rules_locked: _('This subscription allows only direct rules and direct devices.'),
	geodata_locked: _('This subscription does not allow personal rule databases.'),
	setting_ignored: _('The subscription setting "%s" is unknown or invalid and was ignored.'),
	settings_invalid: _('XrayWRT settings are damaged. Save the Advanced page again or reinstall the package.'),
	subscription_access: _('The provider refused access (HTTP %s). The subscription may have expired or the link is wrong.'),
	subscription_repair: _('Cannot finish an interrupted subscription switch. Free some space on the router (delete a subscription you do not use) and try again.'),
	subscription_changed: _('The active subscription changed during the download. Nothing was changed; try again.'),
	subscription_exists: _('This link is already saved as another subscription.'),
	subscription_active: _('Switch to another subscription before deleting the active one.'),
	'subscription_no_servers subscription_empty': _('The provider returned no servers.'),
	subscription_device_limit: _('The device limit has been reached.'),
	subscription_hwid: _('The provider did not accept the device ID.'),
	// The provider's own words (stub server names): shown as they are.
	subscription_refused: _('%s'),
	subscription_protocol: _('This subscription has no server that XrayWRT can use: it does not support their protocol (%s). Servers: %s. Nothing was changed. Ask the service for a subscription for Xray with another protocol, for example VLESS.'),
	subscription_http: _('The provider server answered with an error (HTTP %s). Try again later.'),
	subscription_large: _('The subscription is too large.'),
	subscription_missing: _('This subscription is not saved on the router.'),
	subscription_network: _('The router cannot reach the subscription server. Check the internet connection and the link. (%s)'),
	subscription_not_found: _('Subscription not found (HTTP 404). Check the link in your service account.'),
	subscription_lists: _('The subscription is saved, but some remote lists could not be loaded. Until they load, some sites and addresses may take the wrong route.'),
	subscription_stale: _('The subscription was switched, but its update failed. The saved configuration is in use.'),
	subscription_url: _('The link must start with https://.'),
}).flatMap(([ codes, message ]) => codes.split(' ').map(code => [ code, message ])));

// FETCH_ERROR of fetch.sh in words.
function fetchError(code) {
	const status = /^http_(\d+)$/.exec(code);
	return status ? _('the server answered with error %s').format(status[1])
		: { network: _('no connection'), too_large: _('the file is too large'), invalid_url: _('the link does not lead to an https:// address') }[code] || code;
}

function codedErrorText(message) {
	const raw = String(message ?? '');
	// The stored warning follows, one message per line.
	const waits = /^.* \[E:app_waits\]\n[^]*/m.exec(raw);
	if (waits) return waits[0].split('\n').map(codedErrorText).join('\n');
	const match = / \[E:([a-z0-9_]+)((?:\|[^|\]]*)*)\]$/.exec(raw);
	if (!match) return raw.includes('No space left on device') ? ERRORS.storage_full : raw;
	const plain = raw.slice(0, match.index);
	if (!Object.prototype.hasOwnProperty.call(ERRORS, match[1])) return plain;
	// A reason with a code of its own: code_message turned its last ] into /.
	const args = match[2] ? match[2].slice(1).split('|').map(arg => / \[E:[a-z_]+\/$/.test(arg) ? codedErrorText(arg.slice(0, -1) + ']') : arg) : [];
	if (args.length !== (ERRORS[match[1]].match(/%s/g) || []).length) return plain;
	if (match[1] === 'operation_busy') args[0] = jobLabel(args[0]);
	if (['list_large', 'list_invalid'].includes(match[1])) args[0] = LIST_TITLES()[args[0]] || args[0];
	if (match[1] === 'list_invalid')
		args[1] = args[1].replace(/\((\d+) total\)$/, (suffix, n) => _('(%d in total)').format(n));
	if (['lists_download', 'subscription_network', 'geodata_download'].includes(match[1]))
		args.push(fetchError(args.pop()));
	const translated = ERRORS[match[1]].format(...args).trim();
	if (match[1] === 'config_rejected') {
		const details = coreError(plain.replace(/(?:^|\n)Xray rejected the configuration$/, ''));
		return translated + (details ? '\n' + details : '');
	}
	return translated;
}

function jobErrorText(op, message) {
	const mapped = codedErrorText(message);
	return ['save-config', 'restore-config', 'connect', 'add-subscription', 'use-subscription', 'update-subscription', 'delete-subscription', 'auto-update'].includes(op)
		&& / \[E:config_(rejected|test_oom)\]$/.test(String(message).trim())
		? mapped + '\n' + _('Nothing was changed, the previous configuration is still running.') : mapped;
}

function errorText(res) {
	const output = res?.stderr || res?.stdout;
	const message = String(output || res?.message || (typeof res === 'string' ? res : '')).replace(/^Error: /gm, '').trim();
	// Backend output is not a LuCI transport error, even if it mentions one.
	if (output || res?.name === 'CommandError' || res?.name === 'JobError')
		return codedErrorText(message) || _('The operation failed. Try again. If it fails again, see the log on the Help page.');
	if (res?.name === 'TimeoutError' || (res?.name === 'Error' && message === 'XHR request timed out'))
		return _('The router did not answer in time. The operation may still be running; check again in a minute.');
	if (res?.name === 'Error' && message === 'XHR request aborted by browser')
		return _('No connection to the router. If it is restarting, wait a minute and reload the page.');
	// An expired session reaches us as SessionError, or as rpc error -32002.
	if (res?.name === 'PermissionError' || res?.name === 'SessionError' || (res?.name === 'Error' && message === 'Access denied')
		|| (res?.name === 'RPCError' && /failed with (?:ubus code 6:|HTTP error 403:|error -32002:)/.test(message)))
		return ACCESS_DENIED;
	return codedErrorText(message) || _('The operation failed. Try again. If it fails again, see the log on the Help page.');
}

// On a full flash LuCI's commit leaves an empty settings file. Any other failure of the check must not block saving.
const uciSave = uci.save;
uci.save = async function(...args) {
	const res = await fs.exec(WRITE, [ 'space-check' ]).catch(() => null);
	if (/\[E:storage_full\]/.test(res?.stderr)) throw new Error(ERRORS.storage_full);
	return uciSave.apply(this, args);
};

async function run(bin, args) {
	let res;
	try {
		res = await fs.exec(bin, args);
	}
	catch (e) {
		throw new Error(errorText(e));
	}
	if (res.code !== 0)
		throw Object.assign(new Error(errorText(res)), { name: 'CommandError' });
	return res.stdout || '';
}

async function json(bin, args) {
	const out = await run(bin, args);
	try {
		return JSON.parse(out || '{}');
	}
	catch (e) {
		throw new Error(_('Unexpected response from the router: %s').format(out.slice(0, 200)));
	}
}

async function readLarge(cmd, ...args) {
	let reply;
	try {
		// Config exports with keys are for the write role only.
		reply = await fs.exec_direct(['read-config', 'report-config', 'report-logs'].includes(cmd) ? WRITE : READ, [ cmd, ...args ], 'json');
	}
	catch (e) {
		if (e.name === 'SyntaxError')
			throw new Error(_('Unexpected response from the router.'));
		throw e;
	}
	if (!reply || typeof reply !== 'object')
		throw new Error(_('Unexpected response from the router.'));
	return reply;
}

function randomSuffix() {
	return Array.from(crypto.getRandomValues(new Uint8Array(16)), byte => byte.toString(16).padStart(2, '0')).join('');
}

let waitingJobs = 0;
let jobButtonLocks = 0;
const jobButtons = new Map();

function runningAlert(label, hint) {
	return E('div', { class: 'alert-message notice', style: 'white-space: pre-line' }, [
		_('"%s" is running…').format(label), ' ',
		E('span', { class: 'mw-muted' }, text(hint || _('You can close the page — the operation continues on the router.')))
	]);
}

function setJobSlots(makeAlert) {
	for (const el of document.querySelectorAll?.('.mw-job') || [])
		el.replaceChildren(...(makeAlert ? [ makeAlert() ] : []));
}

// Shared by job(), busy() preparation, and jobs discovered at page load.
function lockJobButtons() {
	jobButtonLocks++;
	for (const button of document.querySelectorAll?.('[data-mw-job]') || []) {
		if (!jobButtons.has(button))
			jobButtons.set(button, button.disabled);
		button.disabled = true;
	}
}

function unlockJobButtons() {
	if (--jobButtonLocks > 0)
		return;
	for (const [ button, disabled ] of jobButtons)
		button.disabled = disabled;
	jobButtons.clear();
}

// Every poll forks the backend on the router: poll gently.
async function waitJob(api, id, op) {
	let failures = 0;
	for (;;) {
		await new Promise(resolve => setTimeout(resolve, 2000));
		let status;
		try {
			status = await api.read('job-status', id);
			failures = 0;
		}
		catch (e) {
			if (++failures < 5)
				continue;
			throw new Error(errorText(e) === ACCESS_DENIED ? ACCESS_DENIED
				: _('Lost connection to the router while waiting for the result.'));
		}
		if (status.state === 'ok')
			return status.result;
		if (status.state === 'error')
			throw Object.assign(new Error(jobErrorText(op, status.error)), { name: 'JobError' });
	}
}

// One coded message per line; two may read the same.
function applyWarningText(st) {
	return [ ...new Set((st.apply_warning || '').split('\n').filter(Boolean).map(errorText)) ].join('\n');
}

function networkChecks(st, diagnostics, redact = false) {
	const state = st.state || (st.running ? 'running' : 'stopped');
	const up = state === 'running' || state === 'degraded';
	const list = [];
	const kb = (value) => typeof value === 'number' && isFinite(value) ? value : null;
	const flash = kb(diagnostics?.flash_free_kb);
	const ram = kb(diagnostics?.ram_available_kb);
	if (st.subscription_insecure)
		list.push([ false, _('The subscription link uses plain http, so the subscription is not updated.'), '' ]);
	if (state === 'degraded')
		list.push(st.degraded_reason === 'observatory'
			? [ false, _('The VPN server is not responding'),
				_('Some sites may not open. Update the subscription or choose another server. If that does not help, press Stop: the internet will work without the VPN.') ]
			: [ false, _('Xray DNS does not answer. VPN traffic may be unavailable.'),
				_('Xray cannot resolve names: check that the VPN servers and DNS servers in the config are reachable.') ]);
	if (up) {
		// The reason can name private links and servers.
		if (st.apply_warning)
			list.push([ false, _('There is a problem with your settings or lists'), redact ? '' : applyWarningText(st) ]);
		if (state !== 'degraded') {
			const dnsOk = st.dns_ok == null ? null : st.dns_ok === true;
			list.push([ dnsOk, dnsOk === false ? _('Xray does not answer DNS queries') : _('Xray answers DNS queries'),
				_('Xray cannot resolve names: check that the VPN servers and DNS servers in the config are reachable.') ]);
		}
		const policyOk = !!st.policy_active;
		list.push([ policyOk, policyOk ? _('Traffic rules are active') : _('Traffic rules are not active: the VPN may not work'),
			_('Press Restart on Home. If that does not help, download the detailed report and contact support.') ]);
	}
	if ((st.custom_dns_servers || []).length)
		list.push([ false, redact ? _('The router has its own DNS servers set') : _('The router has its own DNS servers set: %s').format(st.custom_dns_servers.join(', ')),
			_('These servers answer next to Xray, so some sites may bypass the VPN. Remove them from Network → DHCP and DNS.') ]);
	const conflicts = diagnostics?.conflicts || [];
	if (conflicts.length)
		list.push([ false, redact ? _('Other VPN packages are installed') : _('Other VPN packages are installed: %s').format(conflicts.join(', ')),
			_('These packages also change DNS and the firewall. Use only one VPN package at a time.') ]);
	if (flash != null && flash < 5120)
		list.push([ false, _('Little free flash: %d MB').format(Math.floor(flash / 1024)),
			_('Free some space or the core update may fail.') ]);
	if (ram != null && ram < 20480)
		list.push([ false, _('Little free memory: %d MB').format(Math.floor(ram / 1024)),
			_('Xray may be stopped by the system when memory runs out. Stop other services or use a smaller configuration.') ]);
	return list;
}

// Seconds as the two largest units: "3 d 4 h", "2 h 5 min", "7 min", "40 s".
function formatDuration(seconds) {
	if (!Number.isInteger(seconds) || seconds < 0)
		return '';
	const d = Math.floor(seconds / 86400), h = Math.floor(seconds % 86400 / 3600), m = Math.floor(seconds % 3600 / 60);
	return d ? _('%d d %d h').format(d, h) : h ? _('%d h %d min').format(h, m) : m ? _('%d min').format(m) : _('%d s').format(seconds);
}

// The text of the last update check result, for the Updates page and the Help row.
function updateResultText(result, coreInstalled) {
	const component = name => name === 'app' ? _('App') : _('Xray core');
	const changes = (result?.changes || '').split(' ').filter(Boolean).map(name =>
		component(name) + ' ' + result['installed_' + name] + ' → ' + result[name]).join(', ');
	return !result ? _('Not checked yet.')
		// The stored result can be older than the loss of the core.
		: result.error ? !coreInstalled && /\[E:(core_kept|pkg_busy)\b/.test(result.error) ? ERRORS.core_missing : errorText(result.error)
		: [ result.revoked && !result.updated && _('Installed version revoked.'),
			result.skipped && _('Previously failed: %s').format(result.skipped.replace(/^(app|core)/, component)),
			result.no_rollback && !result.updated && _('The app will update without rollback.'),
			result.updated ? _('Updated: %s').format(changes) : changes ].filter(Boolean).join(' ') || _('Up to date.');
}

function linkHost(link) {
	try { return new URL(link).hostname; }
	catch (e) { return ''; }
}

// The summary and the facts print the same value, so the report prints it once.
const blockClientIpv6Text = st => !st.block_client_ipv6 ? _('no') : st.mode === 'fake-ip' ? _('in effect') : _('no effect in this mode');

const oneLine = v => typeof v === 'string' ? v.replace(/[\x00-\x1f\x7f]/g, ' ').trim().slice(0, 120) : '';

// Help's "System information" grid and the detailed report: [label, value] rows.
// subscription is `subscription-json --mask`; balancers come from `xraywrt balancers`
// and are read only for the report (the core API can take 10 s). date formats the timestamps.
function reportFacts({ status: st = {}, profile, diagnostics: d = {}, subscription: sub, balancers }, date = formatDate) {
	const yesNo = value => value ? _('yes') : _('no');
	const num = value => typeof value === 'number' && isFinite(value) ? value : null;
	const updates = st.updates || {}, result = updates.last_result;
	const rows = [
		[ _('OpenWrt'), oneLine(d.openwrt) ],
		[ _('Router model'), oneLine(d.router_model) ],
		[ _('Router uptime'), formatDuration(d.uptime_s) ],
		[ _('Router time'), oneLine(d.local_time) ],
		// Free flash/RAM floor so a warning never overstates what is left.
		[ _('Free memory'), num(d.ram_available_kb) != null ? _('%d MB').format(Math.floor(d.ram_available_kb / 1024)) : '' ],
		[ _('Free flash'), num(d.flash_free_kb) != null ? _('%d MB').format(Math.floor(d.flash_free_kb / 1024)) : '' ],
		[ _('Tracked connections'), num(d.conntrack?.count) != null && num(d.conntrack?.max) != null ? '%d / %d'.format(d.conntrack.count, d.conntrack.max) : '' ],
		[ _('Flow offloading'), { hardware: _('hardware'), software: _('software'), off: _('no') }[d.flow_offloading] ],
		[ _('XrayWRT version'), st.version ],
		[ _('Core version'), st.core ],
		[ _('Core package'), st.core_package ],
		// RSS is shown as the nearest MB.
		[ _('Xray memory'), num(d.xray_rss_kb) != null ? _('%d MB').format(Math.round(d.xray_rss_kb / 1024)) : '' ],
		[ _('Xray running for'), formatDuration(d.xray_uptime_s) ],
		[ _('XrayWRT temporary files (runtime config, downloads)'), num(d.tmp_xraywrt_kb) != null ? formatBytes(d.tmp_xraywrt_kb * 1024) : '' ],
		[ _('Traffic mode'), modeLabel(st.mode) ],
		[ _('DNS mode'), st.dns_mode ],
		[ _('WAN DNS servers'), Array.isArray(d.wan_dns) ? d.wan_dns.join(', ') || _('none') : '' ],
		[ _('IPv6 traffic through XrayWRT'), st.policy_active ? yesNo(st.ipv6_policy_active) : '' ],
		[ _('Block external IPv6 from clients'), blockClientIpv6Text(st) ],
		[ _('Provider settings'), Object.keys(profile?.provider || {}).join(', ') || _('no') ],
		[ _('Provider lists'), yesNo(profile?.provider_lists) ],
		[ _('Device interfaces'), (st.interfaces || []).join(', ') ],
		[ _('Routing table'), st.route?.table ? _('%s (priority %s)').format(st.route.table, st.route.priority) : _('not active') ],
		[ _('Starts on boot'), yesNo(st.enabled) ]
	];
	if (st.subscription_configured && sub) {
		const [ traffic, expires ] = subscriptionTexts(sub, date);
		rows.push(
			// The masked link is "scheme://host/…"; only the host is shown, an invalid link hides the row.
			[ _('Subscription service'), linkHost(sub.url) ],
			[ _('Last update'), sub.last_update ? date(sub.last_update) : _('Not yet') ],
			[ _('Auto-update'), sub.effective_interval > 0 ? intervalLabel(sub.effective_interval) : _('Never') ],
			[ _('Subscription expiry'), expires ],
			[ _('Used', 'Subscription traffic'), traffic ]);
	}
	rows.push(
		[ _('App and core updates'), { daily: _('Daily'), '3days': _('Every 3 days'), weekly: _('Weekly') }[updates.interval] || _('Never') ],
		[ _('Update channel'), updates.channel === 'beta' ? _('beta', 'Update channel') : '' ],
		[ _('Last check for updates'), updates.last_check ? date(updates.last_check) : _('Not checked yet.') ],
		[ _('Result of the last check'), result ? updateResultText(result, st.core_installed) : '' ]);
	if (balancers?.balancers?.length) {
		// A hidden config must not leak server names: counts only.
		if (profile?.subscription?.hide_config)
			rows.push([ _('Server groups'), _('%d (servers: %d)').format(balancers.balancers.length,
				balancers.balancers.reduce((sum, b) => sum + (b.targets || []).length, 0)) ]);
		else
			for (const b of balancers.balancers)
				rows.push([ _('Server group %s').format(b.tag), b.error ? _('Xray did not answer')
					: _('%s (servers in the group: %d)').format((b.selected || []).join(', ') || _('none'), (b.targets || []).length) ]);
	}
	return rows.filter(([ , value ]) => value != null && value !== '');
}

function reportText(data) {
	const st = data.status || {}, d = data.diagnostics || {};
	const version = v => typeof v === 'string' && /^v?[0-9]+(?:\.[0-9]+){1,4}(?:-[0-9]+)?(?:-r[0-9]+)?$/.test(v) ? v : '—';
	const state = st.state || (st.running ? 'running' : 'stopped');
	const states = { running: _('Running', 'Service state'), stopped: _('Not running', 'Service state'),
		failed: _('Stopped because of an error', 'Service state'), starting: _('Starting…'), degraded: _('Degraded') };
	const rows = [ _('Router model') + ': ' + (oneLine(d.router_model) || '—'),
		_('OpenWrt') + ': ' + (oneLine(d.openwrt) || '—'),
		_('Router uptime') + ': ' + (formatDuration(d.uptime_s) || '—'),
		_('XrayWRT version') + ': ' + version(st.version),
		_('Core version') + ': ' + version(st.core),
		_('Traffic mode') + ': ' + (['fake-ip', 'core'].includes(st.mode) ? modeLabel(st.mode) : '—'),
		_('Service') + ': ' + (states[state] || '—') ];
	if (formatDuration(d.xray_uptime_s))
		rows.push(_('Xray running for') + ': ' + formatDuration(d.xray_uptime_s));
	// The labels of Advanced; "Starts on boot" is among the facts.
	for (const [ key, label ] of [ [ 'dns_hijack', _('Hijack DNS') ], [ 'disable_quic', _('Block QUIC for VPN traffic') ], [ 'block_client_ipv6', _('Block external IPv6 from clients') ] ]) {
		const value = st.flags?.[key];
		if (typeof value === 'boolean')
			rows.push(label + ': ' + (key === 'block_client_ipv6' ? blockClientIpv6Text(st) : value ? _('yes') : _('no')));
	}
	const problems = [];
	const add = (label, hint) => problems.push('- ' + label + (hint ? '\n  ' + hint : ''));
	const hasCode = (message, code) => new RegExp(' \\[E:' + code + '(?:\\|[^\\]]*)?\\]$').test(String(message || '').trim());
	const settingsInvalid = (st.errors || []).some(error => hasCode(error, 'settings_invalid'));
	const dnsPortBusy = hasCode(d.dns_guard_error, 'dns_port_busy');
	if (settingsInvalid)
		add(_('XrayWRT settings are damaged.'), _('Save the Advanced page again or reinstall the package.'));
	if (dnsPortBusy)
		add(_('Port 53 is occupied.'), _('Disable the other DNS service.'));
	if (!st.core_installed)
		add(_('Xray core is not installed'), _('Open the Home page and install the core.'));
	else if (configValid(st.config_valid, st.config_error) === false)
		add(_('The configuration has errors'), _('If you use a subscription, update it. If you changed the rules, correct them on the Rules page. If you edited the configuration by hand, fix it on the Advanced page.'));
	else if ((state === 'stopped' || state === 'failed') && !settingsInvalid && !dnsPortBusy)
		add(_('XrayWRT is not running'), state === 'failed' ? _('Press Restart on Home.') : _('Press Start on Home.'));
	for (const [ ok, label, hint ] of networkChecks(st, d, true))
		if (ok === false) add(label, hint);
	// The lines Home shows about the subscription and the app version.
	if (st.subscription_error)
		add(_('The last subscription update failed: %s').format(errorText(st.subscription_error)));
	const appOutdated = (st.warnings || []).find(warning => hasCode(warning, 'app_outdated'));
	if (appOutdated)
		add(errorText(appOutdated));
	return rows.join('\n') + '\n\n' + (problems.length ? problems.join('\n') : _('No known problems found.'));
}

// Add or drop `name` in the list of options the user keeps (provider_override).
function setProviderOverride(sid, name, own) {
	const list = [].concat(uci.get('xraywrt', 'settings', 'provider_override') || []).filter((v) => v !== name);
	if (own)
		list.push(name);
	if (list.length)
		uci.set('xraywrt', sid, 'provider_override', list);
	else
		uci.unset('xraywrt', sid, 'provider_override');
}

// Locked provider settings are not shown; one line says why. Null when none of `names` is locked.
function lockedNote(profile, names) {
	return names.some(name => profile?.locked?.includes(name))
		? E('p', { class: 'cbi-value-description' }, text(_('Some settings are set by your provider and cannot be changed here.'))) : null;
}

function intervalLabel(value) {
	return { 0: _('Never'), 24: _('Daily'), 72: _('Every 3 days'), 168: _('Weekly') }[value] ?? _('Every %s h').format(value);
}

function modeLabel(mode) {
	return mode === 'core' ? _('Core')
		: mode === 'fake-ip' ? _('Fake-IP')
		: _('unknown');
}

// Provider links as theme buttons (some themes leave a.cbi-button unstyled).
function linkButton(url, label) {
	if (!/^https?:\/\//i.test(String(url || '')))
		return null;
	return button(label, '', () => window.open(String(url), '_blank', 'noopener,noreferrer'));
}

function infoGrid(rows) {
	return E('div', { class: 'mw-grid' }, rows.flatMap(([ k, v ]) => [ E('span', { class: 'mw-muted' }, text(k)), E('span', text(v)) ]));
}

function actionNotice(action) {
	return action === 'unchanged' ? _('Subscription is up to date.')
		: action === 'restarted' ? _('Subscription updated; XrayWRT restarted.')
		: action === 'hot_reloaded' ? _('Subscription updated without restarting Xray.') : _('Subscription updated.');
}

// Why the generator left out a line of “Sites and IP addresses” (skipped-rules in xray-config.uc).
function skipReason(code) {
	const direct = _('the current configuration does not support this kind of direct rule');
	return {
		direct_missing: direct,
		direct_no_sniffing: direct,
		rules_direct_tags: direct,
		rules_proxy_tags: _('the current configuration does not support sending sites to a chosen server or group'),
		rules_target_missing: _('the current configuration has no such server or group'),
		rules_list_sites_core: _('for sites of this list with ports or a protocol, add direct or a server name'),
		rule_ignored: _('this is not a valid rule'),
		rules_limit: _('there are too many sites in the rules: the first 10,000 sites work, the rest is ignored'),
		rules_too_large: _('this rule has too many addresses'),
		rules_sniff_override: _('the current configuration does not support a server together with ports or a protocol')
	}[code];
}

// The saved lines that are not in effect; the result holds only the first of them.
function skippedNotice(skipped) {
	const rows = skipped.rows || [], more = skipped.count - rows.length;
	return [
		_('Some lines in “Sites and IP addresses” do not work or work only in part (%d in total):').format(skipped.count),
		...rows.map(row => {
			const line = _('Line %s (%s)').format(row.line, row.text), reason = skipReason(row.code);
			return reason ? line + ': ' + reason + '.' : line;
		}),
		more > 0 ? _('More lines: %d.').format(more) : null,
		_('Correct these lines, or ask your subscription service about its configuration.')
	].filter(Boolean).join('\n');
}

function resultLevel(result) {
	return result?.apply_status === 'partial' || result?.warnings?.length || result?.skipped ? 'warning' : 'info';
}

function resultNotice(result, fallback) {
	if (result?.skipped)
		return [resultNotice({ ...result, skipped: null }, fallback), skippedNotice(result.skipped)].filter(Boolean).join('\n');
	if (result?.warnings?.length)
		return [result.apply_status === 'partial' ? null : fallback, ...result.warnings.map(errorText)].filter(Boolean).join(' ');
	if (result?.apply_status === 'partial')
		return ERRORS.apply_partial;
	if (result?.apply_status === 'saved' && result.action !== 'unchanged') {
		if (result.pending_reason === 'starting') return _('Settings saved. XrayWRT is still starting.');
		return result.pending_reason === 'degraded'
			? _('Settings saved. XrayWRT will apply them automatically when the VPN recovers.')
			: _('Settings saved. Start XrayWRT to apply them.');
	}
	return fallback;
}

// Values from providers are untrusted: they always become text nodes.
function text(value) {
	return [ String(value ?? '') ];
}

function formatBytes(value) {
	let n = Number(value);
	const units = [ _('B'), _('KB'), _('MB'), _('GB'), _('TB') ];
	let i = 0;

	if (!Number.isFinite(n) || n < 0)
		return '';
	while ((i ? Math.round(n * 10) / 10 : n) >= 1024 && i < units.length - 1) {
		n /= 1024;
		i++;
	}
	let lang;
	try {
		lang = typeof document !== 'undefined' ? document.documentElement?.lang : undefined;
	}
	catch (e) {}
	const formatted = i
		? (lang && /^ru\b/i.test(lang)
			? n.toFixed(1).replace('.', ',')
			: n.toLocaleString(lang || undefined, { minimumFractionDigits: 1, maximumFractionDigits: 1 }))
		: String(n);
	return '%s %s'.format(formatted, units[i]);
}

// Dates follow the LuCI language, not the browser's.
function formatDate(epoch) {
	const n = Number(epoch);
	if (!Number.isFinite(n) || n <= 0)
		return '';
	try {
		return new Date(n * 1000).toLocaleString(document.documentElement.lang || undefined, { dateStyle: 'medium', timeStyle: 'short' });
	}
	catch (e) {
		return new Date(n * 1000).toLocaleString();
	}
}

// Report dates: the log and "Router time" are in the router's zone, so the browser's zone is stated.
function reportDate(epoch) {
	const n = Number(epoch);
	if (!Number.isFinite(n) || n <= 0)
		return '';
	const offset = -new Date(n * 1000).getTimezoneOffset(), abs = Math.abs(offset);
	return new Date((n + offset * 60) * 1000).toISOString().slice(0, 16).replace('T', ' ')
		+ ' UTC' + (offset < 0 ? '-' : '+') + String(Math.floor(abs / 60)).padStart(2, '0') + ':' + String(abs % 60).padStart(2, '0');
}

// Traffic line for a subscription. Missing total means unlimited; missing
// usage means unknown.
function trafficSummary(sub) {
	const hasUsage = sub?.upload != null || sub?.download != null;
	const used = (Number(sub?.upload) || 0) + (Number(sub?.download) || 0);
	if (!(Number(sub?.total) > 0))
		return hasUsage ? _('%s · unlimited').format(formatBytes(used)) : _('Unlimited');
	return hasUsage ? '%s / %s'.format(formatBytes(used), formatBytes(sub.total)) : formatBytes(sub.total);
}

// [traffic, expiry] texts of a subscription; a dash when the provider sent none.
function subscriptionTexts(sub, date = formatDate) {
	return [
		sub?.upload != null || sub?.download != null || sub?.total != null ? trafficSummary(sub) : '—',
		sub?.expire != null ? (Number(sub.expire) === 0 ? _('No expiry') : date(sub.expire)) : '—'
	];
}

function safeLink(url, label) {
	return /^https?:\/\//i.test(String(url || ''))
		? E('a', { href: String(url), target: '_blank', rel: 'noopener noreferrer' }, text(label))
		: null;
}

// Show/hide a block with a theme button (no <details>: some themes hide
// its marker). onOpen runs on every opening by the button; startOpen skips it.
let toggleCount = 0;

function dataTable(labels, body) {
	return E('table', { class: 'table cbi-section-table' }, [
		E('thead', { class: 'thead' }, [ E('tr', { class: 'tr table-titles' },
			labels.map(label => E('th', { class: 'th', scope: 'col' }, text(label)))) ]), body
	]);
}

// A label is a string or an array of nodes.
function toggle(showLabel, hideLabel, content, onOpen, startOpen = false) {
	const id = 'mw-toggle-' + (++toggleCount);
	const button = E('button', { class: 'cbi-button', type: 'button', 'aria-expanded': String(startOpen), 'aria-controls': id }, [].concat(startOpen ? hideLabel : showLabel));
	content.setAttribute('id', id);
	content.hidden = !startOpen;
	button.addEventListener('click', () => {
		content.hidden = !content.hidden;
		button.replaceChildren(...[].concat(content.hidden ? showLabel : hideLabel));
		button.setAttribute('aria-expanded', content.hidden ? 'false' : 'true');
		if (!content.hidden && onOpen)
			onOpen();
	});
	return E('div', { class: 'mw-toggle' }, [ E('div', { class: 'mw-row' }, [ button ]), content ]);
}

function button(label, cls, onclick) {
	const node = E('button', { class: ('cbi-button ' + (cls || '')).trim(), type: 'button' }, text(label));
	node.addEventListener('click', onclick);
	return node;
}

function confirm(title, body, okLabel, { danger = false } = {}) {
	return new Promise(resolve => {
		let settled = false;
		const finish = value => {
			if (settled)
				return;
			settled = true;
			ui.hideModal();
			resolve(value);
		};
		ui.showModal(title, [
			E('p', text(body)),
			E('div', { class: 'mw-row right', style: 'justify-content: flex-end;' }, [
				button(_('Cancel'), '', () => finish(false)), ' ',
				button(okLabel, danger ? 'cbi-button-negative' : 'cbi-button-action', () => finish(true))
			])
		]);
	});
}

// Disable a button while an async action runs; report failures.
async function busy(button, action) {
	const startsJob = button?.hasAttribute('data-mw-job');
	if (button?.disabled)
		return null;
	// A button added to the page after the job started is not locked.
	if (startsJob && this.jobRunning) {
		notify(_('Another operation is running. Wait until it finishes.'));
		return null;
	}
	if (startsJob)
		lockJobButtons();
	if (button) {
		button.disabled = true;
		button.classList.add('spinning');
	}
	try {
		return await action();
	}
	catch (e) {
		notify(errorText(e), 'error');
		return null;
	}
	finally {
		if (button) {
			if (!startsJob)
				button.disabled = false;
			button.classList.remove('spinning');
		}
		if (startsJob)
			unlockJobButtons();
	}
}

// The LuCI banner has no role: announce it to screen readers.
function notify(message, level) {
	const node = ui.addNotification(null, E('p', { style: 'white-space: pre-line' }, text(message)), level || 'info');
	node?.setAttribute?.('role', level === 'error' ? 'alert' : 'status');
}

const NOTICE_KEY = 'xraywrt-notice';
// Backend version this tab already reloaded for: never reload twice for it.
const APP_RELOAD_KEY = 'xraywrt-app-reload';
// Last job whose result a page already showed (or waited for).
const SEEN_JOB_KEY = 'xraywrt-seen-job';
const JOB_ERROR_WINDOW = 600;

// Some browsers block session storage: a notice is then shown at once or not at all.
const session = {
	get: key => { try { return sessionStorage.getItem(key); } catch (e) { return undefined; } },
	set: (key, value) => { try { sessionStorage.setItem(key, value); return true; } catch (e) { return false; } }
};

const markJobSeen = id => session.set(SEEN_JOB_KEY, String(id));

function jobSeen(id) {
	const seen = session.get(SEEN_JOB_KEY);
	return seen === undefined || seen === String(id);
}

function keepNotice(message, level = 'info') {
	if (!session.set(NOTICE_KEY, JSON.stringify({ text: String(message ?? ''), type: level })))
		notify(message, level);
}

function showPendingNotice() {
	const pending = JSON.parse(session.get(NOTICE_KEY) || '{}');
	session.set(NOTICE_KEY, '');
	if (pending.text)
		notify(pending.text, pending.type);
	return !!pending.text;
}

// A page of another app version (a tab open across an upgrade, a SPA theme's cached
// menu of old paths) reloads once with a fresh LuCI menu to get the installed pages.
function reloadForApp(app) {
	if (APP_VERSION === 'dev' || !app || app === APP_VERSION)
		return false;
	// Without session storage a reload loop cannot be ruled out.
	if (session.get(APP_RELOAD_KEY) === app || !session.set(APP_RELOAD_KEY, app))
		return false;
	ui.menu.flushCache();
	location.reload();
	return true;
}

// The updated app has other page paths: drop LuCI's cached menu of the old ones.
function flushMenuAfterAppUpdate(result) {
	if (result?.updated && String(result.changes ?? '').split(/\s+/).includes('app'))
		ui.menu.flushCache();
}

function style() {
	return E('style', text(CSS));
}

function page(title, ...children) {
	return E('div', { class: 'mw-page' }, [ style(), E('h2', text(title)), ...children.filter(Boolean) ]);
}

// Error block with a "Try again" button.
function loadError(e, retry, message) {
	return E('div', { class: 'alert-message error', role: 'alert' }, [
		E('p', text(message.format(errorText(e)))), button(_('Try again'), '', retry) ]);
}

// A rejected load() leaves LuCI on "Loading view…" under a red banner: keep the
// failure for render() and show it inline with a way to retry.
const LOAD_FAILED = Symbol('load failed');

function guardView(definition, title) {
	const { load, render } = definition;
	return Object.assign({}, definition, {
		load: function() {
			return Promise.resolve().then(() => load.apply(this, arguments)).catch((e) => ({ [LOAD_FAILED]: e }));
		},
		render: function(data) {
			if (!data?.[LOAD_FAILED])
				return render.apply(this, arguments);
			return page(title, loadError(data[LOAD_FAILED], () => location.reload(), _('Cannot load the page: %s')));
		}
	});
}

return baseclass.extend({
	// The subscription link is a credential: xraywrt-read masks it, only a user with the write ACL gets it whole.
	read: function(cmd, ...args) { return json(cmd === 'subscription-json' && !this.readOnly() ? WRITE : READ, [ cmd, ...args ]); },
	status: function() { return this.read('status-json'); },
	profiles: function() { return this.read('profiles'); },
	balancers: function() { return this.read('balancers'); },
	balancerSet: function(tag, target) { return this.write('balancer-set', tag, target); },
	// Missing rule databases are downloaded first, which can outlast the LuCI rpc timeout: a job.
	configCheck: function(path) { return this.job('config-check', path); },
	// The GitHub query can outlast the LuCI rpc timeout: a job.
	setProviderOverride,
	coreUpdate: function() { return this.job('core-update'); },
	geodataUpdate: function({ force, file, name } = {}) {
		return this.job('geodata-update', ...(file ? [ '--file', file, '--name', name ] : force ? [ '--force' ] : []));
	},
	CORE_ASSET_MAX_BYTES,
	GEODATA_NAME,
	write: (cmd, ...args) => json(WRITE, [ cmd, ...args ]),
	service: (action) => run(INIT, [ action ]),
	// A provider-controlled option: the first choice follows the provider, the others
	// are own values. The provider choice changes only the override list, never the
	// saved own value. `choice` is the first choice's text from a caller that explains
	// it itself: no generic note and no reset button then.
	providerScalar: function(profile, type, name, make, choice) {
		if (profile.locked?.includes(name)) return null;
		const provider = profile.provider || {};
		if (!(name in provider) && choice == null)
			return make();

		const o = make(type);
		const overrides = () => [].concat(uci.get('xraywrt', 'settings', 'provider_override') || []);
		const generic = choice == null;
		if (generic) {
			const value = name === 'core_log_level' ? o.vallist[o.keylist.indexOf(provider[name])]
				: provider[name] === '1' ? _('Enabled') : _('Disabled');
			choice = _('From subscription: %s').format(value);
		}
		o.value('provider', choice);
		// Keep the provider choice first, followed by the ordinary choices.
		o.keylist.unshift(o.keylist.pop());
		o.vallist.unshift(o.vallist.pop());
		o.cfgvalue = () => overrides().includes(name)
			? uci.get('xraywrt', 'settings', name) ?? o.default : 'provider';
		o.write = (sid, value) => {
			if (value !== 'provider')
				uci.set('xraywrt', sid, name, value);
			setProviderOverride(sid, name, value !== 'provider');
		};
		o.remove = (sid) => o.write(sid, 'provider');
		if (generic && overrides().includes(name)) {
			o.description += ' ' + _('Your override.');
			const render = o.renderWidget;
			const api = this;
			o.renderWidget = function(sid) {
				const reset = api.jobButton(_('Use subscription setting'), 'cbi-button-reset', async () => {
					o.write(sid, 'provider');
					await uci.save();
					return ui.changes.apply(true);
				});
				return E('div', {}, [ render.apply(this, arguments), reset ]);
			};
		}
		return o;
	},
	jobRunning: false,
	jobLabel,
	// C16: the LuCI ACL gives this user read access only.
	readOnly: () => L.hasViewPermission?.() === false,
	job: async function(op, ...args) {
		// A finished check is never announced later: keep the mark of the last real job.
		const seen = id => { if (op !== 'config-check') markJobSeen(id); };
		setJobSlots();
		waitingJobs++;
		this.jobRunning = true;
		lockJobButtons();
		setJobSlots(() => runningAlert(this.jobLabel(op), op === 'config-check' ? _('Stay on this page to see the result.') : ''));
		try {
			const started = await this.write('job-start', op, ...args);
			let result;
			try {
				result = await waitJob(this, started.id, op);
			}
			catch (e) {
				if (e.name === 'JobError')
					seen(started.id);
				throw e;
			}
			seen(started.id);
			return result;
		}
		finally {
			setJobSlots();
			this.jobRunning = --waitingJobs > 0;
			unlockJobButtons();
		}
	},
	// A notice shown right before location.reload() is lost: keep it for the next page load.
	reloadWithNotice: (message, level) => {
		keepNotice(message, level);
		location.reload();
	},
	keepNotice,
	keepResult: result => keepNotice(resultNotice(result), resultLevel(result)),
	resultNotice,
	reloadResult: function(result, fallback) {
		flushMenuAfterAppUpdate(result);
		if (!result?.apply_status && !result?.warnings?.length) return this.reloadWithNotice(fallback);
		this.reloadWithNotice(resultNotice(result, fallback), resultLevel(result));
	},
	notifyResult: function(result, fallback) {
		if (!result?.apply_status) return this.notify(fallback);
		this.notify(resultNotice(result, fallback), resultLevel(result));
	},
	// subscriptionError: the stored reason of the last scheduled subscription update that the page shows itself.
	// onJob: called once a job started elsewhere is found running.
	jobNotice: function(subscriptionError, onJob) {
		const pending = showPendingNotice();
		const notice = E('div', { class: 'mw-job', 'aria-live': 'polite' });
		let edited = false;
		document.addEventListener?.('input', () => { edited = true; }, { once: true });
		const failed = (status, error) => _('"%s" failed: %s').format(this.jobLabel(status.op), jobErrorText(status.op, error || _('The operation failed.')));
		// A job that finished while no page waited for it: show a failure or warning once.
		const showFinished = status => {
			if (!status.id || jobSeen(status.id) || Number(status.now ?? Date.now() / 1000) - Number(status.finished) > JOB_ERROR_WINDOW)
				return;
			markJobSeen(status.id);
			// The page's lasting line already says it; a different failure (lists, packages) is still shown.
			if (status.state === 'error' && !(status.op === 'auto-update' && subscriptionError && status.error === subscriptionError))
				notify(failed(status, status.error), 'error');
			else if (status.state === 'ok' && resultLevel(status.result) === 'warning')
				notify(resultNotice(status.result), 'warning');
		};
		const follow = async status => {
			const check = status.op === 'config-check';
			this.jobRunning = true;
			lockJobButtons();
			const alert = runningAlert(this.jobLabel(status.op), check ? _('Other actions will be available when it ends.') : '');
			notice.appendChild(alert);
			onJob?.();
			let result, error;
			try {
				result = await waitJob(this, status.id, status.op);
			}
			catch (e) {
				error = e;
			}
			const lost = error && error.name !== 'JobError';
			if (!lost && !check)
				markJobSeen(status.id);
			// The page that asked for a check is gone, and its verdict is about text that is gone too.
			const message = lost ? errorText(error) : check ? _('The configuration check has ended.') : error ? failed(status, error.message) : '';
			// A reload would lose what the user typed, or the message about the lost connection.
			if (lost || check || edited) {
				flushMenuAfterAppUpdate(result);
				alert.textContent = message || resultNotice(result, _('"%s" finished. Reload the page to see the result; your unsaved edits are still here.').format(this.jobLabel(status.op)));
				if (!check && resultLevel(result) === 'warning') alert.setAttribute('class', 'alert-message warning');
				this.jobRunning = waitingJobs > 0;
				unlockJobButtons();
			}
			else if (error)
				this.reloadWithNotice(message, 'error');
			else
				this.reloadResult(result, '');
		};
		this.read('job-status').then(status => {
			if (status.state === 'running')
				return follow(status);
			// Not over unsaved edits or a notice; the reloaded page shows a finished job's notice.
			if (!edited && !pending && reloadForApp(status.app))
				return;
			showFinished(status);
		}).catch(e => {
			notice.appendChild(E('div', { class: 'alert-message notice' }, text(errorText(e))));
		});
		return notice;
	},
	upload: async (prefix, content) => {
		if (![ 'xraywrt-config', 'xraywrt-policy-list', 'xraywrt-geodata' ].includes(prefix))
			throw new Error(_('Invalid upload path.'));
		const path = '/tmp/%s.%s'.format(prefix, randomSuffix());
		// cgi-upload refuses empty files; a blank line means an empty list to the backend.
		const blob = content instanceof Blob ? content : new Blob([ content === '' ? '\n' : content ]);
		const data = new FormData();
		data.append('sessionid', rpc.getSessionID());
		data.append('filename', path);
		data.append('filedata', blob);
		const response = await request.post(L.env.cgi_base + '/cgi-upload', data, { timeout: 0 });
		if (!response.ok || response.status !== 200)
			throw new Error(response.status === 403 ? ACCESS_DENIED : _('Unexpected response from the router.'));
		let reply;
		try {
			reply = response.json();
		}
		catch (e) {
			if (e.name === 'SyntaxError')
				throw new Error(_('Unexpected response from the router.'));
			throw e;
		}
		if (reply?.failure)
			throw new Error(_('The upload failed. Check your LuCI permissions and try again.'));
		if (reply?.size !== blob.size)
			throw new Error(_('The upload was incomplete. Try again.'));
		return path;
	},
	readLarge,
	intervalLabel,
	lockedNote,
	modeLabel,
	networkChecks,
	applyWarningText,
	reportText,
	updateResultText,
	LIST_TITLES,
	linkButton,
	infoGrid,
	guardView,
	loadError,
	ACCESS_DENIED,
	actionNotice,
	confirm,
	errorText,
	coreError,
	configValid,
	text, dataTable,
	formatBytes,
	formatDate,
	reportDate,
	trafficSummary,
	subscriptionTexts,
	formatDuration,
	reportFacts,
	safeLink,
	toggle,
	connect: async function(link) {
		if (!/^https:\/\//.test(link))
			throw new Error(ERRORS.subscription_url);
		const res = await this.job('connect', link);
		await new Promise(resolve => setTimeout(resolve, 1500));
		this.reloadResult(res, _('Subscription connected. XrayWRT is starting.'));
	},
	button,
	// A button that starts a job: locked while any job runs. ask: a question before the action; false cancels it.
	jobButton: function(label, cls, action, ask) {
		const node = button(label, cls, async () => {
			if (ask && !node.disabled && !this.jobRunning && !await ask())
				return;
			return this.busy(node, () => action(node));
		});
		node.setAttribute('data-mw-job', '');
		if (this.jobRunning)
			node.setAttribute('disabled', true);
		return node;
	},
	// A subscription link with its button. type=text: some themes (openwrt-2020) style only text inputs.
	linkForm: function(id, label, cls, action) {
		const url = E('input', { id, type: 'text', inputmode: 'url', autocomplete: 'off', spellcheck: 'false',
			class: 'cbi-input-text', style: 'flex: 1 1 16em; min-width: 0; width: auto', placeholder: 'https://provider.example/sub/…' });
		const submit = this.jobButton(label, cls, () => action(url.value.trim()));
		// A form makes Enter (and "Go" on a phone keyboard) press the button.
		const form = E('form', { action: '', class: 'mw-row' }, [ url, submit ]);
		form.addEventListener('submit', e => {
			e.preventDefault();
			submit.click();
		});
		return form;
	},
	// LuCI shows no Save buttons for a page that saves by its own buttons.
	NO_FOOTER: { handleSave: null, handleSaveApply: null, handleReset: null },
	page,
	// Read-only accounts get no UCI (it holds the subscription links), so no form either.
	deniedPage: title => page(title, E('p', { class: 'alert-message warning' }, text(ACCESS_DENIED))),
	busy,
	notify,
	style
});
