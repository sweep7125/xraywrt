#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
node - "$ROOT_DIR" <<'NODE'
const fs = require('fs'), path = require('path'), assert = require('assert');
const root = process.argv[2];
const api = fs.readFileSync(path.join(root, 'rootfs/www/luci-static/resources/xraywrt/api.js'), 'utf8');
const css = api.match(/const CSS = `([\s\S]*?)`;/)[1].replace(/\.mw-sr\s*\{[^}]*\}/g, '');
const hintFont = '.cbi-value-field .cbi-value-description :not(code, pre, textarea, kbd) { font-family: inherit; }';
assert(css.includes(hintFont), 'field hints inherit the theme description font except for monospace elements');
// Theme links are blue on the theme's red error box: there they take the box's own text colour.
const errorLink = '.alert-message.error a { color: inherit; text-decoration: underline; }';
assert(css.includes(errorLink), 'links in an error box are readable');
assert(!/(?:font(?:-[\w-]+)?|opacity|color|background(?:-[\w-]+)?|border(?:-[\w-]+)?|outline(?:-[\w-]+)?)\s*:/.test(css.replace(hintFont, '').replace(errorLink, '')), 'XrayWRT CSS must leave visual styles to the theme');
console.log('ok - layout-only XrayWRT CSS');
NODE
