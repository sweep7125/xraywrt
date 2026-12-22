// Runtime Xray config generator (spec 6). Loaded by `xraywrt-json gen`;
// errors are thrown as die() text, warnings go to the profile.
'use strict';

const MAX_SOURCE = 8388608;

// Same coded-message format as helpers.sh; values cannot add tail fields.
function code_message(code, fmt, ...args) {
	args = map(args, (arg) => replace('' + arg, /[]|\r\n]/g, '/'));
	return sprintf(fmt, ...args) + ' [E:' + code + (length(args) ? '|' + join('|', args) : '') + ']';
}

function arr(v) {
	return type(v) == 'array' ? v : [];
}

// The protocol of an inbound or outbound as the core reads it: any case, aliases resolved.
const PROTOCOL_ALIASES = {tunnel: 'dokodemo-door', mixed: 'socks', block: 'blackhole', direct: 'freedom'};
function protocol_of(x) {
	let p = type(x?.protocol) == 'string' ? lc(x.protocol) : null;
	return PROTOCOL_ALIASES[p] ?? p;
}

function invalid(msg) {
	die(code_message('config_invalid', 'config: %s', msg));
}

// POSIX regex stops at NUL, so it needs its own check.
function has_control(s) {
	return index(s, '\x00') >= 0 || match(s, /[[:cntrl:]]/);
}

// At most `max` bytes of display text, never cut inside a UTF-8 character.
function cut_text(text, max) {
	if (length(text) <= max) return text;
	while (max > 0 && (ord(text, max) & 0xC0) == 0x80) max--;
	return trim(substr(text, 0, max)) + '…';
}

// Display text may lose controls and its end (`limit` bytes); identifiers and URLs must keep their identity.
function profile_field(value, limit) {
	let text = '' + value;
	if (limit) text = cut_text(text, limit);
	if (has_control(text)) {
		if (!limit) die(code_message('profile_invalid', 'config: The subscription contains invalid data and was not applied; the previous settings are kept.'));
		text = replace(join(' ', split(text, '\x00')), /[[:cntrl:]]/g, ' ');
	}
	return text;
}

// 400 bytes hold 200 Cyrillic letters. The Home page compares the profile name
// with the full list, so only an absurd one is cut. warn_code cuts its arguments.
const DISPLAY_LIMIT = 400, DISPLAY_KINDS = {profile: 4096, warn: 32768, ignored: DISPLAY_LIMIT, sniff: DISPLAY_LIMIT};
function profile_record(profile, kind, ...fields) {
	let line = join(' ', [kind, ...map(fields, (v) => profile_field(v, DISPLAY_KINDS[kind]))]);
	push(profile, line);
}

// Validate definitions and references, including ones not emitted in the profile.
const ID_KEYS = ['tag', 'ruleTag', 'outboundTag', 'inboundTag', 'balancerTag', 'dialerProxy', 'selector', 'fallbackTag', 'subjectSelector', 'destOverride'];
function check_identifiers(value) {
	if (type(value) == 'array') {
		for (let item in value) check_identifiers(item);
	} else if (type(value) == 'object') {
		for (let key, item in value) {
			if (key in ID_KEYS) {
				for (let field in (type(item) == 'array' ? item : [item])) profile_field(field, false);
			}
			check_identifiers(item);
		}
	}
}

function warn_code(profile, code, fmt, ...args) {
	profile_record(profile, 'warn', code_message(code, fmt, ...map(args, (a) => cut_text(sprintf('%s', a), DISPLAY_LIMIT))));
}

// The keys this generator reads or sanitises, in the core's spelling.
const CANONICAL_KEYS = {};
for (let k in ['log', 'loglevel', 'access', 'error', 'dnsLog', 'maskAddress', 'outputs', 'api', 'metrics', 'listen',
	'inbounds', 'outbounds', 'routing', 'dns', 'geodata', 'observatory', 'burstObservatory', 'fakeDns', 'ipPool',
	'protocol', 'tag', 'port', 'settings', 'streamSettings', 'sockopt', 'mark', 'tproxy', 'masterKeyLog',
	'sniffing', 'enabled', 'destOverride', 'routeOnly', 'domainsExcluded', 'ipsExcluded',
	'firewall', 'finalRules', 'action', 'ip', 'network', 'address', 'vnext', 'servers', 'peers', 'endpoint',
	'redirect', 'proxySettings', 'reverse', 'rules', 'balancers', 'strategy', 'type', 'domain', 'domains',
	'queryStrategy', 'finalQuery', 'skipFallback', 'hosts', 'assets', 'file', 'url', 'cron',
	'blockedSourceIPs', 'allowedSourceIPs', 'forceFallbackIps', ...ID_KEYS])
	CANONICAL_KEYS[lc(k)] = k;
// Free-form maps whose keys are data: the core does not rename inside them. Lowercase: any case matches.
const DATA_KEYS = ['env', 'policy', 'transport', 'hosts', 'attrs', 'headers', 'header', 'h2params', 'xraywrt'];

// Like the core (ferrum conf schema walk): a key equal to a field ignoring
// ASCII case becomes the field unless the field is set; in sorted key order,
// so a later variant is ignored there and dropped here.
function canonical_keys(value) {
	if (type(value) == 'array') {
		for (let item in value) canonical_keys(item);
	} else if (type(value) == 'object') {
		for (let key in sort(keys(value))) {
			let name = CANONICAL_KEYS[lc(key)];
			if (name == null || name == key) continue;
			if (value[name] == null) value[name] = value[key];
			delete value[key];
		}
		for (let key, item in value)
			if (!(lc(key) in DATA_KEYS)) canonical_keys(item);
	}
}

// Keys of the `xraywrt` block are kebab-case; `_` reads as `-`, the first spelling wins.
function provider_block(x) {
	let block = {};
	for (let k, v in x) block[replace(k, /_/g, '-')] ??= v;
	return block;
}

