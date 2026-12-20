#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh lists.sh nft.sh route.sh dns.sh subscription.sh xray-api.sh service.sh
setup_runtime_paths "$tmpdir"
core_package_installed() { :; }
xray_api() { :; }

(
 SERVICE_PID_FILE="$tmpdir/test.pid"
 XRAY_BIN=bash
 printf '%s\n' "$$" >"$SERVICE_PID_FILE"
 assert_true 'single live PID accepted' service_pid >/dev/null
 printf '\nextra' >>"$SERVICE_PID_FILE"
 assert_false 'extra nonempty PID line rejected' service_pid >/dev/null
)

# The include is inert while stopped: recovery leaves it (no flash write, no reload).
(
 mkdir -p "${FW4_INPUT_INCLUDE%/*}"
 printf 'guest input rules\n' >"$FW4_INPUT_INCLUDE"
 nft() { :; }
 fw4() { printf '%s\n' "$*" >>"$tmpdir/stop-fw4.calls"; }
 dns_cleanup() { :; }
 route_cleanup() { :; }
 pgrep() { return 1; }
 service_pid() { return 1; }
 service_recover
 assert_true 'full recovery keeps the fw4 input include' test -e "$FW4_INPUT_INCLUDE"
 assert_false 'full recovery does not reload fw4' test -e "$tmpdir/stop-fw4.calls"
)
pass 'full recovery keeps the inert fw4 input include'

(
 stop=1
 XRAY_API_SOCKET="$tmpdir/not-ready.sock"
 sleep() { fail 'wait_for_ready slept after a stop request'; }
 assert_false 'wait_for_ready aborts on stop' wait_for_ready "$$"
)
pass 'wait_for_ready honours stop'

# stop_child in BusyBox ash: SIGCHLD ends the wait at once; a core that ignores
# TERM is killed when the 5 s timer (shortened here) ends, also across a Stop.
XRAYWRT_LIB_DIR="$XRAYWRT_LIB_DIR" ash -s -- "$tmpdir" <<'ASH' || fail 'stop_child in ash'
# Runtime ash has no errexit: an interrupted wait returns >128.
set -u
for m in constants helpers service; do . "$XRAYWRT_LIB_DIR/$m.sh"; done
dir="$1"
ms() { echo $(($(date +%s%N) / 1000000)); }
command sleep 30 & core=$!
t0=$(ms); stop_child "$core"; t=$(($(ms) - t0))
! kill -0 "$core" 2>/dev/null || { echo 'core left running' >&2; exit 1; }
[ "$t" -lt 500 ] || { echo "stop_child took $t ms after the core exited" >&2; exit 1; }
[ -z "$(pgrep -P $$ -x sleep)" ] || { echo 'timer left behind' >&2; exit 1; }
stop=0
trap 'stop=1' TERM
sleep() { echo "$1" >"$dir/timer"; command sleep 0.5; }
sh -c "trap '' TERM; exec sleep 30" & core=$!
while [ "$(cat /proc/$core/comm 2>/dev/null)" != sleep ]; do command sleep 0.01; done
( command sleep 0.1; kill -TERM $$ ) &
t0=$(ms); stop_child "$core"; t=$(($(ms) - t0))
! kill -0 "$core" 2>/dev/null || { echo 'core ignoring TERM left running' >&2; exit 1; }
[ "$(cat "$dir/timer")" = 5 ] || { echo "timer is not 5 s: $(cat "$dir/timer")" >&2; exit 1; }
[ "$t" -ge 500 ] && [ "$t" -lt 3000 ] || { echo "SIGKILL after $t ms, not at the timer" >&2; exit 1; }
[ "$stop" = 1 ] || { echo 'Stop lost during stop_child' >&2; exit 1; }
ASH
pass 'stop_child waits for its child, SIGKILL only at the 5 s timer'

# Watchdog DNS probe: an A query straight to the core DNS inbound, past dnsmasq (spec 7.6).
(
 nslookup() { printf '%s\n' "$*" >>"$tmpdir/nslookup.calls"; return "${NSLOOKUP_RC:-0}"; }
 assert_true 'probe passes when the core answers' dns_probe
 assert_eq "-type=a -port=$XRAY_DNS_PORT -timeout=5 -retry=1 $WATCHDOG_PROBE_DOMAIN 127.0.0.1" "$(cat "$tmpdir/nslookup.calls")" 'probe asks the core DNS port on loopback'
 NSLOOKUP_RC=1
 assert_false 'probe fails on no answer, REFUSED or timeout' dns_probe
 echo dns-passthrough >"$tmpdir/passthrough.profile"
 xray_api() { [ "$*" = "statsquery $XRAY_API_TIMEOUT" ] && return "$api_rc"; }
 api_rc=1
 PROFILE_FILE="$tmpdir/passthrough.profile" assert_false 'passthrough detects frozen core' dns_probe
 api_rc=0
 PROFILE_FILE="$tmpdir/passthrough.profile" assert_true 'passthrough checks bounded API instead of DNS' dns_probe
)
pass 'dns_probe queries the core DNS inbound'

# Runtime directories only: no tmpfs links or cache moves in the core directory.
(
 root="$tmpdir/layout"
 sed -e 's|/opt/xraywrt|@ROOT@/opt/xraywrt|g' \
  -e 's|/tmp/|@ROOT@/tmp/|g' -e 's|/var/run/|@ROOT@/run/|g' \
  -e 's|/etc/|@ROOT@/etc/|g' -e "s|@ROOT@|$root|g" \
  "$XRAYWRT_LIB_DIR/constants.sh" >"$tmpdir/layout-constants.sh"
 # shellcheck disable=SC1090
 source "$tmpdir/layout-constants.sh"
 mkdir -p "$root/opt/xraywrt/share"
 printf 'mine\n' >"$root/opt/xraywrt/share/my.dat"
 runtime_dirs_init
 for dir in "$PKG_TMP_DIR" "$PKG_STATE_DIR"; do
  assert_eq 700 "$(stat -c %a "$dir")" "$dir is private"
 done
 assert_file_contains "$root/opt/xraywrt/share/my.dat" mine 'core directory left as is'
 assert_eq '' "$(find "$root/opt/xraywrt" -type l)" 'no links into tmpfs'
)
pass 'runtime_dirs_init creates private runtime directories only'



PKG_STATE_DIR="$tmpdir/run"
PKG_TMP_DIR="$tmpdir/tmp"
PKG_PERSIST_DIR="$tmpdir/etc"
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/lock"
SERVICE_PID_FILE="$PKG_STATE_DIR/pid"
RUNNING_MARKER="$PKG_STATE_DIR/running"
RUNTIME_CONFIG="$tmpdir/runtime.json"
WATCHDOG_INTERVAL=0.1
mkdir -p "$PKG_STATE_DIR"
XRAY_BIN="$tmpdir/xray-core"
printf '#!/bin/sh\n[ ! -e /proc/$$/fd/9 ] || touch "%s"\nexec sleep 30\n' "$tmpdir/core-lock-leaked" >"$XRAY_BIN"
chmod +x "$XRAY_BIN"
cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$RUNTIME_CONFIG"

