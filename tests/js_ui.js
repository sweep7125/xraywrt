const path = require('path');
const h = require('./js_luci_harness.js');

// E() stub: records nodes. A plain string child would be parsed as HTML by
// LuCI, so the test fails on any non-array children.
function E(tag, attrs, children) {
	if (Array.isArray(attrs) || typeof attrs === 'string') {
		children = attrs;
		attrs = {};
	}
	if (typeof children === 'string')
		throw new Error(`E('${tag}') got a string child: ${children}`);
	if (Array.isArray(children) && children.some(c => c === null))
  throw new Error(`E('${tag}') would render literal null text`);
 const n = { tag, attrs: attrs || {}, children: children || [], listeners: {}, classList: { add() {}, remove() {} } };
 n.click = function() { return this.listeners.click?.(); };
 n.hasAttribute = name => name in n.attrs;
 n.setAttribute = (k, v) => { n.attrs[k] = v; };
 n.addEventListener = (type, fn) => { n.listeners[type] = fn; };
 n.appendChild = c => n.children.push(c);
 n.remove = () => { n.children = []; };
 n.removeChild = c => n.children.splice(n.children.indexOf(c), 1);
 n.removeAttribute = k => { delete n.attrs[k]; };
 n.replaceChildren = (...nodes) => { n.children = nodes; };
 Object.defineProperty(n, 'textContent', { get: () => n.children.filter(c => typeof c === 'string').join(''), set: value => { n.children = [value]; } });
 Object.defineProperty(n, 'firstChild', { get: () => n.children[0] });
 return n;
}
// E() plus the value/checked properties of a browser input.
function DOM(tag, attrs, children) {
	const n = E(tag, attrs, children);
	n.value = n.attrs.value || '';
	n.checked = n.attrs.checked != null;
	return n;
}
// Async blocks share stubs (reads, notices): run them one after another.
let chain = Promise.resolve(), finished = false;
process.on('exit', () => {
 if (finished) return;
 console.error('not ok - ui chain never finished');
 process.exitCode = 1;
});
const seq = fn => (chain = chain.then(fn).catch(err => { console.error(err); process.exitCode = 1; }));
const textareaOptions = [];
let lastModal = null;
// Tests may click a modal button themselves; otherwise the confirm button is clicked once.
const ui = {
 addNotification() {},
 activeModal: null,
 autoConfirm: true,
 modalCalls: [],
 showModal(title, children) {
  const modal = lastModal = this.activeModal = { title, children };
  this.modalCalls.push(modal);
  const buttons = collect(E('div', {}, children)).filter(n => n.tag === 'button');
  const choice = buttons.find(n => texts(n).includes('Cancel') === !this.autoConfirm);
  if (this.autoConfirm !== null && choice?.listeners?.click) setTimeout(() => { if (this.activeModal === modal) choice.listeners.click(); }, 0);
 },
 hideModal() { lastModal = this.activeModal = null; },
 Checkbox: class {
  constructor(value, options) { this.value = value; this.options = options; }
  render() {
   const { id, disabled, value_enabled } = this.options;
   this.input = DOM('input', { type: 'checkbox', disabled, checked: this.value === value_enabled ? '' : null });
   this.input.id = 'cb-' + id;
   this.input.disabled = !!disabled;
   const frame = E('div', { id, class: 'cbi-checkbox' }, [this.input, E('label', { for: this.input.id })]);
   frame.querySelector = selector => selector === 'input[type="checkbox"]' ? this.input : null;
   return frame;
  }
  isChecked() { return this.input.checked; }
  getValue() { return this.isChecked() ? this.options.value_enabled : this.options.value_disabled; }
  setValue(value) { this.input.checked = value === this.options.value_enabled; }
 },
 Textarea: class {
 constructor(value, options) { this.value = value; this.options = options; textareaOptions.push(options); }
 render() {
  const area = E('textarea', { id: 'widget.' + this.options.id, class: 'cbi-input-textarea' }, [this.value]);
  area.value = this.value.replace(/\r\n?/g, '\n'); // a real textarea normalises line breaks
  area.classList.add = cls => { area.attrs.class = [area.attrs.class, cls].filter(Boolean).join(' '); };
  const wrapper = E('div', { id: this.options.id }, [area]);
  wrapper.querySelector = selector => selector === 'textarea' ? area : null;
  return wrapper;
 }
} };
const origEvaluate = h.evaluateLuCIModule;
h.evaluateLuCIModule = (relPath, globals = {}) => {
 const deps = { ui, ...globals };
 // The real base view builds the Save & Apply footer (luci.js view.addFooter).
 if (/\/(advanced|traffic)\.js$/.test(relPath) && deps.view)
  deps.view = { ...deps.view, prototype: { addFooter: () => E('div', { class: 'cbi-page-actions' }, []) } };
 if (globals.api && !relPath.endsWith('/configuration.js'))
  deps.configuration = origEvaluate('rootfs/www/luci-static/resources/xraywrt/configuration.js', deps).module;
 const result = origEvaluate(relPath, deps);
 if (relPath.endsWith('/configuration.js')) {
  const render = result.module.render;
  result.module.render = sub => E('div', {}, ['subscription', 'editor', 'runtime'].map(section => render(sub, section)));
 }
 return result;
};
// The real entrypoints request one section; runtime must not inspect subscription data.
{
 const direct = origEvaluate('rootfs/www/luci-static/resources/xraywrt/configuration.js', { E, ui, api: { text: x => [x], style: () => E('style'), toggle: () => E('div'), readOnly: () => false } }).module;
 const sub = { get subscriptions() { throw Error('runtime built subscription controls'); } };
 direct.render(sub, 'runtime');
}
// UX task 8: six visible views; the old page URLs have no aliases.
{
 const fs = require('fs');
 const menu = JSON.parse(h.readSource('rootfs/usr/share/luci/menu.d/luci-app-xraywrt.json'));
 const prefix = 'admin/services/xraywrt/';
 const pages = ['overview', 'subscription', 'traffic', 'updates', 'help', 'advanced'];
 h.assertEq(Object.values(menu).filter(e => e.title && e.action.type === 'view').length, 6, 'six menu entries');
 for (const [i, page] of pages.entries()) {
  h.assertEq(menu[prefix + page]?.order, (i + 1) * 10, page + ' menu order');
  h.assertEq(menu[prefix + page]?.action.path, 'xraywrt/' + page, page + ' view');
  h.assert(fs.existsSync(path.join(h.rootDir, 'rootfs/www/luci-static/resources/view/xraywrt/' + page + '.js')), page + ' exists');
 }
 h.assert(!fs.existsSync(path.join(h.rootDir, 'rootfs/www/luci-static/resources/view/xraywrt/balancers.js')), 'no balancers page');
}
const connectDelays = [];
const api = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, setTimeout: (fn, ms) => { connectDelays.push(ms); setTimeout(fn, 0); } }).module;
const isolatedConfig = origEvaluate('rootfs/www/luci-static/resources/xraywrt/configuration.js', { E, ui, api }).module;
isolatedConfig.render({ get subscriptions() { throw Error('editor built subscription controls'); } }, 'editor');
isolatedConfig.render({ get config_backup() { throw Error('subscription built editor controls'); } }, 'subscription');
h.assertEq(api.trafficSummary({ upload: 1024, download: 1024 }), '2.0 KB · unlimited', 'missing total is unlimited');
h.assertEq(api.trafficSummary({ upload: 0, download: 512, total: 2048 }), '512 B / 2.0 KB', 'usage and total');
h.assertEq(api.trafficSummary({}), 'Unlimited', 'no usage, no total');
h.assertEq(api.trafficSummary({ total: 1073741824 }), '1.0 GB', 'total only');
{
	const ruApi = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, document: { documentElement: { lang: 'ru' } } }).module;
	h.assertEq(ruApi.formatBytes(2048), '2,0 KB', 'Russian decimal comma');
	h.assertEq(ruApi.formatBytes(1048575), '1,0 MB', 'Russian rounded KB promotes to MB');
}
h.assertEq(api.formatBytes(1048575), '1.0 MB', 'rounded KB promotes to MB');
h.assertEq(api.formatBytes(1073741823), '1.0 GB', 'rounded MB promotes to GB');
h.assert(api.safeLink('javascript:alert(1)', 'x') === null, 'non-http links are dropped');
h.assertEq(api.safeLink('https://example.com', 'x').attrs.rel, 'noopener noreferrer', 'external links isolated');
h.assertEq(api.subscriptionError, undefined, 'redundant subscription error alias removed');
console.log('ok - api helpers');

function collect(node, out = []) {
	if (Array.isArray(node)) {
		node.forEach((c) => collect(c, out));
		return out;
	}
	if (node && typeof node === 'object') {
		out.push(node);
		(node.children || []).forEach((c) => collect(c, out));
	}
	return out;
}
function texts(node) {
	return collect(node).flatMap((n) => n.children.filter((c) => typeof c === 'string'));
}
function findButton(node, label) { return collect(node).find((n) => n.tag === 'button' && texts(n).includes(label)); }
const settle = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };
// Debounce timers run only when the test says so.
function fakeTimers() {
	const timers = [];
	return {
		timers,
		globals: { setTimeout: (fn, ms) => timers.push({ fn, ms, live: true }) - 1, clearTimeout: (id) => { if (timers[id]) timers[id].live = false; } },
		pending: () => timers.filter((t) => t.live),
		flush: async () => { for (const t of timers.filter((x) => x.live)) { t.live = false; await t.fn(); } }
	};
}
// The Subscription view's load()/render() data shape is not part of the contract:
// views are mounted through load() with stubbed api.read/api.readLarge.
const reads = { calls: [], sub: {}, responses: {} };
function resetReads(sub = {}, config = { content: 'proxies: []\n' }) {
	Object.assign(reads, { calls: [], sub: { header_interval: 12, ...sub }, responses: { 'read-config': config, 'runtime-config': { content: '', generated: false } } });
}
const readStubs = {
	read: async (cmd) => {
		reads.calls.push(cmd);
		if (cmd === 'subscription-json') return reads.sub;
		throw Error('unexpected read ' + cmd);
	},
	readLarge: async (cmd) => {
		reads.calls.push(cmd);
		if (!(cmd in reads.responses)) throw Error('unexpected readLarge ' + cmd);
		const reply = reads.responses[cmd];
		if (reply instanceof Error) throw reply;
		return reply;
	}
};
// Each read is 10 s later: polls are past the skipped first tick (overview.js liveStatus).
const pollClock = { now: (() => { let t = 0; return () => (t += 10000); })() };
// The backend has an active subscription exactly while the list is not empty.
const savedSub = { active: 's1', subscriptions: [{ id: 's1', name: 'p', active: true }] };
async function mountSubscription(view, sub, config) {
	resetReads(sub, config);
	return view.render(await view.load());
}
async function openToggle(page, label) { await findButton(page, label).listeners.click(); await settle(); }
function toggleOf(page, button) { return collect(page).find((n) => n.attrs.class === 'mw-toggle' && collect(n).includes(button)); }

api.jobNotice = () => E('div', { 'aria-live': 'polite' });

const overview = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { poll: { add() {} },
	E, api, view: { extend: (v) => v }, location: {}, window: {}
}).module;
const base = { core_installed: true, subscription_configured: false, running: false, enabled: false, mode: 'fake-ip', version: '0.8.0', core: 'v1.19.32', nft_active: false, policy_active: false };

{
	const running = { ...base, subscription_configured: true, running: true };
	const rowValue = (sub) => { const nodes = collect(overview.render([ running, sub, [] ])); return nodes.map(n => n.children.filter(c => typeof c === 'string')).flat(); };
	h.assert(rowValue({ auto_update: true, effective_interval: 0 }).includes('The subscription sets no update interval, so it is not updated automatically.'), 'auto-update on without a period');
	h.assert(rowValue({ auto_update: false, effective_interval: 0 }).includes('Never'), 'auto-update off');
	h.assert(rowValue({ auto_update: true, effective_interval: 6 }).includes('Every 6 h'), 'auto-update period');
	h.assert(rowValue({ auto_update: true, effective_interval: 24 }).includes('Daily'), 'auto-update period in the words of Updates');
}
let page = overview.render([ base, {}, [] ]);
h.assert(texts(page).includes('Connect a subscription'), 'first-run card shown without subscription');
h.assert(texts(page).includes('Paste the subscription link from your VPN provider. It starts with https://. vless:// links do not work: ask the provider for an Xray subscription in JSON format. The VPN turns on by itself.'), 'first-run card says which link works');
const firstUrl = collect(page).find(n => n.attrs.id === 'mw-sub-url');
h.assertEq(firstUrl.attrs.type, 'text', 'theme-native first-run text input');
h.assertEq(firstUrl.attrs.inputmode, 'url', 'first-run URL keyboard');

page = overview.render([ Object.assign({}, base, { core_installed: false }), {}, [] ]);
h.assert(texts(page).includes('Xray core is not installed'), 'core card shown when core is missing');
h.assert(texts(page).includes('XrayWRT needs the Xray core. Download it once from GitHub: about 17 MB on the router with the default core.'), 'core card states download and unpacked size');

const evil = '<img src=x onerror=alert(1)>';
page = overview.render([ Object.assign({}, base, { subscription_configured: true, running: true }),
	{ profile_title: evil, announce: evil, effective_interval: 24 } ]);
h.assert(!texts(page).includes('Connect a subscription'), 'first-run card hidden with subscription');
h.assert(texts(page).filter((t) => t === evil).length >= 2, 'provider text rendered as text nodes');
console.log('ok - overview render');

h.assert(!collect(overview.render([ Object.assign({}, base, { subscription_configured: true, running: true }), {} ])).some((n) => n.tag === 'select'), 'no server selection');
console.log('ok - overview without server selection');
{
	const pinned = overview.render([ Object.assign({}, base, { subscription_configured: true, running: true, profile: { name: 'b', selected: 'a', pinned: true } }), {}, [ 'a', 'b' ] ]);
	h.assert(!collect(pinned).some((n) => n.tag === 'select'), 'pinned profile: no server select');
	h.assert(texts(pinned).includes('Server: a (from subscription)'), 'pinned profile: plain server line');
	console.log('ok - overview pinned server line');
}

const diag = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', {
	E, api, view: { extend: (v) => v }, location: {}
}).module;
page = diag.render([Object.assign({}, base, { running: true, dns_ok: false, nft_active: true, policy_active: true, config_valid: true,
	custom_dns_servers: [ '9.9.9.9' ], lists: { dst: 1, src: 0, direct: 0 }, route: {}, errors: [] }), {}]);
const all = texts(page);
h.assert(all.includes('Xray does not answer DNS queries'), 'DNS check listed');
h.assert(all.some((t) => t.includes('9.9.9.9')), 'custom dnsmasq server warning');
h.assert(all.includes('Problem:'), 'failures are announced in text, not only by symbol');
console.log('ok - diagnostics checklist');

// DOM helper shared by Traffic controls.
function EL(tag, attrs, children) {
	const n = E(tag, attrs, children);
	n.listeners = {};
	n.addEventListener = (type, fn) => { n.listeners[type] = fn; };
	n.appendChild = (c) => { n.children.push(c); };
	return n;
}
// Saving: a rejected list keeps the form (no map.save) and shows the error.
seq(async () => {
	const calls = [];
	const tv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/traffic.js', {
		E: EL, view: { extend: (v) => v }, form: {}, widgets: {}, rpc: { declare: () => () => Promise.resolve({}) }, Event,
		api: Object.assign({}, api, {
			upload: async (prefix, c) => { calls.push('upload'); return '/tmp/x'; },
			job: async () => { calls.push('apply'); throw new Error('Line 1 in “Sites and IP addresses” (abc;443) is invalid. [E:rules_qualified_domain_core|1|abc;443]'); },
			errorText: e => { calls.push('map-error'); return api.errorText(e); },
			notify: (msg, level) => calls.push('notify:' + level + ':' + msg)
		})
	}).module;
	tv.lists = { rules: '', src: '', direct_src: '' };
	tv.titles = { rules: 'Sites and IP addresses' };
	tv.map = { parse: async () => { tv.edited.rules = 'abc;443'; calls.push('parse'); }, save: async () => calls.push('save') };
	await tv.handleSaveApply();
	h.assertEq(tv.saving, false, 'invalid list is handled without rejecting the footer action');
	h.assertEq(tv.edited.rules, 'abc;443', 'invalid list edit retained');
	h.assertEq(tv.lists.rules, '', 'installed list unchanged');
	h.assertEq(calls.join(','), 'parse,upload,apply,map-error,notify:error:Line 1 in “Sites and IP addresses” (abc;443): for a site with ports or a protocol, add direct or a named target.', 'lists applied before map.save; error shown');
	console.log('ok - traffic save order');
});

// A2.1: no Mihomo web panel on Home, and no panel RPC.
seq(async () => {
 const calls = [];
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, view: { extend: v => v }, poll: { add() {} }, window: { open: () => { throw new Error('Overview must not open windows'); } },
  api: { ...api, readOnly: () => false, busy: (b, fn) => fn(), read: async () => ({}), readLarge: async () => [],
   write: async cmd => { calls.push(cmd); return {}; }, job: async op => { calls.push(op); return {}; } }
 }).module;
 await ov.load();
 const p = ov.render([{ ...base, running: true, subscription_configured: true }, {}, []]);
 h.assert(!collect(p).some(n => /dashboard/i.test(String(texts(n)))), 'Overview has no dashboard text');
 h.assertEq(calls.length, 0, 'Overview load and render make no panel RPC');
 console.log('ok - Overview has no dashboard');
});