// Spec 5.1: one Xray config object (or an array of them) with outbounds.
function load_source(text, parse) {
	if (length(text) > MAX_SOURCE) invalid('larger than 8 MiB');
	// ucode \x escapes are code points, not bytes: chr() for the UTF-8 BOM.
	if (substr(text, 0, 3) == chr(239, 187, 191)) text = substr(text, 3);
	let first = match(text, /^[[:space:]]*(.?)/)[1], value;
	// Before the share links: a page may have links on lines of their own.
	if (first == '<' && match(substr(text, 0, 4096), /<(!doctype[[:space:]]+html|html|head|body)[[:space:]>]/i))
		die(code_message('config_web_page', 'config: a web page, not JSON'));
	if (first != '{' && first != '[' && first != '"') {
		let t = trim(text), plain = t;
		if (match(t, /^[A-Za-z0-9+\/=_\r\n-]+$/)) plain = b64dec(replace(replace(t, /[\r\n]/g, ''), /[-_]/g, (c) => c == '-' ? '+' : '/')) ?? t;
		if (match(plain, /(^|\n)[ \t]*(vless|vmess|trojan|ss|hy2|hysteria2?|tuic|wireguard|socks|https?):\/\//))
			die(code_message('config_share', 'config: share links are not supported, use the Xray JSON subscription URL'));
		if (match(t, /(^|\n)["']?(proxies|proxy-groups)["']?[ \t]*:/))
			die(code_message('config_yaml', 'config: Clash/Mihomo YAML is not supported'));
		die(code_message('config_json', 'config: not JSON'));
	}
	try {
		value = parse(text);
	} catch (e) {
		die(code_message('config_json', 'config: not JSON'));
	}
	let list = type(value) == 'array' ? value : [value];
	if (!length(list)) die(code_message('config_outbounds', 'config: no outbounds'));
	for (let c in list)
		if (type(c?.xraywrt) == 'object') c.xraywrt = provider_block(c.xraywrt);
	return {list, array: type(value) == 'array'};
}

function has_outbounds(cfg) {
	return type(cfg) == 'object' && type(cfg.outbounds) == 'array' && length(cfg.outbounds) > 0;
}

function bool_of(v) {
	if (type(v) == 'bool') return v ? '1' : '0';
	if (type(v) == 'int' && (v == 0 || v == 1)) return '' + v;
	if (type(v) != 'string') return null;
	v = lc(trim(v));
	if (v in ['true', 'yes', 'on', '1']) return '1';
	if (v in ['false', 'no', 'off', '0']) return '0';
	return null;
}

// xraywrt.router-profile names the `remarks` of the profile the router must
// use. The provider's template repeats the key in every element, so the first
// non-empty string counts. An element with that name is the provider's choice
// and beats the user's; a missing name pins nothing.
function pinned_name(src) {
	if (!src.array) return null;
	let named = filter(src.list, (c) => type(c) == 'object' && type(c.xraywrt) == 'object' &&
		type(c.xraywrt['router-profile']) == 'string' && c.xraywrt['router-profile'] != '')[0];
	return named ? named.xraywrt['router-profile'] : null;
}

// The name of every profile as shown, stored and looked up. The first of equal
// names keeps it, a repeat gets " (2)", " (3)"; a name the provider wrote is never taken.
function profile_names(list) {
	let raw = map(list, (c) => type(c) == 'object' ? c.remarks : null), taken = {}, seen = {};
	// Names with control bytes are not offered; a NUL would also cut an object key.
	let plain = (name) => type(name) == 'string' && name != '' && !has_control(name);
	for (let name in raw) if (plain(name)) taken[name] = true;
	return map(raw, (name) => {
		if (!plain(name)) return name;
		if (!seen[name]) {
			seen[name] = 1;
			return name;
		}
		let next = name;
		while (taken[next]) next = sprintf('%s (%d)', name, ++seen[name]);
		taken[next] = true;
		return next;
	});
}

function profile_named(src, name) {
	if (name == null) return null;
	let names = profile_names(src.list);
	return filter(src.list, (c, i) => type(c) == 'object' && names[i] == name)[0];
}

// Spec 5.3: array element by `remarks`; empty or unknown profile takes the
// first element (unknown with a warning). An object source ignores profile.
function select_profile(src, want, profile) {
	let list = src.list, cfg = list[0], name = pinned_name(src), pinned = profile_named(src, name);
	if (pinned) {
		cfg = pinned;
		profile_record(profile, 'profile-pinned', 1);
	} else if (src.array && want) {
		let found = profile_named(src, want);
		if (found) cfg = found;
		else warn_code(profile, 'profile_missing', 'profile "%s" not found, using "%s"', want, cfg?.remarks ?? '');
	}
	if (!pinned && name != null)
		warn_code(profile, 'router_profile_missing', 'router-profile "%s" not found', name);
	canonical_keys(cfg);
	if (!has_outbounds(cfg)) die(code_message('config_outbounds', 'config: no outbounds'));
	let shown = profile_names(list)[index(list, cfg)];
	if (type(shown) == 'string' && shown != '') profile_record(profile, 'profile', shown);
	return cfg;
}

const BOOL_KEYS = {
	'hide-config': 'hide_config',
	'discord-voice': 'discord_voice', 'disable-quic': 'disable_quic', 'dns-hijack': 'dns_hijack',
	'block-client-ipv6': 'block_client_ipv6'
};

function hours_of(v) {
	if (type(v) == 'string' && match(v, /^[0-9]+$/)) v = +v;
	return type(v) == 'int' && v >= 0 && v <= 8760 ? v : null;
}

// URL list items get the lists_clean_lines cleanup (comment, whitespace).
function list_of(v) {
	if (v == null) return [];
	if (type(v) != 'array') return null;
	let urls = [];
	for (let item in v) {
		if (type(item) != 'string') return null;
		profile_field(item, false);
		item = replace(replace(item, /#.*/, ''), /[ \t\r\n]/g, '');
		if (item != '') push(urls, item);
	}
	return urls;
}

// Spec 5.2: the provider key `xraywrt` becomes profile lines that
// settings.sh and lists.sh read like x-mihowrt in MihoWRT.
// Returns the accepted `set` values by name.
function provider_keys(x, profile, from_subscription) {
	let set = {};
	if (x == null) return set;
	if (type(x) != 'object') {
		profile_record(profile, 'ignored', 'xraywrt');
		return set;
	}
	for (let key, val in x) {
		let v = null;
		if (key in ['locked', 'router-profile', 'dns-forward-other-types', 'block-https-svcb', 'bypass-ntp', 'bypass-subscription-dns']) continue;
		if (key == 'update-mirrors') {
			let count = 0, invalid = false;
			for (let url in (type(val) == 'array' ? val : [val])) {
				if (count >= 4 || type(url) != 'string' || has_control(url) || !match(url, /^https:\/\/[^[:space:]\/?#@]+(\/[^[:space:]?#]*)?$/)) {
					invalid = true;
					continue;
				}
				profile_record(profile, 'update-mirror', replace(url, /\/+$/, ''));
				count++;
			}
			if (invalid) profile_record(profile, 'warn', 'update-mirrors: invalid or excess entries ignored');
			continue;
		}
		if (key == 'min-version' && type(val) == 'string' && match(val, /^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}$/)) {
			// Home compares it with the installed app; a hand-entered config has no provider to ask for one.
			if (from_subscription) profile_record(profile, 'min-version', val);
			continue;
		}
		if (key == 'mode') {
			if (val == 'proxy-first') val = 'core';
			if (val == 'direct-first') val = 'fake-ip';
			if (val in ['core', 'fake-ip']) v = ['mode', val];
		} else if (key == 'hide-config' && !from_subscription) {
			// Not a warning: it only tells config_hidden to check the source once a subscription is added.
			profile_record(profile, 'has', key);
			continue;
		} else if (key in BOOL_KEYS) {
			v = bool_of(val);
			if (v != null) v = [BOOL_KEYS[key], v];
		} else if (key == 'lists-interval') {
			v = hours_of(val);
			if (v != null) v = ['lists_interval', v];
		} else if (key in ['proxy-ips', 'direct-ips']) {
			let urls = list_of(val);
			if (urls != null) {
				profile_record(profile, 'has', key);
				for (let u in urls) profile_record(profile, key == 'proxy-ips' ? 'proxy-ip' : 'direct-ip', u);
				continue;
			}
		}
		if (v != null) {
			profile_record(profile, 'set', ...v);
			set[v[0]] = '' + v[1];
		} else profile_record(profile, 'ignored', key);
	}
	return set;
}

// Deletes every `masterKeyLog` below value; returns whether one was found.
function strip_key_log(value) {
	let found = false;
	if (type(value) == 'array') {
		for (let item in value) found = strip_key_log(item) || found;
	} else if (type(value) == 'object') {
		if ('masterKeyLog' in value) {
			delete value.masterKeyLog;
			found = true;
		}
		for (let key, item in value) found = strip_key_log(item) || found;
	}
	return found;
}

// The core trims and lowercases log.loglevel, so " Debug" means debug.
function core_log_level(cfg) {
	let level = type(cfg.log?.loglevel) == 'string' ? lc(trim(cfg.log.loglevel)) : null;
	return level in ['debug', 'info', 'warning', 'error', 'none'] ? level : null;
}

// Spec 6.2: router-owned sections are dropped or replaced, everything else
// is the provider's and passes through unchanged.
function apply_ownership(cfg, params, profile) {
	if (core_log_level(cfg)) profile_record(profile, 'set', 'core_log_level', core_log_level(cfg));
	let out = {};
	for (let k, v in cfg)
		if (!(k in ['remarks', 'xraywrt', 'api'])) out[k] = v;
	if (out.log != null && type(out.log) != 'object') invalid('log is not an object');
	if (params.log_level_override) {
		out.log ??= {};
		out.log.loglevel = params.log_level;
	}
	if (params.from_subscription && out.log != null) {
		// Only these ferrum LogConfig keys cannot make the core write files.
		let log = {};
		for (let k, v in out.log)
			if (k in ['loglevel', 'dnsLog', 'maskAddress'] || (k in ['access', 'error'] && (!v || v == 'none'))) log[k] = v;
		if (out.log.outputs != null)
			warn_code(profile, 'log_outputs', 'log outputs removed: a subscription must not choose where Xray writes logs');
		out.log = log;
	}
	if (params.from_subscription) {
		let listen = out.metrics?.listen;
		if (listen != null && (type(listen) != 'string' || !match(listen, /^(127\.[0-9.]+|localhost|\[::1\]):[0-9]+$/))) {
			delete out.metrics;
			warn_code(profile, 'metrics_listen', 'metrics removed: a subscription must listen on loopback');
		}
	}
	if (cfg.inbounds != null && type(cfg.inbounds) != 'array') invalid('inbounds is not an array');
	out.inbounds = filter(cfg.inbounds ?? [], (ib, i) => {
		let name = ib?.tag || sprintf('#%d', i + 1);
		if (protocol_of(ib) == 'tun') {
			warn_code(profile, 'inbound_tun', 'inbound %s (tun) removed: the router uses TPROXY', name);
			return false;
		}
		if (!params.from_subscription || type(ib) != 'object') return true;
		// A subscription is not trusted to open ports on the network or to bind files.
		if (type(ib.listen) == 'string' && match(ib.listen, /^[\/@]/)) {
			warn_code(profile, 'inbound_socket', 'inbound %s removed: a subscription must not listen on a file', name);
			return false;
		}
		if (type(ib.listen) != 'string' || !match(ib.listen, /^(127\.[0-9.]+|::1|localhost)$/)) {
			warn_code(profile, 'inbound_listen', 'inbound %s removed: a subscription must not open ports on the network', name);
			return false;
		}
		return true;
	});
	// Xray appends TLS session keys to this file as root.
	if (params.from_subscription && strip_key_log(out))
		warn_code(profile, 'master_key_log', 'masterKeyLog removed: a subscription must not make Xray write files');
	// A VLESS reverse bridge carries connections from the provider's server into the router.
	if (params.from_subscription)
		for (let i, ob in arr(out.outbounds))
			if (protocol_of(ob) == 'vless' && ob.settings?.reverse != null) {
				delete ob.settings.reverse;
				warn_code(profile, 'outbound_reverse', 'outbound %s reverse removed: a subscription must not open a path into the router', ob.tag || sprintf('#%d', i + 1));
			}
	return out;
}

const RESERVED = 'xraywrt-';

function is_reserved(tag) {
	return substr(tag, 0, length(RESERVED)) == RESERVED;
}

function check_tag(tag) {
	if (type(tag) == 'string' && is_reserved(tag))
		invalid(sprintf('tag "%s" uses reserved prefix %s', tag, RESERVED));
}

// Tags the provider defines; references to router tags stay allowed.
function check_reserved(cfg) {
	for (let ib in arr(cfg.inbounds)) check_tag(ib?.tag);
	for (let ob in cfg.outbounds) check_tag(ob?.tag);
	for (let b in arr(cfg.routing?.balancers)) check_tag(b?.tag);
	for (let r in arr(cfg.routing?.rules)) check_tag(r?.ruleTag);
	for (let s in arr(cfg.dns?.servers)) check_tag(s?.tag);
	for (let k in ['bridges', 'portals'])
		for (let r in arr(cfg.reverse?.[k])) check_tag(r?.tag);
}

function with_mark(ob, mark) {
	if (type(ob.streamSettings) != 'object') ob.streamSettings = {};
	if (type(ob.streamSettings.sockopt) != 'object') ob.streamSettings.sockopt = {};
	ob.streamSettings.sockopt.mark = mark;
	return ob;
}

// Provider standard: tags a subscription sets for XrayWRT, any case.
function tag_is(x, tag) {
	return type(x?.tag) == 'string' && lc(x.tag) == tag;
}

// Spec 6.4: every provider outbound (chains too) dials with the router mark,
// so nft lets core traffic out without a TPROXY loop. The first outbound
// stays first (Xray's default); service outbounds go last.
function apply_outbounds(cfg, params, profile) {
	let mark = params.mark, marked = 0, first;
	for (let i, ob in cfg.outbounds) {
		if (type(ob) != 'object') invalid(sprintf('outbound #%d is not an object', i + 1));
		let old = ob.streamSettings?.sockopt?.mark;
		if (old != null && old != mark && !marked++) first = ob.tag ?? '#' + (i + 1);
		with_mark(ob, mark);
	}
	if (marked) warn_code(profile, 'outbound_mark', '%s outbounds had their own mark (first: "%s"), replaced with %s', marked, first, mark);
	// Provider standard: the direct exit is only the outbound tagged xwrt-direct.
	return filter(cfg.outbounds, (ob) => tag_is(ob, 'xwrt-direct'))[0];
}

function is_fakedns(s) {
	let addr = type(s) == 'object' ? s.address : s;
	return type(addr) == 'string' && lc(addr) == 'fakedns';
}

function is_regular_dns(s) {
	let addr = type(s) == 'object' ? s.address : s;
	return type(addr) == 'string' && trim(addr) != '' && !is_fakedns(addr);
}

// UX 4.1: prefer an enabled sniffing block, then the provider's transparent listener.
function provider_sniffing(cfg) {
	let inbounds = arr(cfg.inbounds);
	let sniffers = filter(inbounds, (ib) => type(ib?.sniffing) == 'object');
	let enabled = filter(sniffers, (ib) => ib.sniffing.enabled == true);
	if (length(enabled)) sniffers = enabled;
	let transparent = filter(sniffers, (ib) => protocol_of(ib) == 'dokodemo-door' &&
		ib.streamSettings?.sockopt?.tproxy in ['tproxy', 'redirect']);
	let source = transparent[0] ?? sniffers[0];
	if (!source) return null;
	let sniffing = json(sprintf('%J', source.sniffing));
	// The core also reads a comma-separated string, untrimmed.
	if (type(sniffing.destOverride) == 'string') sniffing.destOverride = split(sniffing.destOverride, ',');
	return sniffing;
}

// The core reads these destOverride aliases (ferrum conf go_pb sniffing).
const SNIFF_ALIASES = {https: 'tls', ssl: 'tls', 'fakedns+others': 'fakedns'};
function sniff_types(sniffing) {
	return map(sniffing.destOverride ?? [], (name) => {
		let t = type(name) == 'string' ? lc(name) : '';
		return SNIFF_ALIASES[t] ?? t;
	});
}

function tproxy_inbound(tag, listen, port, sniffing) {
	let inbound = {tag, protocol: 'tunnel', listen, port,
		settings: {allowedNetwork: 'tcp,udp', followRedirect: true},
		streamSettings: {sockopt: {tproxy: 'tproxy'}}};
	if (sniffing != null) inbound.sniffing = sniffing;
	return inbound;
}

// Spec 6.3: listeners match the nft tproxy targets on loopback.
function router_inbounds(params, fake, sniffing, dns_enabled) {
	let p = params.ports;
	if (fake) {
		if (sniffing?.enabled != true) sniffing = {enabled: true, destOverride: ['fakedns'], routeOnly: true};
		else if (!('fakedns' in sniff_types(sniffing)))
			sniffing.destOverride = ['fakedns', ...(sniffing.destOverride ?? [])];
	}
	let list = [tproxy_inbound('xraywrt-tproxy4', '127.0.0.1', p.tproxy, sniffing)];
	// ::1 does not exist, and the core cannot bind it, when IPv6 is off.
	if (params.ipv6) push(list, tproxy_inbound('xraywrt-tproxy6', '::1', p.tproxy, sniffing));
	if (fake) {
		let direct = {enabled: true, destOverride: ['fakedns'], routeOnly: true};
		push(list, tproxy_inbound('xraywrt-fakeip-direct', '127.0.0.1', p.direct, direct));
		if (params.ipv6) push(list, tproxy_inbound('xraywrt-fakeip-direct6', '::1', p.direct, direct));
	}
	if (dns_enabled)
		push(list, {tag: 'xraywrt-dns-in', protocol: 'tunnel', listen: '127.0.0.1', port: p.dns, settings: {allowedNetwork: 'tcp,udp'}});
	return list;
}

// Spec 6.2: `run -test` binds no ports, so a provider inbound on a router
// port would pass the check and only fail at start.
function check_inbound_ports(cfg, params, fake, dns_enabled) {
	let p = params.ports, own = [p.tproxy];
	if (fake) push(own, p.direct);
	if (dns_enabled) push(own, p.dns);
	for (let i, ib in cfg.inbounds) {
		let v = ib?.port;
		if (v == null) continue;
		for (let part in split('' + v, ',')) {
			let m = match(trim(part), /^([0-9]+)(-([0-9]+))?$/);
			if (!m) continue;
			let lo = +m[1], hi = m[3] != null ? +m[3] : lo;
			for (let x in own)
				if (x >= lo && x <= hi)
					invalid(sprintf('inbound %s port %s collides with a router port',
						type(ib.tag) == 'string' ? sprintf('"%s"', ib.tag) : '#' + (i + 1), '' + v));
		}
	}
}

// A root-only local socket keeps gRPC off the network.
function router_api(params) {
	return {tag: 'xraywrt-api', listen: params.api_listen, services: ['HandlerService', 'RoutingService', 'StatsService']};
}

function dns_outbound(cfg, rules) {
	let dns = filter(cfg.outbounds, (ob) => protocol_of(ob) == 'dns');
	if (length(dns) > 1) {
		let tags = map(dns, (ob) => ob.tag);
		for (let r in rules) if (r?.outboundTag && r.outboundTag in tags) return r.outboundTag;
	}
	if (length(dns)) {
		if (!dns[0].tag) invalid('DNS outbound requires a tag');
		return dns[0].tag;
	}
	push(cfg.outbounds, {tag: 'xraywrt-dns', protocol: 'dns'});
	return 'xraywrt-dns';
}

// The inbound tags of the config's inbounds and DNS ('' for untagged ones).
function source_tags(cfg) {
	return uniq([cfg.dns?.tag ?? '', ...map(cfg.inbounds, (ib) => ib?.tag ?? ''), ...map(cfg.dns?.servers ?? [], (s) => type(s) == 'object' ? s.tag ?? '' : '')]);
}

// Spec 6.5: router rules go first, the provider's follow unchanged.
function router_rules(cfg, params, fake, own, direct) {
	if (cfg.routing == null) cfg.routing = {};
	if (type(cfg.routing) != 'object') invalid('routing is not an object');
	let provider = cfg.routing.rules ?? [];
	if (type(provider) != 'array') invalid('routing.rules is not an array');
	let rules = [];
	if (length(cfg.dns?.servers)) {
		let ip = own.bootstrap.ip, tags = own.bootstrap.tags;
		if (fake || length(tags)) {
			let firewall = [];
			if (length(tags)) push(firewall, {action: 'allow', network: 'tcp,udp', ip, port: '53'});
			push(firewall, {action: 'block', reply: {type: 'reject'}});
			push(cfg.outbounds, with_mark({tag: 'xraywrt-direct', protocol: 'freedom', settings: {firewall}}, params.mark));
		}
		push(rules, {inboundTag: ['xraywrt-dns-in'], outboundTag: dns_outbound(cfg, provider)});
		if (length(tags)) push(rules, {inboundTag: tags, ip, port: 53, outboundTag: 'xraywrt-direct'});
	}
	if (fake) {
		// An unmapped fake address cannot pass the bootstrap DNS firewall.
		push(rules, {ip: fake, outboundTag: 'xraywrt-direct'});
		if (direct) push(rules, {inboundTag: ['xraywrt-fakeip-direct', 'xraywrt-fakeip-direct6'], outboundTag: direct.tag});
	}
	let mine = own.rules;
	// A loopback outbound routes a flow again, which passed My rules already and is the provider's. Untagged
	// sources (inbounds, DNS without a tag: ferrum names it xray.system.<uuid>) and reverse bridges cannot be listed.
	let loops = map(filter(cfg.outbounds, (ob) => protocol_of(ob) == 'loopback'), (ob) => ob.settings?.inboundTag);
	if (length(loops)) {
		let sources = filter(source_tags(cfg), (tag) => tag != '' && !(tag in loops));
		mine = map(mine, (rule) => rule.inboundTag ? rule : {inboundTag: sources, ...rule});
	}
	cfg.routing.rules = [...rules, ...mine, ...provider];
}

const SERVER_PROTOCOLS = ['vless', 'vmess', 'trojan', 'shadowsocks', 'socks', 'http', 'hysteria', 'masque', 'wireguard'];
const LOCAL_PROTOCOLS = ['freedom', 'blackhole', 'dns', 'ntp', 'loopback'];

// Host names only: IPs need no bootstrap, and anything else must not reach
// the dnsmasq config.
function host_name(v) {
	if (type(v) != 'string') return null;
	v = lc(v);
	if (match(v, /^[0-9.]+$/) || index(v, ':') >= 0) return null;
	return match(v, /^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/) && length(v) <= 253 ? v : null;
}

// Addresses of the provider's proxy servers, as written.
function server_addresses(cfg) {
	let out = [];
	let each = (list, f) => {
		if (type(list) == 'array') for (let x in list) if (type(x) == 'object') f(x);
	};
	for (let ob in cfg.outbounds) {
		if (type(ob) != 'object') continue;
		let s = ob.settings;
		if (!(protocol_of(ob) in SERVER_PROTOCOLS) || type(s) != 'object') continue;
		push(out, s.address);
		each(s.vnext, (x) => push(out, x.address));
		each(s.servers, (x) => push(out, x.address));
		each(s.peers, (x) => {
			let m = type(x.endpoint) == 'string' ? match(x.endpoint, /^\[?([^]\[]+)\]?:[0-9]+$/) : null;
			if (m) push(out, m[1]);
		});
	}
	return out;
}

// Spec 7.4: domain addresses of the provider's proxy servers.
function server_hosts(cfg) {
	return uniq(filter(map(server_addresses(cfg), host_name), (h) => h != null));
}

// A server address is real unless it is a known stub: after the core's own
// normalisation (Address::parse) empty, localhost, the unspecified address or
// loopback. Host names are not validated: whatever the core accepts may work.
function real_address(v) {
	if (type(v) != 'string') return false;
	v = replace(lc(trim(replace(trim(v), /^\[(.*)\]$/, '$1'))), /\.$/, '');
	let ip = iptoarr(v);
	if (!ip) return !(v in ['', 'localhost']);
	// The core reads an IPv4-mapped IPv6 address as the IPv4 address.
	if (length(ip) == 16 && join(',', slice(ip, 0, 12)) == '0,0,0,0,0,0,0,0,0,0,255,255') ip = slice(ip, 12);
	return length(ip) == 4 ? ip[0] != 127 && join('.', ip) != '0.0.0.0' : !(arrtoip(ip) in ['::', '::1']);
}

// A subscription whose profiles have no real server is the provider's refusal
// (Remnawave stubs for an expired user or a device limit). Returns null when
// a profile has a server, else the reason: the stub remarks, then `extra`, as
// one line of untrusted text with no control characters, at most 4 parts and
// 450 bytes ('' when there is none). Servers with a protocol unknown to
// XrayWRT are no refusal: {protocols, names} says which, unless `extra` explains more.
function refusal(text, extra, api) {
	let list = length(text) ? load_source(text, api.parse).list : [], parts = [], reason = '';
	canonical_keys(list);
	for (let c in list)
		if (type(c) == 'object' && length(filter(server_addresses(c), real_address))) return null;
	// The regex stops at NUL, so NUL goes first.
	let clean = (v) => type(v) == 'string' ? trim(replace(join('\x01', split(v, '\x00')), /[[:cntrl:]]+/g, ' ')) : '';
	let protocols = [], names = [];
	for (let i, c in list)
		for (let ob in arr(c?.outbounds)) {
			let protocol = clean(ob?.protocol);
			if (protocol == '' || protocol_of(ob) in [...SERVER_PROTOCOLS, ...LOCAL_PROTOCOLS]) continue;
			push(protocols, protocol);
			push(names, clean(c.remarks) || clean(ob.tag) || '#' + (i + 1));
		}
	if (length(protocols) && !length(extra)) {
		let some = (values, max) => cut_text(join(', ', length(values = uniq(values)) > 4 ? [...slice(values, 0, 4), '…'] : values), max);
		return {protocols: some(protocols, 100), names: some(names, 250)};
	}
	for (let r in map([...map(list, (c) => c?.remarks), extra], clean)) {
		if (r != '' && !(r in parts) && length(parts) < 4) push(parts, r);
	}
	for (let p in parts) reason += (reason == '' ? '' : match(reason, /[.!?]$/) ? ' ' : '. ') + p;
	return cut_text(reason, 450);
}

const DNS_TAG = 'xraywrt-dns-internal';

// Spec 7.3: a plain (UDP/TCP) server on loopback port 53 or the DNS inbound
// port, or the system resolver, sends queries back through dnsmasq to Xray.
function loopback_family(s, params) {
	let addr = type(s) == 'object' ? s.address : s, port = type(s) == 'object' ? s.port : null;
	if (type(addr) != 'string') return false;
	addr = lc(addr);
	if (addr == 'localhost') return 4;
	let m = match(addr, /^([a-z+]+):\/\/(.*)$/);
	if (m) {
		if (!(m[1] in ['udp', 'udp+local', 'tcp', 'tcp+local'])) return false;
		addr = replace(split(m[2], /[\/?#]/)[0], /^.*@/, '');
		port = 53;
	}
	m = match(addr, /^\[([0-9A-Fa-f:.]+)\]:([0-9]+)$/) ?? match(addr, /^([^:]+):([0-9]+)$/);
	let host = m ? m[1] : replace(addr, /^\[|\]$/g, '');
	port = m ? +m[2] : (port || 53);
	if (!(port in [53, params.ports.dns])) return false;
	if (host == '::1') return 6;
	return match(host, /^127\./) || host == 'localhost' ? 4 : false;
}

function router_dns(cfg, params, profile) {
	let dns = cfg.dns ?? {}, tags = [], addresses = [];
	if (type(dns) != 'object') invalid('dns is not an object');
	let servers = dns.servers ?? [];
	if (type(servers) != 'array') invalid('dns.servers is not an array');
	let fake = length(filter(servers, is_fakedns));
	if (params.mode == 'fake-ip' && (!fake || !length(filter(servers, is_regular_dns))))
		die(code_message('fake_ip_dns', 'config: fake-ip requires FakeDNS and a regular DNS server'));
	if (!length(servers)) {
		profile_record(profile, 'dns-passthrough');
		return;
	}
	if (fake == length(servers)) invalid('dns.servers contains only FakeDNS');
	for (let i, s in servers) {
		let family = loopback_family(s, params);
		if (!family) continue;
		let ip = filter(params.wan_dns, (a) => length(iptoarr(a)) == (family == 6 ? 16 : 4))[0] ?? params.wan_dns[0];
		if (!ip) invalid('no WAN DNS server to replace localhost');
		if (!s?.tag && !dns.tag) dns.tag = DNS_TAG;
		push(tags, s?.tag || dns.tag);
		push(addresses, ip);
		servers[i] = type(s) == 'object' ? {...s, address: ip, port: 53} : ip;
		warn_code(profile, 'dns_localhost', 'localhost DNS replaced with %s', ip);
	}
	if (length(tags)) profile_record(profile, 'uses-wan-dns');
	return {tags: uniq(tags), ip: uniq(addresses)};
}

// Provider standard: the direct-DNS and proxy-DNS servers, only by their
// tags xwrt-dns-to-direct and xwrt-dns-to-proxy.
function dns_routes(servers) {
	let regular = filter(arr(servers), is_regular_dns), found = {};
	for (let kind in ['direct', 'proxy'])
		found[kind] = filter(regular, (s) => tag_is(s, 'xwrt-dns-to-' + kind))[0];
	return found;
}

// Provider standard: a site line to direct needs xwrt-dns-to-direct, one to a
// server or group xwrt-dns-to-proxy (kinds: those missing). Without it the
// line is skipped as if not typed; of a list link only its sites are.
function skip_untagged_sites(entries, kinds) {
	for (let e in entries) {
		let kind = e.target == 'direct' ? 'direct' : e.target == 'core' ? null : 'proxy';
		if (e.error || !(kind in kinds)) continue;
		if (e.kind == 'site') e.error = 'site_tags';
		else if (e.kind == 'url') e.skip_sites = true;
	}
}

// A provider DNS server entry for our domains, placed before the provider's.
function dns_copy(s, domains) {
	return {...(type(s) == 'object' ? s : {address: s}), domains, skipFallback: true};
}

const FAKE_LIMIT = 10000;
// Of names written by lists.sh lists_site_rows (lowercase).
const HOST_CHARS = 'abcdefghijklmnopqrstuvwxyz0123456789_-.';
// Addresses of one routing rule of My rules, typed or fetched.
const RULE_IPS_LIMIT = 10000;
// Reserved targets: never a provider tag.
const RULE_WORDS = ['direct', 'core'];
const TPROXY_INS = ['xraywrt-tproxy4', 'xraywrt-tproxy6'];

// Spec 11: one Xray domain per line, no prefix = domain:, # comments.
function fake_entry(line) {
	let m = match(line, /^([a-z]+):(.*)$/), kind = m ? m[1] : 'domain', v = m ? m[2] : line;
	switch (kind) {
	case 'domain': case 'full':
		let h = host_name(v);
		return h ? kind + ':' + h : null;
	case 'geosite': case 'keyword':
		return match(v, /^[^ \t\n:]+$/) ? kind + ':' + v : null;
	case 'regexp':
		return length(v) ? line : null;
	case 'ext':
		return match(v, /^[^ \t\n:]+:[^ \t\n:]+$/) ? line : null;
	}
	return null;
}

// A provider tag that My rules can name: a proxy outbound or a balancer whose
// tag is a single word that is not reserved. The direct exit is the word
// `direct`, not a target of its own; a balancer of the same tag still is.
function rule_targets(cfg, direct) {
	let tags = [], reserved = [];
	let take = (tag, exit) => {
		if (type(tag) != 'string') return;
		if (tag in RULE_WORDS || tag == exit) {
			if (!(tag in reserved)) push(reserved, tag);
		} else if (tag != '' && !match(tag, /[[:space:]#]/) && !is_reserved(tag) && !(tag in tags)) {
			push(tags, tag);
		}
	};
	for (let ob in cfg.outbounds)
		if (type(ob) == 'object' && !(protocol_of(ob) in ['freedom', 'blackhole', 'dns', 'ntp'])) take(ob.tag, direct?.tag);
	for (let b in arr(cfg.routing?.balancers))
		if (type(b) == 'object') take(b.tag);
	return {tags, reserved: filter(reserved, (tag) => !(tag in tags))};
}

// Return canonical decimal port syntax, distinct from an omitted qualifier.
function selector_ports(text) {
	let ports = [];
	for (let part in split(text, ',')) {
		let m = match(part, /^([0-9]+)(-([0-9]+))?$/);
		if (!m || +m[1] < 1 || +(m[3] ?? m[1]) > 65535 || +(m[3] ?? m[1]) < +m[1]) return null;
		push(ports, '' + (+m[1]) + (m[3] != null ? '-' + (+m[3]) : ''));
	}
	return join(',', ports);
}

function selector_text(e) {
	return e.value + (e.ports || e.proto ? ';' + e.ports : '') + (e.proto ? ';' + e.proto : '');
}

function address_selector(word) {
	let parts = split(word, ';'), value = parts[0], ports = '', proto = parts[2] ?? '';
	if (length(parts) > 3 || (length(parts) == 3 && !(proto in ['tcp', 'udp']))) return null;
	if (length(parts) == 2 || parts[1]) {
		ports = selector_ports(parts[1]);
		if (ports == null) return null;
	}
	// iptoarr stops at NUL, so the prefix length must too. No regexp: every list row comes here.
	let address = index(value, '\x00') < 0 ? value : split(value, '\x00')[0], slash = rindex(address, '/');
	let digits = slash >= 0 ? substr(address, slash + 1) : '';
	let m = length(digits) && trim(digits, '0123456789') == '', bits = m ? +digits : null;
	let addr = iptoarr(m ? substr(address, 0, slash) : address);
	if (addr) {
		if (bits != null && bits > length(addr) * 8) return null;
		return {kind: 'ip', value: arrtoip(addr) + (bits != null ? '/' + bits : ''), ports, proto, family: length(addr) == 4 ? 'ip' : 'ip6'};
	}
	// A link needs a path: https://youtube.com is a site, written without the scheme.
	// The prefix test first: this regexp is slow and every site row of a list comes here.
	if (substr(value, 0, 4) == 'http' && match(value, /^https?:\/\/[^\/;[:space:][:cntrl:]]+\/[^;[:space:][:cntrl:]]+$/)) return {kind: 'url', value, ports, proto};
	return null;
}

function rule_what(word) {
	let selector = address_selector(word);
	if (selector) return selector;
	// 1.2.3.4-1.2.3.9 is a mistyped address, not a site.
	if (match(split(word, ';')[0], /^[0-9.-]+$/)) return null;
	// A regexp may contain ';': it takes no ports or protocol.
	let parts = substr(word, 0, 7) == 'regexp:' ? [word] : split(word, ';'), site = fake_entry(parts[0]);
	if (site == null) return null;
	if (length(parts) == 1) return {kind: 'site', value: site, ports: '', proto: ''};
	let qualifiers = address_selector('0.0.0.0;' + join(';', slice(parts, 1)));
	return qualifiers ? {kind: 'site', value: site, ports: qualifiers.ports, proto: qualifiers.proto} : null;
}

// Lines of My rules: `<what> [target]`, `#` starts a comment.
function parse_rules(text, tags) {
	let out = [], number = 0;
	for (let raw in split(text ?? '', '\n')) {
		number++;
		let line = trim(replace(raw, /#.*/, ''));
		if (!length(line)) continue;
		let words = split(line, /[ \t]+/), what = rule_what(words[0]);
		let e = {line: number, text: line, ...(what ?? {}), target: words[1] ?? 'core'};
		if (!what || length(words) > 2) e.error = 'bad_entry';
		else if (e.kind == 'site' && (e.ports || e.proto) && e.target == 'core') e.error = 'qualified_domain_core';
		else if (!(e.target in RULE_WORDS) && !(e.target in tags)) e.error = 'unknown_target';
		push(out, e);
	}
	return out;
}

function geo_file(f) {
	if (type(f) != 'string' || !match(f, /^[A-Za-z0-9_][A-Za-z0-9._-]*\.dat$/))
		invalid(sprintf('geodata file "%s" is invalid', f ?? ''));
	return f;
}

// v: one rule or an array of rules.
function geo_walk(v, refs) {
	if (type(v) == 'array') {
		for (let x in v) geo_walk(x, refs);
	} else if (type(v) == 'string') {
		// Prefix test first: every site of My rules comes here up to three times.
		let p = substr(v, 0, 4);
		if (p != 'geos' && p != 'geoi' && p != 'ext:' && p != 'ext-' && ord(p) != 33) return;
		// The core negates IP rules only: "!geosite:x" is plain text to it.
		let m = match(v, /^(geosite):|^!*(geoip):/), f = m ? (m[1] || m[2]) + '.dat' : null;
		if (!f && (m = match(v, /^(ext-domain|ext-site|!*ext(-ip)?):([^:]*):/))) f = geo_file(m[3]);
		if (f && !(f in refs)) push(refs, f);
	}
}

// Problems of a saved My rules text: bad lines, unknown targets, too many sites and
// rule databases not in files (null: the settings are not known, not checked).
function check_rules(text, tags, files) {
	let errors = [], sites = 0;
	for (let e in parse_rules(text, tags)) {
		let refs = [];
		if (!e.error && e.kind == 'site' && files)
			try { geo_walk(e.value, refs); } catch (err) { e.error = 'bad_entry'; }
		refs = filter(refs, (f) => !(f in files));
		if (e.error) push(errors, {line: e.line, text: e.text, code: e.error, target: e.target});
		// Only saving refuses http://: a saved line keeps its cached list.
		else if (e.kind == 'url' && substr(e.value, 0, 7) == 'http://') push(errors, {line: e.line, text: e.text, code: 'https'});
		else if (length(refs)) push(errors, {line: e.line, text: e.text, code: 'geodata', target: refs[0]});
		else if (e.kind == 'site' && ++sites == FAKE_LIMIT + 1) push(errors, {line: e.line, text: e.text, code: 'limit'});
	}
	return errors;
}

// Addresses, subnets and list links of the usable lines that go direct, or all others.
function rule_addresses(text, tags, direct) {
	return map(filter(parse_rules(text, tags), (e) => !e.error && e.kind != 'site' && (e.target == 'direct') == direct), selector_text);
}

// A tag can use cached rows directly or be shadowed by a direct/core list.
function rule_routed_urls(text, tags) {
	let entries = filter(parse_rules(text, tags), (e) => !e.error && e.kind != 'site');
	if (!length(filter(entries, (e) => !(e.target in RULE_WORDS)))) return [];
	return uniq(map(filter(entries, (e) => e.kind == 'url'), (e) => e.value));
}

// Site rows of fetched lists (lists.sh lists_site_rows) act as if typed on
// the link's line, after its addresses. A link with ports or a protocol to
// core cannot take sites, nor one marked skip_sites (skip_untagged_sites):
// one error entry stands for all of them. include:
// rows are not followed: one error entry per list says it is incomplete.
// At most FAKE_LIMIT site rows are read from all lists together: the
// rest is over the site limit, so a big list cannot exhaust the router.
function list_sites(entries, remote, readfile) {
	let out = [], cache = {}, left = FAKE_LIMIT;
	for (let e in entries) {
		push(out, e);
		let path = e.kind == 'url' && !e.error ? remote?.[e.value] : null;
		if (!path) continue;
		let no_sites = e.skip_sites || ((e.ports || e.proto) && e.target == 'core');
		let list = cache[path], seen = list != null;
		if (!list || (list.partial && !no_sites)) {
			// Read one row past what is left, to know that the limit cut it;
			// past the limit no site of a list applies, so it is not read.
			// A link that cannot take sites needs only the first: a later link reads on.
			let cap = no_sites ? 0 : left;
			// addresses: the list may hold address rows (an unread one may).
			list = cache[path] = {include: false, sites: [], partial: no_sites, addresses: cap < 0};
			for (let line in cap < 0 ? [] : split(readfile(path) ?? '', '\n')) {
				// An address row has its first ':' at index 4 at most (each_address); of site rows only full: has.
				let colon = index(line, ':');
				if (!list.addresses && length(line) && (colon < 4 || (colon == 4 && substr(line, 0, 5) != 'full:'))) list.addresses = true;
				if (substr(line, 0, 8) == 'include:') list.include = true;
				else if (length(list.sites) <= cap) {
					let i = colon, kind = i > 0 ? substr(line, 0, i) : null, v = substr(line, i + 1), site;
					// Names were checked when the cache was written: a damaged one
					// still holds only host name characters, which the core accepts.
					if (kind == 'domain' || kind == 'full') site = length(v) && trim(v, HOST_CHARS) == '' ? line : null;
					else if (kind == 'keyword' || kind == 'regexp') site = fake_entry(line);
					if (site != null) push(list.sites, site);
				}
			}
			if (list.include && !seen) push(out, {...e, kind: 'site', error: 'list_include'});
		}
		e.addresses = list.addresses;
		let sites = list.sites;
		if (length(sites) && no_sites) push(out, {...e, kind: 'site', error: e.skip_sites ? 'site_tags' : 'list_sites_core'});
		else for (let site in sites) {
			if (left-- <= 0) { push(out, {...e, kind: 'site', error: 'limit'}); break; }
			push(out, {...e, kind: 'site', value: site});
		}
	}
	return out;
}

// Every list link of My rules, whatever its target: its cache stays.
function rule_urls(text) {
	return uniq(map(filter(parse_rules(text, []), (e) => e.kind == 'url' && (e.error == null || e.error == 'unknown_target')), (e) => e.value));
}

// Both renderers consume the same expanded selector: list rows take the URL's
// qualifiers. Rows with their own are of old caches and are skipped.
function each_address(e, remote, readfile, visit) {
	if (e.kind != 'url') { visit(e); return; }
	let path = remote?.[e.value];
	for (let line in split(path ? readfile(path) ?? '' : '', '\n')) {
		// Skip most site rows (domain:, keyword:..., not full:) fast: an IPv6 group has at most 4 digits.
		let row = index(line, ';') < 0 && index(line, ':') <= 4 ? address_selector(line) : null;
		if (row?.kind != 'ip') continue;
		row.ports = e.ports;
		row.proto = e.proto;
		if (!visit(row)) break;
	}
}

// Sniffing can replace real packet destinations before named IP routing.
function sniff_overrides(sniffing, row) {
	if (!(row.ports || row.proto) || sniffing?.enabled != true || sniffing.routeOnly == true) return false;
	let types = sniff_types(sniffing);
	return ((!row.proto || row.proto == 'tcp') && ('http' in types || 'tls' in types)) ||
		((!row.proto || row.proto == 'udp') && 'quic' in types);
}

// Expand and cap named-target runs identically for Xray and nft.
function expand_address_run(run, remote, readfile, sniffing) {
	let rows = [], seen = {}, urls = {}, capped = !(run.target in RULE_WORDS);
	for (let e in run.items) {
		if (e.kind == 'url') {
			let key = selector_text(e);
			if (urls[key]) continue;
			urls[key] = true;
		}
		each_address(e, remote, readfile, (row) => {
			if (capped && sniff_overrides(sniffing, row)) { run.rejected = true; return true; }
			let key = selector_text(row);
			if (seen[key]) return true;
			seen[key] = true;
			push(rows, row);
			return !capped || length(rows) <= RULE_IPS_LIMIT;
		});
		if (capped && length(rows) > RULE_IPS_LIMIT) break;
	}
	return rows;
}

// Expand before claiming; return whether a surviving selector requires ordered policy.
function prepare_address_run(run, remote, readfile, sniffing) {
	run.rows = expand_address_run(run, remote, readfile, sniffing);
	if (!(run.target in RULE_WORDS) && length(run.rows) > RULE_IPS_LIMIT) {
		run.oversized = true;
		run.rejected = true;
		run.rows = [];
	}
	for (let row in run.rows) if (row.ports || row.proto) return true;
	return false;
}

// Keep run boundaries identical for core and packet policy. Every site row is
// written as it is: the user's lines are not optimised, a repeat included.
function group_rule_runs(entries, on_error, on_limit) {
	let runs = [], sites = 0;
	for (let e in entries) {
		if (e.error && e.error != 'limit') { if (on_error) on_error(e); continue; }
		let kind = e.kind == 'site' ? 'site' : 'ip';
		// The error limit: list_sites read no more rows.
		if (kind == 'site' && (e.error || sites++ >= FAKE_LIMIT)) {
			if (on_limit) on_limit(e);
			continue;
		}
		let last = runs[-1];
		if (last && last.kind == kind && last.target == e.target && (kind != 'site' || (last.ports == e.ports && last.proto == e.proto))) push(last.items, e);
		else push(runs, {kind, target: e.target, ports: e.ports, proto: e.proto, items: [e]});
	}
	return runs;
}

// A run of sites that go direct without ports or protocol: core mode ignores
// them when the provider's sniffing cannot recognize them.
function direct_sites(r) {
	return r.kind == 'site' && r.target == 'direct' && !r.ports && !r.proto;
}

// An ordered packet policy is needed only when the expanded input contains a
// selector. Plain legacy lists retain their direct-before-intercept policy.
// skip_direct and skip_sites repeat the filters of own_rules, so the runs are the same.
function rule_packet_addresses(text, tags, remote, readfile, sniffing, skip_direct, skip_sites) {
	let entries = parse_rules(text, tags);
	if (skip_direct) entries = filter(entries, (e) => e.target != 'direct');
	// Without ports or protocol only a named run over RULE_IPS_LIMIT rows (skipped) gives rows:
	// if all named address rows together are at most RULE_IPS_LIMIT, there is nothing to read.
	let addresses = filter(entries, (e) => !e.error && e.kind != 'site');
	if (!length(filter(addresses, (e) => e.ports || e.proto))) {
		let count = 0;
		for (let e in addresses) if (!(e.target in RULE_WORDS) && count <= RULE_IPS_LIMIT) each_address(e, remote, readfile, () => ++count <= RULE_IPS_LIMIT);
		if (count <= RULE_IPS_LIMIT) return [];
	}
	if (type(sniffing) == 'function') sniffing = sniffing();
	skip_untagged_sites(entries, skip_sites ?? []);
	entries = list_sites(entries, remote, readfile);
	let runs = group_rule_runs(entries, null, null);
	let rows = [], seen = {}, ordered = false, skipped = false, plain = [];
	for (let run in runs) {
		if (run.kind != 'ip') continue;
		// A core or direct run without ports or protocol can neither order nor skip: read it only when needed.
		if (run.target in RULE_WORDS && !length(filter(run.items, (e) => e.ports || e.proto))) { push(plain, run); continue; }
		if (prepare_address_run(run, remote, readfile, sniffing)) ordered = true;
		if (run.rejected) skipped = true;
	}
	if (!ordered && !skipped) return [];
	for (let run in plain) prepare_address_run(run, remote, readfile, sniffing);
	let packet_runs = filter(runs, (run) => run.kind == 'ip');
	if (!ordered) packet_runs = [...filter(packet_runs, (run) => run.target == 'direct'), ...filter(packet_runs, (run) => run.target != 'direct')];
	for (let run in packet_runs) for (let row in run.rows) {
		let key = selector_text(row);
		if (seen[key]) continue;
		seen[key] = true;
		push(rows, [run.target == 'direct' ? 'direct' : 'proxy', row.family, row.value, row.ports, row.proto]);
	}

	if (skipped && !length(rows)) return [['# skipped oversized run']];
	return ordered || skipped ? rows : [];
}

// Xray has no rule that resumes provider routing. Subtract preceding core
// and direct tuples from later tag rules; the untouched provider rules then
// choose the outbound for core, and nft remains responsible for bypass.
const NIBBLE_BITS = ['0000', '0001', '0010', '0011', '0100', '0101', '0110', '0111',
	'1000', '1001', '1010', '1011', '1100', '1101', '1110', '1111'];

function address_prefix(value) {
	let parts = split(value, '/'), addr = iptoarr(parts[0]), bits = '';
	for (let byte in addr) bits += NIBBLE_BITS[byte >> 4] + NIBBLE_BITS[byte & 15];
	return substr(bits, 0, parts[1] != null ? +parts[1] : length(bits));
}

function prefix_address(prefix, family) {
	let width = family == 'ip' ? 32 : 128, bytes = [];
	for (let i = 0; i < width; i += 8) {
		let chunk = substr(prefix, i, 8);
		push(bytes, length(chunk) ? int(chunk, 2) << (8 - length(chunk)) : 0);
	}
	return arrtoip(bytes) + (length(prefix) < width ? '/' + length(prefix) : '');
}

// Stands for an omitted port qualifier: a typed one starts at 1.
const ALL_PORTS = '0-65535';

function port_ranges(ports) {
	return map(split(ports, ','), (p) => {
		let bounds = split(p, '-');
		return [+bounds[0], +(bounds[1] ?? bounds[0])];
	});
}

// Return the ports without the excluded ones: '' if none is left, the same text if none was cut.
function subtract_ports(ports, excluded) {
	if (excluded == ALL_PORTS) return '';
	let left = port_ranges(ports), changed = false;
	for (let cut in port_ranges(excluded)) {
		let lo = cut[0], hi = cut[1], rest = [];
		for (let part in left) {
			let a = part[0], b = part[1];
			if (hi < a || lo > b) { push(rest, part); continue; }
			changed = true;
			if (a < lo) push(rest, [a, lo - 1]);
			if (hi < b) push(rest, [hi + 1, b]);
		}
		left = rest;
	}
	return changed ? join(',', map(left, (r) => r[0] == r[1] ? '' + r[0] : r[0] + '-' + r[1])) : ports;
}

// One list per family and protocol of "<prefix bits> <ports>" texts. Sorted, a prefix
// comes right before all prefixes inside it, because a space sorts before the digits.
function add_address_shadow(shadows, row) {
	let entry = address_prefix(row.value) + ' ' + (row.ports || ALL_PORTS);
	for (let proto in (row.proto ? [row.proto] : ['tcp', 'udp'])) push(shadows[row.family + proto] ??= [], entry);
}

// Cut list[lo] to list[hi - 1], the shadows inside bits, from the ports of prefix. Return the
// ports left if they are the same for all of bits; else push address, ports pairs and return null.
function unshadowed_prefix(out, list, lo, hi, bits, ports, prefix, family) {
	let depth = length(bits);
	for (; lo < hi && ports && ord(list[lo], depth) == 32; lo++) ports = subtract_ports(ports, substr(list[lo], depth + 1));
	if (lo == hi || !ports) return ports;
	let mid = lo, end = hi;
	while (mid < end) {
		let i = (mid + end) >> 1;
		if (ord(list[i], depth) == 48) mid = i + 1; else end = i;
	}
	if (depth < length(prefix)) {
		let one = ord(prefix, depth) == 49;
		return unshadowed_prefix(out, list, one ? mid : lo, one ? hi : mid, substr(prefix, 0, depth + 1), ports, prefix, family);
	}
	let left = unshadowed_prefix(out, list, lo, mid, bits + '0', ports, prefix, family);
	if (left) push(out, prefix_address(bits + '0', family), left);
	let right = unshadowed_prefix(out, list, mid, hi, bits + '1', ports, prefix, family);
	// Equal halves merge again, so shadows of other ports do not fragment a rule.
	if (left != null && left == right) {
		if (left) { pop(out); pop(out); }
		return left;
	}
	if (right) push(out, prefix_address(bits + '1', family), right);
	return null;
}

// Return the parts of a row outside the shadows by protocol, or null if no shadow cuts it.
function unshadowed_address(shadows, row) {
	if (!length(shadows)) return null;
	let prefix = address_prefix(row.value), ports = row.ports || ALL_PORTS, parts = {}, changed = false;
	for (let proto in (row.proto ? [row.proto] : ['tcp', 'udp'])) {
		let list = shadows[row.family + proto] ?? [], out = parts[proto] = [];
		let left = unshadowed_prefix(out, list, 0, length(list), '', ports, prefix, row.family);
		if (left) push(out, row.value, left);
		if (left != ports) changed = true;
	}
	return changed ? parts : null;
}

function address_route_rules(rows, shadows, ref, tag, nonpacket) {
	let groups = {}, rules = [];
	// shortcut: sorts again for each named run, 1 ms per 10,000 rows; keep the runs apart if many alternate.
	for (let family, list in shadows) sort(list);
	for (let row in rows) {
		let parts = unshadowed_address(shadows, row);
		if (parts && !row.ports && !row.proto) push(rules, {ip: [row.value], inboundTag: nonpacket});
		for (let proto, pairs in parts ?? {[row.proto]: [row.value, row.ports]}) {
			for (let i = 0; i < length(pairs); i += 2) {
				let ip = pairs[i], ports = pairs[i + 1] == ALL_PORTS ? '' : pairs[i + 1], key = ports + ';' + proto;
				let group = groups[key];
				if (!group) {
					let rule = {ip: []};
					if (ports) rule.port = ports;
					if (proto) rule.network = proto;
					// Packet selectors must not be applied to Xray's own DNS queries.
					if (ports || proto) rule.inboundTag = TPROXY_INS;
					push(rules, rule);
					group = groups[key] = {rule, seen: {}};
				}
				if (group.seen[ip]) continue;
				group.seen[ip] = true;
				push(group.rule.ip, ip);
			}
		}
	}
	return map(rules, (rule, i) => ({...rule, ...ref, ruleTag: i ? tag + '-' + (i + 1) : tag}));
}

// My rules (spec 11): the own lines of the router, in order. Adjacent lines
// with the same target and kind make one run, so a run is one DNS server
// entry and one routing rule and first-match order is that of the lines.
// Returns the DNS entries and routing rules for the generator.
function own_rules(cfg, params, api, profile, sniffing, sniff, direct) {
	let found = rule_targets(cfg, direct), balancers = map(arr(cfg.routing?.balancers), (b) => b?.tag);
	for (let tag in found.tags) profile_record(profile, 'rules-target', tag);
	for (let tag in found.reserved) profile_record(profile, 'rules-reserved', tag);
	let text = params.rules_file ? api.readfile(params.rules_file) : null;
	let missing = [];
	let entries = parse_rules(text, found.tags);
	// Lines missing from the config, by number: the result of a save names them (lists_apply).
	let skips = {}, skip = (e, code) => { skips['' + e.line] ??= [code, e.text]; };
	if (params.direct_only) entries = filter(entries, (e) => e.target == 'direct');
	// Skip before reading list sites, so skipped ones do not use up the row bound.
	let skip_direct = !direct && length(filter(entries, (e) => !e.error && e.target == 'direct'));
	if (skip_direct) {
		profile_record(profile, 'skip-direct', 1);
		entries = filter(entries, (e) => {
			if (e.error || e.target != 'direct') return true;
			skip(e, 'direct_missing');
			return false;
		});
	}
	let servers = cfg.dns?.servers ?? [], skipped = [];
	skip_untagged_sites(entries, filter(['direct', 'proxy'], (kind) => !dns_routes(servers)[kind]));
	entries = list_sites(entries, params.rules_remote, api.readfile);
	// Provider standard: in core, own FakeDNS copies need the provider's
	// FakeDNS server and FakeDNS sniffing to map fake addresses back.
	let fake_ip = params.mode == 'fake-ip', fake_src = filter(arr(servers), is_fakedns)[0];
	let core_fake = !fake_ip && fake_src != null && length(filter(split(sniff, ','), (s) => s in ['fakedns', 'fakedns+others'])) > 0;
	// UX 4.2: sniffing must recognize direct sites in core. Fake-IP answers
	// these names with real addresses, so they never reach the core.
	let recognizes = core_fake || length(filter(split(sniff, ','), (s) => s in ['http', 'tls', 'quic'])) > 0;
	let limited = false;
	let runs = group_rule_runs(entries, (e) => {
		if (e.error == 'unknown_target') {
			skip(e, 'rules_target_missing');
			if (!(e.target in missing)) push(missing, e.target);
		} else if (e.error == 'site_tags') {
			let kind = e.target == 'direct' ? 'direct' : 'proxy';
			skip(e, 'rules_' + kind + '_tags');
			if (!(kind in skipped)) push(skipped, kind);
		} else if (e.error == 'list_sites_core') {
			skip(e, 'rules_list_sites_core');
			warn_code(profile, 'rules_list_sites_core', 'My rules: line %s: the sites of this list are skipped; for sites with ports or a protocol, add direct or a named target', e.line);
		} else if (e.error == 'list_include') {
			let host = match(e.value, /^https?:\/\/([^\/?#]*@)?(\[[^\]]*\]|[^\/?#:]*)/)?.[2];
			warn_code(profile, 'rules_list_include', 'The list on line %s (%s) refers to other lists (include:). They are not read, so the list is incomplete.', e.line, trim(host, '[]'));
		} else {
			skip(e, 'rule_ignored');
			warn_code(profile, 'rule_ignored', 'My rules: line %s "%s" ignored', e.line, e.text);
		}
	}, (e) => {
		skip(e, 'rules_limit');
		if (!limited) warn_code(profile, 'rules_limit', 'My rules has more than %s sites, the rest is ignored', FAKE_LIMIT);
		limited = true;
	});
	let no_sniffing = !fake_ip && !recognizes && length(filter(runs, direct_sites)) > 0;
	if (no_sniffing) runs = filter(runs, (r) => {
		if (!direct_sites(r)) return true;
		for (let e in r.items) skip(e, 'direct_no_sniffing');
		return false;
	});
	if (length(missing)) warn_code(profile, 'rules_target_missing', 'My rules: the targets %s cannot be used, their lines are skipped; use a server or group from the subscription, or direct', join(', ', missing));
	// rule_packet_addresses repeats the skip; without xwrt-direct no direct line is left here.
	for (let kind in skipped) profile_record(profile, 'skip-sites', kind);
	if ('direct' in skipped)
		warn_code(profile, 'rules_direct_tags', 'Sites and IP addresses: direct lines for sites are skipped: the configuration has no xwrt-dns-to-direct.');
	if ('proxy' in skipped)
		warn_code(profile, 'rules_proxy_tags', 'Sites and IP addresses: lines that send sites to a server or group are skipped: the configuration has no xwrt-dns-to-proxy.');
	let bootstrap = router_dns(cfg, params, profile);
	if (!direct && (skip_direct || params.mode == 'fake-ip' || length(filter(servers, is_fakedns))))
		warn_code(profile, 'direct_missing', 'The configuration has no xwrt-direct outbound: direct rules are not applied, direct devices use the VPN for sites from the lists.');
	if (no_sniffing) warn_code(profile, 'direct_no_sniffing', 'direct domains ignored: the provider config has no sniffing');
	// After router_dns: a copy takes its replacement of localhost.
	let routes = dns_routes(servers);
	let shadows = {}, ordered = false, claimed = {}, last_named = -1;
	// Only a named run that can have address rows (typed, or a list that holds some) counts.
	for (let i, run in runs)
		if (run.kind == 'ip' && !(run.target in RULE_WORDS) && length(filter(run.items, (e) => e.kind != 'url' || e.addresses))) last_named = i;
	// Claim each run immediately so repeated lists do not retain duplicate rows.
	for (let i, run in runs) {
		if (run.kind != 'ip') continue;
		// Rows of a core or direct run only claim and shadow rows of later named runs,
		// and only one with ports or protocol makes the policy ordered.
		if (i > last_named && run.target in RULE_WORDS && !length(filter(run.items, (e) => e.ports || e.proto))) { run.rows = []; continue; }
		if (prepare_address_run(run, params.rules_remote, api.readfile, sniffing)) ordered = true;
		if (run.rejected && !run.oversized) {
			profile_record(profile, 'rules-sniff-skipped-target', run.target);
			warn_code(profile, 'rules_sniff_override', 'My rules: qualified named address selectors incompatible with sniffing are skipped');
			for (let e in run.items)
				if ((e.kind != 'url' || e.addresses) && sniff_overrides(sniffing, e)) skip(e, 'rules_sniff_override');
		}
		run.rows = filter(run.rows, (row) => {
			let key = selector_text(row);
			if (claimed[key]) return false;
			claimed[key] = true;
			return true;
		});
	}
	let dns = [], rules = [], direct_count = 0, fake_count = 0;
	let nonpacket;
	for (let i, run in runs) {
		let values = map(run.items, (e) => e.value), tag = sprintf('xraywrt-rule-%d', i + 1), ref;
		if (run.target == 'direct') ref = {outboundTag: direct.tag};
		else if (run.target in balancers) ref = {balancerTag: run.target};
		else ref = {outboundTag: run.target};
		if (run.kind == 'site') {
			if (run.ports || run.proto) {
				let rule = {domain: values, inboundTag: TPROXY_INS, ...ref, ruleTag: tag};
				if (run.ports) rule.port = run.ports;
				if (run.proto) rule.network = run.proto;
				push(rules, rule);
				continue;
			}
			if (run.target == 'direct') direct_count += length(values);
			let fake = run.target == 'core' ? fake_ip : run.target == 'direct' ? core_fake : fake_ip || core_fake;
			let resolver = run.target == 'core' ? null : run.target == 'direct' ? routes.direct : routes.proxy;
			if (fake) {
				fake_count += length(values);
				// Internal lookups skip FakeDNS and must reach the next entry.
				let entry = dns_copy(fake_src, values);
				delete entry.finalQuery;
				push(dns, entry);
			}
			// finalQuery: a matched name never falls through to another server.
			if (resolver != null) push(dns, {...dns_copy(resolver, values), finalQuery: true});
			if (run.target != 'core') push(rules, {domain: values, ...ref, ruleTag: tag});
		} else if (run.target in RULE_WORDS) {
			// Only a later named run reads the shadows.
			if (ordered && i < last_named) for (let row in run.rows) add_address_shadow(shadows, row);
		} else if (run.oversized) {
			// A list that grew must not stop the start: skip the rule, tell Home.
			for (let e in run.items) skip(e, 'rules_too_large');
			warn_code(profile, 'rules_too_large', 'My rules: the rule "%s" has more than %s addresses and is skipped', run.target, RULE_IPS_LIMIT);
		} else {
			// Before router_inbounds: the router's packet inbounds are not in the list.
			if (!nonpacket) nonpacket = source_tags(cfg);
			push(rules, ...address_route_rules(run.rows, shadows, ref, tag, nonpacket));
		}
	}
	profile_record(profile, 'direct-domains', direct_count);
	let numbers = sort(map(keys(skips), (n) => +n));
	if (length(numbers)) profile_record(profile, 'skipped-rules', sprintf('%J', {count: length(numbers),
		rows: map(slice(numbers, 0, 5), (n) => ({line: n, code: skips['' + n][0], text: profile_field(skips['' + n][1], 200)}))}));
	return {dns, rules, fake_count, bootstrap};
}

function router_fakedns(cfg, params, own, profile) {
	let servers = cfg.dns?.servers ?? [], provided = 0;
	for (let s in servers)
		if (is_fakedns(s)) provided += length(arr(s?.domains));
	profile_record(profile, 'provider-fake-domains', provided);
	profile_record(profile, 'fake-domains', own.fake_count + provided);
	if (length(own.dns)) cfg.dns.servers = [...own.dns, ...servers];
	let fake = length(filter(servers, is_fakedns)) > 0;
	profile_record(profile, 'fake-enabled', fake ? 1 : 0);
	if (!fake) return null;
	// Leave automatic pool sizing to Ferrum. nft and the stale-IP guard
	// need the complete CIDRs, not just the number of allocated addresses.
	let pools = cfg.fakeDns;
	if (pools == null) {
		let strategy = match(lc(cfg.dns.queryStrategy ?? 'UseIP'), /^use(ipv?|_ipv?|_ip_v|-ipv?|-ip-v)([46])$/);
		pools = [];
		if (strategy?.[2] != '6') push(pools, {ipPool: params.fakeip_range});
		if (strategy?.[2] != '4') push(pools, {ipPool: params.fakeip_range6});
	}
	if (type(pools) != 'array') pools = [pools];
	if (!length(pools)) invalid('invalid FakeDNS pool');
	let ranges = {ip: [], ip6: []};
	for (let pool in pools) {
		let value = pool?.ipPool;
		if (type(value) != 'string' || has_control(value) || !match(value, /^[0-9a-fA-F:.]+\/[0-9]+$/)) invalid('invalid FakeDNS pool');
		let row = address_selector(value);
		if (!row) invalid('invalid FakeDNS pool');
		push(ranges[row.family], row.value);
	}
	for (let family, values in ranges) {
		if (length(values)) profile_record(profile, 'fake-' + family, join(' ', uniq(values)));
	}
	return uniq([...ranges.ip, ...ranges.ip6]);
}

// Fields the core reads as a list of geodata rules, by the object or array that holds
// them, in lowercase (the core ignores key case). One string there is a comma-separated list.
const GEO_LISTS = {
	rules: ['domain', 'domains', 'ip', 'source', 'sourceip', 'localip'],
	servers: ['domains', 'expectedips', 'expectips', 'unexpectedips'],
	sniffing: ['domainsexcluded', 'ipsexcluded'],
	finalrules: ['ip'],
	firewall: ['ip']
};
// Rules elsewhere in inbounds and outbounds (finalmask filters, REALITY fallback): split only
// forceFallbackIps, whose type in the core is not known; a missed reference is worse than an extra one.
const GEO_KEYS = ['ip', 'domain', 'blockedsourceips', 'allowedsourceips'];
function geo_fields(v, refs, parent) {
	if (type(v) == 'array') {
		for (let x in v) geo_fields(x, refs, parent);
	} else if (type(v) == 'object') {
		for (let k, x in v) {
			k = lc(k);
			if (k in GEO_LISTS[parent] || k == 'forcefallbackips') geo_walk(type(x) == 'string' ? split(x, ',') : x, refs);
			else if (k in GEO_KEYS) geo_walk(x, refs);
			else if (!(k in DATA_KEYS)) geo_fields(x, refs, k);
		}
	}
}

function geodata_user_assets(cfg, params, profile) {
	let entries = params.geodata_asset ?? [], own_names = [];
	for (let entry in entries) {
		let m = type(entry) == 'string' ? match(entry, /^([A-Za-z0-9_][A-Za-z0-9._-]*\.dat)=(https:\/\/[^[:space:][:cntrl:]]+)$/) : null;
		if (!m || !match(m[2], /^https:\/\/[^\/[:space:]?#]+/)) {
			warn_code(profile, 'geodata_entry', 'geodata asset: invalid entry, expected NAME.dat=https://URL');
			continue;
		}
		let g = cfg.geodata;
		if (length(filter(g?.assets ?? [], (a) => a?.file == m[1]))) {
			let own = m[1] in own_names;
			if (own) warn_code(profile, 'geodata_duplicate', 'geodata %s: duplicate file name, entry skipped', m[1]);
			else warn_code(profile, 'geodata_collision', 'geodata %s: the subscription already has a file with this name, rename yours', m[1]);
			continue;
		}
		if (g == null) cfg.geodata = g = {};
		if (g.assets == null) g.assets = [];
		push(g.assets, {file: m[1], url: m[2]});
		push(own_names, m[1]);
	}
	if (!cfg.geodata) return;
	if (type(cfg.geodata.cron) == 'string') profile_record(profile, 'geodata-cron', cfg.geodata.cron);
	let interval = params.geodata_interval;
	if (interval == 'never') delete cfg.geodata.cron;
	else if (interval in ['daily', '3days', 'weekly'])
		cfg.geodata.cron = (params.cron_minute ?? 17) + ' 4 ' + (interval == '3days' ? '*/3 * *' : interval == 'weekly' ? '* * 1' : '* * *');
}

// Spec 10: the provider's geodata section stays; the profile lists its
// assets and every file that the config refers to.
function geodata_files(cfg) {
	let refs = [];
	geo_fields(cfg.routing?.rules, refs, 'rules');
	geo_fields(cfg.dns?.servers, refs, 'servers');
	// The core compiles each dns.hosts key as a domain rule.
	if (type(cfg.dns?.hosts) == 'object') geo_walk(keys(cfg.dns.hosts), refs);
	geo_fields(cfg.inbounds, refs);
	geo_fields(cfg.outbounds, refs);
	return sort(refs);
}

function check_geodata(cfg) {
	let g = cfg.geodata;
	if (g == null) return;
	if (type(g) != 'object') invalid('geodata is not an object');
	if (g.assets != null && type(g.assets) != 'array') invalid('geodata.assets is not an array');
}

function geodata_refs(cfg, profile) {
	let g = cfg.geodata;
	if (g != null) {
		for (let a in g.assets ?? []) {
			let f = geo_file(a?.file);
			profile_field(a?.url, false);
			if (type(a.url) != 'string' || !match(a.url, /^https:\/\/[^ \t\n]+$/))
				invalid(sprintf('geodata url "%s" is not https', a.url ?? ''));
			profile_record(profile, 'geodata', f, a.url);
		}
	}
	for (let f in geodata_files(cfg)) profile_record(profile, 'geodata-ref', f);
}

function provider_locks(cfg, set, params, profile) {
	if (!params.from_subscription) return;
	for (let key in arr(cfg.xraywrt?.locked)) {
		// Locks name the setting: snake_case, `-` reads as `_`.
		if (type(key) == 'string') key = replace(key, /-/g, '_');
		if (key in ['mode', 'lists_interval'] || (key != 'hide_config' && key in values(BOOL_KEYS))) {
			if (set[key] == null) continue;
			if (key == 'mode') params.mode_override = false;
		} else if (key == 'core_log_level') {
			if (!core_log_level(cfg)) continue;
			params.log_level_override = false;
		} else if (key == 'geodata') {
			params.geodata_asset = [];
			params.geodata_interval = 'provider';
		} else if (key == 'rules') params.direct_only = true;
		else if (key != 'subscription_interval') {
			warn_code(profile, 'setting_ignored', "ignored invalid or unknown setting '%s'", 'locked.' + key);
			continue;
		}
		// The subscription interval header is checked by settings.sh.
		profile_record(profile, 'locked', key);
	}
}

function generate(text, params, api) {
	let profile = [];
	profile_record(profile, 'profile-schema', 1);
	let src = load_source(text, api.parse);
	let cfg = select_profile(src, params.profile ?? '', profile);
	check_identifiers(cfg);
	let set = provider_keys(cfg.xraywrt, profile, params.from_subscription);
	provider_locks(cfg, set, params, profile);
	check_reserved(cfg);
	// Effective mode: the provider's unless UCI provider_override lists it.
	let mode_source = params.mode_override ? 'user' : set.mode != null ? 'provider' : 'auto';
	if (mode_source != 'user') params.mode = set.mode ?? 'core';
	profile_record(profile, 'mode', params.mode);
	profile_record(profile, 'mode-source', mode_source);
	let sniffing = provider_sniffing(cfg);
	let sniff = sniffing?.enabled == true ? join(',', uniq(sniff_types(sniffing))) : '';
	profile_record(profile, 'sniff', (sniff || '0'));
	if (!sniff && length(filter(arr(cfg.routing?.rules), (r) => r?.domain != null)))
		warn_code(profile, 'provider_no_sniffing', 'the provider config has no sniffing: domain rules see only IP addresses');
	if (type(cfg.observatory) == 'object' || type(cfg.burstObservatory) == 'object')
		for (let b in arr(cfg.routing?.balancers))
			if (b?.strategy?.type in ['leastPing', 'leastLoad'] && type(b.tag) == 'string' && b.tag != '')
				profile_record(profile, 'observe-balancer', b.tag);
	cfg = apply_ownership(cfg, params, profile);
	let hosts = server_hosts(cfg);
	for (let h in hosts) profile_record(profile, 'server-host', h);
	let direct = apply_outbounds(cfg, params, profile);
	let own = own_rules(cfg, params, api, profile, sniffing, sniff, direct);
	let fake = router_fakedns(cfg, params, own, profile), dns_enabled = length(cfg.dns?.servers) > 0;
	check_inbound_ports(cfg, params, fake, dns_enabled);
	push(cfg.inbounds, ...router_inbounds(params, fake, sniffing, dns_enabled));
	cfg.api = router_api(params);
	router_rules(cfg, params, fake, own, direct);
	check_geodata(cfg);
	geodata_user_assets(cfg, params, profile);
	geodata_refs(cfg, profile);
	let warnings = {};
	profile = filter(profile, (line) => {
		if (substr(line, 0, 5) != 'warn ') return true;
		if (warnings[line]) return false;
		warnings[line] = true;
		return true;
	});
	return {config: cfg, profile};
}

// Before the first successful runtime build there may be no cached profile.
// Only asked while a subscription is active: hide-config of a hand-entered config is ignored.
function config_hidden(text, want, api) {
	let src = load_source(text, api.parse);
	// Raw reads and edits cover the entire source, not just the running profile.
	for (let cfg in (want == null ? src.list : [select_profile(src, want, [])]))
		if (bool_of(cfg?.xraywrt?.['hide-config']) == '1') return true;
	return false;
}

// Spec 5.3: names of the profiles of an array source (object: none). A name with
// control bytes is not offered: UCI output would read a newline in it as another setting.
function profiles(text, api) {
	let src = load_source(text, api.parse);
	if (!src.array || profile_named(src, pinned_name(src))) return [];
	return filter(profile_names(src.list), (name) => type(name) == 'string' && name != '' && !has_control(name));
}

function equal_config(a, b) {
	if (type(a) != type(b)) return false;
	if (type(a) != 'array' && type(a) != 'object') return a == b;
	if (length(a) != length(b)) return false;
	for (let k, v in a)
		if ((type(a) == 'object' && !(k in b)) || !equal_config(v, b[k])) return false;
	return true;
}

// AddRule replaces rules/balancers, not router settings such as domainStrategy.
function diff_sections(old, next) {
	for (let k in uniq([...keys(old), ...keys(next)]))
		if (!(k in ['outbounds', 'routing']) && (!(k in old) || !(k in next) || !equal_config(old[k], next[k]))) return 'restart';
	// Untagged/duplicate handlers and a different default cannot be replayed by tag.
	for (let cfg in [old, next]) {
		let tags = [];
		for (let ob in cfg.outbounds ?? []) {
			if (type(ob.tag) != 'string' || ob.tag == '' || has_control(ob.tag) || ob.tag in tags) return 'restart';
			push(tags, ob.tag);
		}
	}
	if (old.outbounds?.[0]?.tag != next.outbounds?.[0]?.tag) return 'restart';
	let a = old.routing ?? {}, b = next.routing ?? {};
	for (let k in uniq([...keys(a), ...keys(b)]))
		if (!(k in ['rules', 'balancers']) && (!(k in a) || !(k in b) || !equal_config(a[k], b[k]))) return 'restart';
	return 'hot';
}

// `add` keeps candidate order: when the default (first) handler changed,
// rmo clears the core's default and AddOutbound makes the first added
// handler the new default, so it must lead the ado file.
function outbound_delta(old, next) {
	let a = old.outbounds ?? [], b = next.outbounds ?? [];
	return {
		remove: map(filter(a, (o) => !length(filter(b, (n) => equal_config(o, n)))), (o) => o.tag),
		add: filter(b, (n) => !length(filter(a, (o) => equal_config(o, n))))
	};
}

return { generate, config_hidden, profiles, refusal, diff_sections, outbound_delta, code_message, geodata_files, check_rules, rule_addresses, rule_urls, rule_routed_urls, rule_packet_addresses };