# Watchdog flaps and stop keep the inert include; only uninstall removes it.
for stop_lock in available busy; do
 (
  cycle="$tmpdir/fw4-cycle-$stop_lock"
  setup_runtime_paths "$cycle"
  WATCHDOG_FAILS=1
  WATCHDOG_INTERVAL=0.01
  SOURCE_INTERFACES=br-guest
  POLICY_MODE=fake-ip
  probe_count=0
  service_recovery_schedule() { policy_reapply_ready && rm -f "$DEGRADED_FILE" "$LAST_ERROR_FILE"; }
  before=''
  settings_load() { :; }
  settings_require() { :; }
  wait_for_ready() { :; }
  with_lock() { "$@"; }
  lock_busy() { return 1; }
  # Only the stop path (10 s bound) sees the lock outcome under test.
  lock_acquire() { [ "$stop_lock" = available ] || [ "${RUNTIME_LOCK_TIMEOUT:-}" != 10 ]; }
  lock_release() { :; }
  route_setup() { :; }
  route_cleanup() { :; }
  dns_apply() { :; }
  dns_cleanup() { :; }
  nft_input_hash() { printf 'fixed inputs\n'; }
  nft_render() { printf 'fixed transaction\n' >"$1"; }
  nft_active() { test -e "$cycle/table"; }
  nft() {
   case "$1" in
    -f) touch "$cycle/table" ;;
    delete) rm -f "$cycle/table" ;;
    list) [ "$*" = 'list table inet fw4' ] || fail "unexpected nft call: $*" ;;
    *) fail "unexpected nft call: $*" ;;
   esac
  }
  eval "$(declare -f atomic_write | sed '1s/atomic_write/cycle_atomic_write/')"
  atomic_write() {
   [ "$1" != "$FW4_INPUT_INCLUDE" ] || printf 'write\n' >>"$cycle/include.writes"
   cycle_atomic_write "$@"
  }
  fw4() { printf '%s\n' "$*" >>"$cycle/fw4.calls"; }
  eval "$(declare -f stop_child | sed '1s/stop_child/cycle_stop_child/')"
  stop_child() {
   assert_false 'stop deletes table before stopping core' test -e "$cycle/table"
   assert_true 'stop keeps the include' test -f "$FW4_INPUT_INCLUDE"
   cycle_stop_child "$@"
   touch "$cycle/child-stopped"
  }
  dns_probe() {
   probe_count=$((probe_count + 1))
   if [ "$probe_count" -eq 1 ]; then
    before="$(stat -c '%i:%Y' "$FW4_INPUT_INCLUDE")"
    return 1
   fi
   assert_true 'watchdog keeps include through degradation and recovery' test -f "$FW4_INPUT_INCLUDE"
   assert_eq "$before" "$(stat -c '%i:%Y' "$FW4_INPUT_INCLUDE")" 'watchdog does not rewrite include'
   assert_eq write "$(cat "$cycle/include.writes")" 'watchdog performs no extra include write'
   assert_eq reload "$(cat "$cycle/fw4.calls")" 'watchdog performs no extra fw4 reload'
   # Recovery needs three good probes (2-4); probe 5 sees the recovered state.
   if [ "$probe_count" -le 4 ]; then
    assert_true 'watchdog degraded before recovery' test -f "$DEGRADED_FILE"
    assert_true 'degradation retains our table' test -e "$cycle/table"
   else
    assert_false 'watchdog recovered' test -e "$DEGRADED_FILE"
    assert_true 'recovery restores our table' test -e "$cycle/table"
    touch "$USER_STOP_FILE"
    stop=1
   fi
   return 0
  }
  run_service || fail 'watchdog cycle must stop normally'
  assert_eq 5 "$probe_count" 'test runs both degradation and recovery'
  assert_true 'final stop keeps the include' test -f "$FW4_INPUT_INCLUDE"
  assert_eq reload "$(cat "$cycle/fw4.calls")" 'only startup reloads fw4'
 )
done
pass 'watchdog and stop keep the include with either lock outcome'

# polish: auto_update stamp once
(
 set -e
 settings_load() { LISTS_INTERVAL=0; }
 subscription_due() { return 0; }
 : >"$tmpdir/auto.touch"; : >"$tmpdir/auto.updates"
 subscription_update() { command touch "$PKG_STATE_DIR/subscription.stamp"; echo update >>"$tmpdir/auto.updates"; }
 touch() { printf '%s\n' "$*" >>"$tmpdir/auto.touch"; command touch "$@"; }
 auto_update
 assert_true 'subscription update leaves stamp' test -f "$PKG_STATE_DIR/subscription.stamp"
 assert_eq update "$(cat "$tmpdir/auto.updates")" 'subscription updated once'
 assert_eq '' "$(cat "$tmpdir/auto.touch")" 'auto_update stamp once: no redundant touch'
)
pass 'auto_update stamp once'

# polish: auto_update owns no subscription stamp write
(
 set -e
 assert_false 'auto_update has no own stamp touch' grep -F 'touch "$PKG_STATE_DIR/subscription.stamp"' <<<"$(declare -f auto_update)"
)
pass 'auto_update owns no subscription stamp write'

# polish: prepare records error
(
 set -e
 service_prepare() { echo 'Error: Invalid lists_interval: x' >&2; return 1; }
 rc=0
 declare -F service_prepare_cmd >/dev/null || fail 'service_prepare_cmd helper missing'
 service_prepare_cmd 2>"$tmpdir/helper-prepare.err" || rc=$?
 assert_eq 1 "$rc" 'prepare records error status'
 assert_eq 'Invalid lists_interval: x' "$(cat "$LAST_ERROR_FILE")" 'prepare records error'
 assert_file_contains "$tmpdir/helper-prepare.err" 'Error: Invalid lists_interval: x' 'prepare stderr passes through'
 assert_eq '' "$(find "$PKG_TMP_DIR" "$PKG_STATE_DIR" -name '*.tmp.*')" 'prepare leaves no temporary files'
)
pass 'prepare records error'

# polish: empty error fallback
(
 set -e
 service_prepare() { return 1; }
 rc=0
 declare -F service_prepare_cmd >/dev/null || fail 'service_prepare_cmd helper missing'
 service_prepare_cmd 2>"$tmpdir/helper-empty.err" || rc=$?
 assert_eq 1 "$rc" 'empty error fallback status'
 assert_eq 'XrayWRT could not start. See the system log. [E:service_start]' "$(cat "$LAST_ERROR_FILE")" 'empty error fallback'
)
pass 'empty error fallback'

# polish: one last-error prefix stripping site
(
 set -e
 count="$(grep -hcF 'error_text "$1"' "$ROOT_DIR/rootfs/etc/init.d/xraywrt" "$XRAYWRT_LIB_DIR/service.sh" | awk '{ n += $1 } END { print n + 0 }')"
 assert_eq 1 "$count" 'last error prefix stripped in one helper only'
)
pass 'one last-error prefix stripping site'

# polish: orphan killed after grace
(
 set -e
 rm -f "$RUNNING_MARKER"
 : >"$tmpdir/stop.sleeps"; : >"$tmpdir/stop.kills"
 pgrep() { return 1; }
 kill() { printf '%s\n' "$*" >>"$tmpdir/stop.kills"; return 0; }
 sleep() { echo sleep >>"$tmpdir/stop.sleeps"; }
 service_running() { return 0; }
 service_pid() { echo 4242; }
 policy_cleanup() { :; }
 with_lock() { echo recover >>"$tmpdir/stop.recover"; "$@"; }
 service_wait_stopped || fail 'orphan stop failed'
 sleeps="$(wc -l <"$tmpdir/stop.sleeps")"
 [ "$sleeps" -le 5 ] || fail "orphan killed after grace: slept $sleeps times (max 5)"
 assert_file_contains "$tmpdir/stop.recover" recover 'orphan recovery runs'
 assert_file_contains "$tmpdir/stop.kills" '-9 4242' 'orphan killed with SIGKILL'
)
pass 'orphan killed after grace'

# Stop during a retry rebuild: procd signals the supervisor pid only, the
# download subshell keeps its command line and must not keep interception on.
(
 set -e
 rm -f "$RUNNING_MARKER" "$tmpdir/subshell.cleanup"
 : >"$tmpdir/subshell.kills"
 touch "$USER_STOP_FILE"
 pgrep() {
  [ "$1" != -P ] || { [ "$2" != 4343 ] || echo 5151; return 0; }
  grep -qx -- '-9 4343' "$tmpdir/subshell.kills" && return 1
  echo 4343
 }
 kill() { printf '%s\n' "$*" >>"$tmpdir/subshell.kills"; return 0; }
 sleep() { :; }
 service_running() { return 1; }
 service_pid() { :; }
 policy_cleanup() { touch "$tmpdir/subshell.cleanup"; }
 with_lock() { "$@"; }
 service_wait_stopped || fail 'orphan subshell stop failed'
 assert_file_contains "$tmpdir/subshell.kills" '-9 5151' 'orphan subshell child killed'
 assert_file_contains "$tmpdir/subshell.kills" '-9 4343' 'orphan supervisor subshell killed'
 assert_true 'stop clears interception after an orphan subshell' test -f "$tmpdir/subshell.cleanup"
 rm -f "$USER_STOP_FILE"
)
pass 'orphan supervisor subshell killed after stop'

