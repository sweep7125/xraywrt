#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
load_modules constants.sh helpers.sh validate.sh geodata.sh nft.sh subscription.sh xray-api.sh service.sh
setup_runtime_paths "$tmpdir"
core_package_installed() { :; }
watchdog_observatory_ok() { :; }
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
SERVICE_PID_FILE="$PKG_STATE_DIR/pid"
RUNTIME_CONFIG="$PKG_TMP_DIR/config.json"
XRAY_BIN="$tmpdir/core"
printf '#!/bin/sh\nexec sleep 30\n' >"$XRAY_BIN"
chmod +x "$XRAY_BIN"
cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$RUNTIME_CONFIG"
settings_load() { :; }
balancer_overrides_apply() { echo reapplied >>"$tmpdir/overrides.calls"; }
policy_cleanup() { :; }
stop_child() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }
(
 WATCHDOG_INTERVAL=0.01
 WATCHDOG_FAILS=1
 wait_for_ready() { :; }
 policy_reapply() { :; }
 policy_cleanup() { fail 'hung core must keep policy'; }
 dns_probe() { return 1; }
 # The real xray_api against a frozen core: the API client times out.
 printf '#!/bin/sh\n[ "$1" != api ] || { echo "$*" >>"%s"; exit 1; }\nexec sleep 30\n' "$tmpdir/api.calls" >"$XRAY_BIN"
 assert_false 'hung core returns failure for procd' run_service
 assert_file_contains "$LAST_ERROR_FILE" '[E:core_hung]' 'hung API reported'
 assert_file_contains "$tmpdir/api.calls" "api statsquery --server=unix:$XRAY_API_SOCKET --timeout=$XRAY_API_TIMEOUT" 'hung check asks the core API'
 printf '#!/bin/sh\nexec sleep 30\n' >"$XRAY_BIN"
)
pass 'unresponsive DNS and API trigger restart'
for scenario in readiness policy; do
 (
  wait_for_ready() { [ "$scenario" != readiness ]; }
  policy_cleanup() { echo cleanup >>"$tmpdir/events"; }
  policy_reapply() { echo apply >>"$tmpdir/events"; err 'nft transaction rejected'; return 1; }
  rc=0
  run_service 2>"$tmpdir/stderr" || rc=$?
  assert_eq 1 "$rc" "$scenario failure is reported"
  if [ "$scenario" = readiness ]; then
   assert_eq apply "$(cat "$tmpdir/events")" 'attempt interception even if Xray is not ready'
   expected='core did not become ready'
  else
   expected='Failed to apply routing rules: nft transaction rejected [E:routing_apply|nft transaction rejected]'
   assert_file_not_contains "$tmpdir/stderr" 'core did not become ready' 'policy error is not a readiness error'
  fi
  assert_eq "$expected" "$(cat "$LAST_ERROR_FILE")" "$scenario failure has its own error"
  assert_file_contains "$tmpdir/stderr" "Error: $expected" "$scenario error passed to stderr"
  assert_false 'startup error temporary file removed' test -e "$LAST_ERROR_FILE.err.$$"
 )
 pass "startup error: $scenario"
done