// A14.3/A14.6: Settings (option order, provider values) and Lists forms.
seq(async () => {
 class Option {
  constructor(name, title, description) { Object.assign(this, { name, title, description, dependencies: [], keylist: [], vallist: [] }); }
  depends(k, v) { this.dependencies.push([k, v]); }
  value(k, label) { this.keylist.push(k); this.vallist.push(label); }
  get values() { return this.keylist.map((k, i) => [k, this.vallist[i]]); }
  remove() {}
  write(sid, value) { uci.set('xraywrt', sid, this.name, value); }
  load(sid) { return uci.get('xraywrt', sid, this.name); }
  cfgvalue() { return this.loaded; }
  isActive() { return this.active !== false; }
  setActive(sid, active) { this.active = active; }
  triggerValidation(sid) {
   const value = this.formvalue?.(sid) || '';
   // LuCI first checks optional, then custom validation; inactive fields are not revalidated by checkDepends.
   this.error = !value && this.rmempty === false && !this.optional ? 'non-empty value' : this.validate?.(sid, value);
   return this.error === true || this.error == null;
  }
  renderWidget() { const n = E('input'); n.value = ''; n.style = {}; n.querySelector = () => n; return n; }
 }
 class Flag extends Option {}
 class Map {
  constructor(config, title, description) { Object.assign(this, { options: {}, title, description }); }
  render() {
   uciReady = true; // Map.load loads UCI before options, not before view.render builds them.
   for (const option of Object.values(this.options)) option.loaded = option.load('settings');
   return Promise.resolve(E('form'));
  }
 }
 // Section children are used to move provider fields next to their flags.
 Map.prototype.section = function(Type, id, kind, title) {
  this.sectionTitle = title;
  const section = { children: [] };
  section.option = (Type, name, title, description) => {
   const o = new Type(name, title, description);
   this.options[name] = o; section.children.push(o); return o;
  };
  return section;
 };
 const form = { Map, Flag, Value: Option, DummyValue: Option, ListValue: Option, TextValue: Option, DynamicList: Option, NamedSection: Option };
 let overrides = ['package_auto_update']; const ownSettings = {}; let uciReady = true;
 const uci = { load: async () => {}, get: (pkg, sid, key) => !uciReady ? undefined : key === 'provider_override' ? overrides : ownSettings[key], set: (pkg, section, key, value) => { if (key === 'provider_override') overrides = value; else ownSettings[key] = value; }, unset: (pkg, sid, key) => { if (key === 'provider_override') overrides = []; else delete ownSettings[key]; } };
 const initCalls = []; let initFail = false;
 // providerScalar lives in api.js and reads uci itself.
 const apiU = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, uci }).module;
 const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/advanced.js', {
  E, api: { ...apiU, jobNotice: () => E('div'), service: async (a) => { if (initFail) throw new Error('init'); initCalls.push(a); } }, view: { extend: v => v }, form, uci, widgets: { DeviceSelect: Option }, rpc: { declare: (d) => async (...a) => { initCalls.push([d.method, ...a]); return {}; } }
 }).module;
 const renderSettings = async (profile, init = { xraywrt: { enabled: false } }) => {
  await sv.render([profile, init]);
  return sv.map.options;
 };
 const compactReads = [], compactProfile = { mode: 'fake-ip', provider: {}, subscription: { configured: true, config_backup: true, auto_update: false } };
 const compactView = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/advanced.js', {
  E, api: { ...apiU, jobNotice: () => E('div'), read: async (...args) => { compactReads.push(args); return compactProfile; } },
  view: { extend: v => v }, form, uci, widgets: { DeviceSelect: Option },
  rpc: { declare: () => async () => ({ xraywrt: { enabled: true } }) }
 }).module;
 const compactPage = await compactView.render(await compactView.load());
 h.assertEq(JSON.stringify(compactReads), '[["profile-json","--compact"]]', 'Advanced loads only compact profile');
 h.assert(texts(compactPage).includes('Subscription updates, including automatic ones, replace your edits.'), 'configured flag retains editor warning');
 const partialPage = await compactView.render([{ subscription: compactProfile.subscription }, {}]);
 h.assert(texts(partialPage).includes('Subscription updates, including automatic ones, replace your edits.'), 'partial compact result keeps editor warning');
 let opts = await renderSettings({ mode: 'fake-ip', provider: { disable_quic: '0', mode: 'fake-ip' } });
 h.assertEq(Object.keys(opts).join(' '), '_boot source_network_interfaces update_channel _connection block_client_ipv6 discord_voice disable_quic dns_hijack core_log_level', 'Advanced option order');
 h.assertEq(sv.map.sectionTitle, 'Router', 'Advanced starts with Router');
 const connection = await opts._connection.render();
 h.assert(connection.children[0].tag === 'hr' && connection.children[1].tag === 'h3' && texts(connection).includes('Connection'), 'connection heading follows router options without tabs');
 h.assert(!opts.subscription_auto_update && !opts._subscription_url, 'no duplicate subscription settings');
 h.assert(!opts.core_auto_update, 'no core auto-update field (spec 4.4)');
 h.assertEq(sv.map.title, 'Advanced', 'settings title');
 h.assertEq(opts._boot.title, 'Start on boot', 'boot start checkbox');
 h.assertEq(opts._boot.cfgvalue(), '0', 'boot state from getInitList');
 await opts._boot.write('settings', '0'); h.assertEq(initCalls.length, 0, 'an unchanged boot flag does nothing');
 await opts._boot.write('settings', '1'); await opts._boot.write('settings', '1');
 h.assertEq(opts._boot.cfgvalue(), '1', 'boot flag follows the applied change');
 await opts._boot.write('settings', '0');
 h.assertEq(JSON.stringify(initCalls), '["enable","disable"]', 'boot start changes once per real change, through the init script');
 initFail = true; let bootErr = null;
 try { await opts._boot.write('settings', '1'); } catch (e) { bootErr = e; }
 initFail = false;
 h.assert(bootErr && opts._boot.cfgvalue() === '0', 'a failed init call rejects the save and keeps the shown state');
 h.assert(!(await renderSettings({ mode: 'fake-ip' }, {}))._boot, 'no boot flag when its state is unknown');
 const acl = JSON.parse(h.readSource('rootfs/usr/share/rpcd/acl.d/luci-app-xraywrt.json'))['luci-app-xraywrt'];
 h.assertEq(JSON.stringify([acl.read.ubus.luci, acl.write.ubus.luci]), '[["getInitList"],null]', 'ACL grants no init action beyond the own init script');
 h.assert(!opts.mihomo_log_level && !opts.dashboard, 'no Mihomo-only options');
 h.assert(!opts.dns_upstream, 'no DNS servers for Xray option: provider dns.servers or the WAN DNS');
 h.assert(opts.dns_hijack.description.includes('DoH/DoT'), 'DNS caveat is explicit');
 h.assertEq(opts.discord_voice.values.length, 0, 'Discord Voice without subscription flag is a checkbox');
 h.assert(!opts.dns_refuse_other_types, 'no refuse option (spec 7.5)');
 h.assert(!opts.fake_domains_source, 'fake-IP source belongs on Lists');
 h.assertEq(opts.core_log_level.default, 'warning', 'core log level default');
 h.assertEq(opts.core_log_level.values.map(v => v[0]).join(' '), 'provider none error warning info debug', 'core log levels');
 h.assertEq(opts.core_log_level.values.map(v => v[1]).join(','), 'From subscription: Warnings,Off,Errors,Warnings,Information,Debug', 'core log level labels are translatable words; the first names the level the core then uses');
 h.assertEq((await renderSettings({ mode: 'core', provider: { core_log_level: 'info' } })).core_log_level.values[0][1], 'From subscription: Information', 'first log level choice names the subscription level');
 h.assert(!opts.core_channel, 'Core-only settings have no source selector');
 opts = await renderSettings({ mode: 'fake-ip', provider: { discord_voice: '1' } });
 h.assertEq(opts.discord_voice.values[0][1], 'From subscription: Enabled', 'Discord subscription choice comes first');
 h.assertEq(opts.discord_voice.cfgvalue(), 'provider', 'Discord Voice follows provider');
 opts.discord_voice.write('settings', '0');
 h.assert(overrides.includes('discord_voice'), 'Discord Voice explicit off overrides provider');
 opts.discord_voice.write('settings', 'provider');
 h.assert(!overrides.includes('discord_voice'), 'Discord Voice can return to provider');
 opts = await renderSettings({ mode: 'core', provider: { discord_voice: '1' } });
 h.assert(!opts.discord_voice && !opts.block_client_ipv6 && opts.dns_hijack, 'only fake-ip shows Discord and IPv6; DNS stays visible');
 opts = await renderSettings({ mode: 'core' });
 h.assertEq(opts.disable_quic.default, '1', 'Enable QUIC blocking by default');
 for (const k of Object.keys(ownSettings)) delete ownSettings[k];
 overrides = ['package_auto_update'];
 opts = await renderSettings({ mode: 'fake-ip', provider: { disable_quic: '0', mode: 'fake-ip' } });
 // Provider values and own choices share one labelled dropdown.
 h.assertEq(opts.disable_quic.cfgvalue('settings'), 'provider', 'provider selected without override');
 h.assertEq(JSON.stringify(opts.disable_quic.values), JSON.stringify([['provider', 'From subscription: Disabled'], ['1', 'Enabled'], ['0', 'Disabled']]), 'provider and own flag choices');
 h.assertEq(opts.disable_quic.title, 'Block QUIC for VPN traffic', 'normal accessible option title');
 h.assert(!Object.keys(opts).some(k => /^_(own|prov|provoff)_/.test(k)), 'no extra provider rows');
 opts.disable_quic.write('settings', '1');
 h.assertEq(overrides.join(','), 'package_auto_update,disable_quic', 'own choice preserves other entries');
 opts.disable_quic.write('settings', '0');
 h.assertEq(ownSettings.disable_quic, undefined, 'matching provider value removes QUIC override');
 opts.disable_quic.write('settings', 'provider');
 h.assertEq(overrides.join(','), 'package_auto_update', 'provider choice removes only its entry');
 const proxyFirstOpts = await renderSettings({ mode: 'core', provider: {} });
 h.assert(!Object.keys(proxyFirstOpts).some(k => k.startsWith('_own_')), 'no override controls without provider keys');
 console.log('ok - settings order, defaults and provider values');

 const tv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/traffic.js', {
  E, api: apiU, view: { extend: v => v }, form, uci, rpc: { declare: () => () => Promise.resolve({}) }
 }).module;
 const renderLists = async p => {
  const page = await tv.render([{ rules: 'example.com direct\n', src: 'src', direct_src: 'devices' }, p, {}]);
  h.assert(page.children.includes(tv.applyWarning), 'the warning is outside the form: LuCI empties the form node after saving');
  for (const name of ['_rules', '_src', '_direct_src']) {
   if (tv.map.options[name]) h.assertEq(tv.map.options[name].monospace, true, name + ' native TextValue monospace');
  }
  return tv.map.options;
 };
 const directFirstProfile = { mode: 'fake-ip', provider: { disable_quic: '0' }, provider_lists: true, targets: ['proxy', 'pool'] };
 opts = await renderLists(directFirstProfile);
 h.assertEq(opts.mode.cfgvalue(), 'provider', 'mode follows the configuration unless overridden');
 h.assertEq(JSON.stringify(opts.mode.values), '[["provider","From subscription: Fake-IP"],["core","Core"],["fake-ip","Fake-IP"]]', 'mode choices');
 h.assertEq(opts.mode.description, 'You usually do not need to change this. An unsuitable mode can break access to sites. Xray handles fake IPs, selected addresses and devices. Requires FakeDNS and a regular DNS server.', 'fake-ip meaning is the description');
 h.assertEq(Object.keys(opts).join(' '), '_src _direct_src _rules mode', 'mode field is last');
 const liveRules = opts._rules.renderWidget();
 const descriptions = () => JSON.stringify([opts._src.description]);
 const initial = descriptions();
 const hint = E('div');
 const changeMode = value => opts.mode.onchange({ target: { closest: () => ({ querySelector: () => hint }) } }, 'settings', value);
 changeMode('core'); h.assertEq(hint.textContent, 'You usually do not need to change this. An unsuitable mode can break access to sites. Xray handles all traffic except the exclusions above.', 'live explicit mode');
 h.assertEq(opts.mode.description, hint.textContent, 'mode option tracks change');
 h.assertEq(descriptions(), initial, 'device descriptions untouched');
 h.assert(texts(liveRules).some(t => t.startsWith('Rules like “example.com direct” do not work now')) && !texts(liveRules).some(t => t.startsWith('Site rules with ports')), 'live core guidance');
 const RECOGNITION = 'Rules like “example.com direct” do not work now: site recognition is not enabled in the configuration. If the configuration came from your subscription, contact your VPN provider. Rules for IP addresses and devices work. Site rules with ports or a protocol also need recognition.';
 h.assert(collect(liveRules).some(n => n.attrs.class === 'alert-message warning' && texts(n).join('') === RECOGNITION), 'recognition note is a warning block');
 const proxyHint = 'In this mode, traffic already follows the subscription rules. Lines with core or no target change little. Use direct for exceptions.';
 h.assert(texts(liveRules).includes(proxyHint), 'core explains exceptions');
 changeMode('provider'); h.assertEq(hint.textContent, 'You usually do not need to change this. An unsuitable mode can break access to sites. Xray handles fake IPs, selected addresses and devices. Requires FakeDNS and a regular DNS server.', 'live inherited mode');
 h.assert(!texts(liveRules).some(t => t.startsWith('Rules like “example.com direct” do not work now')), 'inherited fake-ip clears warning');
 h.assert(!texts(liveRules).includes(proxyHint), 'inherited fake-ip clears proxy hint');
 h.assertEq(opts._direct_src.rows, 3, 'compact device list');
 for (const o of [opts._src, opts._direct_src])
  h.assert((o.description + texts(o.renderWidget()).join(' ')).includes('Use a MAC address: it covers IPv4 and IPv6.'), o.option + ' gives the MAC advice');
 h.assertEq(opts.mode.title, 'Traffic mode', 'mode title has its own msgid');
 h.assert(!opts._mode && !texts(api.style()).join('').includes('mw-mode'), 'no custom mode control');
 h.assert(!opts.disable_quic && !opts.lists_interval && !opts.mihomo_log_level, 'provider scalars stay in Advanced; no list interval on Traffic');
 h.assert(!opts.dst_list_source && !opts.direct_list_source && !opts.fake_domains_source && !opts._dst && !opts._direct && !opts._fake && !opts._direct_domains, 'no source selects and no separate site or address lists');
 // One ordered list, with its format and targets under it.
 h.assertEq(opts._rules.title, 'Sites and IP addresses', 'one list for sites and addresses');
 h.assertEq(opts._rules.cfgvalue(), 'example.com direct\n', 'Sites and IP addresses loaded from lists-json');
 const rulesWidget = opts._rules.renderWidget();
 h.assert(texts(rulesWidget).includes('direct') && texts(rulesWidget).includes('core'), 'the hint names direct and core');
 h.assert(toggleOf(rulesWidget, findButton(rulesWidget, 'Servers and groups')).children[1].hidden && texts(rulesWidget).includes('proxy, pool'), 'a few targets sit behind the toggle too');
 const rulesHelp = toggleOf(rulesWidget, findButton(rulesWidget, 'Rule examples and syntax')).children[1];
 for (const example of ['google.com direct', 'geosite:youtube', 'full:www.example.com my-server', '1.2.3.0/24 direct', 'https://example.com/list.txt direct'])
  h.assert(texts(rulesHelp).includes(example), 'format example ' + example);
 h.assert(rulesHelp.hidden && texts(rulesHelp).some(t => t.startsWith('Site rules with ports')), 'port guidance in collapsed examples');
 const RULES_HINT = 'One rule per line. To open a site without the VPN, write its name, a space and the word direct, for example: example.com direct.';
 const SERVER_HINT = ' To send a site through a particular server, use a name from “Servers and groups” instead of direct.';
 const SUBSCRIPTION_HINT = ' Without a second word, the subscription rules decide.';
 const hiddenRules = await renderLists({ ...directFirstProfile, subscription: { hide_config: true }, reserved: ['direct'], sniff_skipped_targets: ['secret'] });
 const hiddenWidget = hiddenRules._rules.renderWidget();
 h.assertEq(texts(hiddenWidget.children[1]).join(''), RULES_HINT + SUBSCRIPTION_HINT, 'hidden configuration: no server sentence');
 h.assert(texts(hiddenWidget).includes('Other targets are configuration tags. Ask your provider for them.') && !findButton(hiddenWidget, 'Servers and groups'), 'hidden targets refer to the provider');
 h.assert(!texts(hiddenWidget).some(t => /proxy, pool|secret|The tags direct|my-server/.test(t)), 'hidden hints omit all tag lists and named examples');
 const noTargets = await renderLists({ mode: 'fake-ip', provider: {}, targets: [] });
 h.assertEq(texts(noTargets._rules.renderWidget().children[1]).join(''), RULES_HINT + SUBSCRIPTION_HINT, 'no targets: no server sentence');
 // Targets hide behind a button; reserved tags are explained once.
 const manyTargets = await renderLists({ mode: 'fake-ip', provider: {}, targets: ['a', 'b', 'c', 'd', 'e', 'f', 'g'], reserved: ['direct', 'core'] });
 const manyWidget = manyTargets._rules.renderWidget();
 const description = manyWidget.children[1];
 h.assert(description.attrs.class === 'cbi-value-description' && texts(description).join('') === RULES_HINT + SERVER_HINT + SUBSCRIPTION_HINT, 'short rules hint before toggles');
 const row = manyWidget.children[2];
 h.assert(row.attrs.class === 'mw-row' && manyWidget.children.length > 3, 'one wrapping toggle row before notes');
 h.assertEq(row.children.map(n => texts(collect(n).find(c => c.tag === 'button')).join('')).join('|'), 'Servers and groups ▾|Rule examples and syntax ▾', 'rules toggle order');
 const targetsButton = findButton(manyWidget, 'Servers and groups');
 h.assert(targetsButton && toggleOf(manyWidget, targetsButton).children[1].hidden === true && texts(manyWidget).includes('a, b, c, d, e, f, g'), 'many targets sit behind a toggle');
 h.assertEq(texts(manyWidget).filter(t => t.startsWith('The tags direct, core of the configuration cannot be used here')).length, 1, 'the reserved tags note appears once');
 h.assert(!texts(rulesWidget).some(t => t.startsWith('The tags')), 'no reserved note without such tags');
 // The device list of each mode follows the mode select, also before saving.
 h.assertEq(JSON.stringify(opts._src.dependencies), '[["mode","fake-ip"],["mode","provider"]]', 'devices via VPN: fake-ip, or the configuration when it is fake-ip');
 h.assertEq(JSON.stringify(opts._direct_src.dependencies), '[]', 'devices always direct in both modes');
 const providerProxy = await renderLists({ mode: 'core', provider: { mode: 'core' } });
 h.assertEq(JSON.stringify(providerProxy._direct_src.dependencies), '[]', 'devices always direct with provider mode');
 h.assertEq(JSON.stringify(providerProxy._src.dependencies), '[["mode","fake-ip"]]', 'devices via VPN do not follow a core configuration');
 const proxyFirstLists = await renderLists({ mode: 'core', provider: {}, lists: {} });
 h.assertEq(proxyFirstLists.mode.description, 'You usually do not need to change this. An unsuitable mode can break access to sites. Xray handles all traffic except the exclusions above.', 'core meaning is the description');
 h.assertEq(proxyFirstLists.mode.vallist[0], 'From subscription: Core', 'configuration mode in the first choice');
 // Overridden: the configuration's own mode is shown only when the provider sets it.
 overrides = ['mode']; ownSettings.mode = 'fake-ip';
 opts = await renderLists({ mode: 'fake-ip', mode_source: 'user', provider: {}, lists: {} });
 h.assertEq(opts.mode.vallist[0], 'From subscription: Core', 'unknown configuration mode: the default core');
 h.assertEq(opts.mode.cfgvalue(), 'fake-ip', 'own mode selected');
 h.assertEq((await renderLists({ mode: 'fake-ip', mode_source: 'user', provider: { mode: 'core' }, lists: {} })).mode.vallist[0], 'From subscription: Core', 'provider mode shown while overridden');
 const autoRules = opts._rules.renderWidget();
 changeMode('provider');
 h.assert(texts(autoRules).includes(proxyHint), 'provider without a mode defaults to core guidance');
 overrides = ['package_auto_update']; delete ownSettings.mode;
 const interval = await renderLists({ mode: 'core', provider: { lists_interval: '24' }, lists: {} });
 h.assert(!interval.lists_interval, 'no interval on Traffic');
 const lockedMode = await renderLists({ mode: 'core', provider: { mode: 'core' }, locked: ['mode'] });
 h.assert(!lockedMode.mode && !lockedMode._mode && !lockedMode._src, 'locked core mode hides the mode and VPN devices');
 const lockedRules = await renderLists({ mode: 'fake-ip', provider: {}, locked: ['rules'] });
 h.assert(!lockedRules._src && lockedRules._direct_src, 'locked rules keep only direct devices');
 h.assert(lockedRules._rules.description.includes('Example: example.org direct'), 'locked rules explain the direct-only format');
 h.assert(texts(E('div', {}, tv.map.description)).join('').includes('Changes take effect after you save them with the button at the bottom of the page.'), 'Rules says when changes take effect');
 // UI-08: a page that hides a locked control says so once; nothing locked here, no line.
 h.assert(texts(E('div', {}, tv.map.description)).includes('Some settings are set by your provider and cannot be changed here.'), 'Rules explains hidden locked settings');
 await renderLists({ mode: 'fake-ip', provider: {}, locked: ['disable_quic'] });
 h.assertEq(typeof tv.map.description, 'string', 'Rules without own locked settings has no lock line');
 const siteTagLine = 'Sites [E:rules_direct_tags]';
 const lockedTagRules = await renderLists({ mode: 'fake-ip', provider: {}, locked: ['rules'], site_tag_warnings: [siteTagLine] });
 h.assert(texts(lockedTagRules._rules.renderWidget()).includes(api.errorText(siteTagLine)), 'locked rules show the skipped site line warning');
 const missingLine = 'The configuration has no xwrt-direct outbound [E:direct_missing]';
 for (const locked of [[], ['rules']]) {
  const missingRules = await renderLists({ mode: 'fake-ip', provider: {}, locked, site_tag_warnings: [missingLine] });
  h.assert(texts(missingRules._rules.renderWidget()).includes(api.errorText(missingLine)), 'Rules show the direct_missing warning, locked: ' + locked);
 }
 const hiddenTagRules = await renderLists({ mode: 'fake-ip', provider: {}, subscription: { hide_config: true }, site_tag_warnings: [siteTagLine] });
 h.assert(texts(hiddenTagRules._rules.renderWidget()).includes(api.errorText(siteTagLine)), 'hidden configuration shows the skipped site line warning');
 const listWidget = proxyFirstLists._rules.renderWidget();
 const entryButton = findButton(listWidget, 'Rule examples and syntax');
 h.assert(entryButton, 'Sites and IP addresses has an Rule examples and syntax toggle');
 const entryHelp = toggleOf(listWidget, entryButton).children[1];
 h.assertEq(entryHelp.hidden, true, 'entry syntax starts hidden');
 h.assertEq(entryButton.attrs['aria-controls'], entryHelp.attrs.id, 'toggle controls syntax help');
 entryButton.click();
 h.assertEq(entryHelp.hidden, false, 'Rule examples and syntax opens syntax');
 h.assertEq(entryButton.attrs['aria-expanded'], 'true', 'open state accessible');
 h.assertEq(texts(entryButton).join(''), 'Rule examples and syntax ▴', 'open arrow');
 h.assertEq(entryButton.children[1].attrs['aria-hidden'], 'true', 'the arrow is not in the accessible name');
 h.assert(texts(listWidget).some(t => t.startsWith('Rules like “example.com direct” do not work now') && t.includes('Site rules with ports or a protocol also need recognition.')), 'core without sniffing: only unqualified direct site rules are skipped');
 h.assert(texts(api.style()).join('').includes('.mw-toggle > [hidden], .mw-page [hidden], .mw-row[hidden] { display: none; }'), 'toggle and row hiding works outside mw-page');
 h.assert(!/go via VPN/.test((await renderLists({ provider: {}, lists: {} }))._mode.cfgvalue()), 'unknown mode: no guessed meaning');
 {
  const unknown = await renderLists({});
  h.assertEq(unknown._mode.cfgvalue(), 'unknown (could not read the configuration)', 'unknown mode not guessed');
  h.assert(!Object.keys(unknown).some(k => k.endsWith('_inactive')), 'no inactive rows without a mode');
 }
 const uploads = [], writes = [];
 const saved = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/traffic.js', {
  E, api: Object.assign({}, apiU, { upload: async (prefix, content) => { uploads.push(content); return content; }, job: async (...args) => writes.push(args), notify() {} }),
  uci: { changes: async () => ({}) }, ui, view: { extend: v => v }, form, rpc: { declare: () => () => Promise.resolve({}) }
 }).module;
 saved.lists = { rules: 'rules', src: 'src', direct_src: 'direct_src' };
 saved.map = { parse: async () => { saved.edited.rules = 'example.com direct'; saved.edited.direct_src = 'edited'; }, save: async () => {} };
 await saved.handleSaveApply();
 h.assertEq(uploads.join(','), 'example.com direct,edited', 'only edited lists uploaded');
 h.assertEq(writes[0].join(','), 'apply-lists,example.com direct,-,edited', 'Sites and IP addresses are the first apply-lists path');
 console.log('ok - lists form, Sites and IP addresses and save');

 // DOM properties used by subscription events mirror actual browser inputs.
 function FormDOM(tag, attrs, children) {
  const n = E(tag, attrs, children);
  n.value = n.attrs.value || (tag === 'textarea' ? (n.children || []).join('') : '');
  n.checked = n.attrs.checked != null;
  return n;
 }
 const subCalls = [], notices = [];
 const subApi = Object.assign({}, api, readStubs, { busy: async (el, fn) => fn(), write: async (...args) => { subCalls.push(args); return { action: 'unchanged' }; }, job: async (...args) => { subCalls.push(args); return { action: 'unchanged' }; }, notify: s => notices.push(s), reloadWithNotice: s => notices.push(s) });
 const subview = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: FormDOM, ui, Blob, view: { extend: v => v }, location: { reload() {} },
  api: subApi
 }).module;
 {
  const p = await mountSubscription(subview, { url: 'https://p.example/sub', auto_update: true, effective_interval: 12, header_interval: 12, active: 's1', subscriptions: [{ id: 's1', name: 'p', active: true }] });
  const nodes = collect(p); h.assert(!nodes.some(n => n.attrs.type === 'checkbox'), 'schedules moved to Updates');
  h.assert(!nodes.some(n => n.attrs.type === 'number'), 'no numeric interval input');
  subCalls.length = 0;
  await nodes.find(n => n.tag === 'button' && texts(n).includes('Update the subscription in use')).listeners.click();
  h.assertEq(JSON.stringify(subCalls), '[["update-subscription"]]', 'the update button runs only the update job');
  h.assertEq(notices.at(-1), 'Subscription is up to date.', 'unchanged update notice');
  h.assert(texts(p).includes('Subscription updates, including automatic ones, replace your edits.'), 'Advanced update warning');
  h.assert(texts(p).includes('Use Xray JSON with outbounds. For several profiles, use an array and choose by remarks on Home. XrayWRT adds router rules. Put router settings under xraywrt.'), 'config format note');
  h.assert(texts(await mountSubscription(subview, { url: '', subscriptions: [] })).some(t => t.startsWith('Paste the subscription link from your VPN provider.') && t.endsWith('The link is not needed if you use your own configuration.')), 'subscription URL hint without format jargon');
 }
 // Exercise the widget contract and handlers using the actual returned textarea.
 const yamlUploads = [];
 const yamlView = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: FormDOM, ui, Blob, view: { extend: v => v }, location: { reload() {} },
  api: { ...api, ...readStubs, busy: async (el, fn) => fn(), upload: async (...args) => { yamlUploads.push(args); return '/tmp/yaml'; },
   write: async (...args) => { subCalls.push(args); return { action: 'unchanged' }; }, job: async (...args) => { subCalls.push(args); return { action: 'unchanged' }; }, notify: message => notices.push(message), reloadWithNotice: message => notices.push(message) }
 }).module;
 const yamlPage = await mountSubscription(yamlView, { url: 'https://p.example/sub' });
 await openToggle(yamlPage, 'Open editor');
 h.assert(texts(yamlPage).some(t => t.includes('apply editor changes')), 'editor explains dedicated save button');
 const yamlNodes = collect(yamlPage);
 const yaml = yamlNodes.find(n => n.tag === 'textarea');
 h.assertEq(textareaOptions.at(-1)?.monospace, true, 'YAML ui.Textarea monospace');
 h.assertEq(textareaOptions.at(-1)?.wrap, false, 'YAML ui.Textarea no wrap');
 h.assert(yamlNodes.some(n => n.attrs.id === 'mw-config' && n.children.includes(yaml)), 'YAML widget id');
 h.assertEq(yaml.attrs.id, 'widget.mw-config', 'LuCI textarea id');
 h.assert(yaml.attrs.class.split(' ').includes('mw-code'), 'YAML editor class');
 h.assertEq(yaml.value, 'proxies: []\n', 'YAML content initialized');
 yaml.value = 'proxies: []\n# edited';
 await yamlNodes.find(n => n.tag === 'button' && texts(n).includes('Save configuration')).listeners.click();
 h.assertEq(yamlUploads.at(-1).join(','), 'xraywrt-config,' + yaml.value, 'apply uploads live YAML textarea value');
 h.assertEq(subCalls.at(-1).join(','), 'save-config,/tmp/yaml', 'apply saves uploaded YAML');
 h.assertEq(notices.at(-1), 'Configuration is unchanged.', 'unchanged apply notice');
 for (const [action, msg] of [['unchanged', 'Subscription is up to date.'], ['restarted', 'Subscription updated; XrayWRT restarted.'], ['hot_reloaded', 'Subscription updated without restarting Xray.'], ['saved', 'Subscription updated.']]) {
  notices.length = 0;
  const view = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
   E: FormDOM, ui, Blob, view: { extend: v => v }, location: { reload() {} }, confirm: () => true,
   api: { ...api, ...readStubs, busy: async (el, fn) => fn(), job: async () => ({ action }), write: async () => ({}), reloadWithNotice: m => notices.push(m) }
  }).module;
  const ns = collect(await mountSubscription(view, { url: 'https://p.example/sub', ...savedSub }));
  await ns.find(n => n.tag === 'button' && texts(n).includes('Update the subscription in use')).listeners.click();
  h.assertEq(JSON.stringify(notices), JSON.stringify([msg]), 'update notice ' + action);
 }
 console.log('ok - YAML native monospace widget, live upload and unsaved edits');
 console.log('ok - subscription checkbox, hints, save and unchanged notice');

 const p = overview.render([Object.assign({}, base, { subscription_configured: true }), { announce: 'Pay: https://p.example/pay now\nhttp://x.example' }, []]);
 const links = collect(p).filter(n => n.tag === 'a' && ['https://p.example/pay','http://x.example'].includes(n.attrs.href));
 h.assertEq(links.length, 2, 'announce HTTP links');
 h.assert(links.every(n => n.attrs.rel === 'noopener noreferrer' && n.attrs.target === '_blank'), 'announce safe link attributes');
 h.assert(texts(p).some(t => t.includes(' now\n')), 'announce newline preserved');
 const unsafe = overview.render([Object.assign({}, base, { subscription_configured: true }), { announce: 'javascript:alert(1) <b>x</b>' }, []]);
 h.assert(texts(unsafe).includes('javascript:alert(1) <b>x</b>'), 'unsafe announce plain text');
 h.assert(!collect(unsafe).some(n => n.tag === 'a' && String(n.attrs.href).startsWith('javascript:')), 'no unsafe links');
 console.log('ok - safe announce links');
 for (const valid of [null, false]) {
  const p = diag.render([Object.assign({}, base, { config_valid: valid, config_error: 'bad yaml', dns_mode: 'redir-host' }), { provider: { disable_quic: '0' }, provider_lists: true }]);
  const t = texts(p);
  if (valid == null) h.assert(t.includes('The configuration will be checked at startup') && t.includes('–'), 'unknown check neutral');
  else h.assert(t.some(s => s.includes('bad yaml')), 'last core error shown');
  for (const label of ['Traffic mode','DNS mode','Provider settings','Provider lists']) h.assert(t.includes(label), 'diagnostic detail ' + label);
  { const cells = texts(collect(p).find(n => n.attrs.class === 'mw-grid' && texts(n).includes('Provider lists'))); h.assertEq(cells[cells.indexOf('Provider lists') + 1], 'yes', 'provider lists row reads profile.provider_lists'); }
 }
 { const cells = texts(collect(diag.render([base, { provider_lists: false }])).find(n => n.attrs.class === 'mw-grid' && texts(n).includes('Provider lists')));
  h.assertEq(cells[cells.indexOf('Provider settings') + 1], 'no', 'no provider settings read like the provider lists row'); }
 console.log('ok - diagnostics unknown/error and profile details');
});

// Design-review regression cases use the rendered DOM and real event handlers.
seq(async () => {
 h.assertEq(api.safeLink('https://example.org', 'Support').attrs.class, undefined, 'safeLink leaves styling to the theme');
 const messages = {
  http_404: 'not found (HTTP 404)', http_401: 'refused access (HTTP 401)', http_403: 'refused access (HTTP 403)',
  http_500: 'error (HTTP 500)', network: 'cannot reach', too_large: 'too large', invalid_url: 'must start with https://.'
 };
 for (const [code, expected] of Object.entries(messages))
  h.assert(api.errorText({ name: 'JobError', message: 'Subscription download failed: ' + code + ' [E:' + ({http_404: 'subscription_not_found', http_401: 'subscription_access|401', http_403: 'subscription_access|403', http_500: 'subscription_http|500', too_large: 'subscription_large', invalid_url: 'subscription_url', network: 'subscription_network|network'})[code] + ']'  }).includes(expected), 'subscription error ' + code);
 h.assertEq(api.errorText('unrelated'), 'unrelated', 'unrelated errors preserved');
 const content = E('pre'); let opens = 0;
 const toggle = api.toggle('Show', 'Hide', content, () => opens++), button = collect(toggle).find(n => n.tag === 'button');
 h.assert(content.hidden && button.attrs['aria-expanded'] === 'false', 'toggle initially hidden');
 button.listeners.click(); h.assert(!content.hidden && button.attrs['aria-expanded'] === 'true' && opens === 1, 'toggle opens and loads');
 button.listeners.click(); h.assert(content.hidden && opens === 1, 'toggle closes without loading');
 button.listeners.click(); h.assertEq(opens, 2, 'toggle reloads on reopen');
 const dates = [];
 class LocaleDate extends Date { toLocaleString(...args) { dates.push(args); return 'date'; } }
 const dateApi = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, Date: LocaleDate, document: { documentElement: { lang: 'ru' } } }).module;
 dateApi.formatDate(1700000000);
 h.assertEq(JSON.stringify(dates[0]), '["ru",{"dateStyle":"medium","timeStyle":"short"}]', 'date uses document language');
 const active = { ...base, subscription_configured: true, running: true, nft_active: true, policy_active: true };
 const missing = overview.render([{ ...base, core_installed: false }, {}, []]);
 h.assertEq(collect(missing).filter(n => n.tag === 'button' && !n.hidden).length, 2, 'install and manual instructions');
 const manual = overview.render([{ ...active, subscription_configured: false }, {}, []]);
 h.assert(texts(manual).includes('There is no subscription. Unless you set your own configuration on the Advanced page, traffic goes without the VPN.') && !collect(manual).some(n => n.attrs.id === 'mw-sub-url'), 'manual YAML one-line hint');
 h.assert(texts(overview.render([{ ...base, config_valid: false }, {}, []])).includes('Xray did not accept the configuration.'), 'invalid config headline');
 for (const [sub, expected] of [
  [{ expire: 1 }, 'Subscription expired. Renew it with the service.'],
  [{ expire: Date.now()/1000 + 86400 }, 'Subscription expires on'],
  [{ total: 100, download: 90 }, 'Over 90% of the subscription traffic is used.'],
  [{ total: 100, upload: 100 }, 'The subscription traffic is used up.']
 ]) h.assert(texts(overview.render([active, sub, []])).some(t => t.includes(expected)), 'subscription warning ' + expected);
 {
  const failed = 'The last subscription update failed: Expired';
  const failedLines = sub => texts(overview.render([{ ...active, subscription_error: 'Expired [E:subscription_refused|Expired]' }, sub, []])).filter(t => t === failed).length;
  h.assertEq(failedLines({}), 1, 'the failed scheduled update is shown once');
  h.assertEq(failedLines({ expire: Date.now()/1000 + 86400 }), 1, 'an expiry date to come does not explain the failure');
  h.assertEq(failedLines({ expire: 1 }), 0, 'an expired subscription already says why');
  h.assertEq(failedLines({ total: 100, upload: 100 }), 0, 'used-up traffic already says why');
  h.assert(!texts(overview.render([active, {}, []])).some(t => t.startsWith('The last subscription update failed')), 'nothing without a recorded failure');
 }
 const future = Math.floor(Date.now() / 1000) + 86400;
 for (const [sub, shown] of [[{ total: 100, refill_date: future }, true], [{ total: 0, refill_date: future }, false], [{ refill_date: future }, false], [{ total: 100, refill_date: 1 }, false]])
  h.assertEq(texts(overview.render([active, sub, []])).some(t => t.includes('Traffic resets on')), shown, 'traffic reset date ' + JSON.stringify(sub));
 h.assert(!collect(diag.render([base, {}])).some(n => n.tag === 'ul' || n.tag === 'li'), 'checklist without bullets');
 const dv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, api, view: { extend: v => v } }).module;
 const dp = dv.render([{ ...base, config_valid: false, config_error: 'Xray 26.1.1 (Xray, Penetrates Everything.) Custom\nFailed to start: bad proxy in /tmp/xraywrt/config-check.1.json', route: { table: 100, priority: 10 } }, { provider: { dns_hijack: '1', disable_quic: '0' } }]);
 h.assert(texts(dp).includes('The configuration has errors'), 'negative config wording');
 h.assert(texts(dp).some(t => t.includes('Xray says: Failed to start: bad proxy') && !t.includes('Penetrates') && !t.includes('/tmp/')), 'core error extraction');
 const noDatabase = 'config needs a.dat, but geodata.assets does not provide it [E:geodata_missing|a.dat]';
 const missingHelp = texts(dv.render([{ state: 'failed', core_installed: true, config_valid: false, config_error: noDatabase }, {}])).join('|');
 h.assert(missingHelp.includes('The configuration needs a.dat') && !missingHelp.includes('If you use a subscription, update it') && !missingHelp.includes('[E:'), 'missing rule database: Help says what to do');
 h.assert(texts(dp).includes('dns_hijack, disable_quic'), 'provider names');
 h.assert(texts(dp).includes('100 (priority 10)'), 'routing table with priority');
 const subCalls = [], errors = []; let fail = false;
 const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', { ui, Blob, E: (tag, attrs, children) => {
  const n = E(tag, attrs, children); n.value = n.attrs.value || (tag === 'textarea' ? n.children.join('') : ''); n.checked = n.attrs.checked != null; return n;
 }, view: { extend: v => v }, location: { reload() {} }, api: { ...api, ...readStubs, busy: async (el, fn) => { try { return await fn(); } catch(e) { errors.push(e.message); } }, write: async (...args) => { subCalls.push(args); return {}; }, job: async (...args) => { subCalls.push(args); if (fail) throw Object.assign(Error('Subscription not found (HTTP 404). Check the link in your service account.'), { name: 'JobError' }); return {}; }, notify() {} } }).module;
 {
  const p = await mountSubscription(sv, { url: 'https://old.example', auto_update: true, active: 's1', subscriptions: [{ id: 's1', name: 'old', active: true }] }, { content: 'yaml' });
  const updateNow = collect(p).find(n => n.tag === 'button' && texts(n).includes('Update the subscription in use'));
  subCalls.length = 0; await updateNow.listeners.click();
  h.assertEq(JSON.stringify(subCalls), '[["update-subscription"]]', 'Update now: no settings write before the job');
  fail = true; await updateNow.listeners.click();
  h.assertEq(errors.at(-1), 'Subscription not found (HTTP 404). Check the link in your service account.', 'job failure text from api.job');
  h.assert(!/subscriptionError/.test(h.readSource('rootfs/www/luci-static/resources/xraywrt/configuration.js')), 'Subscription does not format job errors itself');
 }
 let logReads = 0;
 const logs = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, view: { extend: v => v }, api: { ...api, readLarge: async () => { logReads++; return { available: true, lines: ['hello'] }; } } }).module;
 const lp = logs.render([base, {}]); h.assertEq(logReads, 0, 'log lazy');
 const logButton = collect(lp).find(n => n.tag === 'button' && texts(n).includes('System log'));
 h.assert(!!logButton, 'theme log toggle button');
 logButton?.listeners.click();
 await Promise.resolve(); h.assertEq(logReads, 1, 'log loads on open');
 console.log('ok - design-review DOM and event regressions');
});

seq(async () => {
 const notices = [];
 // A router reboot: first no connection, then a lost session.
 let error = 'aborted';
 const reboot = [], rebooted = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, view: { extend: v => v }, Date: pollClock, poll: { add: fn => reboot.push(fn) }, api: { ...api,
   read: async () => { if (error) throw Error(error); return { state: 'running', running: true, nft_active: true, policy_active: true }; }, notify: s => notices.push(s) }
 }).module.render([{ ...base, running: true, nft_active: true, policy_active: true }, {}, []]);
 await reboot[0](); await reboot[0](); error = 'Access denied'; await reboot[0](); await reboot[0]();
 h.assertEq(notices.length, 0, 'the status box alone shows a lost connection');
 h.assert(texts(rebooted).includes('The current state is unknown') && !texts(rebooted).includes('XrayWRT is running'), 'no stale state after a lost session');
 h.assert(texts(rebooted).includes('Access denied. Log in to LuCI again, or ask for write access.'), 'the page keeps asking to log in');
 error = ''; await reboot[0]();
 h.assert(texts(rebooted).includes('XrayWRT is running'), 'the state returns with the connection');
 console.log('ok - overview shows a lost connection');
});

// The page was rendered from a fresh status-json: the poll tick LuCI runs right away must not read it again.
seq(async () => {
 const polls = [], reads = []; let now = 1000000;
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, view: { extend: v => v }, poll: { add: fn => polls.push(fn) }, Date: { now: () => now },
  api: { ...api, read: async cmd => { reads.push(cmd); return { state: 'running', running: true }; } }
 }).module;
 ov.render([base, {}, []]);
 await polls[0]();
 h.assertEq(reads.length, 0, 'first poll tick right after render does not re-read the state');
 now += 10000; await polls[0]();
 h.assertEq(JSON.stringify(reads), '["service-state-json"]', 'later poll ticks read the state');
 console.log('ok - overview skips the poll tick right after load');
});

for (const [name, check] of [
 ['headline-only live region', () => { const p = overview.render([base, {}, []]); const headline = collect(p).find(n => n.tag === 'strong'); h.assertEq(headline.attrs['aria-live'], 'polite', 'headline itself is live'); }]
]) { try { check(); console.log('ok - overview ' + name); } catch (e) { console.error(e); process.exitCode = 1; } }
seq(async () => {
 const polls = [];
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, view: { extend: v => v }, Date: pollClock, poll: { add: fn => polls.push(fn) }, api: { ...api, read: async () => ({ state: 'running', running: true }) } }).module;
 const p = ov.render([base, {}, []]); const buttons = collect(p).filter(n => n.tag === 'button');
 await polls[0](); h.assert(buttons.every(b => collect(p).includes(b)), 'status buttons stay mounted to preserve keyboard focus');
 console.log('ok - overview stable status controls');
});

// C5: a hidden tab does not poll; nothing on the page waits for the core,
// so starting -> running updates the status in place without a reload.
seq(async () => {
 const polls = [], reads = []; let reloads = 0, hidden = false, next = { state: 'running', running: true };
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, view: { extend: v => v }, Date: pollClock, poll: { add: fn => polls.push(fn) },
  document: { get hidden() { return hidden; } }, api: { ...api, balancers: async () => ({ balancers: [] }), read: async cmd => { reads.push(cmd); return next; },
   reloadWithNotice: () => { reloads++; } }
 }).module;
 ov.render([{ ...base, running: true, state: 'starting' }, {}]);
 hidden = true; await polls[0]();
 h.assertEq(reads.length, 0, 'hidden tab does not read the service state');
 hidden = false; next = { state: 'starting', running: true }; await polls[0]();
 next = { state: 'running', running: true }; await polls[0](); await polls[0]();
 h.assertEq(reads.length, 3, 'visible tab polls the service state');
 h.assertEq(reloads, 0, 'starting -> running does not reload the page');
 console.log('ok - overview polls in place and skips hidden tab');
});