# A Start during a slow Stop launches a new supervisor once the old one is gone.
(
 set -e
 rm -f "$RUNNING_MARKER"
 : >"$tmpdir/newstart.kills"; : >"$tmpdir/newstart.pgrep"
 pgrep() { echo >>"$tmpdir/newstart.pgrep"; [ "$(wc -l <"$tmpdir/newstart.pgrep")" -gt 1 ] && echo 4545; }
 kill() { printf '%s\n' "$*" >>"$tmpdir/newstart.kills"; return 0; }
 sleep() { :; }
 service_running() { return 1; }
 service_pid() { :; }
 policy_cleanup() { :; }
 with_lock() { "$@"; }
 service_wait_stopped || fail 'new start stop failed'
 assert_file_not_contains "$tmpdir/newstart.kills" '-9' 'supervisor of a new Start not killed'
)
pass 'supervisor of a new start survives stop'

# polish: supervisor alive no kill
(
 set -e
 rm -f "$RUNNING_MARKER"
 : >"$tmpdir/supervisor.sleeps"; : >"$tmpdir/supervisor.kills"
 iterations() { wc -l <"$tmpdir/supervisor.sleeps"; }
 pgrep() { [ "$(iterations)" -lt 3 ]; }
 sleep() { echo sleep >>"$tmpdir/supervisor.sleeps"; }
 kill() { printf '%s\n' "$*" >>"$tmpdir/supervisor.kills"; return 0; }
 service_running() { [ "$(iterations)" -lt 4 ]; }
 service_pid() { service_running && echo 4242; }
 policy_cleanup() { :; }
 with_lock() { "$@"; }
 service_wait_stopped || fail 'supervisor stop failed'
 [ "$(iterations)" -ge 3 ] || fail 'stop must wait for supervisor cleanup'
 assert_file_not_contains "$tmpdir/supervisor.kills" '-9' 'supervisor alive no kill'
)
pass 'supervisor alive no kill'

# polish: orphan without pid file
(
 set -e
 rm -f "$SERVICE_PID_FILE" "$RUNNING_MARKER"
 : >"$tmpdir/no-pid.kills"
 # pgrep -f over a fake process table: our core and an unrelated Xray instance.
 pgrep() {
  [ "$1" = -f ] || return 1
  printf '4242 %s run -c %s\n4343 %s run -c /tmp/other/node.json\n' "$XRAY_BIN" "$RUNTIME_CONFIG" "$XRAY_BIN" |
   while read -r fake_pid cmd; do printf '%s\n' "$cmd" | grep -Eq -- "$2" && echo "$fake_pid"; done
 }
 kill() { printf '%s\n' "$*" >>"$tmpdir/no-pid.kills"; return 0; }
 policy_cleanup() { :; }
 service_recover || fail 'orphan recovery failed'
 assert_file_contains "$tmpdir/no-pid.kills" '-9 4242' 'orphan without pid file killed'
 assert_file_not_contains "$tmpdir/no-pid.kills" '4343' 'another Xray instance (own config) is not an orphan'
)
pass 'orphan without pid file'

# A healthy run-service owner must keep its core and policy.
(
 set -e
 pgrep() { return 0; }
 kill() { fail 'live run-service must not kill Xray'; }
 policy_cleanup() { fail 'live run-service must not clean policy'; }
 service_recover
)
pass 'live run-service recovery returns early'

# Readers holding an old inode must never observe a truncated/replaced error.
(
 set -e
 declare -F last_error_record >/dev/null || fail 'last_error_record helper missing'
 printf 'previous error\n' >"$LAST_ERROR_FILE"
 exec 8<"$LAST_ERROR_FILE"
 printf 'Error: replacement error\n' >"$tmpdir/last-error.stderr"
 last_error_record "$tmpdir/last-error.stderr"
 assert_eq 'replacement error' "$(cat "$LAST_ERROR_FILE")" 'last_error_record strips prefix'
 assert_eq 'previous error' "$(cat <&8)" 'error publication replaces inode'
 exec 8<&-
)
pass 'last error published atomically'

(
 settings_load() { return 1; }
 if run_service 2>"$tmpdir/settings.err"; then fail 'empty settings failure must fail'; fi
 assert_eq 'XrayWRT could not start. See the system log. [E:service_start]' "$(cat "$LAST_ERROR_FILE")" 'empty settings error has fallback'
)
pass 'empty settings failure has message'

# A supervisor entered with an inherited lock must drop both fd and depth.
echo '{}' >"$tmpdir/supervisor-runtime.json"
env PKG_STATE_DIR="$PKG_STATE_DIR" HEALTH_FILE="$HEALTH_FILE" DEGRADED_FILE="$DEGRADED_FILE" LAST_ERROR_FILE="$LAST_ERROR_FILE" \
RUNTIME_CONFIG="$tmpdir/supervisor-runtime.json" CHECK_FILE="$tmpdir/supervisor-closed" RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock" ash -c '
 . "$XRAYWRT_LIB_DIR/helpers.sh"
 . "$XRAYWRT_LIB_DIR/validate.sh"
 . "$XRAYWRT_LIB_DIR/service.sh"
 geodata_recover() { return 0; }
 lock_acquire || exit 1
 settings_load() { [ ! -e /proc/$$/fd/9 ] && [ "$LOCK_DEPTH" = 0 ] && touch "$CHECK_FILE"; return 1; }
 run_service
' 2>/dev/null || true
assert_true "supervisor drops inherited lock fd and depth" test -f "$tmpdir/supervisor-closed"
pass "supervisor closes inherited fd 9"

events="$tmpdir/events"
reset_events() {
	: >"$events"
}
settings_load() { :; }
wait_for_ready() { :; }
policy_apply() { echo apply >>"$events"; }
policy_cleanup() { echo cleanup >>"$events"; }
probe_script=""
probe_count=0
# Past the script the core dies: the supervisor exits for a procd respawn.
# shellcheck disable=SC2154 # pid: the core of the calling run_service
dns_probe() {
	probe_count=$((probe_count + 1))
	local verdict
	verdict="$(printf '%s' "$probe_script" | cut -c"$probe_count")"
	[ -n "$verdict" ] || { kill -9 "$pid"; return 1; }
	[ "$verdict" = 1 ]
}

(
 eval "$(declare -f atomic_write | sed '1s/atomic_write/health_atomic_write/')"
 atomic_write() {
  [ "$1" != "$HEALTH_FILE" ] || printf '%s\n' "$2" >>"$tmpdir/health.writes"
  health_atomic_write "$@"
 }
 dns_probe() {
  probe_count=$((probe_count + 1))
  if [ "$probe_count" = 3 ]; then
   assert_eq ok "$(cat "$tmpdir/health.writes")" 'two ok probes publish health once'
  fi
  # The third probe fails and the core dies.
  [ "$probe_count" -le 2 ] || { kill -9 "$pid"; return 1; }
 }
 run_service 2>"$tmpdir/health.err" || :
 assert_eq $'ok\nfail' "$(cat "$tmpdir/health.writes")" 'health writes only on ok to fail transition'
) || { cat "$tmpdir/health.err" >&2; exit 1; }
pass 'watchdog publishes health only when changed'

reset_events
probe_count=0
probe_script="000"
rc=0
run_service 2>/dev/null || rc=$?
assert_eq 1 "$rc" "watchdog exits 1 so procd respawns a dead core"
assert_eq apply "$(cat "$events")" "policy retained on degradation and exit"
assert_eq "Xray exited unexpectedly" "$(cat "$LAST_ERROR_FILE")" "dead core error recorded"

# A core that dies between ticks ends the watchdog sleep at once.
(
 set -o posix # bash ends wait on a trapped SIGCHLD only in POSIX mode; ash always does
 WATCHDOG_INTERVAL=30
 dns_probe() { return 0; }
 rm -f "$SERVICE_PID_FILE"
 ( while [ ! -s "$SERVICE_PID_FILE" ]; do sleep 0.1; done; sleep 1; kill -9 "$(cat "$SERVICE_PID_FILE")" ) &
 SECONDS=0
 rc=0
 run_service 2>/dev/null || rc=$?
 assert_eq 1 "$rc" 'core death between ticks exits for respawn'
 assert_true "core death noticed without waiting for the tick (${SECONDS}s)" test "$SECONDS" -lt 15
) || exit 1
pass 'watchdog notices a dead core at once'
[[ ! -e "$RUNNING_MARKER" ]] || fail "running marker removed"
assert_false "Xray does not inherit fd 9" test -e "$tmpdir/core-lock-leaked"
pass "watchdog fails closed"

