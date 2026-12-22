'use strict';

const fs = require('fs');
const path = require('path');
const vm = require('vm');

const rootDir = path.resolve(__dirname, '..');

function sourcePath(relativePath) {
	return path.join(rootDir, relativePath);
}

function readSource(relativePath) {
	return fs.readFileSync(sourcePath(relativePath), 'utf8');
}

function createContext(globals = {}) {
	const context = Object.assign({
		console,
		Date,
		Math,
		Promise,
		URL,
		URLSearchParams,
		clearTimeout,
		setTimeout,
		baseclass: { extend: value => value },
		_: value => value,
		N_: (n, singular, plural) => n === 1 ? singular : plural,
		uci: {},
		L: { url: path => "/cgi-bin/luci/" + path },
		document: { documentElement: { lang: "en" }, addEventListener() {} },
		window: { addEventListener() {}, removeEventListener() {} }
	}, globals);

	vm.createContext(context);
	vm.runInContext(`
if (!String.prototype.format) {
	String.prototype.format = function() {
		let i = 0;
		const args = arguments;
		return this.replace(/%[ds]/g, () => String(args[i++]));
	};
}
`, context);

	return context;
}

function evaluateLuCIModule(relativePath, globals = {}, source = readSource(relativePath)) {
	const context = createContext(globals);
	const names = Object.keys(context);
	const wrapper = `(function(${names.join(',')}) {\n${source}\n})`;
	const fn = vm.runInContext(wrapper, context, { filename: sourcePath(relativePath) });
	const module = fn(...names.map(name => context[name]));

	return { context, module, source };
}

function extractBetween(source, start, end, label = start) {
	const startIndex = source.indexOf(start);
	if (startIndex === -1)
		throw new Error(`${label} not found`);

	const endIndex = source.indexOf(end, startIndex);
	if (endIndex === -1)
		throw new Error(`${label} end not found`);

	return source.slice(startIndex, endIndex).trim();
}

// LuCI's uci.js: get/set/unset do nothing on a config that was not loaded, and set writes only into an existing section.
function createUci(sections = { settings: {} }) {
	const values = {};
	const calls = [];
	const uci = {
		calls,
		load: async (conf) => {
			calls.push(['load', conf]);
			values[conf] ??= JSON.parse(JSON.stringify(sections));
		},
		get: (conf, sid, opt) => values[conf]?.[sid]?.[opt] ?? null,
		set: (conf, sid, opt, val) => {
			const section = values[conf]?.[sid];
			if (!section)
				return;
			const remove = val == null || val === '';
			calls.push(remove ? ['unset', conf, sid, opt] : ['set', conf, sid, opt, val]);
			if (remove)
				delete section[opt];
			else
				section[opt] = val;
		},
		unset: (conf, sid, opt) => uci.set(conf, sid, opt, null),
		save: async () => { calls.push(['save']); },
		changes: async () => ({})
	};
	return uci;
}

function assert(condition, message) {
	if (!condition) {
		throw new Error(message);
	}
}

function assertEq(actual, expected, message) {
	if (actual !== expected)
		assert(false, `${message}: expected '${expected}', got '${actual}'`);
}

module.exports = {
	assert,
	assertEq,
	createContext,
	createUci,
	evaluateLuCIModule,
	extractBetween,
	readSource,
	rootDir,
	sourcePath
};