// Task 17: long actions and service state polling.
seq(async () => {
 const calls = [], polls = [];
 let fresh = { running: true, enabled: true, state: 'running', dns_ok: true, nft_active: true, policy_active: true };
 const notices = [], delays = connectDelays;
 const bridge = { ...api, jobRunning: false,
  busy: (button, fn) => fn(),
  balancers: async () => ({ balancers: [] }),
  job: async (...args) => { calls.push(['job', ...args]); return { core: 'v1', action: 'unchanged' }; },
  service: async (...args) => calls.push(['service', ...args]),
  write: async (...args) => calls.push(['write', ...args]),
  read: async cmd => { calls.push(['read', cmd]); return cmd === 'service-state-json' ? fresh : cmd === 'status-json' ? { ...base, running: true, state: 'running' } : {}; },
  readLarge: async cmd => { calls.push(['readLarge', cmd]); return []; },
  notify() {}, reloadWithNotice: (...args) => notices.push(args)
 };
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, api: bridge, Date: pollClock, poll: { add: (fn, seconds) => polls.push({ fn, seconds }) },
  view: { extend: v => v }, location: { reload() {} }, window: { setTimeout: (fn, ms) => { delays.push(ms); setTimeout(fn, 0); } }
 }).module;
 const click = async (status, label) => {
  const p = ov.render([status, {}, []]);
  if (label === 'Connect') collect(p).find(n => n.attrs.id === 'mw-sub-url').value = ' https://p.example/sub ';
  await collect(p).find(n => n.tag === 'button' && texts(n).includes(label)).listeners.click();
 };
 for (const [status, label, expected, notice] of [
  [base, 'Connect', [['job', 'connect', 'https://p.example/sub']], 'Subscription connected. XrayWRT is starting.'],
  [{ ...base, core_installed: false }, 'Install Xray core', [['job', 'core-update']], 'Xray core v1 installed.'],
  [{ ...base, subscription_configured: true }, 'Update subscription', [['job', 'update-subscription']], 'Subscription is up to date.'],
  [base, 'Start', [['service', 'enable'], ['job', 'service', 'start'], ['read', 'service-state-json']], 'XrayWRT started.'],
  [{ ...base, enabled: true }, 'Start', [['job', 'service', 'start'], ['read', 'service-state-json']], 'XrayWRT started.'],
  [{ ...base, running: true }, 'Stop', [['write', 'stop-now'], ['read', 'service-state-json']], 'XrayWRT stopped. All traffic bypasses the VPN.'],
  [base, 'Restart', [['job', 'service', 'restart'], ['read', 'service-state-json']], 'XrayWRT restarted.']
 ]) {
  calls.length = 0; notices.length = 0; delays.length = 0;
  if (label === 'Stop') fresh = { running: false, state: 'stopped', nft_active: false, policy_active: false };
  await click(status, label);
  h.assertEq(JSON.stringify(calls), JSON.stringify(expected), 'jobs used: ' + label);
  if (notice !== null) h.assertEq(JSON.stringify(notices), JSON.stringify([[notice]]), 'notice passed to reloadWithNotice (before busy ends): ' + label);
  if (label === 'Connect') h.assertEq(JSON.stringify(delays), '[1500]', 'Connect waits 1.5 s inside busy');
 }
 for (const label of ['Start', 'Restart']) {
  notices.length = 0;
  fresh = { running: false, state: 'failed', last_error: 'x', nft_active: true, policy_active: true };
  await click({ ...base, enabled: true }, label);
  h.assertEq(JSON.stringify(notices), '[]', 'a core that refused to start is no success: ' + label);
 }
 {
  // Enter (or "Go" on a phone keyboard) in the first-run link field connects, like the Connect button.
  const p = ov.render([base, {}, []]);
  const form = collect(p).find(n => n.tag === 'form');
  h.assert(form && collect(form).some(n => n.attrs.id === 'mw-sub-url'), 'first-run link field is in a form');
  h.assertEq(findButton(form, 'Connect').attrs.type, 'button', 'Connect does not submit the form a second time');
  collect(p).find(n => n.attrs.id === 'mw-sub-url').value = 'https://p.example/sub';
  calls.length = 0; let prevented = false;
  await form.listeners.submit({ preventDefault: () => { prevented = true; } }); await settle();
  h.assert(prevented, 'first-run submit stays on the page');
  h.assertEq(JSON.stringify(calls), JSON.stringify([['job', 'connect', 'https://p.example/sub']]), 'Enter in the first-run link field connects');
 }
 console.log('ok - overview jobs used');
 h.assert(collect(ov.render([base, {}, []])).filter(n => n.attrs['data-mw-job'] != null).every(n => n.attrs.disabled == null), 'idle buttons omit disabled attribute (LuCI stringifies false)');
 bridge.jobRunning = true;
 h.assert(collect(ov.render([base, {}, []])).filter(n => n.attrs['data-mw-job'] != null).every(n => n.attrs.disabled === true), 'already-running job disables buttons at render');
 const stop = collect(ov.render([{ ...base, running: true }, {}, []])).find(n => n.tag === 'button' && texts(n).includes('Stop'));
 h.assert(stop && stop.attrs.disabled == null && !stop.hasAttribute('data-mw-job'), 'Stop remains enabled during another job');
 h.assert(collect(ov.render([{ ...base, state: 'starting' }, {}, []])).some(n => n.tag === 'button' && texts(n).includes('Stop')), 'a supervisor still preparing offers Stop');
 bridge.jobRunning = false;
 const marked = ov.render([{ ...base, subscription_configured: true }, {}, []]);
 for (const label of ['Start', 'Restart', 'Update subscription'])
  h.assert(collect(marked).find(n => n.tag === 'button' && texts(n).includes(label)).attrs['data-mw-job'] != null, label + ' marked as job starter');
 for (const [details, expected] of [
  [{ state: 'starting' }, 'Starting…'],
  [{ state: 'degraded', running: true, nft_active: true, policy_active: true }, 'VPN is not responding: site addresses cannot be resolved (DNS)'],
  [{ state: 'failed', last_error: 'x' }, 'XrayWRT stopped because of an error.'],
  [{ state: 'failed', last_error: 'x', nft_active: true, policy_active: true }, 'XrayWRT stopped because of an error.'],
  [{ state: 'failed', config_valid: false, nft_active: true, policy_active: true }, 'Xray did not accept the configuration.'],
  [{ state: 'stopped', config_valid: false }, 'Xray did not accept the configuration.'],
  [{ state: 'running', running: true, nft_active: true, policy_active: true, dns_ok: false }, 'XrayWRT is running, but sites may not open: DNS does not answer']
 ]) {
  const p = ov.render([{ ...base, ...details }, {}, []]);
  h.assert(texts(p).includes(expected), 'headline per state: ' + details.state);
  h.assert(collect(p).some(n => n.attrs['aria-live'] === 'polite' && texts(n).includes(expected)), 'headline is polite');
 }
 console.log('ok - overview headline per state');
 polls.length = 0;
 fresh = { running: true, enabled: true, state: 'running', dns_ok: true, nft_active: true, policy_active: true };
 const p = ov.render([{ ...base, state: 'stopped', config_valid: false }, {}, []]);
 h.assertEq(polls.length, 1, 'one status poll'); h.assertEq(polls[0].seconds, 10, 'poll every 10 seconds');
 const before = collect(p).find(n => n.tag === 'strong');
 // A slow restart blocks traffic: the page must keep reading the state meanwhile.
 calls.length = 0; bridge.jobRunning = true; await polls[0].fn(); bridge.jobRunning = false;
 h.assertEq(JSON.stringify(calls), JSON.stringify([['read', 'service-state-json']]), 'poll uses cheap state read');
 h.assert(collect(p).includes(before), 'status headline stays mounted (focus-safe update)');
 h.assertEq(before.textContent, 'XrayWRT is running', 'headline updated in place');
 fresh = { running: false, enabled: true, state: 'stopped', nft_active: false, policy_active: false };
 await collect(p).find(n => n.tag === 'button' && texts(n).includes('Stop')).listeners.click();
 h.assertEq(JSON.stringify(calls.at(-2)), JSON.stringify(['write', 'stop-now']), 'preserved control uses fresh service state');
 h.assertEq(before.attrs['aria-live'], 'polite', 'only headline announces status');
 h.assert(!collect(p).some(n => n.attrs['aria-live'] && collect(n).some(c => c.tag === 'button')), 'live region excludes buttons');
 const live = ov.render([{ ...base, config_valid: false }, {}, []]);
 fresh = { running: true, enabled: true, state: 'running', dns_ok: false, nft_active: true, policy_active: true }; await polls[1].fn();
 h.assert(texts(live).includes('XrayWRT is running, but sites may not open: DNS does not answer'), 'same-state DNS change updates headline');
 fresh = { running: false, state: 'stopped', enabled: false, nft_active: false, policy_active: false }; await polls[1].fn();
 h.assert(texts(live).includes('Xray did not accept the configuration.'), 'poll preserves full status fields');
 for (const [policy, expected] of [[true, 'VPN traffic is blocked. Press Restart. If that does not help, press Stop: the internet will work without the VPN.'], [false, 'All traffic goes without the VPN.']]) {
  fresh = { running: false, state: 'failed', enabled: true, nft_active: policy, policy_active: policy }; await polls[1].fn();
  h.assert(texts(live).includes(expected), 'poll updates blocked traffic: ' + policy);
 }
 console.log('ok - overview poll');
 const noticeApi = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', {
  E, ui, fs: { exec: async () => ({}) }, setTimeout() {}, location: { reload() {} }
 }).module;
 noticeApi.read = async cmd => { h.assertEq(cmd, 'job-status', 'notice reads current job'); return { state: 'running', op: 'core-update', id: '1' }; };
 const noticeView = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, api: noticeApi, poll: { add() {} }, view: { extend: v => v }
 }).module;
 for (const status of [base, { ...base, core_installed: false }]) {
  const p = noticeView.render([status, {}, []]); await Promise.resolve(); await Promise.resolve();
  h.assert(texts(p).includes('"Xray core update" is running…'), 'job notice shown on page');
  h.assert(texts(p).includes('You can close the page — the operation continues on the router.'), 'muted note in job notice');
 }
 console.log('ok - overview job notice');
});

// Stop while the job slot is taken: the poll must neither turn Stop into "started" nor
// re-enable the busy button, and a failed stop names its reason.
seq(async () => {
 const polls = [], notices = [], writes = [];
 let stateReads = 0, disabledDuringStop = null, toggle = null, shown = null;
 const stopped = { running: false, state: 'stopped', enabled: true, nft_active: false, policy_active: false };
 const held = { ...stopped, nft_active: true, policy_active: true };
 const running = { running: true, state: 'running', enabled: true, dns_ok: true, nft_active: true, policy_active: true };
 const makeView = (reply) => h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, setTimeout: (fn) => fn(), Date: pollClock, poll: { add: (fn) => polls.push(fn) }, view: { extend: v => v }, location: {}, window: {},
  api: { ...api, jobRunning: false,
   busy: async (button, fn) => { button.disabled = true; try { return await fn(); } catch (e) { notices.push('error: ' + e.message); } finally { button.disabled = false; } },
   job: async () => { throw new Error('Stop does not wait for the job slot'); },
   write: async (cmd) => { writes.push(cmd); return {}; },
   read: async (cmd) => { if (cmd !== 'service-state-json') return {}; return reply(++stateReads); },
   reloadWithNotice: (m) => notices.push(m), notify() {} } }).module;
 const clickStop = async (view) => {
  polls.length = 0;
  const page = view.render([{ ...base, ...running }, {}, []]);
  shown = page;
  toggle = collect(page).find(n => n.tag === 'button' && texts(n).includes('Stop'));
  await toggle.listeners.click();
 };
 // Polls run inside the wait loop: one still sees the service running, the next sees it stopped.
 await clickStop(makeView(async (n) => {
  if (n === 1) { await polls[0](); disabledDuringStop = toggle.disabled; await polls[0](); return running; }
  if (n === 4) { h.assert(texts(shown).includes('Stopping…'), 'still stopping while the rules are in place'); h.assertEq(notices.length, 0, 'no direct claim while traffic is blocked'); }
  return n === 2 ? running : n < 5 ? held : stopped;
 }));
 h.assertEq(JSON.stringify(writes), '["stop-now"]', 'Stop is not a job');
 h.assertEq(disabledDuringStop, true, 'a poll does not re-enable Stop while it works');
 h.assertEq(JSON.stringify(notices), JSON.stringify(['XrayWRT stopped. All traffic bypasses the VPN. Starts again after a router reboot.']), 'the notice says stopped, not started');
 // The service never stops: the reason is the stop, not the busy job.
 notices.length = 0;
 await clickStop(makeView(async () => running));
 h.assertEq(JSON.stringify(notices), JSON.stringify(['error: XrayWRT did not stop. Try again.']), 'failed stop names its own reason');
 notices.length = 0;
 await clickStop(makeView(async () => held));
 h.assertEq(JSON.stringify(notices), JSON.stringify(['error: XrayWRT did not stop. Try again.']), 'blocked traffic is never reported as direct');
 h.assert(findButton(shown, 'Stop') && texts(shown).includes('XrayWRT is not running'), 'a failed stop leaves the truth and Stop on the page');
 console.log('ok - overview Stop beside a job');
});

// Where traffic goes, in every state: the sentence on the page and the way out.
seq(async () => {
 const DIRECT = 'All traffic goes without the VPN.', WAIT = 'Wait until the operation finishes, or press Stop: the internet will work without the VPN.';
 const up = { running: true, state: 'running', nft_active: true, policy_active: true }, held = { running: false, state: 'stopped', nft_active: true, policy_active: true };
 const ERROR = 'XrayWRT stopped because of an error.', OFF = 'XrayWRT is not running', RESTART = 'Press Restart. If that does not help, press Stop: the internet will work without the VPN.';
 const failures = [], UNKNOWN = ['The current state is unknown', 'Reload the page. If sites do not open, press Stop: the internet will work without the VPN.'];
 const NO_CORE = 'The Xray core is not installed, so VPN traffic is blocked.';
 for (const [name, details, job, expected, buttons] of [
  ['running', up, false, ['XrayWRT is running', 'Traffic goes through the VPN according to your rules.'], 'Restart,Stop'],
  // The nft table alone already rejects traffic when nothing listens behind it.
  ['nft table present, route missing, core down', { state: 'failed', last_error: 'x', nft_active: true, policy_active: false }, false, [ERROR, 'VPN traffic is blocked. ' + RESTART], 'Restart,Stop'],
  ['nft table present, route missing, stopped', { ...held, policy_active: false }, false, [OFF, 'VPN traffic is blocked. ' + RESTART], 'Restart,Stop'],
  ['nft table present, route missing, core up', { ...up, policy_active: false, nft_active: true }, false, ['XrayWRT is running, but VPN traffic is blocked.', 'Press Restart. If that does not help, press Stop: the internet will work without the VPN.'], 'Restart,Stop'],
  ['no core, route missing', { ...held, core_installed: false, policy_active: false }, false, [NO_CORE], 'Install Xray core,Stop'],
  ['nft state missing', { state: 'stopped', nft_active: undefined }, false, UNKNOWN, 'Restart,Stop'],
  ['nft state unreadable', { ...up, nft_active: null }, false, UNKNOWN, 'Restart,Stop'],
  ['no core, nft state missing', { core_installed: false, nft_active: undefined }, false, UNKNOWN, 'Install Xray core,Stop'],
  ['running, rules missing', { ...up, nft_active: false, policy_active: false }, false, ['XrayWRT is running, but all traffic goes without the VPN.', 'Press Restart.'], 'Restart,Stop'],
  ['running, DNS silent', { ...up, dns_ok: false }, false, ['XrayWRT is running, but sites may not open: DNS does not answer'], 'Restart,Stop'],
  ['running, rules missing, job', { ...up, nft_active: false, policy_active: false }, true, ['XrayWRT is running, but all traffic goes without the VPN.'], 'Restart,Stop'],
  ['route missing, core up, job', { ...up, policy_active: false }, true, ['XrayWRT is running, but VPN traffic is blocked.', WAIT], 'Restart,Stop'],
  ['degraded', { ...up, state: 'degraded' }, false, ['VPN is not responding: site addresses cannot be resolved (DNS)'], 'Restart,Stop'],
  ['degraded, rules missing', { ...up, state: 'degraded', nft_active: false, policy_active: false }, false, ['XrayWRT is running, but all traffic goes without the VPN.', 'Press Restart.'], 'Restart,Stop'],
  ['stopped by the user', { state: 'stopped' }, false, ['Stopped', DIRECT], 'Start'],
  ['stopped, job', { state: 'stopped' }, true, ['Stopped', DIRECT], 'Start'],
  ['slow restart, job not known yet', held, false, [OFF, 'VPN traffic is blocked. ' + RESTART], 'Restart,Stop'],
  ['slow restart', held, true, [OFF, 'VPN traffic is blocked. ' + WAIT], 'Restart,Stop'],
  ['starting, direct', { state: 'starting' }, false, ['Starting…', 'Until XrayWRT starts, all traffic goes without the VPN.'], 'Restart,Stop'],
  ['starting, blocked', { state: 'starting', running: true, nft_active: true, policy_active: true }, false, ['Starting…', 'VPN traffic is blocked until XrayWRT starts. If you need the internet now, press Stop: it will work without the VPN.'], 'Restart,Stop'],
  ['failed, direct', { state: 'failed', last_error: 'x' }, false, [ERROR, DIRECT], 'Restart,Stop'],
  ['failed, blocked', { state: 'failed', last_error: 'x', nft_active: true, policy_active: true }, false, [ERROR, 'VPN traffic is blocked. ' + RESTART], 'Restart,Stop'],
  ['no core, direct', { core_installed: false }, false, ['Xray core is not installed', DIRECT], 'Install Xray core'],
  ['no core, blocked', { core_installed: false, state: 'failed', nft_active: true, policy_active: true }, false, [NO_CORE, 'Install the core, or press Stop: the internet will work without the VPN.'], 'Install Xray core,Stop'],
  ['no core, blocked, job', { ...held, core_installed: false }, true, [NO_CORE, 'Install the core, or press Stop: the internet will work without the VPN.'], 'Install Xray core,Stop']
 ]) try {
  const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
   E, poll: { add() {} }, view: { extend: v => v }, api: { ...api, jobRunning: job } }).module;
  const p = ov.render([{ ...base, subscription_configured: true, ...details }, {}, []]), t = texts(p);
  for (const line of expected) h.assert(t.includes(line), 'traffic, ' + name + ': ' + line);
  const blocked = t.some(s => /VPN traffic is blocked/.test(s));
  h.assertEq(blocked, !!details.nft_active && !(details.policy_active && ['running', 'degraded'].includes(details.state)), 'traffic, ' + name + ': blocked or not');
  h.assert(!(blocked && t.some(s => /^All traffic goes|^Traffic goes/.test(s))), 'traffic, ' + name + ': one answer');
  if (job) h.assert(!t.some(s => s.includes('Press Restart')), 'traffic, ' + name + ': no advice to press a disabled button');
  const visible = collect(p).filter(n => n.tag === 'button' && !n.hidden);
  h.assertEq(visible.map(n => texts(n).join('')).filter(s => ['Install Xray core', 'Start', 'Stop', 'Restart'].includes(s)).sort().join(), buttons, 'traffic, ' + name + ': buttons');
  const stop = findButton(p, 'Stop');
  if (blocked) h.assert(!stop.hidden && !stop.attrs.disabled && !stop.hasAttribute('data-mw-job'), 'traffic, ' + name + ': Stop works during a job');
 } catch (e) { failures.push(e.message); }
 h.assertEq(failures.join('\n'), '', 'traffic state table');
 // No subscription: the hint about direct traffic is not shown over blocked traffic.
 {
  const polls = [];
  const bridge = { ...api, jobRunning: false, read: async () => ({ running: false, state: 'failed', nft_active: true, policy_active: true }) };
  const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, Date: pollClock, poll: { add: fn => polls.push(fn) }, view: { extend: v => v }, api: bridge }).module;
  const p = ov.render([{ ...base, ...up }, {}, []]);
  const hinted = () => texts(p).some(s => s.startsWith('There is no subscription. Unless'));
  h.assert(hinted() && !texts(p).includes('Traffic goes through the VPN according to your rules.'), 'no subscription: the hint, not a VPN claim');
  await polls[0]();
  h.assert(!hinted(), 'no hint while traffic is blocked');
 }
 // The connection drops, then Stop is pressed: its own reads replace the unknown state.
 {
  const polls = [], reports = []; let reads = 0, shown;
  const bridge = { ...api, jobRunning: false, notify() {}, busy: async (b, fn) => fn(), write: async () => ({}), reloadWithNotice: m => reports.push(m),
   read: async () => { if (++reads === 1) throw Error('down'); if (reads === 3) h.assert(texts(shown).includes('Stopping…') && !texts(shown).includes('The current state is unknown'), 'Stop replaces the unknown state'); return reads < 3 ? held : { ...held, nft_active: false, policy_active: false }; } };
  const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, Date: pollClock, setTimeout: fn => fn(), poll: { add: fn => polls.push(fn) }, view: { extend: v => v }, api: bridge }).module;
  shown = ov.render([{ ...base, ...up }, {}, []]);
  await polls[0]();
  h.assert(!texts(shown).some(s => s.startsWith('There is no subscription. Unless')), 'no traffic claim while the state is unknown');
  await findButton(shown, 'Stop').listeners.click();
  h.assertEq(reports.length, 1, 'Stop finished');
 }
 // A job found after the page opened changes the sentence at once.
 {
  let found; const bridge = { ...api, jobRunning: false, jobNotice: (error, onJob) => { found = onJob; return E('div'); } };
  const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, poll: { add() {} }, view: { extend: v => v }, api: bridge }).module;
  const p = ov.render([{ ...base, ...held }, {}, []]);
  bridge.jobRunning = true; found();
  h.assert(texts(p).some(t => t.includes('Wait until the operation finishes, or press Stop')), 'a discovered job changes the advice');
 }
 // Stop during this page's own slow Restart: its late result must not replace the result of Stop.
 for (const late of ['ok', 'error']) {
  const notices = [], writes = []; let finish, reads = 0;
  const bridge = { ...api, jobRunning: false, notify() {},
   busy: async (b, fn) => { try { return await fn(); } catch (e) { notices.push('error: ' + e.message); } },
   job: (op, action) => { h.assertEq(action, 'restart', 'only Restart takes the job slot'); bridge.jobRunning = true; return new Promise((ok, no) => { finish = () => { bridge.jobRunning = false; late === 'ok' ? ok({}) : no(Error('Start failed')); }; }); },
   write: async cmd => { writes.push(cmd); return {}; },
   read: async () => { if (++reads === 2) { finish(); await settle(); } return reads < 4 ? held : { ...held, nft_active: false, policy_active: false }; },
   reloadWithNotice: m => notices.push(m) };
  const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, setTimeout: fn => fn(), poll: { add() {} }, view: { extend: v => v }, api: bridge }).module;
  const p = ov.render([{ ...base, ...up }, {}, []]);
  const restart = findButton(p, 'Restart').listeners.click();
  await findButton(p, 'Stop').listeners.click(); await restart;
  h.assertEq(writes.join(), 'stop-now', 'Stop goes past the running job');
  h.assertEq(JSON.stringify(notices), '["XrayWRT stopped. All traffic bypasses the VPN."]', 'Stop during Restart, late ' + late);
 }
 console.log('ok - overview traffic state table');
});

// Review round 1: one block per finding, so one failure does not hide another.
{
 const overviewWith = (bridge, extra = {}) => h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, Date: pollClock, setTimeout: fn => fn(), poll: { add() {} }, view: { extend: v => v }, ...extra,
  api: { ...api, jobRunning: false, notify() {}, ...bridge } }).module;
 const up = { running: true, state: 'running', nft_active: true, policy_active: true };
 const held = { running: false, state: 'stopped', nft_active: true, policy_active: true };
 const off = { running: false, state: 'stopped', nft_active: false, policy_active: false };
 const HINT = 'There is no subscription. Unless you set your own configuration on the Advanced page, traffic goes without the VPN.';
 const STOPPED = 'XrayWRT stopped. All traffic bypasses the VPN.';

 seq(async () => {
  const polls = [], bridge = { read: async () => up };
  const p = overviewWith(bridge, { poll: { add: fn => polls.push(fn) } }).render([{ ...base, ...off, state: 'starting' }, {}, []]);
  await polls[0]();
  h.assert(texts(p).includes('XrayWRT is running') && texts(p).includes(HINT), 'started without a subscription: the page says there is no VPN');
  console.log('ok - overview no VPN claim after a start without a subscription');
 });

 // A page whose own Restart is still running when Stop is pressed.
 const stopDuringRestart = (read, { status = {}, write = async () => ({}) } = {}) => {
  const notices = [], waits = []; let finish;
  const bridge = {
   busy: async (b, fn) => { try { return await fn(); } catch (e) { notices.push('error: ' + e.message); } },
   job: function() { bridge.self.jobRunning = true; return new Promise((ok, no) => { finish = error => { bridge.self.jobRunning = false; error ? no(error) : ok({}); }; }); },
   jobNotice: () => E('div'),
   write, read: async () => read(), reloadWithNotice: m => notices.push(m), notify: m => notices.push('error: ' + m) };
  bridge.self = { ...api, jobRunning: false, ...bridge };
  const view = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
   E, poll: { add() {} }, view: { extend: v => v }, setTimeout: (fn, ms) => { waits.push(ms); fn(); }, api: bridge.self }).module;
  const p = view.render([{ ...base, subscription_configured: true, ...up, ...status }, {}, []]);
  return { p, notices, waits, restart: findButton(p, 'Restart').listeners.click(), stop: () => findButton(p, 'Stop').listeners.click(),
   finish: error => finish(error) };
 };
 seq(async () => {
  let n = 0;
  const t = stopDuringRestart(() => { if (++n === 1 || n === 3) throw Error('XHR request timed out'); return n < 5 ? held : off; });
  await t.stop(); t.finish(); await t.restart;
  h.assertEq(JSON.stringify(t.notices), JSON.stringify([STOPPED]), 'a failed read does not end Stop');
  console.log('ok - overview Stop survives failed reads');
 });
 seq(async () => {
  const t = stopDuringRestart(() => { throw Error('Access denied'); });
  await t.stop();
  h.assert(texts(t.p).includes('The current state is unknown') && texts(t.p).includes(api.ACCESS_DENIED), 'a lost session during Stop leaves no stale claim');
  console.log('ok - overview Stop shows a lost session');
 });
 seq(async () => {
  const t = stopDuringRestart(() => held);
  await t.stop();
  h.assertEq(JSON.stringify([...new Set(t.waits)]), '[2000]', 'Stop reads the state every 2 s');
  h.assert(t.waits.length <= 60, 'at most 60 waits: ' + t.waits.length);
  console.log('ok - overview Stop polls gently');
 });
 // A job found on the page ends during Stop.
 seq(async () => {
  let found, during, reads = 0; const bridge = { jobNotice: (error, onJob) => { found = onJob; return E('div'); }, busy: async (b, fn) => fn(), job: async () => ({}), write: async () => ({}), reloadWithNotice() {} };
  let p; bridge.read = async () => { if (++reads === 1) { p.view.jobRunning = false; return up; } during = findButton(p.page, 'Restart').hidden; return off; };
  const self = { ...api, notify() {}, ...bridge, jobRunning: false };
  const view = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, poll: { add() {} }, view: { extend: v => v }, setTimeout: fn => fn(), api: self }).module;
  p = { view: self, page: view.render([{ ...base, ...up }, {}, []]) };
  self.jobRunning = true; found();
  h.assert(!findButton(p.page, 'Restart').hidden, 'Restart is there before Stop');
  await findButton(p.page, 'Stop').listeners.click();
  h.assertEq(during, true, 'no Restart while Stop works');
  console.log('ok - overview no Restart during Stop');
 });
 // Restart fails while stop-now is pending.
 for (const accepted of [false, true]) seq(async () => {
  let answer;
  const t = stopDuringRestart(() => off, { write: () => new Promise((ok, no) => { answer = () => accepted ? ok({}) : no(Error('Stop refused')); }) });
  const stop = t.stop(); await settle();
  t.finish(Error('Start failed')); await t.restart; answer(); await stop;
  h.assertEq(JSON.stringify(t.notices), JSON.stringify(accepted ? [STOPPED] : ['error: Stop refused']), 'the result of Stop is shown, accepted: ' + accepted);
  console.log('ok - overview Restart error while Stop is pending, accepted: ' + accepted);
 });
 for (const [name, status] of [['vpn', {}], ['degraded', { state: 'degraded' }], ['direct', { nft_active: false, policy_active: false }], ['blocked', { policy_active: false }]]) seq(async () => {
  const t = stopDuringRestart(() => off, { status: { ...status, subscription_configured: false } });
  h.assert(texts(t.p).includes('Restarting…') && !texts(t.p).some(s => s.includes('Press Restart')), 'restart is named: ' + name);
  const hint = collect(t.p).find(n => n.attrs.class === 'cbi-section' && texts(n).includes(HINT));
  h.assert(!hint || hint.hidden, 'no traffic hint while restarting: ' + name);
  t.finish(); await t.restart;
  console.log('ok - overview Restarting: ' + name);
 });
 seq(async () => {
  const CLAIM = 'Traffic goes through the VPN according to your rules.';
  const t = stopDuringRestart(() => ({ ...held, state: 'failed', last_error: 'x' }));
  h.assert(!texts(t.p).includes(CLAIM), 'no VPN claim once Restart is pressed');
  h.assert(texts(t.p).includes('Restarting…') && !findButton(t.p, 'Stop').hidden, 'Restart is named and Stop stays');
  t.finish(Error('Start failed')); await t.restart;
  h.assert(!texts(t.p).includes(CLAIM) && texts(t.p).includes('XrayWRT stopped because of an error.') && texts(t.p).some(s => s.startsWith('VPN traffic is blocked.')), 'a failed Restart shows the fresh state');
  h.assertEq(JSON.stringify(t.notices), '["error: Start failed"]', 'the Restart error is shown');
  console.log('ok - overview no stale VPN claim after Restart');
 });
}

// Lane F2: R14 Overview failed/degraded alert, next steps, config_valid over failed
seq(async () => {
 const ov = overview;
 // config_valid === false wins over state === 'failed'
 const listLines = ['Saved [E:apply_lists]', 'x [E:lists_download|1|2|a.example|http_500]', 'x [E:apply_partial]', 'Saved [E:apply_lists]'];
 for (const readOnly of [false, true]) {
  const page = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, poll: { add() {} }, view: { extend: v => v }, location: {}, window: {}, api: { ...api, readOnly: () => readOnly } }).module;
  const shown = texts(page.render([{ ...base, apply_warning: listLines.join('\n') }, {}, []])).find(t => t.includes('a.example')) || '';
  h.assertEq(shown.split('\n').length, 3, 'each coded line is shown once');
  h.assert(!shown.includes('[E:') && /Lists were saved.*\n.*error 500.*\nSettings were accepted/.test(shown), 'each line is translated');
 }
 const invalidAndFailed = ov.render([{ ...base, state: 'failed', config_valid: false, last_error: 'some error', config_error: 'bad config' }, {}, []]);
 const invalidNodes = collect(invalidAndFailed);
 h.assert(texts(invalidAndFailed).includes('Xray did not accept the configuration.'), 'config_valid wins over failed');
 h.assert(invalidNodes.some(n => /alert-message error/.test(n.attrs.class || '')), 'invalid config has alert-message error');
 h.assert(texts(invalidAndFailed).includes('What to do: update the subscription, correct your rules on the Rules page or fix the configuration.'), 'invalid config next step');
 h.assert(invalidNodes.some(n => n.tag === 'a' && n.attrs.href?.includes('help') && texts(n).includes('Open Help')), 'invalid config diagnostics link');
 h.assert(texts(invalidAndFailed).some(t => t.includes('Details:')), 'invalid config shows details');

 // state === 'failed' without config_valid === false
 const failedOnly = ov.render([{ ...base, state: 'failed', last_error: 'service died' }, {}, []]);
 const failedNodes = collect(failedOnly);
 h.assert(texts(failedOnly).includes('XrayWRT stopped because of an error.'), 'failed headline');
 h.assert(failedNodes.some(n => /alert-message error/.test(n.attrs.class || '')), 'failed has alert-message error');
 h.assert(!texts(failedOnly).includes('What to do: update the subscription, correct your rules on the Rules page or fix the configuration.'), 'a crash is not fixed by the generic step');
 h.assert(failedNodes.some(n => n.tag === 'a' && n.attrs.href?.includes('help') && texts(n).includes('Open Help')), 'failed diagnostics link');
 h.assert(texts(failedOnly).some(t => t.includes('Details:')), 'failed shows details');

 // The generic step is only for configuration errors; other errors say what to do themselves.
 const nextStepFor = (extra) => texts(ov.render([{ ...base, ...extra }, {}, []])).includes('What to do: update the subscription, correct your rules on the Rules page or fix the configuration.');
 h.assert(nextStepFor({ state: 'failed', last_error: 'Config rejected [E:config_rejected]' }), 'failed with a rejected config: generic step');
 h.assert(!nextStepFor({ state: 'failed', last_error: 'Port 53 is used by AdGuardHome [E:dns_port_busy|AdGuardHome]' }), 'failed with its own instruction: no generic step');
 h.assert(!nextStepFor({ state: 'failed', last_error: 'Xray stopped [E:core_exited]' }), 'failed after a crash: no generic step');
 h.assert(nextStepFor({ state: 'failed', config_valid: false, config_error: 'Failed to start: main: bad' }), 'core rejection text: generic step');
 h.assert(!nextStepFor({ state: 'failed', config_valid: false, last_error: 'Not enough memory [E:config_test_oom]' }), 'memory error: no generic step');
 h.assert(!nextStepFor({ state: 'stopped', config_valid: false, config_error: 'geodata x.dat: download failed [E:geodata_download|x.dat|network]' }), 'download error: no generic step');
 // Xray never saw a config whose geodata download failed: an error, not a rejection.
 const download = 'geodata x.dat: download failed (network) [E:geodata_download|x.dat|network]';
 const notChecked = ov.render([{ ...base, state: 'failed', config_valid: false, nft_active: true, policy_active: true, last_error: download, config_error: download }, {}, []]);
 h.assert(texts(notChecked).includes('XrayWRT stopped because of an error.'), 'download failure: error headline, not a rejection');
 h.assert(!texts(notChecked).some(t => t.includes('did not accept')), 'download failure: no rejection claim');
 h.assert(texts(notChecked).some(t => t.includes('Could not download the geodata file x.dat')), 'download failure: real reason as detail');
 h.assert(!texts(notChecked).includes('What to do: update the subscription, correct your rules on the Rules page or fix the configuration.'), 'download failure: no fix-config hint');
 h.assert(collect(notChecked).some(n => n.tag === 'a' && n.attrs.href?.includes('help')), 'download failure: diagnostics link');
 h.assert(texts(ov.render([{ ...base, state: 'failed', config_valid: false, last_error: 'geodata x.dat: download failed (too_large) [E:geodata_download|x.dat|too_large]', config_error: 'geodata x.dat: download failed (too_large) [E:geodata_download|x.dat|too_large]' }, {}, []])).includes('XrayWRT stopped because of an error.'), 'too large download: error headline');
 h.assert(texts(ov.render([{ ...base, state: 'failed', config_valid: false, last_error: 'config needs x.dat, but geodata.assets does not provide it [E:geodata_missing|x.dat]', config_error: 'config needs x.dat, but geodata.assets does not provide it [E:geodata_missing|x.dat]' }, {}, []])).includes('Xray did not accept the configuration.'), 'missing geodata stays a config problem');

 // state === 'degraded'
 const degraded = ov.render([{ ...base, state: 'degraded' }, {}, []]);
 const degradedNodes = collect(degraded);
 h.assert(degradedNodes.some(n => /alert-message warning/.test(n.attrs.class || '')), 'degraded has alert-message warning');
 h.assert(degradedNodes.some(n => n.tag === 'a' && n.attrs.href?.includes('help') && texts(n).includes('Open Help')), 'degraded diagnostics link');

 // running but dns_ok === false
 const dnsBad = ov.render([{ ...base, state: 'running', running: true, nft_active: true, policy_active: true, dns_ok: false }, {}, []]);
 const dnsBadNodes = collect(dnsBad);
 h.assert(dnsBadNodes.some(n => /alert-message warning/.test(n.attrs.class || '')), 'running bad dns has alert-message warning');
 h.assert(dnsBadNodes.some(n => n.tag === 'a' && n.attrs.href?.includes('help') && texts(n).includes('Open Help')), 'bad dns diagnostics link');

 // normal stopped / normal running have no alert-message
 const normalStopped = ov.render([{ ...base, state: 'stopped' }, {}, []]);
 h.assert(!collect(normalStopped).some(n => !n.hidden && /alert-message/.test(n.attrs.class || '')), 'clean stopped has no alert');
 const normalRunning = ov.render([{ ...base, state: 'running', running: true, nft_active: true, policy_active: true, dns_ok: true }, {}, []]);
 h.assert(!collect(normalRunning).some(n => !n.hidden && /alert-message/.test(n.attrs.class || '')), 'clean running has no alert');

 console.log('ok - overview R14 status alert and diagnostics link');
});

