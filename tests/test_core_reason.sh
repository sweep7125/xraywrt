#!/usr/bin/env bash
# A rejected config keeps the core's reason, not its deprecation warnings (spec: job and stored errors).

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
load_modules constants.sh helpers.sh validate.sh xray-config.sh
setup_runtime_paths "$tmpdir"
XRAY_BIN="$tmpdir/core"
printf '#!/bin/sh\ncat "%s/out"\nexit 23\n' "$tmpdir" >"$XRAY_BIN"
chmod +x "$XRAY_BIN"

banner='ferrum 0.30.0 (Xray 26.11.10-1249 compatible) (rust linux/aarch64)
A unified platform for anti-censorship.
2026/12/20 22:04:55.106249 [Info] infra/conf/serial: Reading config: &{Name:/tmp/xraywrt/runtime.candidate.json Format:json}'
warning='2026/12/20 22:04:55.112493 [Warning] common/errors: This feature "vnext" in VLESS is deprecated, will be removed soon and being migrated to "address" and "port" in its "settings". Please update your config(s) according to release note and documentation before removal.'
reason='Failed to start: config error: failed to build DNS configuration > illegal domain rule: geosite:category-ai-!cn'

run_core() {
	CONFIG_TEST_OUTPUT=""
	xray_config_test_run "$tmpdir/c.json" "$XRAY_BIN" "$tmpdir" 2>"$tmpdir/err" || :
}
many() { for _ in $(seq "$1"); do printf '%s\n' "$warning"; done; }

{ printf '%s\n' "$banner"; many 5; printf '%s\n%s\n' "$reason" 'Xray rejected the configuration [E:config_rejected]'; } >"$tmpdir/out"
run_core
assert_eq "$reason
Xray rejected the configuration [E:config_rejected]" "$CONFIG_TEST_OUTPUT" 'sample reduced to the reason and the coded line'
assert_eq "$CONFIG_TEST_OUTPUT" "$(cat "$tmpdir/err")" 'job error carries the same text'

# 20 warnings are 5 KB: the stored error used to end inside them.
{ printf '%s\n' "$banner"; many 20; printf '%s\n' "$reason"; } >"$tmpdir/out"
run_core
config_check_record err
grep -qF 'illegal domain rule' "$tmpdir/err" || fail "job error lost the reason: $(cat "$tmpdir/err")"
grep -qF 'illegal domain rule' "$CONFIG_ERR_FILE" || fail "stored error lost the reason: $(cat "$CONFIG_ERR_FILE")"
assert_false 'no warning is stored' grep -q Warning "$CONFIG_ERR_FILE"

# Nothing but warnings: do not turn a failure into an empty error.
{ printf '%s\n' "$banner"; many 2; } >"$tmpdir/out"
run_core
assert_eq "$(cat "$tmpdir/out")" "$CONFIG_TEST_OUTPUT" 'warnings-only failure keeps its output'
pass 'core failure keeps its reason'