# shellcheck disable=SC2030 # probe_count is per run_service subshell
(
 policy_cleanup() { echo "cleanup@$probe_count" >>"$events"; }
 reset_events
 probe_count=0
 probe_script="001000"
 rc=0
 run_service 2>/dev/null || rc=$?
 assert_eq 7 "$probe_count" "two failures reset by a success"
 assert_eq apply "$(cat "$events")" "failure retains policy"
 assert_eq 1 "$rc" "dead core exits 1"
)
pass "watchdog tolerates transient failures"

# Spec 9.2: a reload may take the lock right after lock_busy; the watchdog must
# try it without waiting and skip the cycle, or core_restart stalls on it.
# shellcheck disable=SC2030,SC2031 # probe_count is per run_service subshell
(
 service_recovery_schedule() {
  RUNTIME_LOCK_TIMEOUT=0 lock_acquire || return 0
  policy_reapply_ready && rm -f "$DEGRADED_FILE" "$LAST_ERROR_FILE"
  lock_release
 }
 policy_apply() { echo "apply@$probe_count" >>"$events"; }
 policy_cleanup() { echo "cleanup@$probe_count" >>"$events"; }
 eval "$(declare -f lock_acquire | sed '1s/lock_acquire/real_lock_acquire/')"
 lock_acquire() {
  case "$probe_count" in
  3 | 7) echo "busy:${RUNTIME_LOCK_TIMEOUT:-wait}@$probe_count" >>"$events"; return 1 ;;
  esac
  real_lock_acquire
 }
 reset_events
 probe_count=0
 probe_script="00001111111"
 rc=0
 run_service 2>/dev/null || rc=$?
 assert_eq $'apply@0\nbusy:0@3\nbusy:0@7\napply@10' "$(cat "$events")" "busy lock skips degrade and recovery without waiting"
 assert_eq 1 "$rc" "dead core exits 1"
)
pass "watchdog never waits for the runtime lock"

# A core left by a SIGKILLed supervisor is killed before the new one starts.
(
 wait_for_ready() { return 1; }
 pgrep() { [ "$2" = "^$XRAY_BIN run -c $RUNTIME_CONFIG\$" ] && echo 4242; }
 kill() { case "$*" in -9\ 4242) echo "$*" >>"$tmpdir/orphan.kills" ;; *) builtin kill "$@" ;; esac; }
 eval "$(declare -f core_spawn | sed '1s/core_spawn/real_core_spawn/')"
 core_spawn() { echo spawn >>"$tmpdir/orphan.kills"; real_core_spawn; }
 run_service 2>/dev/null || :
 assert_eq $'-9 4242\nspawn' "$(cat "$tmpdir/orphan.kills")" 'orphan core killed before the new core starts'
)
assert_file_contains "$ROOT_DIR/rootfs/etc/init.d/xraywrt" 'procd_set_param respawn 300 5 0' 'procd retries indefinitely'
pass "respawn kills an orphan core"

# The core runs geodata.cron in the router's zone: TZ from /etc/TZ, none without it.
(
 mkdir -p "$PKG_STATE_DIR"
 geodata_snapshot() { :; }
 XRAY_BIN="$tmpdir/tz-core"
 cat >"$XRAY_BIN" <<EOF
#!/bin/sh
echo "\${TZ-unset}" >"$tmpdir/tz-core.env"
EOF
 chmod +x "$XRAY_BIN"
 SYSTEM_TZ_FILE="$tmpdir/TZ"
 echo '<+03>-3' >"$SYSTEM_TZ_FILE"
 export TZ=UTC
 core_spawn
 wait "$pid"
 assert_eq '<+03>-3' "$(cat "$tmpdir/tz-core.env")" 'core gets TZ from /etc/TZ'
 rm "$SYSTEM_TZ_FILE"
 core_spawn
 wait "$pid"
 assert_eq unset "$(cat "$tmpdir/tz-core.env")" 'core gets no TZ without /etc/TZ'
)
pass 'core runs in the router time zone'

load_modules service.sh
nft_apply() { echo nft >>"$events"; }
route_setup() { echo route-fail >>"$events"; return 1; }
dns_apply() { echo dns >>"$events"; }
dns_cleanup() { echo dns-clean >>"$events"; }
nft_cleanup() { echo nft-clean >>"$events"; }
route_cleanup() { echo route-clean >>"$events"; }
reset_events
rc=0
policy_apply || rc=$?
assert_eq 1 "$rc" "apply failure reported"
assert_eq $'nft\nroute-fail' "$(cat "$events")" "partial policy retained"
pass "apply failure retains policy"

(
 route_setup() { echo route >>"$events"; }
 dns_apply() { echo dns-fail >>"$events"; return 1; }
 reset_events
 rc=0
 policy_apply || rc=$?
 assert_eq 1 "$rc" 'DNS failure after nft apply reported'
 assert_eq $'nft\nroute\ndns-fail' "$(cat "$events")" 'DNS failure retains partial policy'
)
pass 'DNS apply failure retains'

# A rejected nft transaction leaves the old live policy alone: no cleanup,
# route/DNS mutation, retry, or compensating delete.
(
 load_modules nft.sh
 settings_require() { return 0; }
 nft_render() { printf 'candidate transaction\n' >"$1"; }
 printf 'old live transaction\n' >"$tmpdir/live-policy"
 nft() {
  printf 'nft:%s\n' "$*" >>"$events"
  case "$1" in
   -f) return 1 ;;
   delete) rm -f "$tmpdir/live-policy" ;;
  esac
 }
 reset_events
 rc=0
 policy_apply 2>"$tmpdir/policy-nft.err" || rc=$?
 assert_eq 1 "$rc" 'failed nft apply reported'
 assert_eq "nft:-f $PKG_TMP_DIR/nft/ruleset.nft" "$(cat "$events")" 'failed nft has no cleanup, partial second apply, route or DNS calls'
 assert_eq 'old live transaction' "$(cat "$tmpdir/live-policy")" 'failed nft leaves previous live policy'
)
pass 'failed nft transaction preserves live policy'

# A policy-only flag apply must reach real policy_apply/nft_apply, without an
# Xray config test or restart when the generated runtime config is identical.
(
 load_modules settings.sh nft.sh
 fake_uci_reset
 fake_uci_set network.lan.ipaddr 192.168.8.1/24
 service_ready() { return 0; }
 cron_update() { :; }
 xray_config_generate() {
  cp "$RUNTIME_CONFIG" "$2"
  printf 'profile-schema 1\nfake-enabled 1\nmode fake-ip\nfake-domains 2\n' >"$2.profile"
 }
 xray_config_key() { return 1; }
 xray_config_test() { fail 'policy-only flag must not test the core'; }
 core_restart() { fail 'policy-only flag must not restart the core'; }
 route_setup() { echo route >>"$events"; }
 dns_apply() { echo dns >>"$events"; }
 ip() { return 0; }
 nft() {
  [ "$1" != list ] || return 1
  assert_eq -f "$1" 'policy-only apply uses nft transaction'
  cp "$2" "$tmpdir/policy-only.nft"
  echo "nft:$BLOCK_CLIENT_IPV6" >>"$events"
 }
 printf 'profile-schema 1\nfake-enabled 1\nmode fake-ip\nfake-domains 2\n' >"$PROFILE_FILE"
 rm -f "$NFT_APPLIED_FILE"
 for flag in 1 0; do
  fake_uci_set xraywrt.settings.block_client_ipv6 "$flag"
  reset_events
  service_reload
  assert_eq "$(printf 'nft:%s\nroute\ndns' "$flag")" "$(cat "$events")" 'policy-only flag reaches nft with effective setting'
  if [ "$flag" = 1 ]; then
   assert_file_contains "$tmpdir/policy-only.nft" client_ipv6_egress 'policy-only flag enables boundary'
  else
   assert_file_not_contains "$tmpdir/policy-only.nft" client_ipv6_egress 'policy-only flag disables boundary'
  fi
 done
 # The live table is current: the supervisor's reload after startup must not log it again.
 nft() {
  [ "$1" = -f ] || return 0
  echo "nft:$1" >>"$events"
 }
 log() { echo "log:$*" >>"$events"; }
 reset_events
 service_reload
 assert_eq $'route\ndns' "$(cat "$events")" 'unchanged reload does not log Policy applied'
 # A policy-only setting saved before the reload is still applied and logged.
 fake_uci_set xraywrt.settings.dns_hijack 0
 reset_events
 service_reload
 assert_eq $'nft:-f\nroute\ndns\nlog:Policy applied (fake-ip)' "$(cat "$events")" 'changed DNS hijack setting applies and logs the policy'
)
pass 'policy-only flag apply skips core test and reload'