// Lane F2: R41 + R42 + R48
seq(async () => {
 const ov = overview;
 // R42: Restart button hidden when stopped, visible when running
 const stoppedPage = ov.render([{ ...base, running: false }, {}, []]);
 const restartStopped = findButton(stoppedPage, 'Restart');
 h.assert(restartStopped && restartStopped.hidden === true, 'Restart hidden when stopped');
 const runningPage = ov.render([{ ...base, running: true, subscription_configured: true }, {}, []]);
 const restartRunning = findButton(runningPage, 'Restart');
 h.assert(restartRunning && restartRunning.hidden !== true, 'Restart visible when running');

 // R42: Start button without subscription is plain cbi-button with explanation
 const noSubPage = ov.render([{ ...base, running: false, subscription_configured: false }, {}, []]);
 const startNoSub = findButton(noSubPage, 'Start');
 h.assertEq(startNoSub.attrs.class, 'cbi-button', 'Start without subscription is plain button');
 h.assert(texts(noSubPage).some(t => t.includes('There is no subscription. If you start XrayWRT now, the VPN will not work: all traffic goes direct, unless you have set your own configuration.')), 'no sub explanation note shown');

 // R42: autostart wording
 const bootEnabled = ov.render([{ ...base, enabled: true }, {}, []]);
 h.assert(texts(bootEnabled).includes('Starts on boot'), 'autostart enabled wording');
 const bootDisabled = ov.render([{ ...base, enabled: false }, {}, []]);
 h.assert(texts(bootDisabled).includes('Does not start on boot'), 'autostart disabled wording');

 console.log('ok - overview R41 R42 R48');
});


// Lane F2: R43 + R44 + R46
seq(async () => {
 const ov = overview;
 // R43: subscription panel shows '—' when no data, and manual-only auto-update
 const emptySub = ov.render([{ ...base, subscription_configured: true, running: true }, {}, []]);
 const emptySubTexts = texts(emptySub);
 h.assert(emptySubTexts.includes('—'), 'subscription shows dash when no data');
 h.assert(!emptySubTexts.includes('Unlimited') && !emptySubTexts.includes('No expiry'), 'empty sub omits Unlimited/No expiry');
 h.assert(emptySubTexts.includes('The subscription sets no update interval, so it is not updated automatically.'), 'no interval says it is not updated automatically');

 // R46: empty DHCP device list shows hint
 const tv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/traffic.js', {
  E, api, form: { Map: class { section() { return { tab() {}, taboption() { return { renderWidget() { return E('div'); } }; } }; } } },
  uci: { get: () => null, set() {}, unset() {} }, ui, widgets: { DeviceSelect: class {} }, rpc: { declare: () => async () => ({ dhcp_leases: [], dhcp6_leases: [] }) }, view: { extend: v => v }
 }).module;
 const node = E('div'); const area = E('textarea'); area.value = ''; node.querySelector = s => s === 'textarea' ? area : null;
 const emptyLeasesPicker = tv.addLeasePicker(node, { dhcp_leases: [], dhcp6_leases: [] }, 'Device note');
 h.assert(texts(emptyLeasesPicker).includes('No devices found in DHCP. Enter a MAC address, e.g. aa:bb:cc:dd:ee:ff.'), 'empty DHCP hint shown');

 console.log('ok - overview R43 R44 R46');
});


seq(async () => {
 const events = {}, removed = [], calls = [];
 const win = { addEventListener: (name, fn) => { events[name] = fn; }, removeEventListener: (name, fn) => { removed.push(fn); delete events[name]; } };
 const dom = (tag, attrs, children) => { const node = E(tag, attrs, children); node.value = node.attrs.value || ''; node.checked = node.attrs.checked != null; return node; };
 const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: dom, ui, Blob, window: win, view: { extend: v => v },
  api: { ...api, ...readStubs, busy: async (button, fn) => fn(),
   write: async (...args) => { calls.push(args); return {}; }, job: async (...args) => { calls.push(args); return { action: 'saved' }; },
   upload: async () => '/tmp/yaml', reloadWithNotice() {}, notify() {} }
 }).module;
 // Unsaved editor edits guard navigation.
 const guarded = await mountSubscription(sv, { url: 'https://p.example/sub', config_backup: true });
 await openToggle(guarded, 'Open editor');
 collect(guarded).find(n => n.tag === 'textarea').value += '# edit';
 const guard = events.beforeunload;
 const event = { preventDefault() { this.prevented = true; } }; guard(event);
 h.assert(event.prevented && event.returnValue === '', 'beforeunload blocks navigation with YAML edits');
 ui.autoConfirm = false;
 await findButton(guarded, 'Restore previous configuration').listeners.click();
 h.assertEq(events.beforeunload, guard, 'cancel restore retains edit guard');
 const restoreOk = collect(ui.modalCalls.at(-1).children).find(n => n.tag === 'button' && !texts(n).includes('Cancel'));
 h.assert(restoreOk.attrs.class.includes('cbi-button-negative'), 'YAML restore uses destructive modal button');
 await findButton(guarded, 'Save configuration').listeners.click();
 h.assert(!events.beforeunload && removed.includes(guard), 'successful YAML save removes beforeunload guard');
 ui.autoConfirm = true;
 // A modal closed from outside never resolves: it must not have locked the job buttons first.
 const busyCalls = [];
 const sv2 = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: dom, ui, Blob, window: win, view: { extend: v => v },
  api: { ...api, ...readStubs, busy: async (button, fn) => { busyCalls.push(button); return fn(); },
   write: async () => ({}), job: async () => ({ action: 'saved' }), upload: async () => '/tmp/yaml', reloadWithNotice() {}, notify() {} }
 }).module;
 const pending = await mountSubscription(sv2, { url: 'https://p.example/sub', config_backup: true });
 await openToggle(pending, 'Open editor');
 collect(pending).find(n => n.tag === 'textarea').value += '# edit';
 ui.autoConfirm = null;
 findButton(pending, 'Restore previous configuration').listeners.click();
 await settle();
 h.assertEq(busyCalls.length, 0, 'open confirm modals do not lock job buttons');
 ui.hideModal(); ui.autoConfirm = true;
 console.log('ok - subscription modal cancellation and dirty-navigation guard');
});

// Task 18: safe editor, large uploads, restore and shared job controls.
seq(async () => {
 async function check(name, fn) {
  try { await fn(); console.log('ok - subscription ' + name); }
  catch (e) { console.error('not ok - subscription ' + name, e); process.exitCode = 1; }
 }
 const restoreNotices = []; let calls = [], reloads = 0, noticeCalls = 0, applyEvents = [];
 const bridge = { ...api, ...readStubs, jobRunning: false,
  busy: (b, fn) => fn(),
  upload: async (...args) => { calls.push(['upload', ...args]); return '/tmp/xraywrt-config.test'; },
  job: async (...args) => { calls.push(['job', ...args]); return { action: 'unchanged' }; },
  write: async (...args) => { calls.push(['write', ...args]); return {}; },
  jobNotice: () => { noticeCalls++; return E('div', { 'aria-live': 'polite' }); }, notify: m => restoreNotices.push(m),
  reloadWithNotice: m => { restoreNotices.push(m); applyEvents.push('notice'); reloads++; applyEvents.push('reload'); }
 };
 const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: DOM, ui, Blob, api: bridge, view: { extend: v => v },
  location: { reload: () => { reloads++; applyEvents.push('reload'); } }
 }).module;
 const saved = { url: 'https://old.example', active: 's1', subscriptions: [{ id: 's1', name: 'old', active: true }] };
 const render = async (backup = true, auto = true, interval = auto ? 12 : 0) => {
  const p = await mountSubscription(sv, { ...saved, auto_update: auto, effective_interval: interval, config_backup: backup }, { content: 'yaml' });
  await openToggle(p, 'Open editor');
  return p;
 };
 const button = (p, label) => collect(p).find(n => n.tag === 'button' && texts(n).includes(label));
 // C7: one light read; the backup flag comes with the subscription JSON.
 await check('unknown backup keeps editor usable without status-json', async () => {
  const p = await mountSubscription(sv, saved, { content: 'yaml' });
  await openToggle(p, 'Open editor');
  h.assertEq(reads.calls.join(','), 'subscription-json,read-config', 'no status-json read');
  h.assert(collect(p).some(n => n.tag === 'textarea'), 'editor remains available');
  h.assert(button(p, 'Save configuration') && button(p, 'Update the subscription in use'), 'actions remain available');
  h.assert(!button(p, 'Restore previous configuration'), 'unknown backup hides restore');
 });
 await check('malformed YAML response', async () => {
  {
   for (const reply of [{}, { content: null }, { content: 42 }, null]) {
    const p = await mountSubscription(sv, { url: 'https://old.example' }, reply);
    await openToggle(p, 'Open editor');
    h.assert(texts(p).includes('Cannot load the configuration: Unexpected response from the router.'), 'malformed response error');
    h.assert(!collect(p).some(n => n.tag === 'textarea') && !button(p, 'Save configuration') && !button(p, 'Restore previous configuration'), 'no unsafe editor actions');
   }
   const empty = await mountSubscription(sv, { url: 'https://old.example' }, { content: '' });
   await openToggle(empty, 'Open editor');
   h.assert(collect(empty).some(n => n.tag === 'textarea'), 'empty string is valid YAML content');
  }
 });
 await check('apply reloads after notice', async () => {
  const notify = bridge.notify;
  try {
   for (const [action, msg] of [['unchanged', 'Configuration is unchanged.'], ['restarted', 'Configuration checked and applied; Xray restarted.'], ['hot_reloaded', 'Configuration checked and applied without restarting Xray.'], ['saved', 'Configuration checked and saved.']]) {
    const job = bridge.job; applyEvents = []; restoreNotices.length = 0;
    try {
     bridge.job = async () => ({ action });
     const before = reloads;
     const edited = await render(); collect(edited).find(n => n.tag === 'textarea').value += ' ';
     await button(edited, 'Save configuration').listeners.click();
     h.assertEq(reloads, before + 1, 'successful apply reloads');
     h.assertEq(applyEvents.join(','), 'notice,reload', 'notice before reload');
     h.assertEq(JSON.stringify(restoreNotices), JSON.stringify([msg]), 'apply notice ' + action);
    } finally { bridge.job = job; }
   }
  } finally { bridge.notify = notify; reloads = 0; }
 });
 await check('apply large YAML and byte limit', async () => {
  const p = await render(), yaml = collect(p).find(n => n.tag === 'textarea');
  yaml.value = 'x'.repeat(1572864); calls = [];
  await button(p, 'Save configuration').listeners.click();
  h.assertEq(calls[0][0], 'upload', 'upload first'); h.assertEq(calls[0][1], 'xraywrt-config', 'upload prefix');
  h.assertEq(calls[0][2], yaml.value, 'full large content');
  h.assertEq(calls[1].join(','), 'job,save-config,/tmp/xraywrt-config.test', 'save as job');
  for (const content of ['x'.repeat(8388609), 'я'.repeat(4194305)]) {
   yaml.value = content; calls = []; let error = '';
   try { await button(p, 'Save configuration').listeners.click(); } catch(e) { error = e.message; }
   h.assertEq(error, 'The configuration is larger than 8 MiB.', 'byte limit message'); h.assertEq(calls.length, 0, 'oversize not uploaded');
  }
  yaml.value = 'x'.repeat(8388608); calls = []; await button(p, 'Save configuration').listeners.click();
  h.assertEq(calls[0][0], 'upload', 'exact limit accepted');
 });
 await check('editor actions share one row, notice after the heading', async () => {
  const p = await render();
  const row = collect(p).find(n => n.attrs.class === 'mw-row' && n.children.includes(button(p, 'Save configuration')));
  h.assert(row && row.children.includes(button(p, 'Restore previous configuration')), 'apply and restore in one mw-row');
  const top = p.children.filter(c => c && typeof c === 'object').map(c => c.tag + (c.attrs['aria-live'] ? ':live' : ''));
  h.assert(!top.includes('h2'), 'configuration widgets leave heading and notices to their page');
 });
 await check('restore', async () => {
  reloads = 0;
  const p = await render(); const restore = button(p, 'Restore previous configuration'); h.assert(restore, 'backup restore button');
  const restoreNote = q => collect(q).find(n => n.textContent === 'Automatic updates will replace the restored configuration again.');
  h.assert(!restoreNote(p).hidden, 'automatic update warning shown');
  calls = []; ui.autoConfirm = false; await restore.listeners.click(); h.assertEq(calls.length, 0, 'cancel restore');
  ui.autoConfirm = true; await restore.listeners.click(); h.assertEq(calls[0].join(','), 'job,restore-config', 'restore job'); h.assertEq(reloads, 1, 'reload after restore');
  for (const [action, msg] of [['unchanged', 'Configuration is unchanged.'], ['restarted', 'Configuration checked and applied; Xray restarted.'], ['hot_reloaded', 'Configuration checked and applied without restarting Xray.'], ['saved', 'Configuration checked and saved.']]) {
   bridge.job = async () => ({ action }); restoreNotices.length = 0; await restore.listeners.click();
   h.assertEq(restoreNotices[0], msg, 'restore notice ' + action);
  }
  bridge.job = async (...args) => { calls.push(['job', ...args]); return { action: 'unchanged' }; };
  h.assert(!button(await render(false), 'Restore previous configuration'), 'no restore without backup');
  h.assert(restoreNote(await render(true, false)).hidden, 'automatic warning hidden when off');
  h.assert(restoreNote(await render(true, true, 0)).hidden, 'automatic warning hidden without an update period');
  h.assert(!restoreNote(await render(true, false, 12)).hidden, 'automatic warning shown when a locked period updates anyway');

 });
 await check('job notice and shared locks', async () => {
  noticeCalls = 0;
  for (const running of [false, true]) {
   bridge.jobRunning = running; const p = await render();
   for (const label of ['Update the subscription in use', 'Save configuration', 'Restore previous configuration']) {
    const b = button(p, label); h.assert(b.attrs['data-mw-job'] != null, label + ' marked');
    h.assert(running ? b.attrs.disabled === true : b.attrs.disabled == null, label + ' running state');
   }
  }
  h.assertEq(noticeCalls, 0, 'configuration widgets leave job notice to the page'); bridge.jobRunning = false;
 });
 await check('Enter with a first link starts the Connect job', async () => {
  const p = await mountSubscription(sv, { url: '' });
  h.assert(button(p, 'Connect') && !button(p, 'Update the subscription in use'), 'only Connect is visible');
  collect(p).find(n => n.attrs.id === 'mw-url').value = ' https://new.example ';
  calls = [];
  collect(p).find(n => n.tag === 'form').listeners.submit({ preventDefault() {} });
  await new Promise(resolve => setTimeout(resolve, 0));
  h.assertEq(JSON.stringify(calls), JSON.stringify([['job', 'connect', 'https://new.example']]), 'Enter runs only Connect');
 });
 await check('update job', async () => {
  calls = []; await button(await render(), 'Update the subscription in use').listeners.click();
  h.assertEq(JSON.stringify(calls), '[["job","update-subscription"]]', 'update sequence');
 });
});


// Plan task 12: the YAML editor loads on demand; the YAML passed to Mihomo is a second, read-only view.
// The test E() supports appendChild, removeChild and textContent; views may also use replaceChildren.
seq(async () => {
 async function check(name, fn) {
  try { await fn(); console.log('ok - subscription ' + name); }
  catch (e) { console.error('not ok - subscription ' + name, e); process.exitCode = 1; }
 }
 const jobs = [];
 const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: DOM, ui, Blob, view: { extend: v => v }, location: { reload() {} },
  api: { ...api, ...readStubs, busy: async (el, fn) => fn(), upload: async () => '/tmp/yaml', write: async () => ({}),
   job: async (...args) => { jobs.push(args); return { action: 'unchanged' }; }, notify() {}, reloadWithNotice() {} }
 }).module;
 const editorLabel = 'Open editor', effectiveShow = 'Running Xray configuration', effectiveHide = 'Hide running config';
 const readCount = cmd => reads.calls.filter(c => c === cmd).length;
 const editorAreas = p => collect(p).filter(n => n.tag === 'textarea');
 await check('no yaml at load', async () => {
  resetReads({ url: 'https://p.example/sub' });
  const p = sv.render(await sv.load());
  h.assertEq(readCount('read-config'), 0, 'load does not read the YAML');
  h.assertEq(readCount('runtime-config'), 0, 'load does not read the effective YAML');
  const open = findButton(p, editorLabel);
  await open.listeners.click(); await settle();
  h.assertEq(readCount('read-config'), 1, 'first opening reads the YAML');
  h.assertEq(editorAreas(p)[0]?.value, 'proxies: []\n', 'editor shows the loaded YAML');
  await open.listeners.click(); await open.listeners.click(); await settle();
  h.assertEq(readCount('read-config'), 1, 'second opening does not read again after success');
  h.assertEq(editorAreas(p).length, 1, 'still one editor');
 });
 await check('yaml load error retry', async () => {
  resetReads({ url: 'https://p.example/sub' }, Error('x'));
  const p = sv.render(await sv.load());
  const open = findButton(p, editorLabel), box = toggleOf(p, open);
  await open.listeners.click(); await settle();
  h.assert(texts(box).includes('Cannot load the configuration: x'), 'error alert inside the toggle');
  h.assertEq(editorAreas(p).length, 0, 'no textarea after a failed load');
  h.assert(!findButton(p, 'Save configuration'), 'no Save config after a failed load');
  await open.listeners.click();
  reads.responses['read-config'] = { content: 'proxies: []\n' };
  await open.listeners.click(); await settle();
  h.assertEq(readCount('read-config'), 2, 'reopening retries');
  h.assertEq(editorAreas(p).length, 1, 'editor after a successful retry');
  h.assert(findButton(p, 'Save configuration'), 'Save config after a successful retry');
  h.assert(!texts(box).includes('Cannot load the configuration: x'), 'error alert gone after the retry');
 });
 await check('update confirm only when edited', async () => {
  const p = await mountSubscription(sv, { url: 'https://p.example/sub', ...savedSub });
  ui.modalCalls.length = 0; jobs.length = 0;
  await findButton(p, 'Update the subscription in use').listeners.click();
  h.assertEq(ui.modalCalls.length, 0, 'editor never opened: no confirm');
  h.assert(jobs.some(j => j[0] === 'update-subscription'), 'update ran');
  await openToggle(p, editorLabel);
  jobs.length = 0;
  await findButton(p, 'Update the subscription in use').listeners.click();
  h.assertEq(ui.modalCalls.length, 0, 'editor opened but not edited: no confirm');
  h.assert(jobs.some(j => j[0] === 'update-subscription'), 'update ran after an unedited opening');
 });
 await check('effective yaml', async () => {
  const content = 'mixed-port: 7890\nsecret: "s"\ntproxy-port: 7894\n';
  for (const generated of [false, true]) {
   const p = await mountSubscription(sv, { url: 'https://p.example/sub' });
   reads.responses['runtime-config'] = { content, generated };
   const show = findButton(p, effectiveShow), box = toggleOf(p, show);
   h.assert(show, 'toggle label ' + effectiveShow);
   h.assertEq(readCount('runtime-config'), 0, 'not read before opening');
   const before = textareaOptions.length;
   await show.listeners.click(); await settle();
   h.assert(texts(show).includes(effectiveHide), 'toggle label ' + effectiveHide);
   h.assertEq(readCount('runtime-config'), 1, 'opening reads runtime-config');
   const area = collect(box).find(n => n.tag === 'textarea');
   h.assert(area, 'read-only textarea inside the toggle');
   h.assertEq(area.value, content, 'textarea equals the reply');
   const opts = textareaOptions.slice(before).find(o => o.readonly);
   h.assert(opts, 'ui.Textarea created with readonly');
   h.assertEq(opts.monospace, true, 'monospace');
   h.assertEq(opts.wrap, false, 'no wrap');
   h.assertEq(opts.rows, 24, '24 rows');
   h.assert(texts(box).includes('Config passed to Xray, with router rules added. Secrets are masked with ***.'), 'note text');
   const stopped = collect(box).some(n => String(n.textContent).includes('XrayWRT is not running; this is what it would pass at start.'));
   h.assertEq(stopped, generated, 'not-running line only when generated');
   await show.listeners.click(); await show.listeners.click(); await settle();
   h.assertEq(readCount('runtime-config'), 2, 'each opening reads again');
   h.assert(!editorAreas(p).some(n => n.attrs.id === 'widget.mw-config'), 'the YAML editor stays unloaded');
   h.assertEq(readCount('read-config'), 0, 'effective view does not read the editable YAML');
  }
 });
 await check('load error offers Try again', async () => {
  resetReads({ url: 'https://p.example/sub' }, Error('x'));
  const p = sv.render(await sv.load());
  const open = findButton(p, editorLabel), box = toggleOf(p, open);
  h.assert(open.attrs['aria-controls'] && box.children[1].attrs.id === open.attrs['aria-controls'], 'toggle button controls its region');
  await open.listeners.click(); await settle();
  h.assert(collect(box).some(n => n.attrs.role === 'alert'), 'load error is an alert');
  reads.responses['read-config'] = { content: 'proxies: []\n' };
  await findButton(box, 'Try again').listeners.click(); await settle();
  h.assertEq(editorAreas(p).length, 1, 'Try again loads the editor');
 });
 await check('effective yaml error', async () => {
  const p = await mountSubscription(sv, { url: 'https://p.example/sub' });
  reads.responses['runtime-config'] = Error('boom');
  const show = findButton(p, effectiveShow), box = toggleOf(p, show);
  await show.listeners.click(); await settle();
  h.assert(texts(box).includes('Cannot load the configuration: boom'), 'error alert inside the effective toggle');
  h.assert(!collect(box).some(n => n.tag === 'textarea'), 'no textarea after a failed load');
 });
});

