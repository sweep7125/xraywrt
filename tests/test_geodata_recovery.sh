#!/usr/bin/env bash
# Leftovers of an interrupted publication and the locked build of a respawned supervisor.
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(TMPDIR=/root make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh xray-config.sh subscription.sh service.sh
migrate() { :; }
setup_runtime_paths "$tmpdir"
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
RUNTIME_CONFIG="$tmpdir/runtime.json"
printf '{}' >"$RUNTIME_CONFIG"
printf old >"$XRAY_SHARE_DIR/a.dat"
# A start after a power loss: the copies go before the prune and the config test.
printf copy >"$XRAY_SHARE_DIR/a.dat.new"
printf copy >"$XRAY_SHARE_DIR/a.dat.old"
(
 settings_load() { :; }
 xray_config_prepare() { :; }
 xray_config_generate() {
  assert_eq '' "$(find "$XRAY_SHARE_DIR" -name '*.old' -o -name '*.new')" 'the start removes the copies first'
  touch "$tmpdir/recovered"
  return 1
 }
 assert_false 'test stops at the build' runtime_config_build "$tmpdir/candidate.json"
)
assert_true 'the build was reached' test -f "$tmpdir/recovered"
assert_eq old "$(cat "$XRAY_SHARE_DIR/a.dat")" 'the active file stays'
pass 'a start removes the copies of an interrupted publication'

(
 rm -f "$tmpdir/runtime.json"
 settings_load() { :; }
 settings_ensure_generated() { :; }
 runtime_dirs_init() { :; }
 cron_update() { :; }
 runtime_config_build() { assert_eq 1 "$LOCK_HELD" 'missing-runtime respawn build is locked'; touch "$tmpdir/build-locked"; return 1; }
 stop=0
 assert_false 'failed build' service_prepare_run
 assert_true 'missing runtime build reached under lock' test -f "$tmpdir/build-locked"
)
pass 'procd missing-runtime build owns runtime lock'
