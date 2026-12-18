#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
node - "$ROOT_DIR" <<'NODE'
const fs = require('fs'), path = require('path'), assert = require('assert');
const root = process.argv[2];
const dir = path.join(root, 'rootfs/www/luci-static/resources');
const files = [...fs.readdirSync(path.join(dir, 'xraywrt')).filter(f => f.endsWith('.js')).map(f => path.join(dir, 'xraywrt', f)), ...fs.readdirSync(path.join(dir, 'view/xraywrt')).map(f => path.join(dir, 'view/xraywrt', f))];
const strings = new Set();
const key = (id, context = '') => JSON.stringify([context, id]);
const literal = "'(?:[^'\\\\]|\\\\.)*'";
const decode = s => Function('return ' + s)();
for (const file of files) {
 const source = fs.readFileSync(file, 'utf8');
 for (const m of source.matchAll(new RegExp('(?<![\\w])_\\(\\s*(' + literal + ')(?:,\\s*(' + literal + '))?', 'g')))
  strings.add(key(decode(m[1]), m[2] && decode(m[2])));
 for (const m of source.matchAll(new RegExp('N_\\([^,]+,\\s*(' + literal + '),\\s*(' + literal + ')', 'g'))) { strings.add(key(decode(m[1]))); strings.add(key(decode(m[2]))); }
}
const po = fs.readFileSync(path.join(root, 'po/ru/xraywrt.po'), 'utf8');
const catalog = new Set();
for (const block of po.split('\n\n')) {
 const context = block.match(/^msgctxt (".*")$/m);
 for (const m of block.matchAll(/^msgid(?:_plural)? (".*"(?:\n".*")*)/gm)) {
  const value = m[1].split('\n').map(s => JSON.parse(s)).join('');
  if (!value) continue;
  const entry = key(value, context ? JSON.parse(context[1]) : '');
  assert(!catalog.has(entry), 'duplicate translation: ' + entry);
  catalog.add(entry);
 }
}
// Menu titles are translated from the same catalog.
const menu = JSON.parse(fs.readFileSync(path.join(root, 'rootfs/usr/share/luci/menu.d/luci-app-xraywrt.json'), 'utf8'));
for (const entry of Object.values(menu)) if (entry.title && entry.title !== 'XrayWRT') strings.add(key(entry.title));
const missing = [...strings].filter(s => !catalog.has(s));
const obsolete = [...catalog].filter(s => !strings.has(s));
assert.deepStrictEqual(missing, [], 'missing translations');
assert.deepStrictEqual(obsolete, [], 'obsolete translations');
assert(po.includes('Plural-Forms: nplurals=3;'), 'Russian plural header');
const msgstrs = [...po.matchAll(/msgstr(?:\[\d+\])?\s+(".*"(?:\s*\n".*")*)/g)].map(m => m[1]);
msgstrs.push(JSON.stringify(fs.readFileSync(path.join(root, 'README.ru.md'), 'utf8')));
for (const str of msgstrs) {
 const text = JSON.parse('[' + str.replace(/\n/g, ',') + ']').join('');
 assert(!/(?:GiB|MiB|KiB|ГиБ|МиБ|КиБ)/.test(text), 'forbidden GiB/MiB/KiB in Russian translation: ' + text);
}

// Copy edits must preserve formatting arguments in both languages.
for (const block of po.split('\n\n')) {
 const id = block.match(/^msgid (".*")$/m);
 if (!id || !JSON.parse(id[1])) continue;
 const placeholders = value => (value.match(/%(?:\d+\$)?[sd]/g) || []).sort();
 for (const translated of block.matchAll(/^msgstr(?:\[\d+\])? (".*")$/gm)) {
  // An empty msgstr shows English to Russian users without any warning.
  assert(JSON.parse(translated[1]), 'empty Russian translation: ' + id[1]);
  assert.deepStrictEqual(placeholders(JSON.parse(translated[1])), placeholders(JSON.parse(id[1])), 'format arguments: ' + id[1]);
 }
}
console.log('ok - exact JS translation catalog including plurals');
NODE