// Task 19: one Save & Apply, partial file writes, and MAC-aware leases.
seq(async () => {
 class Option {
  constructor(name, title, description) { Object.assign(this, { name, title, description, dependencies: [], keylist: [], vallist: [] }); }
  depends(...args) { this.dependencies.push(args); }
  value(k, label) { this.keylist.push(k); this.vallist.push(label); }
  get values() { return this.keylist.map((k, i) => [k, this.vallist[i]]); }
  cfgvalue() { return this.uci.get('xraywrt', 'settings', this.name) ?? this.default; }
  write(sid, value) { this.uci.set('xraywrt', sid, this.name, value); }
  remove(sid) { this.uci.unset('xraywrt', sid, this.name); }
  isActive() { return !this.dependencies.length || this.dependencies.some(([key, value]) => this.options[key].cfgvalue('settings') === value); }
  renderWidget() { const n = E('input'); n.style = {}; n.querySelector = () => n; return n; }
 }
 class Map {
  constructor(name, title, description) { Object.assign(this, { name, title, description, options: {} }); }
  section() {
   const section = { children: [], tab() {} };
   section.taboption = (tab, Type, name, title, description) => {
    const o = new Type(name, title, description); o.tab = tab; section.children.push(o); this.options[name] = o; return o;
   };
   section.option = (Type, name, title, description) => section.taboption(null, Type, name, title, description);
   return section;
  }
  render() { return Promise.resolve(E('form')); }
 }
 const form = { Map, Flag: class extends Option {}, Value: Option, DummyValue: Option, ListValue: Option, TextValue: Option, DynamicList: Option, NamedSection: Option };
 const lists = { rules: 'https://example.com/list.txt direct\n', src: '', direct_src: '' };
 // view: traffic.js (default) or advanced.js, whose render takes [profile, init].
 const setup = (overrides = {}, leasesRPC = async () => ({}), view = 'traffic') => {
  const calls = [], notices = [], edits = {};
  const bridge = { ...api, jobRunning: false, busy: (button, fn) => fn(),
   readLarge: async cmd => { calls.push(['readLarge', cmd]); return { ...lists }; },
   read: async () => ({}), upload: async (...args) => { calls.push(['upload', ...args]); return '/tmp/xraywrt-policy-list.test'; },
   job: async (...args) => { calls.push(['job', ...args]); return {}; },
   notify: (...args) => notices.push(args), jobNotice: () => { calls.push(['jobNotice']); return E('div', { 'aria-live': 'polite' }, ['JOB NOTICE']); },
   ...overrides
  };
  const settings = {};
  const uci = {
   get: (pkg, sid, key) => settings[key],
   set: (pkg, sid, key, value) => { settings[key] = value; },
   unset: (pkg, sid, key) => { delete settings[key]; },
   changes: async () => { calls.push(['changes']); return {}; }
  };
  const ui = {
   changes: { apply: checked => calls.push(['apply', checked]) },
   showModal(title, children) {
    calls.push(['modal', title, children]);
    const confirm = collect(E('div', {}, children)).find(n => n.tag === 'button' && !texts(n).includes('Cancel'));
    if (confirm?.listeners?.click) setTimeout(confirm.listeners.click, 0);
   },
   hideModal() {}
  };
  // providerScalar lives in api.js and reads this test's uci.
  bridge.providerScalar = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, uci }).module.providerScalar.bind(bridge);
  const tv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/' + view + '.js', {
   E, api: bridge, form, uci, ui, Event, window: { addEventListener() {}, removeEventListener() {}, confirm: msg => { calls.push(['confirm', msg]); return true; } }, widgets: { DeviceSelect: Option }, rpc: { declare: () => leasesRPC }, view: { extend: v => v }
  }).module;
  const render = async (data = { ...lists }, profile = {}) => {
   const page = await tv.render(view === 'traffic' ? [data, profile, {}] : [{ mode: 'fake-ip', ...profile, subscription: { url: 'https://p.example/sub' } }]);
   for (const o of Object.values(tv.map.options)) Object.assign(o, { uci, options: tv.map.options });
   return page;
  };
  const saving = () => {
   tv.map.parse = async () => { calls.push(['parse']); Object.assign(tv.edited, edits); };
   tv.map.save = async (...args) => { calls.push(['save', ...args]); await tv.map.parse(); };
   calls.length = 0;
  };
  return { tv, ui, bridge, calls, notices, edits, uci, settings, render, saving };
 };
 async function check(name, fn) {
  try { await fn(); console.log('ok - lists ' + name); }
  catch (e) { console.error('not ok - lists ' + name, e); process.exitCode = 1; }
 }
 const settingsSetup = overrides => setup(overrides, undefined, 'advanced');
 async function checkSettings(name, fn) {
  try { await fn(); console.log('ok - settings ' + name); }
  catch (e) { console.error('not ok - settings ' + name, e); process.exitCode = 1; }
 }
 // Plan task 20: Advanced client IPv6 policy uses the existing provider controls.
 const ipv6Flag = t => {
  const o = t.tv.map.options.block_client_ipv6;
  h.assert(o instanceof (t.tv.profile?.provider?.block_client_ipv6 ? form.ListValue : form.Flag), 'client IPv6 uses the appropriate control');
  return o;
 };
 const ipv6Title = 'Block external IPv6 from clients';
 const ipv6Description = 'Keep external IPv6 of client devices from reaching the internet without the VPN.';
 await checkSettings('client IPv6 on by default', async () => {
  const t = settingsSetup(); await t.render(); const o = ipv6Flag(t);
  h.assertEq(o.tab, null, 'client IPv6 is visible without tabs');
  h.assertEq(o.title, ipv6Title, 'client IPv6 title');
  h.assertEq(o.description, ipv6Description, 'client IPv6 scope and limits');
  h.assertEq(o.default, '1', 'client IPv6 default on');
  h.assertEq(o.cfgvalue('settings'), '1', 'unset UCI defaults on');
  h.assertEq(o.rmempty, false, 'explicit off must stay in UCI');
  h.assert(!t.tv.map.options._own_block_client_ipv6, 'no override without provider');
  const catalog = require('fs').readFileSync(path.join(h.rootDir, 'po/ru/xraywrt.po'), 'utf8');
  for (const [english, russian] of [
   [ipv6Title, 'Блокировать внешний IPv6 клиентов'],
   [ipv6Description, 'Не пускать IPv6 устройств в интернет мимо VPN.']
  ]) h.assert(catalog.includes(`msgid "${english.replace(/"/g, '\\"')}"\nmsgstr "${russian}"`), 'exact Russian translation: ' + english);
 });
 await checkSettings('provider dropdown preserves saved own value', async () => {
  const t = settingsSetup(); t.settings.block_client_ipv6 = '0'; t.settings.provider_override = ['package_auto_update'];
  await t.render(lists, { provider: { block_client_ipv6: '1' } });
  const o = ipv6Flag(t);
  h.assertEq(o.cfgvalue('settings'), 'provider', 'provider applies initially');
  h.assertEq(o.values[0][1], 'From subscription: Enabled', 'provider value displayed');
  h.assertEq(o.title, ipv6Title, 'dropdown keeps accessible title');
  o.write('settings', '0');
  h.assertEq(t.settings.provider_override.join(','), 'package_auto_update,block_client_ipv6', 'own adds override');
  h.assertEq(t.settings.block_client_ipv6, '0', 'own choice saved');
  h.assertEq(o.cfgvalue('settings'), '0', 'own off wins');
  o.write('settings', 'provider');
  h.assertEq(t.settings.provider_override.join(','), 'package_auto_update', 'provider removes only this override');
  h.assertEq(t.settings.block_client_ipv6, '0', 'provider choice keeps saved own off');
  h.assertEq(o.cfgvalue('settings'), 'provider', 'provider selected again');
  t.settings.provider_override = ['block_client_ipv6']; o.remove('advanced');
  h.assert(!('provider_override' in t.settings), 'last override removed cleanly');
  h.assertEq(t.settings.block_client_ipv6, '0', 'remove also preserves own value');
 });
 await checkSettings('override survives provider removal and return', async () => {
  const t = settingsSetup();
  await t.render(lists, { provider: { block_client_ipv6: '1' } });
  ipv6Flag(t).write('settings', '0');
  await t.render(lists, {});
  h.assert(ipv6Flag(t) instanceof form.Flag, 'provider disappears: plain flag');
  h.assertEq(ipv6Flag(t).cfgvalue('settings'), '0', 'own off used without provider');
  h.assertEq(t.settings.provider_override.join(','), 'block_client_ipv6', 'override retained');
  await t.render(lists, { provider: { block_client_ipv6: '1' } });
  h.assertEq(ipv6Flag(t).cfgvalue('settings'), '0', 'override restored when provider returns');
 });
 await checkSettings('provider log level dropdown', async () => {
  const t = settingsSetup(); t.settings.core_log_level = 'error';
  await t.render(lists, { provider: { core_log_level: 'debug' } });
  let o = t.tv.map.options.core_log_level;
  h.assertEq(o.cfgvalue('settings'), 'provider', 'log level follows provider');
  h.assertEq(o.values[0][1], 'From subscription: Debug', 'provider log level readable label');
  h.assertEq(o.values.map(v => v[0]).join(','), 'provider,debug,info,warning,error,none', 'all own log levels');
  o.write('settings', 'none');
  h.assertEq(t.settings.core_log_level, 'none', 'own log level saved');
  h.assertEq(t.settings.provider_override.join(','), 'core_log_level', 'log override saved');
  o.write('settings', 'provider');
  h.assertEq(t.settings.core_log_level, 'none', 'provider choice preserves own level');
  h.assert(!t.settings.provider_override, 'log override removed');
  await t.render(lists, {}); o = t.tv.map.options.core_log_level;
  h.assertEq(o.default, 'warning', 'plain log default remains warning');
  h.assertEq(o.cfgvalue('settings'), 'provider', 'core default without override');
  h.assertEq(o.values.map(v => v[0]).join(','), 'provider,none,error,warning,info,debug', 'core default and explicit levels');
  o.write('settings', 'debug');
  h.assertEq(t.settings.provider_override.join(','), 'core_log_level', 'explicit level applies even without provider log');
 });
 await checkSettings('routing defaults', async () => {
  const t = settingsSetup(); await t.render();
  for (const [name, value] of [['dns_hijack', '1'], ['disable_quic', '1']]) {
   const o = t.tv.map.options[name];
   h.assertEq(o.default, value, name + ' default');
   h.assertEq(o.rmempty, false, name + ' explicit value stays saved');
  }
 });
 await check('buttons', async () => {
  const t = setup(); const p = await t.render();
  h.assertEq(t.tv.handleSave, null, 'no plain Save'); h.assertEq(typeof t.tv.handleSaveApply, 'function', 'Save & Apply defined');
  h.assertEq(t.tv.map.description, 'Choose which sites and devices connect through your subscription’s server (VPN) and which connect directly. These rules apply to the current subscription. Changes take effect after you save them with the button at the bottom of the page.', 'map description');
  h.assert(texts(p).includes('JOB NOTICE'), 'job notice on page');
 });
 await checkSettings('flags keep explicit values', async () => {
  const t = settingsSetup(); await t.render({ ...lists }, { provider: { dns_hijack: '1', lists_interval: '6' } });
  const flags = Object.values(t.tv.map.options).filter(o => o instanceof form.Flag);
  h.assertEq(flags.length, 4, 'flags rendered');
  // Beta is off by default: without it nothing is stored.
  h.assert(flags.filter(o => o.name !== 'update_channel').every(o => o.rmempty === false), 'flags with a default value must not be removed by form.Flag.parse');
 });
 await check('no null or empty children', async () => {
  const t = setup(); const p = await t.render({ ...lists });
  h.assert(collect(p).every(n => n.children.every(c => c != null && c !== false)), 'no null child that LuCI would print');
  h.assert(texts(p).includes('JOB NOTICE'), 'job notice present');
  h.assert(!t.tv.map.options._mode.cfgvalue().includes('To change the mode'), 'mode help is not part of the value');
 });
 await check('save unchanged lists', async () => {
  for (const snapshot of [lists, { ...lists, src: 'aa:bb:cc:dd:ee:ff # phone\n' }]) {
   const t = setup(); await t.render({ ...snapshot }); t.saving();
   // LuCI removes optional empty values even when they were already empty.
   for (const [kind, value] of Object.entries(snapshot)) t.edits[kind] = value;
   await t.tv.handleSaveApply(null, '0');
   h.assert(!t.calls.some(c => ['upload', 'job', 'apply'].includes(c[0])), 'no uploads, list job, or UCI apply');
   h.assertEq(JSON.stringify(t.calls.find(c => c[0] === 'save')), JSON.stringify(['save', null, true]), 'map saved silently');
   h.assertEq(t.notices.at(-1)[0], 'Changes applied.', 'empty changes success notice');
  }
 });
 await check('save one list', async () => {
  const t = setup(); await t.render(); t.saving(); t.edits.src = '192.168.1.5';
  await t.tv.handleSaveApply(null, '0');
  h.assertEq(JSON.stringify(t.calls.filter(c => ['upload', 'job', 'save'].includes(c[0]))), JSON.stringify([
   ['upload', 'xraywrt-policy-list', '192.168.1.5'], ['job', 'apply-lists', '-', '/tmp/xraywrt-policy-list.test', '-'], ['save', null, true]
  ]), 'one upload then partial job then map.save');
  h.assertEq(t.tv.lists.src, '192.168.1.5', 'snapshot refreshed');
 });
 await check('clearing a list uploads and applies it', async () => {
  const t = setup(); await t.render({ ...lists, src: '192.168.1.5\n' }); t.saving(); t.edits.src = '';
  await t.tv.handleSaveApply(null, '0');
  h.assertEq(JSON.stringify(t.calls.filter(c => ['upload', 'job'].includes(c[0]))), JSON.stringify([
   ['upload', 'xraywrt-policy-list', ''], ['job', 'apply-lists', '-', '/tmp/xraywrt-policy-list.test', '-']
  ]), 'cleared list uploaded and applied');
  h.assertEq(t.tv.lists.src, '', 'snapshot cleared');
 });
 await check('apply with foreign changes', async () => {
  for (const mode of ['0', '1']) for (const changedList of [false, true]) {
   const t = setup(); await t.render(); t.saving();
   if (changedList) t.edits.src = '192.168.1.5';
   t.uci.changes = async () => ({ network: [['set', 'lan', 'ipaddr', '192.168.2.1']] });
   await t.tv.handleSaveApply(null, mode);
   h.assertEq(JSON.stringify(t.calls.filter(c => c[0] === 'apply')), JSON.stringify([['apply', mode === '0']]), 'foreign UCI changes applied like stock LuCI');
  }
  const t = setup(); await t.render(); t.saving(); t.uci.changes = async () => ({ xraywrt: [] });
  await t.tv.handleSaveApply(null, '0'); h.assert(!t.calls.some(c => c[0] === 'apply'), 'empty change arrays do not apply');
 });
 await check('stored apply warning', async () => {
  const stored = 'Not in use yet. [E:apply_rejected]\nconfig: no FakeDNS [E:fake_ip_dns]';
  const reads = [];
  let state = async () => ({ apply_warning: stored });
  const result = { apply_status: 'partial', warnings: stored.split('\n') };
  const t = setup({ job: async () => result, read: async cmd => { reads.push(cmd); return cmd === 'service-state-json' ? state() : { mode: 'fake-ip' }; } });
  const shown = p => collect(p).filter(n => n.attrs.role === 'status' && !n.hidden).map(n => n.textContent);
  const page = await t.tv.render(await t.tv.load());
  h.assertEq(JSON.stringify(shown(page)), JSON.stringify([api.applyWarningText({ apply_warning: stored })]), 'the reason of Home is on Rules');
  // The notice after saving gives the reason itself.
  t.saving(); t.edits.src = '192.168.1.5'; await t.tv.handleSaveApply(null, '0');
  h.assertEq(shown(page).length, 0, 'the reason is not shown twice');
  // Corrected without a reload: the old reason goes.
  t.tv.showApplyWarning({ apply_warning: stored }); result.warnings = []; state = async () => ({ apply_warning: null });
  t.edits.src = '192.168.1.6'; await t.tv.handleSaveApply(null, '0');
  h.assertEq(shown(page).length, 0, 'a corrected setting clears the reason');
  state = async () => { throw Error('timeout'); };
  h.assertEq(shown(await t.tv.render(await t.tv.load())).length, 0, 'a failed read opens the page without the reason');
 });
 await check('skipped rules survive UCI apply', async () => {
  const kept = [], result = { apply_status: 'applied', warnings: [], skipped: { count: 1, rows: [{ line: 1, code: 'rule_ignored', text: 'x' }] } };
  const t = setup({ job: async () => result, keepResult: r => kept.push(r) });
  await t.render(); t.saving(); t.edits.src = '192.168.1.5';
  t.uci.changes = async () => ({ xraywrt: [['set', 'settings', 'mode', 'fake-ip']] });
  await t.tv.handleSaveApply(null, '0');
  h.assertEq(JSON.stringify(kept), JSON.stringify([{ skipped: result.skipped }]), 'skipped lines kept before LuCI reload flow; the page shows a stored warning itself');
 });
 await check('rejected list', async () => {
  const t = setup({ job: async () => { throw Object.assign(Error(api.errorText(Error("Invalid src entries: x [E:list_invalid|src|x]"))), { name: 'JobError' }); } }); await t.render(); t.saving(); t.edits.src = 'x';
  await t.tv.handleSaveApply(null, '0');
  h.assertEq(t.tv.saving, false, 'save guard released after rejection');
  h.assertEq(t.notices.at(-1)[0], '"Devices via VPN" has invalid lines: x', 'list title in notice');
  h.assert(!t.calls.some(c => c[0] === 'save'), 'settings not saved');
  h.assertEq(t.tv.edited.src, 'x', 'edits retained'); h.assertEq(t.tv.lists.src, '', 'installed snapshot unchanged');
 });
 await check('settings failure after lists', async () => {
  const t = setup(); await t.render(); t.saving(); t.edits.src = '192.168.1.5';
  t.tv.map.save = async () => { throw Error('disk full'); };
  await t.tv.handleSaveApply(null, '0');
  h.assertEq(t.tv.saving, false, 'save guard released after settings failure');
  h.assert(t.notices.at(-1)[0].includes('Lists were saved, but settings could not be saved: disk full'), 'partial success explained');
  h.assertEq(t.tv.lists.src, '192.168.1.5', 'applied lists remembered');
  h.assert(!t.calls.some(c => c[0] === 'apply'), 'no UCI apply after failed save');
 });
 await check('lists load failure', async () => {
  for (const result of ['reject', null, {}, { ...lists, src: null }]) {
   const t = setup({ readLarge: async cmd => { h.assertEq(cmd, 'lists-json', 'lists use readLarge'); if (result === 'reject') throw Error('read failed'); return result; } });
   const p = await t.tv.render(await t.tv.load());
   h.assert(collect(p).some(n => /alert-message error/.test(n.attrs.class || '')), 'load error box');
   h.assert(texts(p).some(s => s.includes('Cannot load the lists:')), 'error cause shown');
   for (const name of ['_rules', '_src']) h.assertEq(t.tv.map.options[name].readonly, true, name + ' read-only');
   t.saving(); t.edits.src = 'accidental'; await t.tv.handleSaveApply(null, '0');
   h.assert(!t.calls.some(c => c[0] === 'upload' || c[0] === 'job'), 'failed load never uploads');
  }
 });
 await check('mode help', async () => {
  const t = setup(); await t.render({ ...lists }, { mode: 'core' });
  h.assertEq(t.tv.map.options.mode.description, 'You usually do not need to change this. An unsuitable mode can break access to sites. Xray handles all traffic except the exclusions above.', 'mode help is the description');
  h.assertEq(t.tv.map.options.mode.cfgvalue(), 'provider', 'mode follows the configuration');
  h.assert(!Object.keys(t.tv.map.options).some(k => k.endsWith('_inactive')), 'no inactive list rows: each mode shows its own device list');
 });
 const lease = { hostname: 'phone', macaddr: 'AA:BB:CC:DD:EE:FF', ipaddr: '192.168.1.5' };
 const picker = (t, leases, value = '', description = 'Devices text.') => {
  const area = { value, listeners: {}, addEventListener(k, fn) { this.listeners[k] = fn; }, dispatchEvent(ev) { this.listeners[ev.type]?.(); } };
  const widget = E('div'); widget.querySelector = q => q === 'textarea' ? area : null;
  const p = t.tv.addLeasePicker(widget, leases, description), selects = collect(p).filter(n => n.tag === 'select');
  return { p, area, addAs: selects[0], select: selects[1] };
 };
 const add = (p, index) => { p.select.value = p.select.children[index + 1].attrs.value; p.select.listeners.change(); };
 await check('picker add as', async () => {
  const t = setup();
  const p = picker(t, { dhcp_leases: [lease], dhcp6_leases: [{ hostname: 'tv', ip6addrs: ['2001:db8::5/128'] }, { ip6addr: '2001:db8::6' }] });
  h.assert(p.addAs, 'two selects'); h.assertEq(p.addAs.value, 'mac', 'MAC default');
  add(p, 0); add(p, 0); h.assertEq(p.select.value, '', 'picker resets after repeated selection');
  h.assertEq(p.area.value, 'aa:bb:cc:dd:ee:ff # phone\n', 'MAC lower-case, hostname, once');
  p.addAs.value = 'ip'; add(p, 0); add(p, 0);
  h.assertEq(p.area.value, 'aa:bb:cc:dd:ee:ff # phone\n192.168.1.5 # phone\n', 'IP hostname, once');
  p.addAs.value = 'mac'; add(p, 1);
  h.assert(texts(p.p).includes('MAC address unavailable. Added the IP address instead.'), 'MAC fallback explained');
  p.addAs.value = 'ip'; add(p, 1);
  const q = picker(t, { dhcp_leases: [{ macaddr: lease.macaddr }] });
  q.addAs.value = 'ip'; add(q, 0);
  h.assert(!q.area.value && texts(q.p).includes('IP address unavailable.'), 'missing IP explained');
  h.assertEq(p.area.value.split('2001:db8::5').length - 1, 1, 'DHCPv6 fallback strips prefix and deduplicates');
  h.assert(p.area.value.includes('2001:db8::5 # tv'), 'IPv6 hostname'); add(p, 2); h.assert(p.area.value.includes('2001:db8::6'), 'singular ip6addr fallback');
 });
 await check('picker without labels', async () => {
  const p = picker(setup(), { dhcp_leases: [lease] });
  const outsideOptions = collect(p.p).filter(n => n.tag !== 'option').flatMap(n => n.children.filter(c => typeof c === 'string'));
  h.assert(!outsideOptions.includes('Add a device') && !outsideOptions.includes('Add as'), 'no visible label text outside <option>');
  h.assert(!collect(p.p).some(n => n.tag === 'label'), 'no label elements');
  h.assertEq(p.select.attrs['aria-label'], 'Add a device', 'device select accessible name');
  h.assertEq(texts(p.select.children[0]).join(''), 'Add a device…', 'device select placeholder option');
  h.assertEq(p.addAs.attrs['aria-label'], 'Add as', 'Add as select accessible name');
  h.assertEq(JSON.stringify(p.addAs.children.map(o => [o.attrs.value, texts(o).join('')])), JSON.stringify([['mac', 'MAC address (recommended)'], ['ip', 'IP address']]), 'Add as options');
  h.assertEq(p.addAs.value, 'mac', 'MAC is the default');
  const row = collect(p.p).find(n => (n.attrs.class || '').split(' ').includes('mw-picker'));
  h.assert(row && row.attrs.class.split(' ').includes('mw-row'), 'picker row is mw-row mw-picker');
  h.assert(row.children.includes(p.select) && row.children.includes(p.addAs), 'selects are direct children of the picker row (.mw-picker > select)');
 });
 await check('DHCPv6 host address only', async () => {
  const p = picker(setup(), { dhcp6_leases: [
   { ip6addrs: ['2001:db8:1::/56', '2001:db8::7/128'] },
   { ip6addrs: ['2001:db8:2::/64'], ip6addr: '2001:db8::8/128' },
   { ip6addrs: ['2001:db8:3::/64'] },
   { ip6addr: '2001:db8:4::/56' },
   { macaddr: lease.macaddr, ip6addr: '2001:db8:5::/64' },
   { ipaddr: '192.168.1.6', ip6addr: '2001:db8:6::/64' }
  ] });
  h.assertEq(p.select.children.length, 5, 'prefix-only leases without MAC or IPv4 omitted');
  add(p, 0); add(p, 1); add(p, 2); add(p, 3);
  h.assertEq(p.area.value, '2001:db8::7\n2001:db8::8\naa:bb:cc:dd:ee:ff\n192.168.1.6\n', 'host addresses chosen, never delegated prefixes');
 });
 await check('leases unavailable', async () => {
  const t = setup({}, async () => { throw Error('RPC unavailable'); });
  const data = await t.tv.load(); h.assertEq(data[2], null, 'failed leases remain unavailable');
  const p = picker(t, data[2], '192.168.1.9\naa:bb:cc:dd:ee:ff');
  h.assert(!texts(p.p).some(s => s.includes('Not connected now:')), 'no false offline note');
  h.assert(!p.select, 'unavailable picker omitted');
 });
 // L-6: blur fires change between mouse down and mouse up on Save, so the note must already be current.
 await check('offline note follows typing, so change moves nothing', async () => {
  const p = picker(setup(), {}, '192.168.1.9');
  const note = collect(p.p).find(n => n.textContent.startsWith('Not connected now:'));
  h.assert(note, 'initial note'); p.area.value = '192.168.1.10';
  p.area.listeners.input?.();
  h.assertEq(note.textContent, 'Not connected now: 192.168.1.10', 'typing recomputes');
  p.area.listeners.change();
  h.assertEq(note.textContent, 'Not connected now: 192.168.1.10', 'change after typing moves nothing');
  p.area.value = '192.168.1.11'; p.area.listeners.change?.();
  h.assertEq(note.textContent, 'Not connected now: 192.168.1.11', 'change alone recomputes (the picker writes from code)');
 });
 await check('private mac marked, no notification', async () => {
  const help = 'Keep the device’s private MAC address fixed for this network, or the rule will stop working.';
  const t = setup(), p = picker(t, { dhcp_leases: [{ hostname: 'phone', macaddr: 'DA:A1:19:00:00:01', ipaddr: '192.168.1.7' }, { macaddr: 'DA:A1:19:00:00:02' }, { hostname: 'laptop', macaddr: '00:11:22:33:44:55' }] }, '', 'Devices text.');
  h.assertEq(texts(p.select.children[1]).join(''), 'phone (192.168.1.7, private MAC)', 'private MAC marked in the option');
  h.assertEq(texts(p.select.children[2]).join(''), 'unknown (DA:A1:19:00:00:02, private MAC)', 'private MAC without host or IP');
  h.assertEq(texts(p.select.children[3]).join(''), 'laptop (00:11:22:33:44:55)', 'global MAC not marked');
  const descs = collect(p.p).filter(n => n.attrs?.class === 'cbi-value-description' && texts(n).join('').startsWith('Devices text.'));
  h.assertEq(descs.map(n => texts(n).join('')).join('|'), 'Devices text. ' + help, 'private MAC reminder in the same description block');
  const before = JSON.stringify(collect(p.p).map(n => n.tag));
  add(p, 0); add(p, 1);
  h.assertEq(t.notices.length, 0, 'adding a private MAC shows no notification');
  h.assertEq(JSON.stringify(collect(p.p).map(n => n.tag)), before, 'no element appears or disappears');
  const plain = setup(), q = picker(plain, { dhcp_leases: [{ hostname: 'laptop', macaddr: '00:11:22:33:44:55' }] }, '', 'Devices text.');
  h.assert(!collect(q.p).some(n => texts(n).join('').includes(help)), 'no reminder when no lease has a private MAC');
 });
 await check('not connected now', async () => {
  const value = 'aa:bb:cc:dd:ee:ff # phone\n192.168.1.9\n2001:db8::5';
  for (const present of [false, true]) {
   const leases = { dhcp_leases: [lease, ...(present ? [{ ipaddr: '192.168.1.9' }] : [])] };
   const p = picker(setup(), leases, value);
   const notes = collect(p.p).filter(n => !n.hidden && typeof n.textContent === 'string' && n.textContent.startsWith('Not connected now:'));
   h.assertEq(notes.map(n => n.textContent).join(''), present ? '' : 'Not connected now: 192.168.1.9', 'only absent MAC and IPv4 listed');
  }
  const p = picker(setup(), {}, 'aa:bb:cc:dd:ee:ff # phone');
  h.assert(texts(p.p).includes('Not connected now: aa:bb:cc:dd:ee:ff'), 'absence even without leases');
 });
 await check('read-only account gets a notice instead of a form', async () => {
  // Read-only accounts get no UCI: a notice instead of a form that cannot load.
  for (const view of ['traffic', 'advanced']) {
   const t = setup({ readOnly: () => true }, undefined, view);
   const page = await t.tv.render(view === 'traffic' ? [{ ...lists }, {}, {}] : [{}]);
   h.assertEq(t.tv.addFooter().children.length, 0, view + ': no footer buttons under the notice');
   h.assert(!t.tv.map && texts(page).includes('Access denied. Log in to LuCI again, or ask for write access.'), view + ': read-only user gets a notice, no form');
  }
 });

 await check('running job blocks saving the rules', async () => {
  const t = setup(); t.bridge.jobRunning = true;
  await t.render(); t.saving();
  await t.tv.handleSaveApply(null, '0'); h.assertEq(t.calls.length, 0, 'running jobs do not save');
  h.assertEq(t.notices.at(-1)[0], 'Another operation is running. Wait until it finishes.', 'the page says why');
 });
});

// C16: a read-only LuCI user sees no action buttons.
seq(async () => {
 const actions = ['Update the subscription in use', 'Save configuration', 'Restore previous configuration'];
 for (const readOnly of [false, true]) {
  const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
   E: DOM, ui, Blob, view: { extend: v => v }, api: { ...api, ...readStubs, readOnly: () => readOnly }
  }).module;
  const p = await mountSubscription(sv, { url: 'https://p.example/sub', config_backup: true, ...savedSub }, { content: 'yaml' });
  // The raw configuration (with keys) is for the write role: read-only users get no editor.
  h.assertEq(!!findButton(p, 'Open editor'), !readOnly, 'editor toggle shown=' + !readOnly);
  if (!readOnly) await openToggle(p, 'Open editor');
  for (const label of actions) h.assertEq(!!findButton(p, label), !readOnly, label + ' shown=' + !readOnly);
  h.assertEq(collect(p).some(n => n.tag === 'textarea'), !readOnly, 'YAML visible only to the write role, read-only=' + readOnly);
  h.assertEq(reads.calls.includes('read-config'), !readOnly, 'read-only never reads the raw config');
  h.assert(findButton(p, 'Running Xray configuration'), 'viewing stays available');
 }
 console.log('ok - subscription read-only hides actions');
});

seq(async () => {
 const check = async (name, fn) => {
  try { await fn(); console.log('ok - subscription ' + name); }
  catch (e) { console.error('not ok - subscription ' + name + ': ' + e.message); process.exitCode = 1; }
 };
 await check('load-error retry directly reloads without saving an empty notice', async () => {
  let reloads = 0, noticeReloads = 0;
  const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
   E, ui, view: { extend: v => v }, location: { reload() { reloads++; } },
   api: { ...api, reloadWithNotice() { noticeReloads++; } }
  }).module;
  findButton(sv.render({ error: Error('read failed') }), 'Try again').listeners.click();
  h.assertEq(reloads, 1, 'retry directly reloads');
  h.assertEq(noticeReloads, 0, 'retry does not save an empty notice');
 });
});

// C16: Overview uses the same read-only check as the other views.
seq(async () => {
 for (const readOnly of [false, true]) {
  const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
   E, poll: { add() {} }, view: { extend: v => v }, api: { ...api, readOnly: () => readOnly }
  }).module;
  for (const running of [false, true]) {
   const p = ov.render([{ ...base, subscription_configured: true, running }, {}, []]);
   for (const label of [running ? 'Stop' : 'Start', 'Restart', 'Update subscription'])
    h.assertEq(!!findButton(p, label), !readOnly, 'overview ' + label + ' shown=' + !readOnly);
  }
  const missingCore = ov.render([{ ...base, core_installed: false }, {}, []]);
  h.assertEq(!!findButton(missingCore, 'Install Xray core'), !readOnly, 'install core shown=' + !readOnly);
  const firstRun = ov.render([{ ...base, subscription_configured: false, running: false }, {}, []]);
  h.assertEq(!!findButton(firstRun, 'Connect'), !readOnly, 'connect shown=' + !readOnly);
 }
 console.log('ok - overview read-only hides service and core actions');
});

seq(async () => {
 const errors = texts(diag.render([{ ...base, errors: ["Invalid XrayWRT settings [E:settings_invalid]"] }, {}, {}]));
 h.assert(errors.includes('XrayWRT settings are damaged. Save the Advanced page again or reinstall the package.'), 'diagnostics maps status errors');
});

seq(async () => {
 const last_error = "config: no outbounds [E:config_outbounds]";
 const detail = 'The configuration has no outbounds.';
 const status = { ...base, state: 'failed', last_error };
 h.assert(texts(overview.render([status, {}, []])).some(t => t.includes(detail)), 'overview maps backend status error');
 h.assert(texts(diag.render([status, {}, {}])).some(t => t.includes('Last error: ' + detail)), 'diagnostics maps backend status error');
 const raw = "Xray 26.1.1 (Xray, Penetrates Everything.) Custom\nFailed to start: bad proxy\nXray rejected the configuration [E:config_rejected]";
 const headline = 'Xray rejected the configuration.\nFailed to start: bad proxy';
 h.assert(texts(overview.render([{ ...status, last_error: raw }, {}, []])).some(t => t.includes(headline)), 'overview summarizes core rejection');
 h.assert(texts(diag.render([{ ...status, last_error: raw }, {}, {}])).some(t => t.includes('Last error: ' + headline)), 'diagnostics summarizes core rejection');
 const invalid = { ...status, config_valid: false, last_error, config_error: 'Xray 26.1.1 (Xray, Penetrates Everything.)\nraw bad config' };
 h.assert(texts(overview.render([invalid, {}, []])).includes('Details: ' + detail), 'overview prefers mapped last_error to raw config output');
 const rawOnly = overview.render([{ ...invalid, last_error: '' }, {}, []]);
 h.assert(texts(rawOnly).includes('Details: raw bad config'), 'overview extracts error message when only config_error exists');
 h.assert(!texts(rawOnly).some(t => t.includes('Penetrates')), 'overview hides the version banner');
 // Rejected config with interception kept: only the core's reason, no Start hint about direct traffic.
 const ferrum = "ferrum 0.29.0 (Xray 26.11.10-1249 compatible) (rust linux/x86_64)\n2026/12/16 03:57:11.330811 [Info] infra/conf/serial: Reading config: &{Name:/tmp/xraywrt/x.json Format:json}\nFailed to start: bad proxy\nXray rejected the configuration [E:config_rejected]";
 const blocked = overview.render([{ ...status, config_valid: false, nft_active: true, policy_active: true, subscription_configured: false, last_error: ferrum }, {}, []]);
 h.assertEq(texts(blocked).filter(t => t.startsWith('Details: ')).join('|'), 'Details: Xray rejected the configuration.\nFailed to start: bad proxy', 'rejection details: the reason without the log lines');
 h.assert(!texts(blocked).some(t => t.includes('If you start XrayWRT now')), 'no direct-traffic Start hint after a failure');
 console.log('ok - status views map backend errors and core rejection');
});

// Task 20: diagnostics keeps its checklist while exposing runtime risks.
seq(async () => {
 const check = async (name, fn) => {
  try { await fn(); console.log('ok - diagnostics ' + name); }
  catch (e) { console.error('not ok - diagnostics ' + name + ': ' + e.message); process.exitCode = 1; }
 };
 const healthy = { ...base, state: 'running', running: true, dns_ok: true, nft_active: true, policy_active: true };
 const resources = { conflicts: [], flash_free_kb: 5120, ram_available_kb: 20480, xray_rss_kb: 45000, open_proxy_ports: [] };
 const render = (st = healthy, diagnostics = resources) => diag.render([st, {}, diagnostics]);
 const item = (p, label) => collect(p).find(n => n.tag === 'div' && n.children.some(c => c?.tag === 'strong' && texts(c).includes(label)));
 await check('plain-http subscription', () => {
  const label = 'The subscription link uses plain http, so the subscription is not updated.';
  const row = item(render({ ...healthy, subscription_insecure: true }), label);
  h.assert(row && texts(row).includes('Problem:'), 'insecure subscription is a problem item');
  h.assert(!collect(row).some(n => n.tag === 'div' && n !== row), 'insecure subscription has no hint');
  for (const value of [false, undefined])
   h.assert(!item(render({ ...healthy, subscription_insecure: value }), label), 'no warning without insecure subscription');
  const catalog = require('fs').readFileSync(path.join(h.rootDir, 'po/ru/xraywrt.po'), 'utf8');
  h.assert(catalog.includes('msgid "' + label + '"\nmsgstr "') && !catalog.includes('msgid "' + label + '"\nmsgstr ""'), 'Russian translation: ' + label);
 });
 await check('subscription is a fact, not a check', () => {
  for (const configured of [true, false])
   h.assert(!texts(render({ ...healthy, subscription_configured: configured })).some(t => /^(Subscription configured|No subscription)/.test(t)), 'no subscription check row');
 });
 await check('client IPv6 flag effect', () => {
  const value = (st) => { const p = render(st); const t = texts(p); const i = t.indexOf('Block external IPv6 from clients'); return i < 0 ? null : t[i + 1]; };
  h.assertEq(value({ ...healthy, block_client_ipv6: false, mode: 'fake-ip' }), 'no', 'flag off');
  h.assertEq(value({ ...healthy, block_client_ipv6: true, mode: 'fake-ip' }), 'in effect', 'flag on in fake-ip');
  h.assertEq(value({ ...healthy, block_client_ipv6: true, mode: 'core' }), 'no effect in this mode', 'flag on in core');
  h.assertEq(value({ ...healthy, mode: 'fake-ip' }), 'no', 'old backend without the field');
 });
 await check('failed state', () => {
  const row = item(render({ ...healthy, state: 'failed', last_error: 'x' }), 'XrayWRT is not running');
  h.assert(texts(row).includes('Problem:'), 'failed state overrides stale running boolean');
  h.assert(texts(row).some(t => t.split('\n').includes('Last error: x')), 'last_error in failed hint');
  const stopped = item(render({ ...healthy, state: 'stopped', running: false, last_error: 'x' }), 'XrayWRT is not running');
  h.assert(!texts(stopped).some(t => t.includes('Last error:')), 'no last_error unless failed');
 });
 await check('unknown DNS answer', () => {
  const row = item(render({ ...healthy, dns_ok: null }), 'Xray answers DNS queries');
  h.assert(row && texts(row).includes('Unknown:') && !texts(row).includes('Problem:'), 'null dns_ok is unknown, not a problem');
  h.assert(texts(item(render({ ...healthy, dns_ok: false }), 'Xray does not answer DNS queries')).includes('Problem:'), 'false dns_ok is a problem');
 });
 await check('log read error', async () => {
  const dv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, view: { extend: v => v }, api: { ...api,
   readLarge: async () => { throw Object.assign(Error('denied'), { name: 'PermissionError' }); } } }).module;
  const p = dv.render([healthy, {}, resources]);
  collect(p).find(n => n.tag === 'button' && texts(n).includes('System log')).listeners.click();
  await new Promise(r => setTimeout(r, 0));
  h.assert(texts(p).includes('Cannot read the log: Access denied. Log in to LuCI again, or ask for write access.'), 'log error uses errorText');
 });
 await check('degraded state', () => {
  const row = item(render({ ...healthy, state: 'degraded' }), 'Xray DNS does not answer. VPN traffic may be unavailable.');
  h.assert(row && texts(row).includes('Problem:'), 'degraded service is a failed check');
 });
 await check('starting and stopped states', () => {
  h.assert(texts(render({ ...healthy, state: 'starting' })).includes('Starting…'), 'starting state has neutral wording');
  h.assert(texts(item(render({ ...healthy, state: 'stopped' }), 'XrayWRT is not running')).includes('Problem:'), 'stopped state is not running');
 });
 await check('conflicts', () => {
  const row = item(render(healthy, { ...resources, conflicts: ['podkop'] }), 'Other VPN packages are installed: podkop');
  h.assert(texts(row).includes('Problem:'), 'conflicting package is a failure');
  h.assert(texts(row).includes('These packages also change DNS and the firewall. Use only one VPN package at a time.'), 'conflict hint');
  h.assert(!texts(render()).some(t => t.startsWith('Other VPN packages')), 'no conflict item for empty list');
 });
 await check('resources', () => {
  const p = render(healthy, { ...resources, flash_free_kb: 4000, ram_available_kb: 15000 });
  h.assert(texts(p).includes('Little free flash: 3 MB'), 'flash floor MB');
  h.assert(texts(p).includes('Little free memory: 14 MB'), 'memory floor MB');
  h.assert(texts(p).includes('Xray may be stopped by the system when memory runs out. Stop other services or use a smaller configuration.'), 'memory hint');
  h.assert(texts(p).includes('Xray memory') && texts(p).includes('44 MB'), 'RSS detail rounds to MB');
 });
 await check('resource thresholds and unknowns', () => {
  for (const value of [null, undefined, 5120]) {
   const p = render(healthy, { ...resources, flash_free_kb: value, ram_available_kb: value == 5120 ? 20480 : value, xray_rss_kb: null });
   h.assert(!texts(p).some(t => t.startsWith('Little free')), 'no false low resource warning');
   h.assert(!texts(p).includes('0 MB'), 'unknown RSS not zero');
  }
  h.assert(texts(render(healthy, { ...resources, flash_free_kb: 0 })).includes('Little free flash: 0 MB'), 'zero flash is low');
 });
 await check('system facts', () => {
  const grid = p => { const v = texts(toggleOf(p, findButton(p, 'System information')).children[1]); return label => v.includes(label) ? v[v.indexOf(label) + 1] : undefined; };
  const facts = { ...resources, openwrt: 'OpenWrt 24.10.0 r28427 mediatek/filogic aarch64_cortex-a53', uptime_s: 93784, xray_uptime_s: 40,
   local_time: '2026-12-17 16:30 MSK (+0300)', conntrack: { count: 1234, max: 16384 }, flow_offloading: 'software', wan_dns: ['192.0.2.53', '2001:db8::53'] };
  const st = { ...healthy, nft_active: true, policy_active: true, ipv6_policy_active: false, core_package: '26.1.0-r1', subscription_configured: true,
   updates: { interval: '3days', last_check: 1700000000, last_result: { changes: 'core', installed_core: '26.1.0', core: '26.2.0', skipped: 'app1.0' } } };
  const sub = { url: 'https://sub.example.net/…', last_update: 1700000000, effective_interval: 24, expire: 0, upload: 1024, download: 1024 };
  const dv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, view: { extend: v => v }, api }).module;
  const row = grid(dv.render([st, {}, facts, sub]));
  for (const [label, value] of [['OpenWrt', facts.openwrt], ['Router uptime', '1 d 2 h'], ['Xray running for', '40 s'], ['Router time', facts.local_time],
   ['Tracked connections', '1234 / 16384'], ['Flow offloading', 'software'], ['WAN DNS servers', '192.0.2.53, 2001:db8::53'],
   ['IPv6 traffic through XrayWRT', 'no'], ['Core package', '26.1.0-r1'], ['Subscription service', 'sub.example.net'], ['Auto-update', 'Daily'],
   ['App and core updates', 'Every 3 days'], ['Result of the last check', 'Previously failed: App1.0 Xray core 26.1.0 → 26.2.0']])
   h.assertEq(row(label), value, label);
  h.assertEq(row('Free memory'), '20 MB', 'free memory floors to MB');
  h.assertEq(row('Update channel'), undefined, 'no channel row on stable');
  h.assertEq(grid(dv.render([{ ...st, updates: { ...st.updates, channel: 'beta' } }, {}, facts, sub]))('Update channel'), 'beta', 'beta channel row');
  h.assertEq(grid(dv.render([st, {}, facts, { ...sub, url: 'not a link' }]))('Subscription service'), undefined, 'invalid link hides the service row');
  const durations = [[0, '0 s'], [59, '59 s'], [60, '1 min'], [3599, '59 min'], [3600, '1 h 0 min'], [86399, '23 h 59 min'], [86400, '1 d 0 h']];
  for (const [seconds, value] of durations) h.assertEq(api.formatDuration(seconds), value, 'duration ' + seconds);
  h.assertEq(api.formatDuration(null), '', 'unknown duration');
  const bare = grid(dv.render([{ ...healthy, nft_active: false, policy_active: false }, {}, { ...resources, conntrack: { count: null, max: 16384 } }, null]));
  for (const label of ['Tracked connections', 'IPv6 traffic through XrayWRT', 'Subscription service', 'Router uptime'])
   h.assertEq(bare(label), undefined, 'no row without data: ' + label);
 });
 await check('list entry summary', () => {
  h.assert(!texts(render()).includes('List entries'), 'raw source-line totals are not presented as effective entries');
 });
 await check('temporary storage', () => {
  const values = texts(render(healthy, { ...resources, tmp_xraywrt_kb: 2560, tmp_free_kb: 6399 }));
  const size = 'XrayWRT temporary files (runtime config, downloads)';
  const free = 'Free temporary storage';
  h.assertEq(values[values.indexOf(size) + 1], '2.5 MB', 'temporary files use byte formatter');
  h.assert(!values.includes(free), 'free tmpfs row removed');
  const small = texts(render(healthy, { ...resources, tmp_xraywrt_kb: 12 }));
  h.assertEq(small[small.indexOf(size) + 1], '12.0 KB', 'small temporary files are not zero MB');
  h.assert(!texts(render(healthy, { ...resources, tmp_xraywrt_kb: null, tmp_free_kb: null })).includes(size), 'unknown sizes absent');
  const zero = texts(render(healthy, { ...resources, tmp_xraywrt_kb: 0, tmp_free_kb: 0 }));
  h.assertEq(zero[zero.indexOf(size) + 1], '0 B', 'empty directory is zero');
 });
 await check('no proxy port warning (the generator keeps only loopback inbounds)', () => {
  h.assert(!texts(render(healthy, { ...resources, open_proxy_ports: [7890] })).some(t => t.includes('7890')), 'no open ports item');
 });
 await check('last configuration check', () => {
  h.assert(texts(render(healthy, { ...resources, config_test: { valid: null, output: [] } })).includes('Xray checks the config at startup.'), 'unchecked');
  const good = render(healthy, { ...resources, config_test: { valid: true, output: [] } });
  const details = toggleOf(good, findButton(good, 'System information')).children[1];
  h.assert(details.hidden && texts(details).includes('Xray accepted the configuration'), 'successful last check in collapsed details');
  const bad = render(healthy, { ...resources, config_test: { valid: false, output: ['Failed to start: x', 'line 2'] } });
  h.assert(texts(bad).includes('Xray rejected the config:') && texts(bad).includes('Failed to start: x\nline 2'), 'run -test output shown');
 });
 await check('diagnostics read and partial failure', async () => {
  const calls = [];
  const dv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, view: { extend: v => v }, api: { ...api,
   read: async (...args) => { calls.push(args); if (args[0] === 'diagnostics-json') throw Error('Access denied'); return args[0] === 'status-json' ? healthy : {}; }
  } }).module;
  const data = await dv.load(); const p = dv.render(data);
  h.assert(calls.some(c => c.length === 1 && c[0] === 'diagnostics-json'), 'diagnostics-json without args');
  h.assert(calls.some(c => c[0] === 'profile-json' && c[1] === '--compact'), 'Help requests compact profile');
  h.assert(calls.some(c => c.join(' ') === 'subscription-json --mask'), 'Help reads the subscription with a masked link');
  calls.length = 0;
  const ro = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, view: { extend: v => v }, api: { ...api, readOnly: () => true,
   read: async (...args) => { calls.push(args); return {}; } } }).module;
  await ro.load();
  h.assert(calls.some(c => c.join(' ') === 'subscription-json'), 'read-only Help uses the wrapper, which masks the link itself');
  h.assert(texts(p).includes('Service is running') && texts(p).includes('Technical details'), 'rest remains usable');
  h.assert(texts(p).some(t => t.includes('Cannot load diagnostics: Access denied. Log in to LuCI again, or ask for write access.')), 'partial failure cause uses errorText');
  h.assert(texts(p).includes('Reload the page to try again.'), 'partial failure retry hint');
 });
 await check('large log and job notice', async () => {
  const calls = []; let notices = 0;
  const dv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/help.js', { E, view: { extend: v => v }, api: { ...api,
   readLarge: async (...args) => { calls.push(args); return { available: true, lines: ['hello'] }; },
   jobNotice: () => { notices++; return E('div', { 'aria-live': 'polite' }); }
  } }).module;
  const p = dv.render([healthy, {}, resources]);
  h.assertEq(notices, 1, 'shared job notice included');
  h.assertEq(calls.length, 0, 'log remains lazy');
  collect(p).find(n => n.tag === 'button' && texts(n).includes('System log')).listeners.click();
  await Promise.resolve();
  h.assertEq(calls.map(c => c.join(',')).join(';'), 'logs-json,300', 'log through readLarge');
  h.assert(texts(p).includes('hello'), 'loaded log shown');
 });
 await check('R14 summary line and negative labels and hints', () => {
  const pHealthy = render(healthy);
  h.assert(texts(pHealthy).includes('No problems found.'), 'summary shows no problems when healthy');
  const pRefused = render({ ...healthy, apply_warning: 'x [E:apply_rejected]\nnew config failed to start, previous restored [E:config_start]' });
  h.assert(texts(pRefused).includes('1 problem found. Start with the first one.'), 'settings not in use are a problem');
  const refusedText = texts(item(pRefused, 'There is a problem with your settings or lists'));
  h.assert([].concat(refusedText).join(' ').includes('then press Restart on the Home page') && [].concat(refusedText).join(' ').includes('The new configuration did not start'), 'the reason and the advice of Home');

  const pStopped = render({ ...healthy, state: 'stopped', running: false });
  h.assert(texts(pStopped).includes('1 problem found. Start with the first one.'), 'summary shows 1 problem');
  const pMultiple = render({ ...healthy, state: 'stopped', running: false, core_installed: false, custom_dns_servers: ['9.9.9.9'] });
  h.assert(texts(pMultiple).includes('2 problems found. Start with the first one.'), 'summary shows multiple problems');

  const coreMissing = item(pMultiple, 'Xray core is not installed');
  h.assert(coreMissing && texts(coreMissing).includes('Problem:'), 'negative label for core missing');
  const configRowWithoutCore = item(pMultiple, 'The configuration will be checked at startup');
  h.assert(configRowWithoutCore && texts(configRowWithoutCore).includes('Unknown:'), 'config unknown without core');

  const stoppedRow = item(pStopped, 'XrayWRT is not running');
  h.assert(stoppedRow && texts(stoppedRow).includes('Problem:'), 'negative label for stopped service');

  const pDnsFail = render({ ...healthy, dns_ok: false });
  const dnsRow = item(pDnsFail, 'Xray does not answer DNS queries');
  h.assert(dnsRow && texts(dnsRow).includes('Problem:'), 'negative label for failed DNS');

  const pPolicyFail = render({ ...healthy, nft_active: false, policy_active: false });
  const policyRow = item(pPolicyFail, 'Traffic rules are not active: the VPN may not work');
  h.assert(policyRow && texts(policyRow).includes('Problem:'), 'negative label for inactive policy');

  h.assert(texts(stoppedRow).includes('Press Start on Home.'), 'stopped hint is press start');
  // One cause, one problem: not running is a consequence of a missing core or a rejected config.
  for (const st of [{ state: 'stopped', core_installed: false }, { state: 'failed', config_valid: false }, { state: 'stopped', config_valid: false }]) {
   const p = render({ ...healthy, running: false, ...st });
   h.assert(texts(p).includes('1 problem found. Start with the first one.'), 'one cause counts once: ' + JSON.stringify(st));
   const row = item(p, 'XrayWRT is not running');
   h.assert(row && texts(row).includes('Unknown:') && !texts(row).includes('Problem:'), 'not running is unknown: ' + JSON.stringify(st));
  }
  const pDownload = render({ ...healthy, state: 'failed', running: false, core_installed: true, config_valid: false, last_error: 'geodata x.dat: download failed (network) [E:geodata_download|x.dat|network]', config_error: 'geodata x.dat: download failed (network) [E:geodata_download|x.dat|network]' });
  h.assert(texts(item(pDownload, 'XrayWRT is not running')).some(t => t.startsWith('Press Restart on Home. If it stops again, check the log below.')), 'download failure is not a config fix');
  h.assert(!item(pDownload, 'The configuration has errors') && item(pDownload, 'The configuration will be checked at startup'), 'download failure: config not judged');
 });
 await check('R40 subscription improvements', async () => {
  const windowListeners = {}, windowRemoved = {};
  const mockWindow = {
   addEventListener(event, fn) { windowListeners[event] = fn; },
   removeEventListener(event, fn) { windowRemoved[event] = fn; delete windowListeners[event]; }
  };
  let reloads = 0;
  const mockApi = {
   ...api, ...readStubs, jobRunning: false,
   read: async (cmd) => {
    if (cmd === 'subscription-json') throw new Error('sub read failed');
    return {};
   },
   readLarge: async () => ({ content: 'yaml: test' }),
   upload: async () => '/tmp/cfg',
   job: async () => ({ action: 'saved' }),
   reloadWithNotice: () => { reloads++; }
  };
  const sv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
   E: DOM, ui, Blob, api: mockApi, view: { extend: v => v }, window: mockWindow,
   location: { reload: () => { reloads++; } }
  }).module;

  const errData = await sv.load();
  const errPage = sv.render(errData);
  h.assert(texts(errPage).some(t => t.includes('Cannot load subscription settings: sub read failed')), 'load error shows alert');
  const retryBtn = collect(errPage).find(n => n.tag === 'button' && texts(n).includes('Try again'));
  h.assert(retryBtn, 'load error has retry button');
  retryBtn.listeners.click();
  h.assertEq(reloads, 1, 'retry button reloads');

  const svOk = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
   E: DOM, ui, Blob, view: { extend: v => v }, window: mockWindow,
   api: { ...mockApi, read: async () => ({ url: 'https://sub.example', auto_update: true, header_interval: 12 }) },
   location: { reload: () => { reloads++; } }
  }).module;
  const page = svOk.render(await svOk.load());

  h.assert(collect(page).some(n => n.attrs.class === 'alert-message warning' && texts(n).includes('Subscription updates, including automatic ones, replace your edits.')), 'overwrite note is alert-message warning');

  const formNode = collect(page).find(n => n.tag === 'form');
  h.assert(formNode, 'form wraps URL input');
  const urlInput = collect(formNode).find(n => n.attrs.id === 'mw-url');
  h.assert(urlInput, 'url input is inside form');
  let prevented = false;
  formNode.listeners.submit({ preventDefault: () => { prevented = true; } });
  h.assert(prevented, 'form submit calls preventDefault');

  h.assert(windowListeners.beforeunload, 'beforeunload listener registered');
  const fakeEvent = { preventDefault() { this.defaultPrevented = true; } };
  windowListeners.beforeunload(fakeEvent);
  h.assert(!fakeEvent.defaultPrevented, 'no beforeunload block without edits');
 });
});

