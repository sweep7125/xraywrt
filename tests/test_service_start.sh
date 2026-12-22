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
  cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$RUNTIME_CONFIG"
  wait_for_ready() { [ "$scenario" != readiness ]; }
  policy_cleanup() { echo cleanup >>"$tmpdir/events"; }
  policy_reapply() { echo apply >>"$tmpdir/events"; err 'nft transaction rejected'; return 1; }
  rc=0
  run_service 2>"$tmpdir/stderr" || rc=$?
  assert_eq 1 "$rc" "$scenario failure is reported"
  if [ "$scenario" = readiness ]; then
   assert_eq apply "$(cat "$tmpdir/events")" 'attempt interception even if Xray is not ready'
   expected='Xray started but did not become ready. XrayWRT keeps trying by itself; the VPN does not work until then. If this keeps happening, update the subscription or see the log on the Help page. [E:core_not_ready]'
  else
   expected='Failed to apply routing rules: nft transaction rejected [E:routing_apply|nft transaction rejected]'
   assert_file_not_contains "$tmpdir/stderr" '[E:core_not_ready]' 'policy error is not a readiness error'
  fi
  assert_eq "$expected" "$(cat "$LAST_ERROR_FILE")" "$scenario failure has its own error"
  assert_file_contains "$tmpdir/stderr" "Error: $expected" "$scenario error passed to stderr"
  assert_false 'startup error temporary file removed' test -e "$LAST_ERROR_FILE.err.$$"
 )
 pass "startup error: $scenario"
done

(
 PREPARE_RETRY_WAIT=3
 rm -f "$RUNTIME_CONFIG" "$LAST_ERROR_FILE"
 migrate() { :; }
 subscription_recover() { :; }
 settings_ensure_generated() { :; }
 runtime_dirs_init() { :; }
 cron_update() { :; }
 policy_reapply() { :; }
 runtime_config_build() {
  echo build >>"$tmpdir/backoff"
  [ "$(grep -c build "$tmpdir/backoff")" -ge 3 ] || { err 'cannot build'; return 1; }
  echo '{}' >"$1"
 }
 core_spawn() { echo spawn >>"$tmpdir/backoff"; return 1; }
 sleep() {
  lock_busy && fail 'the wait must not hold the runtime lock'
  assert_eq 'cannot build' "$(cat "$LAST_ERROR_FILE")" 'the reason is recorded'
  echo sleep >>"$tmpdir/backoff"
  # Start pressed during the second wait.
  [ "$(grep -c sleep "$tmpdir/backoff")" != 4 ] || rm "$LAST_ERROR_FILE"
 }
 assert_false 'a core that does not start fails for procd' run_service 2>/dev/null
 assert_eq 'build sleep sleep sleep build sleep build spawn' "$(tr '\n' ' ' <"$tmpdir/backoff" | sed 's/ $//')" 'the supervisor retries, at once after a Start'
 assert_false 'the next try builds a new config' test -e "$RUNTIME_CONFIG"
 echo '{}' >"$RUNTIME_CONFIG"
 echo 'refused [E:apply_rejected]' >"$APPLY_WARNING_FILE"
 run_service 2>/dev/null || :
 assert_true 'refused settings do not replace the last working config' test -e "$RUNTIME_CONFIG"
 rm "$APPLY_WARNING_FILE"
)
pass 'supervisor prepares, waits after an error and tries again'

cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$RUNTIME_CONFIG"
(
 rm -f "$RUNNING_MARKER" "$tmpdir/overrides.calls"
 applied=0
 marker_at_unlock=no
 eval "$(declare -f lock_release | sed '1s/lock_release/real_lock_release/')"
 lock_release() {
  if [ "$applied" = 1 ]; then
   assert_eq 1 "$LOCK_HELD" 'startup policy owns runtime lock'
   [ ! -f "$RUNNING_MARKER" ] || marker_at_unlock=yes
   applied=2
  fi
  real_lock_release
 }
 wait_for_ready() { return 0; }
 policy_reapply() {
  assert_eq 1 "$LOCK_HELD" 'startup policy applied inside runtime lock'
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
 XRAYWRT_CLI=false
 procd_open_instance() { touch "$PKG_STATE_DIR/launched"; }
 procd_set_param() { :; }
 procd_close_instance() { :; }
 mkdir -p "$PKG_TMP_DIR"
 RUNTIME_CONFIG="$PKG_TMP_DIR/config.json"
 stop_service
 assert_true 'Stop writes its file' test -f "$USER_STOP_FILE"
 touch "$RUNTIME_CONFIG" "$LAST_ERROR_FILE" "$CONFIG_INVALID_FILE" "$CONFIG_REJECTED_FILE"
 start_service
 for file in "$USER_STOP_FILE" "$RUNTIME_CONFIG" "$LAST_ERROR_FILE" "$CONFIG_INVALID_FILE" "$CONFIG_REJECTED_FILE"; do
  assert_false "Start clears ${file##*/}" test -e "$file"
 done
 assert_true 'Start launches the supervisor' test -f "$PKG_STATE_DIR/launched"
 action=restart stop_service
 assert_false 'Restart writes no stop file' test -e "$USER_STOP_FILE"
)
pass 'Start clears old state and leaves the preparation to the supervisor'

# procd leaves an unchanged running instance alone: Start must not touch the config under its core.
(
 source_init_xraywrt_lib
 setup_runtime_paths "$tmpdir/live"
 SKIP_START_FILE="$tmpdir/live/skip-start"
 RUNTIME_CONFIG="$PKG_TMP_DIR/config.json"
 SUPERVISOR_PID_FILE="$PKG_STATE_DIR/supervisor.pid"
 XRAYWRT_CLI="$tmpdir/live/cli"
 export LIVE_DIR="$tmpdir/live"
 mkdir -p "$PKG_TMP_DIR"
 cat >"$XRAYWRT_CLI" <<'CLI'
#!/bin/sh
echo "$1" >>"$LIVE_DIR/calls"
CLI
 chmod +x "$XRAYWRT_CLI"
 procd_open_instance() { touch "$LIVE_DIR/launched"; }
 procd_set_param() { :; }
 procd_close_instance() { :; }
 logger() { :; }
 # A child with the exact command line of core_spawn.
 mkdir "$LIVE_DIR/cwd"
 cd "$LIVE_DIR/cwd"
 echo 'while :; do sleep 0.2; done' >run
 (exec -a "$XRAY_BIN" bash run -c "$RUNTIME_CONFIG") &
 core=$!
 trap 'kill "$core" 2>/dev/null || :' EXIT
 for _ in 1 2 3 4 5 6 7 8 9 10; do
  ! pgrep -f "^$XRAY_BIN run -c $RUNTIME_CONFIG\$" >/dev/null || break
  sleep 0.1
 done
 # check_start <expected cli call> <text>
 check_start() {
  rm -f "$LIVE_DIR/calls" "$LIVE_DIR/launched"
  echo live >"$RUNTIME_CONFIG"
  touch "$DEGRADED_FILE"
  start_service
  # The reload runs in the background.
  sleep 0.5
  assert_eq "$1" "$(cat "$LIVE_DIR/calls" 2>/dev/null)" "$2: command"
  assert_true "$2: procd gets the instance" test -f "$LIVE_DIR/launched"
 }
 echo "$BASHPID" >"$SUPERVISOR_PID_FILE"
 check_start reload 'live core'
 assert_eq live "$(cat "$RUNTIME_CONFIG")" 'a live core keeps its config'
 assert_true 'a live core keeps its degraded state' test -f "$DEGRADED_FILE"
 echo 999999 >"$SUPERVISOR_PID_FILE"
 check_start '' 'core of a dead supervisor'
 assert_false 'without a supervisor the config is built again' test -e "$RUNTIME_CONFIG"
)
pass 'start on a running core reloads'
(
 source_init_xraywrt_lib
 assert_eq /tmp/xraywrt.skip-start "$(busybox ash -c '. "$1"; printf "%s" "$SKIP_START_FILE"' _ "$XRAYWRT_LIB_DIR/constants.sh")" 'new skip-start constant'
 setup_runtime_paths "$tmpdir/skip"
 SKIP_START_FILE="$tmpdir/new.skip-start"
 XRAYWRT_CLI=true
 procd_open_instance() { touch "$tmpdir/skip.opened"; }
 procd_set_param() { :; }
 procd_close_instance() { :; }
 # Left by a failed install of an older package.
 touch "$SKIP_START_FILE"
 assert_true 'Start with an empty skip marker' start_service
 assert_true 'an empty skip marker does not skip Start' test -e "$tmpdir/skip.opened"
 assert_false 'skip marker consumed' test -e "$SKIP_START_FILE"
 assert_true 'no legacy skip-start name' absent -rq LEGACY_SKIP_START_FILE "$XRAYWRT_LIB_DIR" "$ROOT_DIR/rootfs/etc/init.d"
)
pass 'skip-start marker supported'
