#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh fetch.sh pkg.sh core.sh
setup_runtime_paths "$tmpdir"
CORE_TMP_DIR="$PKG_TMP_DIR/core-update"
CORE_JSON_FILE="$tmpdir/core.json"
XRAY_BIN="$tmpdir/xray"
for channel in core Jolymmiles/Xray-core XTLS/Xray-core arbitrary/repo; do
 assert_false "removed --channel $channel rejected at CLI/job boundary" core_args_valid --channel "$channel"
done
pass 'removed core channel flag rejected'
json="$(xraywrt-json build status --arg core '')"
assert_eq false "$(jq 'has("core_channel")' <<<"$json")" 'status does not expose selectable core channels'
pass 'production JSON schemas have no channel selectors'