// A14.2: Overview state, profile, core and profile warnings (spec 15).
seq(async () => {
 const applies = [], uci = h.createUci({ settings: {}, s1234: {} }), sets = uci.calls;
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, poll: { add() {} }, view: { extend: v => v }, uci,
  ui: { ...ui, changes: { apply: checked => applies.push(checked) } },
  api: { ...api, busy: (b, fn) => fn(), status: async () => ({}), read: async () => ({}), profiles: async () => [] }
 }).module;
 // The profile select writes UCI: Home must load it, or LuCI drops the change.
 await ov.load(); sets.length = 0;
 const st = { ...base, subscription_configured: true, running: true, state: 'running',
  profile: { name: 'Fast', selected: 'Main' }, core_source: { source: 'channel', channel: 'Jolymmiles/Xray-core', tag: 'v26.11.1' },
  warnings: ["profile \"Fast\" not found, using \"Main\" [E:profile_missing|Fast|Main]", "ignored invalid or unknown setting 'foo' [E:setting_ignored|foo]", 'fake_domains.txt: bad line',
  'inbound tun-in (tun) removed: the router uses TPROXY [E:inbound_tun|tun-in]', "12 outbounds had their own mark (first: \"proxy\"), replaced with 1 [E:outbound_mark|12|proxy|1]", "localhost DNS replaced with 192.0.2.53 [E:dns_localhost|192.0.2.53]",
  "Sites and IP addresses: line 4 \"bad domain\" ignored [E:rule_ignored|4|bad domain]", "“Sites and IP addresses” contains more than 10000 sites, the rest is ignored [E:rules_limit|10000]",
  "My rules: the targets gone cannot be used, their lines are skipped; use a server or group from the subscription, or direct [E:rules_target_missing|gone]",
  "geodata own.dat: the subscription already has a file with this name, rename yours [E:geodata_collision|own.dat]",
  "geodata own.dat: duplicate file name, entry skipped [E:geodata_duplicate|own.dat]",
  "geodata asset: invalid entry, expected NAME.dat=https://URL [E:geodata_entry]",
  'something new from a later version'] };
 const p = ov.render([st, {}, ['Main', 'Backup']]);
 const t = texts(p);
 h.assertEq(collect(p).find(n => n.attrs.class === 'mw-warnings').children.length, st.warnings.length - 1, 'all warnings but the local DNS note in one list');
 h.assert(!t.some(s => s.startsWith('Mode:')), 'Home has no mode line');
 h.assert(!t.includes('Local DNS was replaced with 192.0.2.53.'), 'the local DNS note is not on Home');
 h.assert(texts(diag.render([st, {}, {}])).includes('Local DNS was replaced with 192.0.2.53.'), 'Help shows the local DNS note');
 h.assert(!t.includes('Core source') && !t.some(s => s.includes('v1.19.32')), 'Home omits versions');
 for (const w of ['Server "Fast" is not in the configuration; "Main" is used.', 'The subscription setting "foo" is unknown or invalid and was ignored.',
  'fake_domains.txt: bad line',
  'Inbound tun-in of the subscription was removed: it is not allowed on the router.',
  'Outbounds with their own mark: 12 (the first is "proxy"). XrayWRT replaced the mark with 1.',
  'Line 4 in “Sites and IP addresses” ("bad domain") is not valid and was ignored.',
  '“Sites and IP addresses” has too many sites: the first 10000 work, the rest is ignored.',
  'These targets in “Sites and IP addresses” cannot be used, so their lines are skipped: gone. Use a server or group from the subscription, or direct.',
  'Geodata file own.dat is already supplied by the subscription. Rename your file.',
  'Geodata file own.dat is listed more than once; the duplicate was skipped.',
  'A geodata link was skipped: use NAME.dat and an HTTPS URL without spaces.',
  'something new from a later version'])
  h.assert(t.includes(w), 'warning: ' + w);
 const select = collect(p).find(n => n.attrs.id === 'mw-profile');
 h.assertEq(select.value, 'Main', 'profile dropdown shows the used profile');
 const collision = collect(ov.render([{ ...st, profile: { name: 'A\tB', selected: 'A B' } }, {}, ['A\tB', 'A B']])).find(n => n.attrs.id === 'mw-profile');
 h.assertEq(collision.value, 'A\tB', 'profile dropdown uses original identity despite display collision');
 h.assertEq(collect(collision).find(n => n.tag === 'option' && n.attrs.selected === '').attrs.value, 'A\tB', 'original option is selected');
 const rejected = collect(ov.render([{ ...st, profile: { name: 'B\nX', selected: 'A' } }, {}, ['A', 'B\nX']])).find(n => n.attrs.id === 'mw-profile');
 h.assertEq(rejected.value, 'A', 'rejected profile choice shows the running profile');
 h.assertEq(collect(select).filter(n => n.tag === 'option').length, 2, 'profiles from the backend');
 h.assert(collect(p).some(n => n.tag === 'label' && n.attrs.for === 'mw-profile'), 'profile dropdown labelled');
 select.value = 'Backup'; await select.listeners.change(); await settle();
 h.assertEq(JSON.stringify(sets), '[["set","xraywrt","settings","profile","Backup"],["save"]]', 'profile saved to UCI');
 h.assertEq(JSON.stringify(applies), '[true]', 'Save & Apply reloads XrayWRT with the profile');
 sets.length = 0;
 const pSub = ov.render([{ ...st, has_balancers: true }, { active: 's1234' }, ['Main', 'Backup']]), selectSub = collect(pSub).find(n => n.attrs.id === 'mw-profile');
 selectSub.value = 'Backup'; await selectSub.listeners.change(); await settle();
 h.assertEq(ui.modalCalls.at(-1).title, 'Change the connection option', 'restart confirmation distinguishes a profile from a server');
 h.assertEq(JSON.stringify(sets), '[["set","xraywrt","s1234","profile","Backup"],["save"]]', 'the server is saved in the active subscription');
 ui.autoConfirm = false; sets.length = 0;
 const p2 = ov.render([st, {}, ['Main', 'Backup']]), select2 = collect(p2).find(n => n.attrs.id === 'mw-profile');
 select2.value = 'Backup'; await select2.listeners.change(); await settle();
 h.assertEq(sets.length, 0, 'cancelled profile change saves nothing'); h.assertEq(select2.value, 'Main', 'selection restored');
 ui.autoConfirm = true;
 h.assert(!collect(ov.render([st, {}, ['Main']])).some(n => n.attrs.id === 'mw-profile'), 'no dropdown for a single profile');
 h.assert(!collect(ov.render([{ ...st, warnings: [] }, {}, []])).some(n => texts(n).includes('Notes on the subscription settings')), 'no empty warnings box');
 const roUci = h.createUci();
 const ro = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, poll: { add() {} }, view: { extend: v => v }, uci: roUci, api: { ...api, readOnly: () => true, read: async () => ({}) } }).module;
 h.assertEq(collect(ro.render([st, {}, ['Main', 'Backup']])).find(n => n.attrs.id === 'mw-profile').attrs.disabled, true, 'read-only profile dropdown');
 await ro.load();
 h.assertEq(roUci.calls.length, 0, 'read-only Home does not load UCI (its ACL has none)');
 const reads = [];
 const loader = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, poll: { add() {} }, view: { extend: v => v }, uci: h.createUci(),
  api: { ...api, read: async cmd => { reads.push(cmd); if (cmd === 'profiles') throw Error('x'); return {}; } } }).module;
 h.assertEq(JSON.stringify((await loader.load())[2]), '[]', 'profiles failure keeps the page');
 h.assertEq(reads.join(','), 'status-json,subscription-json,profiles', 'overview first render reads no balancers');
 h.assert(!/proxies-json|delay|dashboard/i.test(h.readSource('rootfs/www/luci-static/resources/view/xraywrt/overview.js')), 'no Mihomo server selection');
 console.log('ok - overview profile, core, mode and warnings');
});

// Task set 2: immediate themed checkbox and pretty JSON keep dirty guard clean.
seq(async () => {
 const calls = [], notes = []; let guard, reject = false;
 const v = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: DOM, ui, Blob, view: { extend: v => v }, window: { addEventListener: (event, fn) => { guard = fn; }, removeEventListener() {} },
  api: { ...api, ...readStubs, busy: async (el, fn) => { try { await fn(); } catch {} },
   write: async (...args) => { calls.push(args); if (reject) throw Error('failed'); }, notify: msg => notes.push(msg) }
 }).module;
 const raw = '{"outbounds":[{"protocol":"freedom"}]}', pretty = JSON.stringify(JSON.parse(raw), null, 2);
 const p = await mountSubscription(v, { url: 'https://saved.example', auto_update: false }, { content: raw });

 await openToggle(p, 'Open editor');
 h.assertEq(collect(p).find(n => n.tag === 'textarea').value, pretty, 'one-line JSON is pretty-printed on open');
 let dirty = false; guard({ preventDefault() { dirty = true; } }); h.assert(!dirty, 'pretty-printed text is clean');
 // Large integers and key order survive; saving unchanged text does nothing.
 const exact = '{"b":1,"a":12345678901234567890123,"outbounds":[]}';
 const q = await mountSubscription(v, { url: '' }, { content: exact });
 await openToggle(q, 'Open editor');
 const area = collect(q).find(n => n.tag === 'textarea');
 h.assertEq(area.value, exact, 'large integer and key order kept');
 calls.length = 0; notes.length = 0;
 await findButton(q, 'Save configuration').listeners.click(); await settle();
 h.assertEq(calls.length, 0, 'unchanged text is not saved'); h.assertEq(notes.at(-1), 'Configuration is unchanged.', 'unchanged notice');
 // Multi-line text is shown as stored; a CRLF config opened and saved untouched is unchanged.
 for (const stored of ['{\n"a":1}', '{\r\n  "a": 1\r\n}\r\n']) {
  const m = await mountSubscription(v, { url: '' }, { content: stored });
  await openToggle(m, 'Open editor');
  h.assertEq(collect(m).find(n => n.tag === 'textarea').value, stored.replace(/\r\n/g, '\n'), 'multi-line text shown as stored');
  const guardEvent = { preventDefault() { this.prevented = true; } }; guard(guardEvent);
  h.assert(!guardEvent.prevented, 'untouched multi-line text is clean');
  calls.length = 0; notes.length = 0;
  await findButton(m, 'Save configuration').listeners.click(); await settle();
  h.assertEq(calls.length, 0, 'untouched multi-line text is not saved'); h.assertEq(notes.at(-1), 'Configuration is unchanged.', 'untouched multi-line notice');
 }
 const runtime = '{\n  "n": 12345678901234567890,\n  "d": 1.50\n}\n';
 reads.responses['runtime-config'] = { content: runtime };
 await openToggle(p, 'Running Xray configuration');
 h.assertEq(collect(p).filter(n => n.tag === 'textarea')[1].value, runtime, 'runtime config shown as the router sent it');
 const blank = await mountSubscription(v, { url: '' });
 const banner = last => collect(overview.render([{ ...base, updates: { last_result: last } }, {}, []])).find(n => texts(n).includes('XrayWRT update available') && /alert-message/.test(n.attrs.class || ''));
 const revoked = banner({ changes: 'app', revoked: true });
 h.assert(revoked.attrs.class.includes('warning') && texts(revoked).includes('Installed version revoked.'), 'revoked banner warns and says why');
 h.assert(collect(revoked).some(n => n.tag === 'a' && texts(n).includes('XrayWRT update available')), 'revoked banner: the sentence is the link to Updates');
 h.assert(banner({ changes: 'app' }).attrs.class.includes('notice') && !texts(banner({ changes: 'app' })).includes('Installed version revoked.'), 'plain update banner is a notice');
 h.assertEq(texts(banner({ changes: 'app' })).join('').trim(), 'XrayWRT update available', 'the notice is just the link sentence, no separate Updates word');
 h.assert(!banner({ changes: 'app', updated: true }), 'no banner after the update was installed');
 h.assert(!collect(overview.render([base, {}, []])).some(n => n.tag === 'a' && texts(n).includes('XrayWRT update available')), 'Home has no update block');
 const minVersion = collect(overview.render([{ ...base, warnings: ["The provider's configuration is made for XrayWRT 0.3.0 or newer. Installed: 0.2.1. [E:app_outdated|0.3.0|0.2.1]"] }, {}, []]));
 const minNotice = minVersion.find(n => /alert-message notice/.test(n.attrs.class || '') && texts(n).join('').includes('XrayWRT 0.3.0 or newer. Installed: 0.2.1.'));
 h.assert(minNotice && collect(minNotice).some(n => n.tag === 'a' && /updates$/.test(n.attrs.href)), 'provider minimum version: a notice linking to Updates');
 h.assert(!minVersion.some(n => texts(n).includes('Notes on the subscription settings')), 'provider minimum version is not a configuration warning');
 console.log('ok - immediate checkbox and pretty JSON');
});

// A14.4: Config page Validate (config-check) shows Xray's error.
seq(async () => {
 let checkReply = { ok: false, error: 'Xray rejected the configuration [E:config_rejected]', output: 'Xray 26 (Xray, x)\nFailed to start: bad outbound' };
 const calls = [];
 const cv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', {
  E: DOM, ui, Blob, view: { extend: v => v },
  api: { ...api, ...readStubs, busy: async (b, fn) => fn(), upload: async (prefix, content) => { calls.push(['upload', prefix, content]); return '/tmp/xraywrt-config.v'; },
   configCheck: async path => { calls.push(['check', path]); return checkReply; }, job: async (...a) => { calls.push(a); return {}; } }
 }).module;
 const p = await mountSubscription(cv, { url: '' }, { content: '{"outbounds":[]}' });
 await openToggle(p, 'Open editor');
 collect(p).find(n => n.tag === 'textarea').value = '{"outbounds":[{}]}';
 await findButton(p, 'Validate').listeners.click(); await settle();
 h.assertEq(JSON.stringify(calls), '[["upload","xraywrt-config","{\\"outbounds\\":[{}]}"],["check","/tmp/xraywrt-config.v"]]', 'Validate checks the edited text without installing');
 const result = collect(p).find(n => n.attrs['aria-live'] === 'polite' && collect(n).some(c => c.attrs?.role === 'alert'));
 h.assert(result && texts(result).includes('Xray rejected the configuration.') && texts(result).includes('Failed to start: bad outbound'), 'Xray error shown in a live region');
 checkReply = { ok: true, error: null, output: null };
 await findButton(p, 'Validate').listeners.click(); await settle();
 h.assert(texts(p).includes('The configuration is valid: Xray accepts it.'), 'valid result');
 h.assert('data-mw-job' in findButton(p, 'Validate').attrs, 'Validate waits for other operations');
 // The verdict belongs to the checked text only.
 const editedArea = collect(p).find(n => n.tag === 'textarea');
 editedArea.listeners.input();
 h.assert(!texts(p).includes('The configuration is valid: Xray accepts it.'), 'an edit removes the old result');
 let finish; checkReply = new Promise(resolve => { finish = resolve; });
 const late = findButton(p, 'Validate').listeners.click(); await settle();
 h.assert(texts(p).includes('Checking…'), 'check is running');
 editedArea.listeners.input();
 finish({ ok: false, error: 'late', output: 'late' }); await late; await settle();
 h.assert(!texts(p).includes('late') && !texts(p).includes('Checking…'), 'a check that ends after an edit shows no verdict');
 h.assert(texts(p).includes('The text was changed during the check. Press Validate again.'), 'and says what to do');
 checkReply = null;
 let noResult; await findButton(p, 'Validate').listeners.click().catch(e => { noResult = e.message; }); await settle();
 h.assertEq(noResult, 'The check gave no result. Try again.', 'a check without a result is an error');
 h.assert(!texts(p).includes('Checking…'), 'and does not look like a running one');
 h.assertEq(reads.calls.filter(c => c === 'runtime-config').length, 0, 'runtime view stays lazy');
 const ro = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', { E: DOM, ui, Blob, view: { extend: v => v }, api: { ...api, ...readStubs, readOnly: () => true } }).module;
 const rp = await mountSubscription(ro, { url: '' }, { content: '{}' });
 h.assert(!findButton(rp, 'Open editor') && !findButton(rp, 'Validate'), 'read-only user has no editor and cannot run config-check');
 console.log('ok - config Validate');
});