nested() {
	with_lock true
	[ "$LOCK_DEPTH" = 1 ] || fail "outer lock must survive nested release"
}
with_lock nested
assert_false "lock released after outer call" lock_busy
pass "lock is re-entrant"

# Network fetches must not hold the runtime lock (LuCI saves would time out).
load_modules fetch.sh subscription.sh config.sh
lock_seen=""
http_fetch() {
	lock_seen="$lock_seen ${LOCK_DEPTH:-0}"
	assert_false "network download leaves lock free" lock_busy
	mkdir -p "$(dirname "$2")"
	printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2"
}
config_install() {
	[ "${LOCK_DEPTH:-0}" -gt 0 ] || fail "config_install must run under the lock"
	echo '{"action":"saved"}'
}
cron_update() { :; }
subscription_metadata_from_headers() { echo '{}'; }
FETCH_HDR="$tmpdir/headers"
lists_urls() { :; }
SUBSCRIPTION_META_FILE="$tmpdir/etc/sub.json"
set_active_subscription https://sub.example/x
settings_load() { SUBSCRIPTION_URL=https://sub.example/x; SUBSCRIPTION_INTERVAL=1; LISTS_INTERVAL=1; }
subscription_update >/dev/null
assert_eq " 0" "$lock_seen" "subscription download runs without the lock"
pass "network fetch outside the lock"

# --- review fixes -----------------------------------------------------------
load_modules service.sh
policy_apply() { echo apply >>"$events"; }
policy_cleanup() { echo "cleanup marker=$([ -e "$RUNNING_MARKER" ] && echo yes || echo no)" >>"$events"; }
wait_for_ready() { :; }
settings_load() { :; }

# B: the running marker is gone before cleanup, so hotplug/reload cannot
# re-point DNS at a dying Xray.
reset_events
probe_count=0
probe_script="0"
WATCHDOG_FAILS=1
run_service 2>/dev/null || true
assert_eq apply "$(cat "$events")" "failure does not clean policy"
WATCHDOG_FAILS=3
pass "marker removed before cleanup"

# A: stop never waits on a busy lock longer than procd allows.
start_runtime_lock_holder "$RUNTIME_LOCK_FILE" "$tmpdir/holder.ready"
holder=$LOCK_HOLDER_PID
reset_events
start=$(date +%s)
probe_script="$(printf '1%.0s' {1..200})"
probe_count=0
( sleep 1; touch "$USER_STOP_FILE"; kill -TERM $$ ) &
run_service 2>/dev/null || true
elapsed=$(( $(date +%s) - start ))
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
[ "$elapsed" -lt 25 ] || fail "stop took ${elapsed}s with a busy lock (procd kills at 30s)"
assert_file_contains "$events" "cleanup" "cleanup still happens without the lock"
rm -f "$USER_STOP_FILE"
pass "stop does not wait on a busy lock"

# M: list upload paths cannot escape /tmp.
nested="/tmp/xraywrt-policy-list.$$.dir"
mkdir -p "$nested"
: >"$nested/x"
if lists_apply "$nested/x" "$nested/x" "$nested/x" 2>/dev/null; then fail "nested list path must be rejected"; fi
rm -rf "$nested"
pass "list path check"

# Lists saved from LuCI rebuild nft with the full settings (interfaces etc.).
(
	load_modules settings.sh
	SOURCE_INTERFACES=""
	fake_uci_set xraywrt.settings.source_network_interfaces br-custom
	service_ready() { return 0; }
	lists_install() { echo 1; }
	lists_update_remote() { :; }
	nft_apply() { echo "nft:$SOURCE_INTERFACES" >>"$events"; }
	reset_events
	lists_apply - /tmp/xraywrt-policy-list.b /tmp/xraywrt-policy-list.c >/dev/null
	assert_file_contains "$events" "nft:br-custom" "apply-lists must load settings before nft_apply"
)
pass "apply-lists loads settings"

# A partial list upload must reach the real nft_apply once, without rebuilding
# unchanged lists or making a separate nft delete/apply call.
(
 load_modules settings.sh lists.sh nft.sh
 setup_runtime_paths "$tmpdir/partial-lists"
 setup_list_paths "$tmpdir/partial-lists"
 lists_ensure_files
 fake_uci_reset
 printf 'profile-schema 1\nfake-enabled 0\nmode fake-ip\n' >"$PROFILE_FILE"
 service_ready() { return 0; }
 cron_update() { :; }
 ip() { return 0; }
 nft_active() { return 0; }
 nft() {
  [ "$1" != list ] || return 1
  printf '%s\n' "$*" >>"$tmpdir/partial-lists/nft.calls"
  assert_eq -f "$1" 'partial list apply uses one nft transaction'
  cp "$2" "$tmpdir/partial-lists/applied.nft"
 }
 settings_load
 nft_apply
 : >"$tmpdir/partial-lists/nft.calls"
 for kind in rules direct_src; do
  cp "$(lists_file "$kind")" "$tmpdir/partial-lists/$kind.before"
 done
 partial_upload="/tmp/xraywrt-policy-list.partial.$$"
 trap 'rm -f "$partial_upload"' EXIT
 printf '192.168.1.99\n' >"$partial_upload"
 lists_apply - "$partial_upload" - >"$tmpdir/partial-lists/result.json"
 assert_eq true "$(jq -r .changed "$tmpdir/partial-lists/result.json")" 'partial list upload reports a change'
 assert_eq "-f $PKG_TMP_DIR/nft/ruleset.nft" "$(cat "$tmpdir/partial-lists/nft.calls")" 'partial list apply calls nft -f exactly once'
 assert_file_contains "$tmpdir/partial-lists/applied.nft" 'proxy_src { 192.168.1.99 }' 'single transaction includes updated device list'
 for kind in rules direct_src; do
  assert_true "partial apply leaves $kind unchanged" cmp -s "$(lists_file "$kind")" "$tmpdir/partial-lists/$kind.before"
 done
 assert_false 'partial upload removed' test -e "$partial_upload"
)
pass 'partial list apply runs nft -f once'

# Keep the core alive through degradation and recovery, then end with a dead core.
load_modules service.sh
WATCHDOG_FAILS=3
WATCHDOG_INTERVAL=0.01
probe_count=0
probe_script=00010111000
service_recovery_schedule() {
 policy_reapply_ready && rm -f "$DEGRADED_FILE" "$LAST_ERROR_FILE"
}
wait_for_ready() { :; }
settings_load() { :; }
policy_cleanup() {
 if [ "$probe_count" = 3 ]; then
  assert_true 'degraded visible before policy cleanup' test -f "$DEGRADED_FILE"
 fi
 echo "cleanup:$([ -e "$RUNNING_MARKER" ] && echo yes || echo no)" >>"$events"
}
policy_apply() { echo apply >>"$events"; }
dns_probe() {
 probe_count=$((probe_count + 1))
 if [ "$probe_count" = 2 ]; then
  assert_eq fail "$(cat "$HEALTH_FILE")" "failed probe written"
 fi
 if [ "$probe_count" = 4 ]; then
  exec 8<"$HEALTH_FILE"
  assert_true "degraded file created" test -f "$DEGRADED_FILE"
  assert_false "degraded marker absent before recovery" test -e "$RUNNING_MARKER"
 fi
 if [ "$probe_count" = 5 ]; then
  assert_eq fail "$(cat <&8)" 'health publication replaces inode'
  exec 8<&-
  assert_eq ok "$(cat "$HEALTH_FILE")" "successful probe written"
  assert_true 'one good probe leaves degraded policy' test -f "$DEGRADED_FILE"
  assert_eq apply "$(cat "$events")" 'f,f,f,ok,f does not reapply'
 fi
 if [ "$probe_count" = 8 ]; then
  assert_true 'two consecutive good probes leave degraded policy' test -f "$DEGRADED_FILE"
  assert_eq apply "$(cat "$events")" 'failure resets recovery counter'
 fi
 if [ "$probe_count" = 9 ]; then
  assert_false "recovery clears degraded file" test -e "$DEGRADED_FILE"
  assert_false "ready clears last error" test -e "$LAST_ERROR_FILE"
  assert_true "recovery restores marker" test -e "$RUNNING_MARKER"
 fi
 [ "$probe_count" != 11 ] || kill -9 "$pid"
 [ "$(printf '%s' "$probe_script" | cut -c"$probe_count")" = 1 ]
}
reset_events
rc=0
run_service 2>"$tmpdir/watchdog.err" || rc=$?
assert_eq 1 "$rc" "dead core exits for respawn"
assert_eq 11 "$probe_count" "loop continues after three consecutive good probes"
assert_false "exit removes health" test -e "$HEALTH_FILE"
assert_false "exit removes degraded" test -e "$DEGRADED_FILE"
assert_eq "Xray exited unexpectedly" "$(cat "$LAST_ERROR_FILE")" "watchdog error recorded"
assert_eq $'apply\napply' "$(cat "$events")" "only recovery reapplies"
pass "watchdog degrades in place and restores policy and marker"

exec 9>>"$tmpdir/init-inherited.flock"
source_init_xraywrt_lib
assert_false "init script closes inherited fd 9 before procd" test -e "/proc/$$/fd/9"
PKG_STATE_DIR="$tmpdir/run"
LAST_ERROR_FILE="$tmpdir/last_error"
USER_STOP_FILE="$tmpdir/stopped"
SKIP_START_FILE="$tmpdir/skip-start"
XRAYWRT_CLI="$tmpdir/cli"
printf '#!/bin/sh\nexit 0\n' >"$XRAYWRT_CLI"
chmod +x "$XRAYWRT_CLI"
procd_open_instance() { :; }
procd_set_param() { :; }
procd_close_instance() { :; }
stop_service
assert_true "Stop creates sticky flag" test -f "$USER_STOP_FILE"
start_service
assert_false "Start clears sticky flag" test -f "$USER_STOP_FILE"
old_umask="$(umask)"
umask 022
for action in stop_service start_service; do
 PKG_STATE_DIR="$tmpdir/init-state-$action"
 USER_STOP_FILE="$PKG_STATE_DIR/stopped"
 "$action"
 assert_eq 700 "$(stat -c %a "$PKG_STATE_DIR")" "init $action creates the state directory private"
done
umask "$old_umask"
PKG_STATE_DIR="$tmpdir/run"
USER_STOP_FILE="$tmpdir/stopped"
printf '#!/bin/sh\necho "Error: Invalid lists_interval: x" >&2\necho "Invalid lists_interval: x" >"%s"\nexit 1\n' "$LAST_ERROR_FILE" >"$XRAYWRT_CLI"
logger() { printf '%s\n' "$*" >>"$tmpdir/prepare.log"; }
if start_service 2>"$tmpdir/prepare.err"; then fail 'invalid prepare must fail'; fi
assert_file_contains "$tmpdir/prepare.err" 'Invalid lists_interval: x' 'prepare reason visible on stderr'
assert_file_contains "$tmpdir/prepare.log" 'Invalid lists_interval: x' 'prepare reason logged'
assert_eq 'Invalid lists_interval: x' "$(cat "$LAST_ERROR_FILE")" 'prepare error strips prefix'
assert_false 'failed prepare removes temporary file' test -e "$LAST_ERROR_FILE.tmp.$$"
# A Start while the supervisor prepares after boot fails on the lock, not on the configuration.
printf '#!/bin/sh\necho "The router is busy with another task (process 7). Try again in a minute. [E:runtime_busy]" >"%s"\nexit 1\n' "$LAST_ERROR_FILE" >"$XRAYWRT_CLI"
: >"$tmpdir/prepare.log"
if start_service 2>"$tmpdir/prepare.err"; then fail 'busy prepare must fail'; fi
assert_eq '-p daemon.err -t xraywrt Start failed: The router is busy with another task (process 7). Try again in a minute. [E:runtime_busy]' "$(cat "$tmpdir/prepare.log")" 'busy Start logs only the real reason'
printf '#!/bin/sh\necho "XrayWRT could not start. See the system log. [E:service_start]" >"%s"\nexit 1\n' "$LAST_ERROR_FILE" >"$XRAYWRT_CLI"
if start_service 2>"$tmpdir/prepare.err"; then fail 'empty prepare failure must fail'; fi
assert_eq 'XrayWRT could not start. See the system log. [E:service_start]' "$(cat "$LAST_ERROR_FILE")" 'empty prepare error has fallback'
assert_file_contains "$tmpdir/prepare.err" 'XrayWRT could not start. See the system log.' 'fallback visible on stderr'
printf '#!/bin/sh\nexit 0\n' >"$XRAYWRT_CLI"
start_service
assert_false 'successful prepare clears error' test -e "$LAST_ERROR_FILE"
assert_false 'successful prepare clears temporary file' test -e "$LAST_ERROR_FILE.tmp.$$"
pass 'prepare last error'
assert_false 'old refresh command removed from runtime' grep -R -E 'dns[-_]refresh' "$ROOT_DIR/rootfs"
pass 'old refresh command removed'

# Execute the actual renamed CLI dispatch with the real DNS/nft apply functions.
(
 load_modules settings.sh lists.sh nft.sh dns.sh
 setup_runtime_paths "$tmpdir/refresh"
 RUNNING_MARKER="$PKG_STATE_DIR/running"
 RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
 setup_list_paths "$tmpdir/refresh"
 lists_ensure_files
 fake_uci_reset
 fake_uci_set dhcp.cfg01 dnsmasq
 fake_uci_set dhcp.cfg01.confdir "$tmpdir/refresh/dnsmasq.d"
 DNS_AUTO_RESOLVFILE="$tmpdir/refresh/resolv"
 printf 'nameserver 10.0.0.1\n' >"$DNS_AUTO_RESOLVFILE"
 touch "$RUNNING_MARKER"
 service_running() { return 0; }
 routes="$tmpdir/refresh/routes"
 printf '2001:db8:1::/64 dev br-lan\n' >"$routes"
 ip() { [ "$*" != '-6 route show table main' ] || cat "$routes"; return 0; }
 nft_active() { return 0; }
 nft() { [ "$1" != list ] || return 1; echo "$*" >>"$tmpdir/refresh/nft.calls"; }
 dns_restart_dnsmasq() { echo restart >>"$tmpdir/refresh/restarts"; }
 route_setup() { :; }
 runtime_refresh() { echo refresh >>"$tmpdir/refresh/runtime.calls"; }
 # Observe settings reload under the runtime lock, without replacing apply.
 eval "$(declare -f settings_load | sed '1s/settings_load/refresh_settings_load/')"
 settings_load() {
  [ "${LOCK_DEPTH:-0}" = 1 ] || fail 'net-refresh must load settings under lock'
  refresh_settings_load
 }
 sed '/^LIB=/,/xraywrt_load_modules.*exit 1/d' "$ROOT_DIR/rootfs/usr/bin/xraywrt" >"$tmpdir/refresh/cli.sh"
 NET_REFRESH_DELAY=0
 declare -F net_refresh_coalesced >/dev/null || fail 'CLI coalescer missing'
 eval "$(declare -f net_refresh_coalesced | sed '1s/net_refresh_coalesced/refresh_coalesced_real/')"
 net_refresh_coalesced() {
  echo coalesced >>"$tmpdir/refresh/coalesced.calls"
  refresh_coalesced_real
 }
 refresh_cli() { ( set -- net-refresh; source "$tmpdir/refresh/cli.sh"; ); }
 mkdir -p "${PROFILE_FILE%/*}"
 printf 'profile-schema 1\nfake-enabled 0\nuses-wan-dns\n' >"$PROFILE_FILE"
 refresh_cli
 refresh_cli
 assert_eq 1 "$(wc -l <"$tmpdir/refresh/nft.calls" | tr -d ' ')" 'unchanged refresh skips nft -f'
 assert_eq 1 "$(wc -l <"$tmpdir/refresh/restarts" | tr -d ' ')" 'unchanged refresh skips dnsmasq restart'
 printf '2001:db8:2::/64 dev br-guest\n' >>"$routes"
 refresh_cli
 assert_eq 3 "$(wc -l <"$tmpdir/refresh/coalesced.calls" | tr -d ' ')" 'CLI dispatches through coalescer'
 assert_eq 2 "$(wc -l <"$tmpdir/refresh/nft.calls" | tr -d ' ')" 'new route calls nft -f once'
 assert_eq 1 "$(wc -l <"$tmpdir/refresh/restarts" | tr -d ' ')" 'new route does not restart dnsmasq'
 assert_eq 1 "$(wc -l <"$tmpdir/refresh/runtime.calls" | tr -d ' ')" 'route change does not regenerate the config'
 printf 'nameserver 10.0.0.2\n' >"$DNS_AUTO_RESOLVFILE"
 refresh_cli
 assert_eq 2 "$(wc -l <"$tmpdir/refresh/runtime.calls" | tr -d ' ')" 'WAN DNS change regenerates the config'
 printf 'nameserver 10.0.0.3\n' >"$DNS_AUTO_RESOLVFILE"
 printf 'profile-schema 1\nfake-enabled 0\ndns-upstream\n' >"$PROFILE_FILE"
 refresh_cli
 assert_eq 2 "$(wc -l <"$tmpdir/refresh/runtime.calls" | tr -d ' ')" 'config without WAN DNS is not regenerated'
)
pass 'refresh is idempotent'

for candidate_kind in same changed rejected; do
 (
  PKG_TMP_DIR="$tmpdir/tmp"
  RUNTIME_CONFIG="$tmpdir/reload.json"
  PROFILE_FILE="$tmpdir/reload.profile"
  CONFIG_OK_FILE="$tmpdir/reload.config.ok"
  CONFIG_ERR_FILE="$tmpdir/reload.config.err"
  SUPERVISOR_PID_FILE="$tmpdir/reload.supervisor.pid"
  echo "$$" >"$SUPERVISOR_PID_FILE"
  service_running() { return 0; }
  service_ready() { return 0; }
  settings_load() { :; }
  cron_update() { :; }
  xray_config_generate() {
   assert_eq "$XRAY_CONFIG" "$1" 'reload generates from installed config'
   printf '%s runtime\n' "$candidate_kind" >"$2"
   printf 'candidate profile\n' >"$2.profile"
  }
  xray_config_key() { return 1; }
  xray_config_test() {
   echo test >>"$events"
   CONFIG_TEST_OUTPUT='candidate rejected'
   [ "$candidate_kind" != rejected ]
  }
  core_restart() { echo restart >>"$events"; }
  policy_apply() { echo apply >>"$events"; }
  printf 'same runtime\n' >"$RUNTIME_CONFIG"
  geodata_snapshot
  printf 'previous profile\n' >"$PROFILE_FILE"
  printf 'previous check\n' >"$CONFIG_ERR_FILE"
  rm -f "$CONFIG_OK_FILE"
  reset_events
  rc=0
  service_reload || rc=$?
  if [ "$candidate_kind" = rejected ]; then
   assert_eq 1 "$rc" 'rejected candidate fails reload'
   assert_eq test "$(cat "$events")" 'rejected candidate tested without restart or policy apply'
   assert_eq 'same runtime' "$(cat "$RUNTIME_CONFIG")" 'rejected candidate preserves runtime'
   assert_eq 'previous profile' "$(cat "$PROFILE_FILE")" 'rejected candidate preserves profile'
   assert_eq 'candidate rejected' "$(cat "$CONFIG_ERR_FILE")" 'rejected candidate records failed check'
   assert_false 'rejected candidate does not record success' test -e "$CONFIG_OK_FILE"
  else
   assert_eq 0 "$rc" 'candidate reload succeeds'
   assert_eq 'candidate profile' "$(cat "$PROFILE_FILE")" 'candidate profile installed'
   if [ "$candidate_kind" = same ]; then
    assert_eq apply "$(cat "$events")" 'same candidate no test or restart, policy applied once'
    assert_eq 'previous check' "$(cat "$CONFIG_ERR_FILE")" 'same candidate preserves last check'
    assert_false 'same candidate does not record a new check' test -e "$CONFIG_OK_FILE"
   else
    assert_eq $'test\nrestart\napply' "$(cat "$events")" 'changed candidate tested and the core restarted once'
    assert_eq 'changed runtime' "$(cat "$RUNTIME_CONFIG")" 'changed candidate installed'
    assert_true 'changed candidate records successful check' test -f "$CONFIG_OK_FILE"
    assert_false 'successful check clears old error' test -e "$CONFIG_ERR_FILE"
   fi
  fi
  assert_false 'reload removes candidate config' test -e "$PKG_TMP_DIR/config.candidate.json"
  assert_false 'reload removes candidate profile' test -e "$PKG_TMP_DIR/config.candidate.json.profile"
 )
 pass "$candidate_kind candidate reload"
done

# Spec 9.3 step 1: the same generation key only re-applies the policy.
(
 PKG_TMP_DIR="$tmpdir/tmp"
 RUNTIME_CONFIG="$tmpdir/reload.json"
 PROFILE_FILE="$tmpdir/reload.profile"
 printf 'live runtime\n' >"$RUNTIME_CONFIG"
 geodata_snapshot
 printf 'live profile\n' >"$PROFILE_FILE"
 service_ready() { return 0; }
 settings_load() { :; }
 cron_update() { :; }
 xray_config_key() { echo key-1; }
 xray_config_generate() { fail 'same inputs must not generate'; }
 policy_apply() { echo apply >>"$events"; }
 runtime_config_key_store key-1
 reset_events
 service_reload
 assert_eq apply "$(cat "$events")" 'same inputs only apply policy'
 xray_config_key() { echo key-2; }
 xray_config_generate() { echo generate >>"$events"; cp "$RUNTIME_CONFIG" "$2"; cp "$PROFILE_FILE" "$2.profile"; }
 reset_events
 service_reload
 assert_eq $'generate\napply' "$(cat "$events")" 'new inputs regenerate'
 assert_eq key-2 "$(cat "$RUNTIME_CONFIG.inputs")" 'new inputs remembered'
)
pass 'reload skips generation for the same inputs'

(
 PKG_TMP_DIR="$tmpdir/tmp"
 RUNTIME_CONFIG="$tmpdir/reload.json"
 PROFILE_FILE="$tmpdir/reload.profile"
 CONFIG_OK_FILE="$tmpdir/reload.config.ok"
 CONFIG_ERR_FILE="$tmpdir/reload.config.err"
 SUPERVISOR_PID_FILE="$tmpdir/reload.supervisor.pid"
 echo "$$" >"$SUPERVISOR_PID_FILE"
 service_running() { return 0; }
 service_ready() { return 0; }
 settings_load() { :; }
 cron_update() { :; }
 policy_apply() { :; }
 xray_config_generate() {
  printf 'new runtime\n' >"$2"
  printf 'new profile\n' >"$2.profile"
 }
 xray_config_key() { return 1; }
 xray_config_test() { return 0; }
 printf 'previous runtime\n' >"$RUNTIME_CONFIG"
 printf 'previous profile\n' >"$PROFILE_FILE"
 cp "$RUNTIME_CONFIG" "$tmpdir/runtime.before"
 cp "$PROFILE_FILE" "$tmpdir/profile.before"
 previous_kept=0
 # The new runtime does not start; the restored one does.
 core_restart() {
  if cmp -s "$RUNTIME_CONFIG" "$tmpdir/runtime.before"; then
   echo restored >>"$tmpdir/restarts"
   return 0
  fi
  cmp -s "$RUNTIME_CONFIG.prev" "$tmpdir/runtime.before" && previous_kept=1
  return 1
 }
 rc=0
 service_reload 2>"$tmpdir/reload.err" || rc=$?
 assert_eq 1 "$rc" 'reload failure reported'
 assert_eq 1 "$previous_kept" 'previous runtime kept until the core restart'
 assert_eq restored "$(cat "$tmpdir/restarts")" 'previous runtime restarted'
 assert_true 'runtime rolled back' cmp -s "$RUNTIME_CONFIG" "$tmpdir/runtime.before"
 assert_true 'profile rolled back' cmp -s "$PROFILE_FILE" "$tmpdir/profile.before"
 assert_file_contains "$tmpdir/reload.err" 'new config failed to start, previous restored' 'reload failure logged'
 core_restart() { return 0; }
 service_reload
 assert_eq 'new runtime' "$(cat "$RUNTIME_CONFIG")" 'successful reload installs runtime'
 assert_eq 'new profile' "$(cat "$PROFILE_FILE")" 'successful reload installs profile'
 assert_false 'success removes previous runtime' test -e "$RUNTIME_CONFIG.prev"
 assert_false 'success removes previous profile' test -e "$PROFILE_FILE.prev"

 for missing in profile both; do
  rm -f "$PROFILE_FILE"
  [ "$missing" != both ] || rm -f "$RUNTIME_CONFIG"
  core_restart() { return 0; }
  rc=0
  service_reload 2>"$tmpdir/reload.err" || rc=$?
  assert_eq 0 "$rc" "reload succeeds with missing $missing"
  assert_eq 'new profile' "$(cat "$PROFILE_FILE")" 'reload installs missing profile'
  assert_eq 'new runtime' "$(cat "$RUNTIME_CONFIG")" 'reload installs runtime'

  printf 'previous runtime\n' >"$RUNTIME_CONFIG"
  rm -f "$PROFILE_FILE"
  [ "$missing" != both ] || rm -f "$RUNTIME_CONFIG"
  core_restart() { return 1; }
  rc=0
  service_reload 2>"$tmpdir/reload.err" || rc=$?
  assert_eq 1 "$rc" "reload failure with missing $missing reported"
  assert_false 'rollback leaves no stray profile' test -e "$PROFILE_FILE"
  if [ "$missing" = both ]; then
   assert_false 'rollback leaves no stray runtime' test -e "$RUNTIME_CONFIG"
  else
   assert_eq 'previous runtime' "$(cat "$RUNTIME_CONFIG")" 'rollback restores existing runtime'
  fi
 done
)
pass 'reload rollback'

(
 # No core in the fixture: keep the hourly core repair out of these ticks.
 package_update() { :; }
 settings_load() { LISTS_INTERVAL=0; }
 subscription_due() { return 0; }
 subscription_update() { err 'subscription failed'; return 1; }
 assert_false 'auto-update reports subscription failure' auto_update 2>"$tmpdir/auto.err"
 subscription_due() { return 1; }
 settings_load() { LISTS_INTERVAL=1; }
 lists_urls() { echo https://list.example/x; }
 lists_update_remote() { echo changed; return 1; }
 service_ready() { return 0; }
 nft_apply() { echo applied >"$tmpdir/auto-applied"; }
 assert_false 'auto-update reports partial list failure' auto_update
 assert_true 'partial changed lists still applied' test -f "$tmpdir/auto-applied"
 lists_update_remote() { echo changed; }
 nft_apply() { return 1; }
 assert_false 'auto-update reports policy failure' auto_update
 service_ready() { return 1; }
 auto_update || fail 'stopped service is not an automatic update failure'
)
pass 'auto-update accumulates update and apply failures'

start_test_supervisor() {
 local dir="$1" body="$2" name paths=""
 mkdir -p "$dir/run"
 PKG_STATE_DIR="$dir/run"
 RUNTIME_LOCK_FILE="$dir/run/lock"
 SERVICE_PID_FILE="$dir/run/xray.pid"
 SUPERVISOR_PID_FILE="$dir/run/supervisor.pid"
 RESTART_RESULT_FILE="$dir/run/restart.result"
 RUNNING_MARKER="$dir/run/running"
 LAST_ERROR_FILE="$dir/run/last_error"
 HEALTH_FILE="$dir/run/health"
 DEGRADED_FILE="$dir/run/degraded"
 RUNTIME_CONFIG="$dir/runtime.json"
 XRAY_BIN="$dir/core"
 cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$RUNTIME_CONFIG"
 printf '#!/bin/sh\necho "$*" >>"%s/spawns"\nexec sleep 30\n' "$dir" >"$XRAY_BIN"
 chmod +x "$XRAY_BIN"
 # The supervisor re-reads constants.sh; hand it the same paths.
 for name in PKG_STATE_DIR RUNTIME_LOCK_FILE SERVICE_PID_FILE SUPERVISOR_PID_FILE RESTART_RESULT_FILE \
  RUNNING_MARKER LAST_ERROR_FILE HEALTH_FILE DEGRADED_FILE RUNTIME_CONFIG XRAY_BIN; do
  paths="$paths$name='${!name}'
"
 done
 SUP="$dir" PATHS="$paths" ash -c '
  for m in constants helpers validate geodata service; do . "$XRAYWRT_LIB_DIR/$m.sh"; done
  eval "$PATHS"
  core_package_installed() { :; }
  WATCHDOG_INTERVAL=0.2
  settings_load() { :; }
  policy_reapply_ready() { :; }
  policy_cleanup() { :; }
  nft_fw4_input_cleanup() { :; }
  dns_probe() { return 0; }
  wait_for_ready() { :; }
  eval "$1"
  run_service
 ' ash "$body" 2>"$dir/err" &
 supervisor=$!
 wait_until 250 test -s "$SUPERVISOR_PID_FILE" || fail 'supervisor did not publish its pid'
}

# Spec 9.3: core_restart asks the real supervisor (SIGUSR1) to restart Xray
# on the published runtime and reports whether it became ready.
(
 # Earlier in-shell run_service calls leave USR1 ignored, which the
 # supervisor would inherit and could not trap.
 trap - USR1
 sup="$tmpdir/supervisor"
 start_test_supervisor "$sup" 'wait_for_ready() { [ ! -f "$SUP/fail-ready" ]; }'
 assert_eq "$supervisor" "$(cat "$SUPERVISOR_PID_FILE")" 'supervisor publishes its pid'
 wait_until 250 test -s "$SERVICE_PID_FILE" || fail 'core did not publish its pid'
 first="$(cat "$SERVICE_PID_FILE")"
 assert_true 'core pid is numeric' is_uint "$first"
 assert_true 'restart of a ready core succeeds' core_restart
 assert_eq 2 "$(wc -l <"$sup/spawns" | tr -d ' ')" 'restart spawns the core again'
 assert_eq "run -c $RUNTIME_CONFIG" "$(tail -n1 "$sup/spawns")" 'restart runs the published runtime'
 assert_false 'old core stopped' kill -0 "$first" 2>/dev/null
 touch "$sup/fail-ready"
 assert_false 'restart of a core that is not ready fails' core_restart
 assert_false 'restart result consumed' test -e "$RESTART_RESULT_FILE"
 kill -TERM "$supervisor"
 wait "$supervisor" || fail 'supervisor stops cleanly'
 assert_false 'stop removes the supervisor pid' test -e "$SUPERVISOR_PID_FILE"
 assert_false 'core_restart needs a live supervisor' core_restart
)
pass 'core_restart through the supervisor'

# Spec 9.2: a late USR1 (core_restart) during stop must not kill the
# supervisor before its cleanup.
(
 trap - USR1
 sup="$tmpdir/late-usr1"
 start_test_supervisor "$sup" '
  policy_cleanup() { kill -USR1 $$; kill -TERM $$; }
  log() { [ "$*" != "XrayWRT stopped" ] || touch "$SUP/cleaned"; }
 '
 kill -TERM "$supervisor"
 rc=0
 wait "$supervisor" || rc=$?
 assert_eq 0 "$rc" 'late USR1 or a second TERM does not kill the stopping supervisor'
 assert_true 'stop cleanup completed' test -f "$sup/cleaned"
 assert_false 'stop removes the supervisor pid' test -e "$SUPERVISOR_PID_FILE"
)
pass 'stop ignores a late restart request'