(
 PREPARE_RETRY_WAIT=3
 rm -f "$RUNTIME_CONFIG"
 settings_ensure_generated() { :; }
 runtime_dirs_init() { echo dirs >>"$tmpdir/prepare.calls"; }
 cron_update() { echo cron >>"$tmpdir/prepare.calls"; }
 runtime_config_build() { echo build >>"$tmpdir/backoff"; return 1; }
 core_spawn() { fail 'no core without a runtime config'; }
 sleep() {
  lock_busy && fail 'backoff must not hold the runtime lock'
  echo sleep >>"$tmpdir/backoff"
 }
 assert_false 'unbuildable config fails for procd' run_service 2>/dev/null
 assert_eq $'build\nsleep\nsleep\nsleep' "$(cat "$tmpdir/backoff")" 'unbuildable config backs off before the respawn'
 # A boot start leaves the whole prepare to the supervisor.
 assert_eq $'dirs\ncron' "$(cat "$tmpdir/prepare.calls")" 'supervisor prepares runtime dirs and cron'
 : >"$tmpdir/backoff"
 sleep() { echo sleep >>"$tmpdir/backoff"; cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$RUNTIME_CONFIG"; }
 assert_false 'a config built meanwhile still respawns' run_service 2>/dev/null
 assert_eq $'build\nsleep' "$(cat "$tmpdir/backoff")" 'a config built by Start ends the backoff'
)
pass 'supervisor backs off a config it cannot build'

(
 rm -f "$RUNNING_MARKER" "$tmpdir/overrides.calls"
 applied=0
 marker_at_unlock=no
 eval "$(declare -f lock_release | sed '1s/lock_release/real_lock_release/')"
 lock_release() {
  if [ "$applied" = 1 ]; then
   assert_eq 1 "$LOCK_DEPTH" 'startup policy owns runtime lock'
   [ ! -f "$RUNNING_MARKER" ] || marker_at_unlock=yes
   applied=2
  fi
  real_lock_release
 }
 wait_for_ready() { return 0; }
 policy_reapply() {
  assert_eq 1 "$LOCK_DEPTH" 'startup policy applied inside runtime lock'
  applied=1
 }
 WATCHDOG_INTERVAL=0.01
 dns_probe() {
  if [ ! -f "$tmpdir/requested-restart" ]; then
   touch "$tmpdir/requested-restart"
   restart=1
  else
   stop=1
  fi
  return 0
 }
 run_service
 assert_true 'core start records geodata content' geodata_unchanged
 assert_eq 2 "$(wc -l <"$tmpdir/overrides.calls" | tr -d ' ')" 'overrides applied after startup and in-process restart readiness'
 assert_eq 2 "$applied" 'startup readiness publication checked under lock'
 assert_eq yes "$marker_at_unlock" 'startup marker published before releasing policy lock'
)
pass 'startup marker and policy share runtime lock'

(
 source_init_xraywrt_lib
 setup_runtime_paths "$tmpdir/init"
 SKIP_START_FILE="$tmpdir/init/skip-start"
 XRAYWRT_CLI="$tmpdir/init/cli"
 export INIT_TEST_STATE="$PKG_STATE_DIR"
 cat >"$XRAYWRT_CLI" <<'CLI'
#!/bin/sh
for file in health degraded last_error config.invalid config.rejected; do
 [ ! -e "$INIT_TEST_STATE/$file" ] || echo "$file" >>"$INIT_TEST_STATE/stale"
done
if [ -f "$INIT_TEST_STATE/reject" ]; then
 : >"$INIT_TEST_STATE/config.invalid"
 echo 'Xray rejected the configuration' >"$INIT_TEST_STATE/last_error"
 exit 1
fi
CLI
 chmod +x "$XRAYWRT_CLI"
 touch "$HEALTH_FILE" "$DEGRADED_FILE" "$LAST_ERROR_FILE" "$CONFIG_INVALID_FILE" "$CONFIG_REJECTED_FILE"
 procd_open_instance() { touch "$PKG_STATE_DIR/launched"; }
 procd_set_param() { :; }
 procd_close_instance() { :; }
 start_service
 assert_false 'start clears stale health/degraded/error before prepare' test -e "$PKG_STATE_DIR/stale"
 assert_false 'start clears health before supervisor launch' test -e "$HEALTH_FILE"
 assert_false 'start clears degraded before supervisor launch' test -e "$DEGRADED_FILE"
 assert_false 'start clears last error before supervisor launch' test -e "$LAST_ERROR_FILE"
 assert_false 'start clears config invalid marker before prepare' test -e "$CONFIG_INVALID_FILE"
 assert_false 'start retests a remembered rejection' test -e "$CONFIG_REJECTED_FILE"
 assert_true 'valid configuration launches supervisor' test -f "$PKG_STATE_DIR/launched"
 rm "$PKG_STATE_DIR/launched"
 touch "$PKG_STATE_DIR/reject"
 assert_false 'invalid configuration aborts start' start_service 2>"$tmpdir/prepare.err"
 assert_true 'prepare failure marks configuration invalid' test -f "$CONFIG_INVALID_FILE"
 assert_file_contains "$tmpdir/prepare.err" 'Xray rejected the configuration' 'prepare failure keeps error text'
 # Fail-closed: a restart keeps the policy, so a supervisor must keep retrying.
 assert_true 'failed prepare still launches the retrying supervisor' test -f "$PKG_STATE_DIR/launched"
 rm "$PKG_STATE_DIR/launched"
 XRAYWRT_UPDATE_CONTROL=1
 printf '#!/bin/sh\n: >"%s"\necho rejected >"%s"\nexit 1\n' "$USER_STOP_FILE" "$LAST_ERROR_FILE" >"$XRAYWRT_CLI.stop"
 chmod +x "$XRAYWRT_CLI.stop"
 XRAYWRT_CLI="$XRAYWRT_CLI.stop" start_service 2>/dev/null
 assert_false 'Stop during a failed prepare launches nothing' test -e "$PKG_STATE_DIR/launched"
 unset XRAYWRT_UPDATE_CONTROL
 rm -f "$USER_STOP_FILE" "$PKG_STATE_DIR/reject"
 printf '#!/bin/sh\necho transient >"$INIT_TEST_STATE/last_error"\nexit 1\n' >"$XRAYWRT_CLI"
 assert_false 'transient prepare failure aborts start' start_service 2>"$tmpdir/prepare.err"
 assert_false 'transient prepare failure does not block hotplug' test -e "$CONFIG_INVALID_FILE"
 rm "$PKG_STATE_DIR/launched"
 printf '#!/bin/sh\nexit 0\n' >"$XRAYWRT_CLI"
 start_service
 assert_false 'manual start clears previous configuration failure' test -e "$CONFIG_INVALID_FILE"
 assert_true 'fixed configuration launches supervisor' test -f "$PKG_STATE_DIR/launched"
 rm "$PKG_STATE_DIR/launched"
 # Boot must not wait for prepare (geodata downloads): the supervisor runs it.
 printf '#!/bin/sh\ntouch "$INIT_TEST_STATE/prepared"\n' >"$XRAYWRT_CLI"
 action=boot start_service
 assert_false 'boot skips the synchronous prepare' test -e "$PKG_STATE_DIR/prepared"
 assert_true 'boot launches the supervisor' test -f "$PKG_STATE_DIR/launched"
)
pass 'start removes stale state and marks only configuration failures'
(
 source_init_xraywrt_lib
 assert_eq /tmp/xraywrt.skip-start "$(busybox ash -c '. "$1"; printf "%s" "$SKIP_START_FILE"' _ "$XRAYWRT_LIB_DIR/constants.sh")" 'new skip-start constant'
 setup_runtime_paths "$tmpdir/skip"
 SKIP_START_FILE="$tmpdir/new.skip-start"
 XRAYWRT_CLI=/bin/false
 touch "$SKIP_START_FILE"
 assert_true 'recent skip marker suppresses prepare' start_service
 assert_false 'skip marker consumed' test -e "$SKIP_START_FILE"
 assert_false 'no legacy skip-start name' grep -rq LEGACY_SKIP_START_FILE "$XRAYWRT_LIB_DIR" "$ROOT_DIR/rootfs/etc/init.d"
)
pass 'skip-start marker supported'