// Signed package pair and independent geodata updates.
seq(async () => {
 const calls = [], notices = [], uciCalls = [];
 let uploads = 0;
 const bridge = { ...api, busy: async (b, fn) => { try { return await fn(); } catch (e) { notices.push('error:' + e.message); } },
  upload: async (prefix, file) => { calls.push(['upload', prefix, file.name]); return '/tmp/' + prefix + '.' + (++uploads); },
  job: async (...a) => { calls.push(a); return a[0] === 'update-check' ? { changes: 'app core', installed_app: '1', installed_core: '2', app: '2', core: '3', revoked: true } : { updated: true }; },
  reloadWithNotice: m => notices.push(m), notify: (m, l) => notices.push((l || 'info') + ':' + m) };
 const uci = { load: async () => {}, get: () => undefined, set: (...a) => uciCalls.push(['set', ...a]), unset: (...a) => uciCalls.push(['unset', ...a]), save: async () => uciCalls.push(['save']) };
 const coreUi = { ...ui, changes: { apply: checked => { uciCalls.push(['apply', checked]); } } };
 const cv = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/updates.js', { E: DOM, ui: coreUi, uci, view: { extend: v => v }, api: bridge }).module;
 const st = { ...base, core: '26.11.1', core_source: { source: 'file' }, core_channel: { current: 'Jolymmiles/Xray-core', default: 'Jolymmiles/Xray-core' },
  geodata: [{ file: 'geosite.dat', asset: true, referenced: true, present: true, size: 2048, mtime: 1700000000 }, { file: 'ext.dat', asset: false, referenced: true, present: false, size: null, mtime: null }] };
 const render = (diag = { flash_free_kb: 20 * 1024, ram_available_kb: 100 * 1024 }) => cv.render([st, diag]);
 let p = render();
 h.assert(texts(p).includes('By link') && texts(p).includes('From a file'), 'geodata links and upload are on Updates');

 h.assert(!texts(p).some(t => /Presets|zip only/.test(t)), 'no preset texts');
 await findButton(p, 'Check for updates').listeners.click(); await settle();
 h.assert(collect(p).some(n => n.tag === 'p' && n.textContent.startsWith('Last checked: ')), 'check timestamp on its own line');
 h.assert(texts(p).some(t => t.includes('App 1 → 2, Xray core 2 → 3') && t.includes('revoked')), 'pair preview');
 await findButton(p, 'Install update').listeners.click(); await settle();
 h.assertEq(JSON.stringify(calls), '[["update-check"],["update"]]', 'one pair update');
 // Geodata table and actions.
 const rows = collect(collect(p).find(n => n.tag === 'table')).filter(n => n.tag === 'tr');
 h.assertEq(rows.length, 3, 'header and two geodata files');
 h.assert(rows[1].children.every(c => c.attrs['data-title']), 'mobile file labels');
 h.assert(texts(rows[1]).includes('geosite.dat') && texts(rows[1]).includes('2.0 KB') && texts(rows[1]).includes('Available, not checked'), 'present asset row, the other needed file is missing');
 h.assert(texts(rows[2]).includes('ext.dat') && texts(rows[2]).includes('Missing'), 'missing reference row');
 calls.length = 0; await findButton(p, 'Update rule databases').listeners.click(); await settle();
 h.assertEq(JSON.stringify(calls), '[["geodata-update","--force"]]', 'forced geodata update');
 const geoFile = collect(p).find(n => n.attrs.id === 'mw-geo-file'), geoName = collect(p).find(n => n.attrs.id === 'mw-geo-name');
 // The native file control stays hidden; our button opens it and our text names the choice.
 h.assertEq(geoFile.attrs.hidden, '', 'native file input hidden');
 const chooseFile = findButton(p, 'Choose file'), geoFileName = collect(p).find(n => /\bmw-file-name\b/.test(n.attrs.class || ''));
 h.assertEq(chooseFile.attrs.type, 'button', 'choose button does not submit');
 h.assertEq(chooseFile.attrs['aria-label'], 'Rule database file: Choose file', 'choose button names its field for screen readers');
 h.assertEq(geoFileName.textContent, 'No file chosen', 'no file chosen yet');
 let pickerOpened = 0; geoFile.click = () => { pickerOpened++; };
 chooseFile.listeners.click(); h.assertEq(pickerOpened, 1, 'choose button opens the native picker');
 geoFile.files = [{ name: 'ext.dat', size: 10 }]; geoName.value = '';
 geoFile.listeners.change(); h.assertEq(geoFileName.textContent, 'ext.dat', 'chosen file name shown');
 geoFile.files = []; geoFile.listeners.change(); h.assertEq(geoFileName.textContent, 'No file chosen', 'cleared choice');
 geoFile.files = [{ name: 'ext.dat', size: 10 }];
 // Closing a confirmation without resolving it must never hold the job lock.
 const oldConfirm = bridge.confirm, oldBusy = bridge.busy; let busyCalls = 0;
 bridge.busy = async (button, fn) => { busyCalls++; return oldBusy(button, fn); };
 bridge.confirm = () => new Promise(() => {});
 findButton(p, 'Upload').listeners.click();
 h.assertEq(busyCalls, 0, 'upload confirmation does not acquire job lock');
 bridge.confirm = oldConfirm; bridge.busy = oldBusy;
 // A real busy operation started while the modal is open must block upload.
 let resumeConfirmation, finishOther, racedUploads = 0; const lockedButtons = [];
 const real = origEvaluate('rootfs/www/luci-static/resources/xraywrt/api.js', {
  E: DOM, ui: coreUi, uci, fs: { exec: async () => ({}) }, document: { querySelectorAll: () => lockedButtons }
 }).module;
 Object.assign(real, { confirm: () => new Promise(resolve => { resumeConfirmation = resolve; }),
  upload: async () => { racedUploads++; return '/tmp/unused'; }, readOnly: () => false });
 const events = E('document');
 real.status = async () => ({ updates: { enabled: false, provider: false } });
 const realView = origEvaluate('rootfs/www/luci-static/resources/view/xraywrt/updates.js', { document: events, E: DOM, ui: coreUi, uci, view: { extend: v => v }, api: real }).module;
 const autoStatus = { ...st, updates: { enabled: true, provider: true, last_result: {
  changes: 'app', installed_app: '1', app: '2', no_rollback: true, skipped: 'core 3' } } };
 const box = page => collect(page).find(n => n.attrs.id === 'mw-package_update_interval');
 const autoPage = realView.render([autoStatus]), auto = box(autoPage);
 h.assertEq(collect(autoPage).filter(n => n.tag === 'select').length, 3, 'lists, geodata and app schedules without a subscription; no channel on stable');
 const installHour = page => texts(page).some(t => t.includes('Usually installs in the 04:00 hour'));
 h.assert(!installHour(autoPage), 'no install hour when the schedule is Never');
 h.assert(installHour(realView.render([{ ...st, updates: { interval: 'daily' } }])), 'install hour under a daily schedule');
 // The beta switch is on Advanced: here one line says that it is on, with the way there.
 const betaPage = () => realView.render([{ ...st, updates: { channel: 'beta' } }]), stablePage = realView.render([st]);
 h.assert(!texts(stablePage).some(t => /[Bb]eta/.test(t)), 'nothing about beta on stable');
 const betaLine = collect(betaPage()).find(n => n.tag === 'p' && texts(n).includes('Beta versions are on.'));
 h.assert(collect(betaLine).some(n => n.tag === 'a' && n.attrs.href.endsWith('/advanced') && texts(n).includes('You can turn them off on the Advanced page.')), 'beta line leads to Advanced');
 h.assertEq(collect(betaPage()).filter(n => n.tag === 'select').length, 3, 'no channel select on beta');
 // A stable release ended beta during the check.
 const endedPage = betaPage(), betaJob = real.job, betaStatus = real.status;
 real.job = async () => ({}); real.status = async () => ({ updates: {} });
 await findButton(endedPage, 'Check for updates').listeners.click(); real.job = betaJob; real.status = betaStatus;
 h.assertEq(collect(endedPage).find(n => n.tag === 'p' && texts(n).includes('Beta versions are on.')).hidden, true, 'the beta line goes when beta ended');
 real.readOnly = () => true;
 h.assert(texts(betaPage()).includes('Beta versions are on.') && !texts(betaPage()).some(t => t.includes('turn them off')), 'read-only: beta is named, no promise to turn it off');
 real.readOnly = () => false;
 // The app and the core are installed, lists and rule databases are updated: the label says which.
 const labelOf = id => texts(collect(autoPage).find(n => n.tag === 'label' && n.attrs.for === id)).join('');
 h.assertEq(['package_update_interval', 'lists_interval', 'geodata_interval'].map(k => labelOf('mw-' + k)).join(), 'Install automatically,Update automatically,Update automatically', 'schedule labels');
 // A file the settings do not use was never read by the core; without a core nothing was.
 const geoFiles = [{ file: 'used.dat', asset: true, referenced: true, present: true }, { file: 'idle.dat', asset: true, referenced: false, present: true }, { file: 'gone.dat', asset: true, referenced: false, present: false }];
 const geoStates = (files, core_installed) => { const page = realView.render([{ ...st, core_installed, geodata: files }]);
  return files.map(f => texts(collect(page).find(n => n.tag === 'tr' && texts(n).includes(f.file)))[2]).join() + '|' + texts(page).some(t => t.startsWith('Files marked “not checked”')); };
 h.assertEq(geoStates(geoFiles, true), 'Available,Available, not checked,Missing|true', 'an unused linked file is marked and explained');
 h.assertEq(geoStates([geoFiles[0]], true), 'Available|false', 'no note when the core has used every file');
 h.assertEq(geoStates([geoFiles[0], { ...geoFiles[2], referenced: true }], true), 'Available, not checked,Missing|true', 'another needed file is missing: the core has tested none');
 h.assertEq(geoStates([geoFiles[0]], false), 'Available, not checked|true', 'no core: nothing was checked');
 const failed = realView.render([{ ...st, updates: { last_result: { error: 'download failed [E:update_manifest]' } } }]);
 h.assert(collect(failed).some(n => n.attrs.class === 'alert-message warning' && texts(n).some(t => t.includes('Try again later.'))), 'failed check is actionable');
 const kept = { changes: 'core', installed_core: '1', core: '2', error: 'busy [E:pkg_busy]' };
 const keptPage = core_installed => { const page = realView.render([{ ...st, core_installed, updates: { last_result: kept } }]); return texts(page).join('|'); };
 h.assert(/Another installation is running/.test(keptPage(true)) && /Install update/.test(keptPage(true)), 'busy: the core works on, the install is still offered');
 h.assert(!/was not changed|is kept/.test(keptPage(false)) && /Install it on the Home page/.test(keptPage(false)), 'no core: Updates points to Home');
 const retryPage = realView.render([{ ...st, core_installed: true, updates: { last_result: { ...kept, error: undefined } } }]), realJob = real.job, realStatus = real.status;
 real.status = async () => ({ updates: { last_result: kept } });
 real.job = async () => { throw new Error('busy [E:pkg_busy]'); };
 await findButton(retryPage, 'Install update').listeners.click(); real.job = realJob;
 h.assert(/Another installation is running/.test(texts(retryPage).join('|')) && findButton(retryPage, 'Install update'), 'a failed install keeps its button');
 real.job = async () => { throw new Error('no connection'); };
 const checkPage = realView.render([{ ...st, core_installed: true, updates: { last_result: kept } }]);
 await findButton(checkPage, 'Check for updates').listeners.click();
 h.assert(texts(checkPage).join('|').includes('no connection') && findButton(checkPage, 'Install update'), 'a failed check keeps the offer');
 // The new version went in although the install failed: the router dropped the offer.
 real.status = async () => ({ updates: { last_result: { error: 'x' } } }); real.job = async () => { throw new Error('installed [E:core_restore_failed|x]'); };
 const installedPage = realView.render([{ ...st, core_installed: true, updates: { last_result: kept } }]);
 await findButton(installedPage, 'Install update').listeners.click(); real.job = realJob; real.status = realStatus;
 h.assert(!findButton(installedPage, 'Install update'), 'an installed version is not offered again');
 h.assert(!texts(realView.render([st])).some(t => /Set by the subscription\.|Set the router time zone/.test(t)), 'no hint for local auto setting');
 h.assert(texts(autoPage).some(t => t.includes('Previously failed: Xray core 3') && t.includes('without rollback')), 'localized failure and rollback warning');
 auto.value = 'weekly'; await auto.listeners.change();
 h.assert(uciCalls.some(c => c.join(',') === 'set,xraywrt,settings,package_update_interval,weekly'), 'global schedule saved');
 const realReload = real.reloadWithNotice; real.reloadWithNotice = m => notices.push('applied:' + m);
 await events.listeners['uci-applied'](); real.reloadWithNotice = realReload;
 h.assert(notices.includes('applied:Changes applied.'), 'schedule change notice after apply');
 const realRead = real.read; real.read = async cmd => { if (cmd === 'subscription-json') throw new Error('read failed'); return {}; };
 const loaded = await realView.load(); real.read = realRead;
 h.assertEq(JSON.stringify(loaded.slice(3)), '[{}]', 'a failed subscription read does not break Updates');
 h.assert(texts(realView.render(loaded)).includes('URL lists'), 'Updates renders without the subscription');
 const locked = realView.render([st, {}, {locked:['lists_interval','subscription_interval','geodata']}, {url:'saved'}]);
 h.assertEq(collect(locked).filter(n => n.tag === 'select').length, 1, 'only the global schedule available');
 h.assertEq(texts(locked).filter(t => t === 'Some settings are set by your provider and cannot be changed here.').length, 1, 'Updates explains hidden locked settings once');
 h.assert(!texts(realView.render([st, {}, {locked:['subscription_interval', 'mode']}, {}])).includes('Some settings are set by your provider and cannot be changed here.'), 'Updates has no lock line when nothing shown is locked');
 h.assert(!texts(realView.render([st, {}, {}, {}])).includes('Subscription'), 'no subscription row without a link');
 const sections = page => collect(page).filter(n => n.tag === 'h3').map(n => texts(n).join('')).map(t => t.startsWith('XrayWRT') ? 'XrayWRT' : t);
 h.assertEq(sections(realView.render([st, {}, {}, { url: 'saved' }])).join(), 'XrayWRT,Subscription,URL lists,Rule databases', 'XrayWRT updates come first');
 // Subscription auto-update: a checkbox with the subscription's interval; none, nothing to switch.
 const subAuto = (sub, profile = {}) => realView.render([st, {}, profile, { url: 'saved', ...sub }]);
 const subBox = page => collect(page).find(n => n.attrs.id === 'mw-subscription_interval');
 const onPage = subAuto({ header_interval: 24 }), onBox = subBox(onPage);
 h.assert(onBox.tag === 'input' && onBox.attrs.type === 'checkbox' && onBox.attrs.checked != null, 'auto-update is a checkbox, checked by default');
 h.assert(texts(onPage).includes('Update automatically') && texts(onPage).includes('From subscription: Daily'), 'checkbox label and the subscription interval');
 h.assert(subBox(subAuto({ header_interval: 24, auto_update: false })).attrs.checked == null, 'unchecked when auto-update is off');
 h.assert(subBox(subAuto({ header_interval: 12 })) && texts(subAuto({ header_interval: 12 })).includes('From subscription: Every 12 h'), 'other interval in hours');
 for (const header of [undefined, null, 0, 8761, 1.5]) {
  const none = subAuto({ header_interval: header });
  h.assert(!subBox(none) && texts(none).includes('The subscription sets no update interval, so it is not updated automatically.'), 'no valid interval: no checkbox, says so: ' + header);
 }
 h.assert(!subBox(subAuto({ header_interval: 24 }, { locked: ['subscription_interval'] })), 'locked: no checkbox');
 real.readOnly = () => true; h.assert(subBox(subAuto({ header_interval: 24 })).attrs.disabled, 'read-only: checkbox disabled'); real.readOnly = () => false;
 uciCalls.length = 0; onBox.checked = false; await onBox.listeners.change();
 h.assert(uciCalls.some(c => c.join(',') === 'set,xraywrt,settings,subscription_interval,never'), 'unchecked saves never');
 h.assertEq(onBox.checked, true, 'checkbox shows the saved value until the applied change re-renders the page');
 uciCalls.length = 0; const offBox = subBox(subAuto({ header_interval: 24, auto_update: false })); offBox.checked = true; await offBox.listeners.change();
 h.assert(uciCalls.some(c => c.join(',') === 'set,xraywrt,settings,subscription_interval,provider'), 'checked saves provider');
 const cron = realView.render([{ ...st, updates: { geodata_cron: '0 4 */3 * *' } }, {}, {}, {}]);
 h.assert(collect(cron).some(n => n.tag === 'option' && texts(n).includes('From subscription: Every 3 days')), 'provider cron in plain words');
 const rawCron = realView.render([{ ...st, updates: { geodata_cron: '0 */6 * * *' } }, {}, {}, {}]);
 h.assert(collect(rawCron).some(n => n.tag === 'option' && texts(n).includes('From subscription: 0 */6 * * *')), 'other provider cron shown as written');
 h.assert(!findButton(realView.render([{ ...st, geodata: [] }, {}, {}, {}]), 'Update rule databases'), 'no rule database update without files');
 h.assert(!findButton(realView.render([{ ...st, geodata: [{ file: 'own.dat', asset: false, present: true }, { file: 'gone.dat', asset: false, referenced: true, present: false }] }, {}, {}, {}]), 'Update rule databases'), 'no rule database update without a link');
 h.assert(!findButton(locked, 'Upload') && findButton(locked,'Update rule databases') && findButton(locked,'Update now'), 'locks hide uploads but not update buttons');
 real.readOnly = () => true;
 const readPage = realView.render([autoStatus]);
 h.assert(box(readPage).attrs.disabled && !findButton(readPage, 'Install update'), 'read-only auto setting and pair');
 real.readOnly = () => false;
 const racePage = realView.render([st, {}]), raceUpload = findButton(racePage, 'Upload');
 collect(racePage).find(n => n.attrs.id === 'mw-geo-file').files = [{ name: 'ext.dat', size: 10 }];
 const other = E('button', { 'data-mw-job': '' }); lockedButtons.push(raceUpload, other);
 const pendingUpload = raceUpload.listeners.click();
 const pendingOther = real.busy(other, () => new Promise(resolve => { finishOther = resolve; }));
 h.assert(raceUpload.disabled, 'other action locks upload while confirmation is open');
 const { busy: realBusy } = real; let explained = 0;
 real.busy = async () => { explained++; }; await raceUpload.listeners.click(); real.busy = realBusy;
 h.assertEq(explained, 1, 'a blocked Upload click reaches busy(), which tells why');
 resumeConfirmation(true); await pendingUpload;
 h.assertEq(racedUploads, 0, 'confirmation cannot start upload during another action');
 h.assert(raceUpload.disabled, 'confirmation does not start upload or release the other action');
 finishOther(); await pendingOther;
 h.assert(!raceUpload.disabled, 'upload unlocks after the other action');
 calls.length = 0; uploads = 0; await findButton(p, 'Upload').listeners.click(); await settle();
 h.assertEq(JSON.stringify(calls), '[["upload","xraywrt-geodata","ext.dat"],["geodata-update","--file","/tmp/xraywrt-geodata.1","--name","ext.dat"]]', 'geodata upload with the file name');
 h.assert(texts(E('div', {}, ui.modalCalls.at(-1).children)).some(t => t.includes('cannot be checked now')), 'unverified warning before geodata upload');
 h.assert(texts(E('div', {}, ui.modalCalls.at(-1).children)).some(t => t.includes('unless another required file is still missing')), 'confirm explains incomplete-set validation exception');
 geoName.value = '../x.dat'; calls.length = 0; await findButton(p, 'Upload').listeners.click(); await settle();
 h.assertEq(calls.length, 0, 'bad geodata name refused');
 h.assert(texts(cv.render([{ ...st, geodata: [] }, {}])).includes('The configuration uses no rule database files.'), 'empty geodata');
 {
  const sources = cv.render([{ ...st, geodata: [...st.geodata, { file: 'own.dat', asset: false, present: true, size: 1, mtime: 1 }] }, {}]);
  const sourceOf = file => texts(collect(sources).find(n => n.tag === 'tr' && texts(n).includes(file)))[1];
  h.assertEq(JSON.stringify(['geosite.dat', 'own.dat', 'ext.dat'].map(sourceOf)), '["from the configuration","uploaded","—"]', 'rule database source: configuration, uploaded or none');
  // The subscription's file wins over a saved link of the same name, and the router warns then.
  const linked = ['sub.dat', 'mine.dat', 'clash.dat'].map(file => ({ file, asset: true, present: true, size: 1, mtime: 1 }));
  const linkSources = (profile = {}) => { const page = cv.render([{ ...st, subscription_configured: true, geodata: linked,
    warnings: ['geodata clash.dat: the subscription already has a file with this name, rename yours [E:geodata_collision|clash.dat]'] }, {}, profile]);
   return linked.map(f => texts(collect(page).find(n => n.tag === 'tr' && texts(n).includes(f.file)))[1]).join(); };
  const wasGet = uci.get, wasReadOnly = bridge.readOnly;
  uci.get = () => ['mine.dat=https://example.com/mine.dat', 'clash.dat=https://example.com/clash.dat'];
  h.assertEq(linkSources(), 'from the subscription,my link,from the subscription', 'subscription link, own link, name clash');
  h.assertEq(linkSources({ locked: ['geodata'] }), 'from the subscription,from the subscription,from the subscription', 'locked: own links are not used');
  bridge.readOnly = () => true;
  h.assertEq(linkSources(), 'linked file,linked file,linked file', 'read-only cannot know the own links');
  h.assertEq(linkSources({ locked: ['geodata'] }), 'from the subscription,from the subscription,from the subscription', 'read-only, locked');
  bridge.readOnly = wasReadOnly;
  uci.get = wasGet;
 }
 // User geodata editor (on Updates) validates before touching UCI, then uses LuCI apply.
 const rules = collect(p).find(n => n.attrs.class === 'cbi-section' && collect(n).some(c => c.tag === 'h3' && texts(c).includes('Rule databases')));
 const ownToggles = collect(rules).filter(n => n.attrs.class === 'mw-toggle');
 h.assertEq(ownToggles.length, 1, 'rule databases have one toggle for own files');
 const ownToggle = ownToggles[0];
 h.assertEq(texts(ownToggle.children[0]).join(), 'Add my own rule database', 'own database toggle label');
 h.assert(ownToggle.children[1].hidden === true, 'own databases: collapsed without saved links');
 h.assert(collect(ownToggle).some(n => n.tag === 'table') === false && collect(ownToggle).some(n => n.attrs['aria-label'] === 'File name') === false, 'no link rows yet');
 h.assert(findButton(ownToggle, 'Add file') && findButton(ownToggle, 'Save links') && collect(ownToggle).some(n => n.attrs.id === 'mw-geo-file'), 'one block holds the link controls and the file upload');
 const ownTexts = texts(ownToggle);
 h.assert(ownTexts.indexOf('By link') > 0 && ownTexts.indexOf('By link') < ownTexts.indexOf('From a file'), 'intro, then By link, then From a file');
 h.assert(ownTexts.some(t => t.startsWith('For geosite or geoip .dat files not supplied by the subscription.')), 'one intro line');
 const editor = ownToggle.children[1];
 h.assert(!collect(editor).some(n => n.tag === 'table'), 'no empty table header without rows');
 h.assert(collect(editor).some(n => /\bmw-row\b/.test(n.attrs.class || '') && collect(n).includes(findButton(editor, 'Add file'))), 'Add file sits in an mw-row');
 await findButton(editor, 'Add file').click();
 h.assert(collect(editor).some(n => n.tag === 'table'), 'table appears with the first row');
 let inputs = collect(editor).filter(n => n.attrs['aria-label'] === 'File name' || n.attrs['aria-label'] === 'File URL');
 h.assertEq(inputs.length, 2, 'name + URL table row');
 inputs[0].value = '../bad.dat'; inputs[1].value = 'https://own.example/a.dat';
 uciCalls.length = 0;
 await findButton(editor, 'Save links').click();
 h.assertEq(uciCalls.length, 0, 'invalid name prevents save');
 inputs[0].value = 'own.dat'; inputs[1].value = 'http://own.example/a.dat';
 await findButton(editor, 'Save links').click();
 h.assertEq(uciCalls.length, 0, 'HTTP URL prevents save');
 inputs[1].value = 'https://own.example/a\x01bad';
 await findButton(editor, 'Save links').click();
 h.assertEq(uciCalls.length, 0, 'control byte URL prevents save');
 inputs[1].value = 'https://own.example/a.dat?x=y';

 await findButton(editor, 'Save links').click();
 h.assertEq(JSON.stringify(uciCalls), '[["set","xraywrt","settings","geodata_asset",["own.dat=https://own.example/a.dat?x=y"]],["save"],["apply",true]]', 'the same UCI save/apply as other settings, no settings form');
 await findButton(editor, 'Remove').click();
 h.assert(!collect(editor).some(n => n.tag === 'table'), 'table disappears with the last row');
 uciCalls.length = 0;
 await findButton(editor, 'Save links').click();
 h.assertEq(uciCalls[0][0], 'unset', 'empty table unsets assets');
 uci.get = (pkg, sid, key) => key === 'geodata_asset' ? ['saved.dat=https://own.example/saved'] : '0 7 * * *';
 const savedPage = render();
 h.assert(collect(savedPage).some(n => n.attrs.value === 'saved.dat'), 'saved asset loaded');
 // The settings keep a file that is present: only the button replaces it.
 for (const [present, url, notices] of [[true, 'https://own.example/new', 1], [true, 'https://own.example/saved', 0], [false, 'https://own.example/new', 0]]) {
  const kept = [], page = E('document');
  const relinked = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/updates.js', { document: page, E: DOM, ui: coreUi, uci, view: { extend: v => v }, api: { ...bridge, keepNotice: (...args) => kept.push(args) } }).module
   .render([{ ...st, geodata: [{ file: 'saved.dat', asset: true, present, size: 1, mtime: 1 }] }, {}]);
  collect(relinked).find(n => n.attrs['aria-label'] === 'File URL').value = url;
  await findButton(relinked, 'Save links').click();
  h.assertEq(kept.length, 0, 'no notice before the settings are applied');
  page.listeners['uci-applied']?.();
  h.assertEq(kept.length, notices, 'changed link of a present database: ' + present + ' ' + url);
  if (notices) h.assert(kept[0][0].includes('saved.dat') && kept[0][0].includes('Update rule databases') && kept[0][1] === 'warning', 'the notice names the file and the button');
 }
 const savedToggle = collect(savedPage).find(n => n.attrs.class === 'mw-toggle' && findButton(n, 'Hide my own rule databases'));
 h.assert(savedToggle && savedToggle.children[1].hidden === false && savedToggle.children[0].children[0].attrs['aria-expanded'] === 'true', 'own databases start open when links are saved');

 uci.get = () => undefined;
 // Advanced keeps only the editor below the settings form.
 const advanced = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/advanced.js', { E: DOM, ui: coreUi, uci, view: { extend: v => v }, api: bridge, widgets: {}, rpc: { declare: () => async () => ({}) }, form: { Map: class { section() { return { option() { return { keylist: [], vallist: [], value() {}, depends() {} }; } }; } render() { return Promise.resolve(E('form')); } } } }).module;
 const advancedPage = await advanced.render([{}]);
 h.assert(!texts(advancedPage).includes('By link') && !texts(advancedPage).includes('Add my own rule database'), 'geodata links are not on Advanced');
 // Advanced: the editor card has one heading with its note, below the settings form.
 const maint = collect(advancedPage).find(n => n.attrs.class === 'cbi-section' && collect(n).some(c => c.tag === 'h3' && texts(c).includes('Xray configuration')));
 h.assert(maint, 'Advanced has an Xray config card');
 h.assert(!collect(advancedPage).some(n => /^h[1-6]$/.test(n.tag) && texts(n).includes('Maintenance')), 'no Maintenance heading');
 h.assertEq(collect(advancedPage).filter(n => n.tag === 'h3').length, 1, 'one heading below the settings form');
 h.assert(!texts(maint).some(t => t.includes('apply editor changes')), 'save instructions hidden until editor loads');
 h.assert(collect(advancedPage).findIndex(n => n.tag === 'form') < collect(advancedPage).indexOf(maint), 'the editor card sits below the settings form');
 for (const label of ['Open editor']) {
  const opener = findButton(maint, label);
  h.assert(opener && toggleOf(maint, opener).children[1].hidden === true, label + ': collapsed');
 }
 h.assert(!findButton(advancedPage, 'Save & Apply'), 'no second Save & Apply beside the LuCI footer');
 // The LuCI footer sits between the settings form and the editor card; the loader's own footer is empty.
 const nodesOf = collect(advancedPage);
 h.assert(nodesOf.findIndex(n => n.attrs.class === 'cbi-page-actions') > nodesOf.findIndex(n => n.tag === 'form')
  && nodesOf.findIndex(n => n.attrs.class === 'cbi-page-actions') < nodesOf.indexOf(maint), 'footer is built under the settings form, above the editor card');
 h.assertEq(advanced.addFooter().children.length, 0, 'the view own addFooter adds nothing');
 // Help groups lazy controls into one technical section.
 const hidden = { hide_config: true };
 const hiddenEditor = await advanced.render([{ subscription: hidden }]);
 h.assert(!findButton(hiddenEditor, 'Open editor') && texts(hiddenEditor).includes('The provider has hidden the configuration.'), 'hidden editor replaced by note');
 const hiddenHelp = diag.render([base, { subscription: hidden }, {}]);
 h.assert(!findButton(hiddenHelp, 'Running Xray configuration') && texts(hiddenHelp).includes('The provider has hidden the configuration.'), 'hidden runtime replaced by note');
 const helpCard = collect(diag.render([base, {}, {}])).find(n => /\bcbi-section\b/.test(n.attrs.class || '') && findButton(n, 'Running Xray configuration'));
 h.assert(helpCard && findButton(helpCard, 'System information') && findButton(helpCard, 'System log') && texts(helpCard).includes('Technical details'), 'shared technical section');
 // Subscription: no LuCI form and footer, only its own buttons.
 const subView = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/subscription.js', { E: DOM, ui: coreUi, view: { extend: v => v }, api: bridge }).module;
 h.assert(subView.handleSave === null && subView.handleSaveApply === null && subView.handleReset === null, 'Subscription has no LuCI footer');
 h.assert(!/form\.Map|'require form'/.test(h.readSource('rootfs/www/luci-static/resources/view/xraywrt/subscription.js')), 'no form.Map on Subscription');
 h.assert(findButton(subView.render({ url: 'https://sub.example', ...savedSub }), 'Update the subscription in use'), 'Subscription keeps its own buttons');
 // Without a saved link: only the URL field and Connect; one heading.
 const noUrl = subView.render({ url: '' });
 h.assert(!findButton(noUrl, 'Update the subscription in use') && !findButton(noUrl, 'Save') && findButton(noUrl, 'Connect'), 'no saved link: Connect only');
 h.assert(!texts(noUrl).includes('No automatic update schedule. Press "Update now" to update manually.'), 'no update-period hint without a saved link');
 h.assertEq(collect(noUrl).filter(n => /^h[23]$/.test(n.tag) && texts(n).includes('Subscriptions')).length, 1, 'one Subscription heading');
 // Expert controls sit behind one collapsed toggle per section.
 const expert = render();
 h.assert(!findButton(expert, 'Show advanced options'), 'no advanced options toggle');
 h.assert(collect(expert).some(n => /\bcbi-value\b/.test(n.attrs.class || '') && collect(n).some(c => c.attrs?.id === 'mw-geo-file')), 'the file input sits in a standard row, so the focus outline stays inside the card');
 const ro = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/updates.js', { E: DOM, ui, uci, view: { extend: v => v }, api: { ...bridge, readOnly: () => true } }).module;
 const rp = ro.render([st, {}]);
 for (const label of ['Check for updates', 'Install update', 'Add my own rule database', 'Update rule databases', 'Upload', 'Add file', 'Save links']) h.assert(!findButton(rp, label), 'read-only hides ' + label);
 h.assert(texts(rp).includes('geosite.dat'), 'read-only still sees geodata');
 console.log('ok - core page version, updates, space and geodata');
});

// Backend failure in load(): an inline error with the message and a retry, not "Loading view…" forever.
seq(async () => {
 let reloads = 0;
 const failing = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, location: { reload: () => reloads++ } }).module;
 const reject = async () => { throw new Error('backend is down'); };
 const stub = { ...failing, read: reject, readLarge: reject, status: reject, profiles: reject };
 for (const [name, title] of [['overview', 'XrayWRT'], ['updates', 'Updates'], ['help', 'Help']]) {
  const v = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/' + name + '.js', { E, ui, uci: { load: async () => {} }, poll: { add() {} }, view: { extend: x => x }, api: stub }).module;
  const page = v.render(await v.load());
  h.assert(texts(page).includes(title) && texts(page).includes('Cannot load the page: backend is down'), name + ' shows the failure inline');
  h.assert(collect(page).some(n => n.attrs?.role === 'alert'), name + ' failure is an alert');
  const before = reloads;
  findButton(page, 'Try again').listeners.click();
  h.assertEq(reloads, before + 1, name + ' retry reloads the view');
 }
 // Without the profile the page would show locked settings as editable: a failed read is an error, not "no locks".
 const profileFails = { ...failing, status: async () => base, readLarge: async () => ({ rules: '', src: '', direct_src: '' }),
  read: async cmd => { if (cmd === 'profile-json') throw new Error('profile unreadable'); return {}; } };
 for (const [name, title] of [['traffic', 'Rules'], ['advanced', 'Advanced'], ['updates', 'Updates'], ['help', 'Help']]) {
  const v = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/' + name + '.js', { E, ui, uci: h.createUci(), view: { extend: x => x }, rpc: { declare: () => async () => ({}) }, api: profileFails }).module;
  h.assert(texts(await v.render(await v.load())).includes('Cannot load the page: profile unreadable'), name + ' shows a failed profile read');
 }
 console.log('ok - views show a load failure with retry');
});


seq(async () => {
 const menu = JSON.parse(h.readSource('rootfs/usr/share/luci/menu.d/luci-app-xraywrt.json'));
 h.assertEq(JSON.stringify(Object.keys(menu).filter(k => menu[k].action.type === 'alias')), '["admin/services/xraywrt"]', 'only the section entry is an alias; no old page URLs');
 const calls = [], notices = [];
 let balancerData = { balancers: [] }, balancerReads = 0;
 const bridge = { ...api, status: async () => base, profiles: async () => [], read: async () => ({}), balancers: async () => { balancerReads++; return balancerData; },
  balancerSet: async (...args) => calls.push(args), busy: async (b, fn) => fn(),
  reloadWithNotice: msg => notices.push(msg) };
 const evalView = extra => h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', {
  E, poll: { add() {} }, view: { extend: v => v }, api: { ...bridge, ...extra }
 }).module;
 const homeData = [{ ...base, core_installed: true, subscription_configured: true }, {}, []];
 // The status says whether the block exists (has_balancers); the list is read only when it is opened.
 const create = extra => {
  const v = evalView(extra);
  return { render: async (data, present = Boolean(data?.balancers?.length || data?.stale?.length)) => {
   balancerData = data;
   const page = v.render([{ ...homeData[0], has_balancers: present }, {}, []]);
   const show = findButton(page, 'Choose server');
   if (show) { await show.listeners.click(); await settle(); }
   return page;
  } };
 };
 const v = create();
 const empty = await v.render({ balancers: [], stale: [] });
 h.assert(!texts(empty).includes('The configuration has no balancers. Add them on the Advanced page.') && !findButton(empty, 'Choose server'), 'no balancers: no section and no placeholder');
 h.assertEq(balancerReads, 0, 'Home without balancers never reads them');
 balancerReads = 0;
 const closed = evalView().render([{ ...homeData[0], has_balancers: true }, {}, []]);
 h.assertEq(balancerReads, 0, 'Home with balancers reads nothing until the block is opened');
 h.assert(toggleOf(closed, findButton(closed, 'Choose server')).children[1].hidden === true, 'balancers are collapsed by default');
 balancerData = { balancers: [] };
 await findButton(closed, 'Choose server').listeners.click(); await settle();
 h.assertEq(balancerReads, 1, 'opening the block reads the balancers once');
 h.assert(!findButton(closed, 'Hide server selection'), 'stale flag removes the disclosure');
 h.assert(Array.isArray(evalView({ balancers: () => new Promise(() => {}) }).render(homeData).children), 'a pending balancer read does not block the first render');
 const b = { tag: '<main>', targets: ['node-a', 'node-b'], selected: ['node-a'], override: null };
 let page = await v.render({ balancers: [b, { ...b, tag: 'backup', override: 'node-b' }] });
 h.assert(findButton(page, 'Hide server selection'), 'balancers sit in a disclosure');
 h.assert(texts(page).includes('Group: <main>') && texts(page).includes('Currently in use: node-a') && !texts(page).includes('Currently in use: node-b'), 'tag, current target and override shown as text');
 const groups = collect(page).find(n => n.attrs.class === 'mw-balancers');
 const rows = groups.children.filter(n => n.attrs.class === 'cbi-value');
 h.assertEq(rows.length, 2, 'two stacked group rows');
 rows.forEach((row, i) => {
  const picker = collect(row).find(n => n.tag === 'select');
  h.assert(picker.attrs.id === 'mw-server-' + i && row.children[0].attrs.for === picker.attrs.id && !picker.attrs.disabled, 'each group labels its own enabled selector');
 });
 const select = collect(page).find(n => n.tag === 'select');
 h.assertEq(select.attrs.disabled, null, 'enabled dropdown omits disabled attribute');
 h.assert(collect(page).some(n => n.tag === 'label' && n.attrs.for === select.attrs.id && texts(n).includes('Group: <main>')), 'dropdown labelled with balancer tag');
 const hint = collect(page).find(n => n.attrs.id === select.attrs['aria-describedby']);
 h.assert(hint && texts(hint).includes('Automatic: the subscription chooses the server. Pick one to always use it.'), 'pin warning visible and associated with control');
 h.assertEq(collect(select).filter(n => n.tag === 'option').map(n => n.attrs.value).join(','), ',node-a,node-b', 'only candidates plus Auto');
 select.value = 'node-b'; await select.listeners.change();
 h.assertEq(JSON.stringify(calls.at(-1)), '["<main>","node-b"]', 'pin without restart');
 h.assert(!findButton(page, 'Auto'), 'Auto is only an option');
 select.value = ''; await select.listeners.change();
 h.assertEq(JSON.stringify(calls.at(-1)), '["<main>",""]', 'automatic passes empty target');
 h.assertEq(notices.at(-1), 'Server choice saved.', 'successful change refreshes live selection');
 h.assert(!texts(page).includes('Fallback') && texts(select).includes('Automatic'), 'no fallback, automatic option');
 for (const selected of [[], [''], ['', ''], ['location-auto']]) {
  const automatic = await v.render({ balancers: [{ ...b, selected, fallback: 'location-auto' }] });
  h.assert(texts(automatic).includes('Server') && !texts(automatic).some(t => t.startsWith('Currently in use:')) && !texts(automatic).includes('location-auto'), 'empty selection shows automatic without the fallback tag');
 }
 const single = await v.render({ balancers: [{ ...b, targets: ['node-a'], fallback: 'node-b' }] });
 h.assert(!findButton(single, 'Hide server selection'), 'single target hidden');
 h.assert(!collect(single).some(n => n.tag === 'select' || n.attrs.id?.startsWith('balancer-pin-hint-')), 'single target has no selector or pin hint');
 const ro = create({ readOnly: () => true }); page = await ro.render({ balancers: [b] });
 h.assert(!findButton(page, 'Auto'), 'read-only cannot reset');
 h.assertEq(collect(page).find(n => n.tag === 'select').attrs.disabled, true, 'read-only dropdown disabled');
 let notified = false;
 const bad = create({ balancerSet: async () => { throw Error('API down'); }, busy: async (el, fn) => { try { await fn(); } catch { notified = true; } } });
 page = await bad.render({ balancers: [b] });
 const failedSelect = collect(page).find(n => n.tag === 'select'); failedSelect.value = 'node-b'; await failedSelect.listeners.change();
 h.assert(notified, 'mutation failure reaches shared error notification'); h.assertEq(failedSelect.value, '', 'failed dropdown restored');
 const broken = create({ balancers: async () => { throw Error('API unavailable'); } });
 page = await broken.render({ balancers: [b] }, true);
 h.assert(!texts(page).includes('API unavailable') && texts(page).includes('Cannot read server choice from Xray.') && texts(page).includes('Stopped'), 'balancer read failure leaves Home usable');
 console.log('ok - Server choice list, actions, empty/error and read-only states');
 // Spec 15/16: stopped core, per-balancer errors, unsettable tags, stale overrides.
 page = await v.render({ running: false, balancers: [], stale: [] });
 h.assert(!texts(page).includes('Start XrayWRT to see balancers.') && !collect(page).some(n => n.tag === 'select'), 'stopped core: no balancers section');
 h.assertEq(api.errorText({ name: 'CommandError', message: 'Error: Xray is not running [E:not_running]' }), 'Xray is not running', 'stopped core set error mapped');
 page = await v.render({ running: true, balancers: [{ ...b, error: 'api' }, { ...b, tag: 'b', error: 'timeout' }], stale: [] });
 h.assert(texts(page).includes('Cannot read server choice from Xray.') && texts(page).includes('Not checked: the time limit was reached.'), 'per-balancer errors shown');
 page = await v.render({ running: true, balancers: [{ ...b, tag: 'a=b', settable: false }], stale: [] });
 h.assert(!findButton(page, 'Hide server selection'), 'unsettable groups hidden');
 page = await v.render({ running: true, balancers: [{ ...b, targets: ['node-a'], saved: 'node-a', override: 'node-a' }] });
 h.assert(findButton(page, 'Reset') && !collect(page).some(n => n.tag === 'select'), 'active single choice has reset only');
 await findButton(page, 'Reset').listeners.click();
 h.assertEq(JSON.stringify(calls.at(-1)), '["<main>",""]', 'single choice returns to Automatic');
 page = await v.render({ running: true, balancers: [{ ...b, targets: ['node-a'], saved: 'node-b', stale: true }] });
 h.assert(texts(page).includes('Saved choice node-b is not applied.') && !collect(page).some(n => n.tag === 'select'), 'stale single choice removable without selector');
 await findButton(page, 'Reset').listeners.click();
 h.assertEq(JSON.stringify(calls.at(-1)), '["<main>",""]', 'live stale override removable');
 page = await v.render({ running: true, balancers: [b, { ...b, tag: 'ignored', targets: [] }], stale: [{ tag: 'gone', target: 'node-a' }] });
 h.assert(!texts(page).includes('ignored') && texts(page).includes('Group: gone') && texts(page).includes('Saved choice node-a is not applied.'), 'empty group hidden, missing group marked');
 await findButton(page, 'Reset').listeners.click();
 h.assertEq(JSON.stringify(calls.at(-1)), '["gone",""]', 'stale override removable');
 page = await ro.render({ running: true, balancers: [], stale: [{ tag: 'gone', target: 'node-a' }] });
 h.assert(!findButton(page, 'Reset'), 'read-only cannot remove stale overrides');
 console.log('ok - Balancers stopped, error, unsettable and stale states');
});

// Home: state first, then warnings, subscription, server, balancers.
seq(async () => {
 const fs = require('fs'), path = require('path');
 const ov = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/overview.js', { E, poll: { add() {} }, view: { extend: v => v }, uci: {}, api: { ...api, balancers: async () => ({ balancers: [] }) } }).module;
 const st = { ...base, core_installed: true, subscription_configured: true, running: true, warnings: ['w'], has_balancers: true };
 const page = ov.render([st, { profile_title: 'P' }, ['A', 'B']]);
 const all = collect(page);
 const headline = all.find(n => n.tag === 'strong' && n.attrs['aria-live'] === 'polite');
 const order = [ headline,
  all.find(n => n.attrs.class === 'alert-message warning' && texts(n).includes('Notes on the subscription settings')),
  findButton(page, 'Update subscription'),
  all.find(n => n.attrs.id === 'mw-profile'),
  findButton(page, 'Choose server') ].map(n => all.indexOf(n));
 h.assert(order.every((i, k) => i >= 0 && (k === 0 || i > order[k - 1])), 'Home order: state, warnings, subscription, server, balancers: ' + order);
 h.assert(!all.some(n => n.tag === 'a' && texts(n).includes('Updates')) && !texts(page).includes('Core version'), 'no update block on Home');
 h.assert(texts(page).includes('Connection option'), 'profile distinguished from server choice');
 const pinned = ov.render([{ ...st, profile: { pinned: true, selected: 'Auto' } }, {}, ['A', 'B']]);
 const server = collect(pinned).find(n => n.attrs.class === 'cbi-section mw-balancers-section');
 const profile = server.children[0];
 h.assert(profile.attrs.class === 'cbi-value' && texts(profile).join('|') === 'Connection option|Auto' && findButton(server.children[1], 'Choose server'), 'read-only subscription profile row above server choice');
 h.assert(h.readSource('po/ru/xraywrt.po').includes('msgctxt "Subscription traffic"\nmsgid "Used"\nmsgstr "Использовано"') && h.readSource('rootfs/www/luci-static/resources/view/xraywrt/overview.js').includes("_('Used', 'Subscription traffic')"), 'traffic label avoids LuCI storage translation');
 // No user-visible text calls the first page "Overview": the menu says Home.
 const dir = 'rootfs/www/luci-static/resources/';
 for (const f of [...fs.readdirSync(path.join(h.rootDir, dir, 'view/xraywrt')).map(x => dir + 'view/xraywrt/' + x), dir + 'xraywrt/api.js', dir + 'xraywrt/configuration.js'])
  h.assert(!/_\('[^']*\bOverview\b/.test(h.readSource(f)), f + ' calls Home "Overview"');
 h.assert(!/msgid "[^"]*\bOverview\b/.test(h.readSource('po/ru/xraywrt.po')), 'catalog calls Home "Overview"');
 const helpNodes = collect(diag.render([base, {}, {}]));
 const helpAt = label => helpNodes.indexOf(helpNodes.find(n => n.tag === 'button' && texts(n).includes(label)));
 h.assert(helpAt('Check again') >= 0 && helpAt('Check again') < helpAt('Running Xray configuration'), 'Help: the configuration passed to Xray sits below the checklist');
 console.log('ok - Home order and naming');
});

// UX task 9: provider-first controls, missing subscription period, degraded reasons and direct sites.
seq(async () => {
 class Option {
  constructor(name, title, description) { Object.assign(this, { name, title, description, keylist: [], vallist: [] }); }
  value(k, v) { this.keylist.push(k); this.vallist.push(v); }
  depends() {}
  isActive() { return this.active !== false; }
  setActive(sid, active) { this.active = active; }
  triggerValidation(sid) {
   const value = this.formvalue?.(sid) || '';
   // LuCI first checks optional, then custom validation; inactive fields are not revalidated by checkDepends.
   this.error = !value && this.rmempty === false && !this.optional ? 'non-empty value' : this.validate?.(sid, value);
   return this.error === true || this.error == null;
  }
  renderWidget() { return E('input'); }
 }
 class Map {
  constructor(config, title, description) { this.options = {}; this.description = description; }
  section() {
   const option = (Type, name, title, description) => this.options[name] = new Option(name, title, description);
   return { option, taboption: (tab, ...args) => option(...args), tab() {} };
  }
  render() { return Promise.resolve(E('form')); }
 }
 const form = { Map, DummyValue: Option, TextValue: Option, ListValue: Option, Flag: Option, NamedSection: Option };
 const settings = { provider_override: ['disable_quic'] }, writes = [];
 const uci = { get: (p, s, k) => settings[k], set: (p, s, k, v) => { settings[k] = v; writes.push([k, v]); }, unset: (p, s, k) => { delete settings[k]; }, save: async () => writes.push(['save']) };
 const apiUci = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui: { ...ui, changes: { apply: async () => writes.push(['apply']) } }, fs: { exec: async () => ({}) }, uci }).module;
 const bridge = { ...apiUci, busy: async (el, fn) => fn() };
 const traffic = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/traffic.js', {
  E, api: bridge, uci, ui: { ...ui, changes: { apply: async () => writes.push(['apply']) } }, form, rpc: { declare: () => async () => ({}) }, view: { extend: v => v }
 }).module;
 const lists = { rules: 'example.com direct\n', src: '', direct_src: '' };
 for (const source of ['provider', 'auto']) {
  await traffic.render([lists, { mode: 'core', mode_source: source, sniff: 'tls' }, {}]);
  const modeOption = traffic.map.options.mode;
  h.assertEq(modeOption.cfgvalue(), 'provider', 'mode follows the configuration: ' + source);
  h.assertEq(modeOption.description, 'You usually do not need to change this. An unsuitable mode can break access to sites. Xray handles all traffic except the exclusions above.', 'one line explains the current mode');
  modeOption.write('settings', 'fake-ip');
  h.assertEq(settings.mode, 'fake-ip', 'mode choice saved');
  h.assertEq(settings.provider_override.join(','), 'disable_quic,mode', 'mode override preserves other choices');
  await traffic.render([lists, { mode: 'fake-ip', mode_source: 'user', sniff: 'tls' }, {}]);
  h.assertEq(traffic.map.options.mode.cfgvalue(), 'fake-ip', 'own mode shown');
  traffic.map.options.mode.write('settings', 'provider');
  h.assertEq(settings.provider_override.join(','), 'disable_quic', 'first choice removes only the mode override');
  h.assert(!collect(traffic.map.options.mode.renderWidget()).some(n => n.tag === 'button'), 'no extra buttons beside the mode list');
 }
 // Direct sites in core need site recognition; the editor stays editable and says so.
 for (const sniff of ['0', 'fakedns', 'tls', 'fakedns,http', 'quic']) {
  await traffic.render([lists, { mode: 'core', sniff }, {}]);
  const field = traffic.map.options._rules;
  const available = /(?:^|,)(?:http|tls|quic)(?:,|$)/.test(sniff);
  h.assert(field && !field.readonly && !field.disabled, 'Sites and IP addresses stay editable: ' + sniff);
  h.assertEq(field.cfgvalue(), 'example.com direct\n', 'saved rules stay visible');
  h.assertEq(texts(field.renderWidget()).some(t => t.startsWith('Rules like “example.com direct” do not work now')), !available, 'recognition note only without sniffing: ' + sniff);
 }
 await traffic.render([lists, { mode: 'fake-ip', sniff: 'tls', sniff_skipped_targets: ['proxy'] }, {}]);
 const sniffWarning = texts(traffic.map.options._rules.renderWidget()).join(' ');
 h.assert(sniffWarning.includes('proxy') && sniffWarning.includes('saved') && sniffWarning.includes('not applied') && sniffWarning.includes('replace'), 'Sites and IP addresses shows affected target and explains sniffing skip');
 // The Home warnings about skipped site lines, in the same words.
 const tagWarnings = ['Sites [E:rules_direct_tags]', 'Sites [E:rules_proxy_tags]'];
 await traffic.render([lists, { mode: 'fake-ip', sniff: 'tls', site_tag_warnings: tagWarnings }, {}]);
 const tagNotes = collect(traffic.map.options._rules.renderWidget()).filter(n => n.attrs.class === 'alert-message warning').map(n => texts(n).join(''));
 h.assertEq(JSON.stringify(tagNotes), JSON.stringify(tagWarnings.map(api.errorText)), 'Sites and IP addresses shows the skipped site line warnings of Home');
 h.assert(!/xwrt-/.test(tagNotes.join(' ')), 'no internal names');
 // One cause, one notice: direct site lines are already reported as skipped.
 for (const [line, notes] of [[tagWarnings[0], 1], [tagWarnings[1], 2]]) {
  await traffic.render([lists, { mode: 'core', sniff: '0', site_tag_warnings: [line] }, {}]);
  h.assertEq(collect(traffic.map.options._rules.renderWidget()).filter(n => n.attrs.class === 'alert-message warning').length, notes, 'notices for ' + line);
 }
 // Fake-IP needs no site recognition.
 for (const sniff of ['0', 'fakedns']) {
  await traffic.render([lists, { mode: 'fake-ip', sniff }, {}]);
  h.assert(!texts(traffic.map.options._rules.renderWidget()).some(t => t.startsWith('Rules like “example.com direct” do not work now')), 'fake-ip needs no recognition note: ' + sniff);
 }
 await traffic.render([lists, { mode: 'fake-ip', sniff: 'tls' }, {}]);
 const listCalls = [];
 bridge.upload = async (prefix, content) => { listCalls.push(['upload', prefix, content]); return '/tmp/xraywrt-policy-list.direct'; };
 bridge.job = async (...args) => { listCalls.push(args); return {}; };
 bridge.notify = () => {};
 uci.changes = async () => ({});
 const rulesField = traffic.map.options._rules;
 traffic.map.parse = async () => rulesField.write('settings', 'full:direct.example direct\n');
 traffic.map.save = async () => {};
 await traffic.handleSaveApply();
 h.assertEq(JSON.stringify(listCalls), JSON.stringify([['upload', 'xraywrt-policy-list', 'full:direct.example direct\n'], ['apply-lists', '/tmp/xraywrt-policy-list.direct', '-', '-']]), 'Sites and IP addresses use the first upload slot');
 const advanced = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/advanced.js', {
  E, api: bridge, uci, ui: { ...ui, changes: { apply: async () => writes.push(['apply']) } }, widgets: {}, form, view: { extend: v => v }, rpc: { declare: () => async () => ({}) }
 }).module;
 await advanced.render([{ mode: 'core', provider: { disable_quic: '0' }, locked: ['disable_quic'] }]);
 h.assert(!advanced.map.options.disable_quic, 'Advanced hides a locked provider setting');
 h.assert(texts(E('div', {}, advanced.map.description)).includes('Some settings are set by your provider and cannot be changed here.'), 'Advanced explains hidden locked settings');
 await advanced.render([{ mode: 'core', provider: {}, locked: ['discord_voice', 'mode'] }]);
 h.assertEq(typeof advanced.map.description, 'string', 'Advanced has no lock line when its own settings are not locked');
 // The override note is built before form.Map loads UCI: Advanced must load it first.
 const advUci = h.createUci({ settings: { provider_override: ['disable_quic'] } });
 const advApi = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui: { ...ui, changes: { apply: async () => {} } }, fs: { exec: async () => ({}) }, uci: advUci }).module;
 const loadedAdvanced = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/advanced.js', {
  E, api: { ...advApi, busy: async (el, fn) => fn(), read: async () => ({ mode: 'core', provider: { disable_quic: '0' } }) }, uci: advUci, ui, widgets: {}, form, view: { extend: v => v }, rpc: { declare: () => async () => ({}) }
 }).module;
 await loadedAdvanced.render(await loadedAdvanced.load());
 const overridden = loadedAdvanced.map.options.disable_quic;
 h.assert(overridden.description.includes('Your override.'), 'Advanced marks overridden fields');
 await findButton(overridden.renderWidget('settings'), 'Use subscription setting').click();
 h.assert(!advUci.get('xraywrt', 'settings', 'provider_override'), 'Advanced reset removes the last override');
 bridge.readOnly = () => false;
 h.assert(h.readSource('rootfs/www/luci-static/resources/view/xraywrt/traffic.js').includes('api.LIST_TITLES'), 'one list title table');
 h.assert(!h.readSource('rootfs/www/luci-static/resources/view/xraywrt/advanced.js').includes('geodataCronValid'), 'no client cron parser');
 const configuration = origEvaluate('rootfs/www/luci-static/resources/xraywrt/configuration.js', { E, ui, api: bridge, Blob }).module;
 const changed = overview.render([{ ...base, overrides: 2 }, {}, []]);
 h.assert(texts(changed).includes('You changed settings that come from the subscription: 2. View'), 'Home override count');
 h.assert(collect(changed).some(n => n.tag === 'a' && n.attrs.href?.endsWith('/advanced')), 'override link to Advanced');
 h.assert(!texts(overview.render([{ ...base, overrides: 0 }, {}, []])).some(t => t.startsWith('You changed settings')), 'no zero override notice');
 for (const [reason, message] of [['dns', 'VPN is not responding: site addresses cannot be resolved (DNS)'], ['observatory', 'The VPN server is not responding'], [undefined, 'VPN is not responding: site addresses cannot be resolved (DNS)']]) {
  const p = overview.render([{ ...base, state: 'degraded', running: true, nft_active: true, policy_active: true, degraded_reason: reason }, {}, []]);
  h.assert(texts(p).includes(message), 'degraded reason: ' + reason);
  h.assert(texts(p).includes('Some sites may not open. Update the subscription or choose another server. If that does not help, press Stop: the internet will work without the VPN.'), 'degraded direct path explained');
 }
 const observatoryHelp = texts(diag.render([{ ...base, state: 'degraded', degraded_reason: 'observatory', dns_ok: true }, {}, {}]));
 h.assert(observatoryHelp.includes('The VPN server is not responding'), 'Help reports observatory degradation');
 h.assert(observatoryHelp.includes('Some sites may not open. Update the subscription or choose another server. If that does not help, press Stop: the internet will work without the VPN.'), 'Help explains observatory recovery');
 h.assert(!observatoryHelp.includes('Xray DNS does not answer. VPN traffic may be unavailable.'), 'Help does not blame healthy DNS');
 h.assert(texts(diag.render([base, {}, {}])).includes('The configuration has no server check, so XrayWRT notices a failed server only when DNS stops answering.'), 'Help explains DNS-only detection');
 {
  const helpNodes = collect(diag.render([base, {}, {}]));
  const hintAt = helpNodes.findIndex(n => n.attrs.class === 'cbi-value-description' && texts(n).includes('The configuration has no server check, so XrayWRT notices a failed server only when DNS stops answering.'));
  h.assert(hintAt > helpNodes.findIndex(n => n.attrs.class === 'mw-check'), 'DNS-only hint sits below the checklist');
 }
 h.assert(!texts(diag.render([{ ...base, observatory_signal: true }, {}, {}])).includes('The configuration has no server check, so XrayWRT notices a failed server only when DNS stops answering.'), 'Help hides DNS-only warning with a live observatory signal');
 console.log('ok - provider-first mode, auto-update, direct sites, degraded reasons and DRY');
});

// Several saved subscriptions: the table, its buttons and the add form.
seq(async () => {
 const calls = []; let question = '';
 const apiReal = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui }).module;
 const bridge = { ...apiReal, readOnly: () => false, busy: async (el, fn) => fn(), confirm: async (...a) => { question = a[1]; calls.push(['confirm', a[0]]); return true; },
  job: async (...args) => { calls.push(args); return { action: args[0] === 'add-subscription' ? 'added' : 'switched' }; },
  connect: async link => calls.push(['connect', link]),
  reloadResult: (res, note) => calls.push(['notice', note]) };
 const configuration = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/configuration.js', { E, ui, api: bridge, Blob }).module;
 const sub = { url: 'https://p.example/a', auto_update: true, header_interval: 12, active: 'sa', subscriptions: [
  { id: 'sa', name: 'Alpha', active: true, updated: 1700000000, meta: { upload: 1, download: 2, total: 100, expire: 0 } },
  { id: 'sb', name: 'Beta', active: false, updated: null, meta: {} } ] };
 const page = configuration.render(sub, 'subscription');
 const table = collect(page).find(n => n.tag === 'table' && /cbi-section-table/.test(n.attrs.class));
 h.assert(table, 'standard LuCI section table');
 h.assertEq(texts(collect(table).find(n => n.attrs.class === 'tr table-titles')).join('|'), 'Name|Status|Data used|Subscription expiry|Updated|Actions', 'table columns');
 const rows = collect(table).filter(n => n.tag === 'tr' && n.attrs.class === 'tr');
 h.assertEq(rows.length, 2, 'one row per subscription');
 h.assert(rows[0].children.every(c => c.attrs['data-title']), 'mobile subscription labels');
 h.assert(texts(rows[0]).includes('Alpha') && texts(rows[0]).includes('In use') && texts(rows[0]).includes('No expiry'), 'active row: name, marker, expiry');
 h.assert(!findButton(rows[0], 'Use') && !findButton(rows[0], 'Delete'), 'active row has no Use, and no Delete while others exist');
 h.assert(texts(rows[1]).includes('Beta') && !texts(rows[1]).includes('In use') && texts(rows[1]).filter(t => t === '—').length === 3, 'inactive row without data shows dashes');
 h.assert(findButton(rows[1], 'Use') && findButton(rows[1], 'Delete'), 'inactive row has Use and Delete');
 h.assert(!collect(page).some(n => n.attrs.id === 'mw-url') && !findButton(page, 'Connect') && findButton(page, 'Update the subscription in use'), 'the update button, no link field');
 await findButton(rows[1], 'Use').click();
 h.assertEq(JSON.stringify(calls.splice(0)), JSON.stringify([['use-subscription', 'sb'], ['notice', 'Subscription "Beta" is now in use.']]), 'Use starts the switch job');
 await findButton(rows[1], 'Delete').click();
 h.assertEq(JSON.stringify(calls.splice(0)), JSON.stringify([['confirm', 'Delete the subscription?'], ['delete-subscription', 'sb'], ['notice', 'Subscription deleted.']]), 'Delete asks first');
 h.assertEq(question, '"Beta" is removed from the router with its saved configuration and rule databases.', 'another subscription: the short question');
 // The job started after the page was drawn, so the buttons are not locked: busy() tells why.
 const { busy } = bridge; let blocked = 0;
 bridge.jobRunning = true; bridge.busy = async () => { blocked++; };
 for (const label of ['Use', 'Delete']) await findButton(rows[1], label).click();
 await findButton(page, 'Update the subscription in use').click(); await findButton(page, 'Add').click();
 bridge.jobRunning = false; bridge.busy = busy;
 h.assertEq(blocked + ' ' + calls.length, '4 0', 'a blocked click reaches busy() and asks nothing');
 const switchHint = 'To delete the subscription in use, switch to another one first.';
 h.assert(texts(page).includes(switchHint), 'why the active row has no Delete');
 const order = collect(page), at = label => order.indexOf(findButton(page, label));
 h.assert(order.indexOf(table) < at('Update the subscription in use') && at('Update the subscription in use') < at('Add'), 'update button right under the table');
 const input = collect(page).find(n => n.attrs.id === 'mw-add-url');
 const add = findButton(page, 'Add');
 let message = '';
 input.value = '';
 try { await add.click(); } catch (e) { message = e.message; }
 h.assertEq(message, 'Enter the subscription link.', 'empty link refused');
 h.assertEq(calls.length, 0, 'empty link starts no job');
 input.value = ' https://p.example/c ';
 await add.click();
 h.assertEq(JSON.stringify(calls.splice(0)), JSON.stringify([['add-subscription', 'https://p.example/c'], ['notice', 'Subscription added. Press "Use" to switch to it.']]), 'Add sends the trimmed link');
 const only = collect(configuration.render({ ...sub, subscriptions: [sub.subscriptions[0]] }, 'subscription')).filter(n => n.tag === 'tr' && n.attrs.class === 'tr');
 h.assert(findButton(only[0], 'Delete') && !findButton(only[0], 'Use'), 'the last subscription can be deleted');
 await findButton(only[0], 'Delete').click(); calls.length = 0;
 h.assertEq(question, '“Alpha” is the only subscription. After you delete it, the VPN stops working and all traffic goes direct. The subscription settings, its configuration and rule databases are deleted too. To get the VPN back you will need a subscription link.', 'the last subscription: what is lost');
 h.assert(!texts(configuration.render({ ...sub, subscriptions: [sub.subscriptions[0]] }, 'subscription')).includes(switchHint), 'no switch hint for a single subscription');
 bridge.readOnly = () => true;
 const readOnly = configuration.render(sub, 'subscription');
 h.assert(!findButton(readOnly, 'Use') && !findButton(readOnly, 'Delete') && !findButton(readOnly, 'Add'), 'read-only role sees no buttons');
 h.assert(collect(readOnly).some(n => n.tag === 'table'), 'read-only role still sees the table');
 bridge.readOnly = () => false;
 const first = configuration.render({ url: '', subscriptions: [] }, 'subscription');
 const connect = findButton(first, 'Connect');
 h.assert(connect && !collect(first).some(n => n.tag === 'table'), 'no subscription: the Connect form');
 collect(first).find(n => n.attrs.id === 'mw-url').value = ' https://p.example/first ';
 await connect.click();
 h.assertEq(JSON.stringify(calls), JSON.stringify([['connect', 'https://p.example/first']]), 'Subscription uses the shared Connect action');
 console.log('ok - subscription table, Use, Delete, Add and read-only');
});
// Advanced: the beta switch and boot start through a whole save, on LuCI's form and UCI rules.
{
 const BOOT_SAVED = 'The “Start on boot” setting is saved.';
 // router: committed UCI, which the updater changes behind the page. As in uci.js, unset records
 // a deletion only for an option the page has loaded, and save re-reads the changed config.
 const advancedPage = async (settings = {}, { boot = false, readOnly = false } = {}) => {
  const router = { ...settings }, log = [], notices = [], dirty = new Set(), fail = {};
  let values = null, changes = {}, deletes = new Set(), listeners = [];
  const uci = {
   unload() { values = null; changes = {}; deletes = new Set(); },
   load: async () => { if (fail.load) throw Error(fail.load); values ??= { ...router }; },
   get: (c, s, key) => key == null ? values : deletes.has(key) ? null : changes[key] ?? values?.[key] ?? null,
   set: (c, s, key, value) => { if (!values) return; if (value == null) return uci.unset(c, s, key); deletes.delete(key); changes[key] = value; },
   unset: (c, s, key) => { delete changes[key]; if (values && key in values) deletes.add(key); },
   save: async () => {
    if (fail.save) throw Error(fail.save);
    for (const key of deletes) { delete router[key]; dirty.add(key); }
    for (const key in changes) if (router[key] !== changes[key]) { router[key] = changes[key]; dirty.add(key); }
    uci.unload(); await uci.load();
   }
  };
  class Option {
   constructor(name, title, description) { Object.assign(this, { name, title, description, rmempty: true, keylist: [], vallist: [] }); }
   value(key, label) { this.keylist.push(key); this.vallist.push(label); }
   load() { return uci.get('xraywrt', 'settings', this.name); }
   cfgvalue() { return this.loaded; }
   write(sid, value) { uci.set('xraywrt', sid, this.name, value); }
   remove(sid) { uci.unset('xraywrt', sid, this.name); }
   // Without the loaded section LuCI draws no field, and a save then removes the option.
   show() { this.active = !!uci.get('xraywrt', 'settings'); this.loaded = this.load(); this.shown = this.cfgvalue('settings') ?? this.default; }
   parse() { return !this.active ? this.remove('settings') : this.shown == null || this.shown === this.cfgvalue('settings') ? null : this.write('settings', this.shown); }
  }
  // Flag: write or remove on every save, changed or not.
  class Flag extends Option {
   constructor(...args) { super(...args); this.enabled = '1'; this.default = '0'; }
   parse() {
    if (!this.active) return this.remove('settings');
    const value = this.shown === this.enabled ? this.enabled : '0';
    return value === this.default && this.rmempty ? this.remove('settings') : this.write('settings', value);
   }
  }
  class Map {
   constructor() { this.options = {}; }
   section() { return { option: (Type, ...args) => this.options[args[0]] = new Type(...args) }; }
   render() { for (const o of Object.values(this.options)) o.show(); return Promise.resolve(E('form')); }
   // Not silent: a failed save is shown in a "Save error" window and rejected.
   async save() {
    try { await Promise.all(Object.values(this.options).map(o => o.parse())); await uci.save(); }
    catch (e) { notices.push('error:' + e.message); throw e; }
    await this.render();
   }
  }
  const apply = async checked => { log.push('apply:' + checked + ':' + [...dirty].sort()); await applied(); };
  // The default handlers of luci.js: a rejected save is not applied.
  const View = {
   handleSave() { return this.map.save(); },
   handleSaveApply(ev, mode) { return this.handleSave(ev).then(() => apply(mode == '0')); }
  };
  // LuCI tells the page only about changes that were really applied.
  const applied = async () => { if (!dirty.size) return; dirty.clear(); const called = listeners; listeners = called.filter(l => !l.once); for (const l of called) await l.fn(); };
  // providerScalar lives in api.js and reads uci itself.
  const pageApi = h.evaluateLuCIModule('rootfs/www/luci-static/resources/xraywrt/api.js', { E, ui, fs: { exec: async () => ({}) }, uci }).module;
  const page = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/advanced.js', {
   E, uci, form: { Map, Flag, ListValue: Option, DummyValue: Option, NamedSection: Option }, widgets: { DeviceSelect: Option },
   rpc: { declare: () => async () => ({ xraywrt: { enabled: boot } }) }, view: { extend: v => ({ ...View, ...v }) },
   document: { addEventListener: (name, fn, options) => listeners.push({ fn, once: options?.once }) },
   api: { ...pageApi, readOnly: () => readOnly, read: async () => ({ mode: 'core' }), jobNotice: () => E('div'), notify: (m, level) => notices.push((level || 'info') + ':' + m),
    job: async op => { log.push('job:' + op); throw Error('busy'); },
    service: async action => { if (fail.service) throw Error(fail.service); log.push('service:' + action); } }
  }).module;
  const node = await page.render(await page.load());
  return { page, node, router, log, notices, fail, applied, reset: () => page.map.render(), opts: page.map?.options, beta: () => [router.update_channel, router.beta_since].map(v => v ?? '-').join(),
   turn: on => { page.map.options.update_channel.shown = on ? 'beta' : '0'; }, apply: () => page.handleSaveApply(null, '0').catch(() => {}) };
 };
 const advancedTest = (name, fn) => seq(async () => {
  try { await fn(); console.log('ok - advanced save: ' + name); }
  catch (e) { console.error('not ok - advanced save: ' + name, e); process.exitCode = 1; }
 });

 advancedTest('beta off, on', async () => {
  const t = await advancedPage();
  h.assertEq(t.opts.update_channel.title, 'Get beta versions', 'switch title');
  h.assertEq(t.opts.update_channel.shown, '0', 'off by default');
  t.turn(true); await t.apply();
  h.assertEq(t.beta(), 'beta,-', 'beta is on');
  h.assertEq(t.log.join(' '), 'apply:true:dns_hijack,update_channel', 'turning on starts no check');
 });
 advancedTest('beta on, off', async () => {
  const t = await advancedPage({ update_channel: 'beta', beta_since: '50' });
  h.assertEq(t.opts.update_channel.shown, 'beta', 'shown as on');
  t.turn(false); await t.apply();
  h.assertEq(t.beta(), '-,-', 'both options removed');
  h.assertEq(t.log.join(), 'apply:true:beta_since,dns_hijack,update_channel', 'applied');
 });
 advancedTest('beta on stays on with other changes', async () => {
  const t = await advancedPage({ update_channel: 'beta', beta_since: '50' });
  t.opts.core_log_level.shown = 'debug'; await t.apply();
  h.assertEq(t.beta(), 'beta,50', 'the term goes on');
 });
 advancedTest('start on boot alone', async () => {
  const saved = { dns_hijack: '1' };
  let t = await advancedPage(saved); t.opts._boot.shown = '1'; await t.apply();
  h.assertEq(t.log.join(), 'service:enable,apply:true:', 'saved without a UCI change');
  h.assertEq(t.notices.join(), 'info:' + BOOT_SAVED, 'the page says it is saved');
  t = await advancedPage(saved); t.opts._boot.shown = '1'; await t.page.handleSave();
  h.assertEq(t.notices.join(), 'info:' + BOOT_SAVED, 'plain Save says it too');
  t = await advancedPage(saved); t.opts._boot.shown = '1'; t.opts.core_log_level.shown = 'debug'; await t.apply();
  h.assertEq(t.log.join(), 'service:enable,apply:true:core_log_level,provider_override', 'other changes are still applied');
 });
 advancedTest('failures are shown', async () => {
  for (const step of ['service', 'save']) {
   const t = await advancedPage(); t.opts._boot.shown = '1'; t.fail[step] = step + ' failed'; await t.apply();
   h.assertEq(t.notices.filter(n => n.startsWith('error:')).join(), 'error:' + step + ' failed', step);
   h.assert(!t.log.some(l => l.startsWith('apply')), step + ': nothing is applied');
   h.assertEq(t.notices.includes('info:' + BOOT_SAVED), step !== 'service', step + ': saved is said only when it is true');
   delete t.fail[step]; t.turn(true); await t.apply(); h.assertEq(t.beta(), 'beta,-', step + ': the next save works');
  }
 });
 advancedTest('failed read, Reset, Save removes nothing', async () => {
  const saved = { source_network_interfaces: 'br-lan', update_channel: 'beta', beta_since: '50', dns_hijack: '0', disable_quic: '0', core_log_level: 'debug', provider_override: ['core_log_level'] };
  const t = await advancedPage(saved);
  t.fail.load = 'no answer'; await t.apply(); await t.reset();
  h.assertEq(t.notices.join(), 'error:no answer', 'the failure is shown');
  delete t.fail.load; await t.apply();
  h.assertEq(JSON.stringify(t.router), JSON.stringify(saved), 'all settings are kept');
 });
 advancedTest('an old page keeps a choice made elsewhere', async () => {
  for (const change of [t => { t.opts._boot.shown = '1'; }, t => t.turn(true)]) {
   const t = await advancedPage({ dns_hijack: '1' });
   Object.assign(t.router, { core_log_level: 'debug', provider_override: ['core_log_level'], source_network_interfaces: 'br-guest' });
   change(t); await t.apply();
   h.assertEq([t.router.core_log_level, t.router.provider_override, t.router.source_network_interfaces].join(), 'debug,core_log_level,br-guest', 'the newer choice stays');
  }
 });
 advancedTest('read-only access gets no switch', async () => {
  const t = await advancedPage({ update_channel: 'beta' }, { readOnly: true });
  h.assert(!t.opts && texts(t.node).includes(api.ACCESS_DENIED), 'the notice instead of the settings');
 });
}
seq(() => { finished = true; });
