#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
# Stop pressed while a job waits for the supervisor: not a failed restart, so no config rollback.
STOP_DIR="$tmpdir" ash -s <<'ASH'
set -eu
for m in constants helpers validate settings geodata xray-config lists dns config xray-api service; do . "$XRAYWRT_LIB_DIR/$m.sh"; done
SUPERVISOR_PID_FILE="$STOP_DIR/sup" RESTART_RESULT_FILE="$STOP_DIR/result" USER_STOP_FILE="$STOP_DIR/stopped" CORE_READY_WAIT=3
sleep 30 & sup=$!
trap '' USR1
echo "$sup" >"$SUPERVISOR_PID_FILE"
: >"$USER_STOP_FILE"
core_restart
rm -f "$USER_STOP_FILE"
sleep 30 & echo $! >"$SUPERVISOR_PID_FILE"
if core_restart; then echo "silent supervisor must still fail" >&2; exit 1; fi
kill "$sup" $(cat "$SUPERVISOR_PID_FILE") 2>/dev/null || :
# The supervisor exits without an answer (Restart pressed): the wait ends with it.
CORE_READY_WAIT=20
sleep 30 & sup=$!
echo "$sup" >"$SUPERVISOR_PID_FILE"
( sleep 1; kill -9 "$sup" ) &
t0=$(date +%s)
if core_restart; then echo "a dead supervisor must fail the restart" >&2; exit 1; fi
[ $(($(date +%s) - t0)) -le 4 ] || { echo "core_restart kept polling a dead supervisor" >&2; exit 1; }
CORE_READY_WAIT=3
# The supervisor aborted its readiness wait on Stop and wrote "fail" first: still not a failed restart.
rm -f "$USER_STOP_FILE"
( trap ': >"$USER_STOP_FILE"; echo fail >"$RESTART_RESULT_FILE"' USR1; : >"$STOP_DIR/sup-ready"; while :; do sleep 0.1; done ) & sup=$!
echo "$sup" >"$SUPERVISOR_PID_FILE"
i=0; while [ ! -f "$STOP_DIR/sup-ready" ] && [ $i -lt 250 ]; do sleep 0.02; i=$((i+1)); done
[ -f "$STOP_DIR/sup-ready" ] || { kill "$sup" 2>/dev/null; echo "fake supervisor never became ready" >&2; exit 1; }
core_restart || { kill "$sup" 2>/dev/null; echo "fail answer after Stop must not be a failed restart" >&2; exit 1; }
kill "$sup" 2>/dev/null || :
ASH
pass "stop during a core restart is not a failed restart"

# The real CLI, job module, init script and supervisor; rc.common and procd are stubs: one lock
# around every init action (procd_lock), and an instance that is not respawned.
T="$tmpdir/box"
mkdir -p "$T/run" "$T/tmp"
cp -R "$XRAYWRT_LIB_DIR" "$T/lib"
cp "$ROOT_DIR/rootfs/usr/bin/xraywrt" "$T/xraywrt"
sed "s|/usr/lib/xraywrt/|$T/lib/|; 1d" "$ROOT_DIR/rootfs/etc/init.d/xraywrt" >"$T/init.body"
sed -i "s|/etc/init.d/xraywrt|$T/init|g" "$T/xraywrt" "$T/lib/job.sh"
sed -i "s|/usr/bin/xraywrt|$T/xraywrt|g; s|\"/var/run/xraywrt\"|\"$T/run\"|; s|^PKG_TMP_DIR=.*|PKG_TMP_DIR=\"$T/tmp\"|; s|^SKIP_START_FILE=.*|SKIP_START_FILE=\"$T/skip\"|" \
	"$T/lib/constants.sh" "$T/lib/job.sh"
export STOP_BOX="$T" XRAYWRT_LIB_DIR="$T/lib"
cat >>"$T/lib/service.sh" <<'S'
settings_ensure_generated() { :; }
settings_load() { :; }
subscription_recover() { :; }
migrate() { :; }
runtime_dirs_init() { :; }
cron_update() { :; }
balancer_overrides_apply() { :; }
service_reload() { :; }
dns_probe() { :; }
watchdog_observatory_ok() { :; }
policy_apply() { : >"$STOP_BOX/policy"; }
policy_cleanup() { rm -f "$STOP_BOX/policy"; }
core_spawn() { sleep 49 9>&- & pid=$!; echo "$pid" >"$SERVICE_PID_FILE"; }
wait_for_ready() { :; }
service_pid() { cat "$SERVICE_PID_FILE" 2>/dev/null; }
# A slow download: a child, like curl, that inherits the lock.
runtime_config_build() {
	echo partial >"$1"
	mkdir -p "$GEODATA_TMP_DIR/assets"
	echo x >>"$STOP_BOX/building"
	[ ! -f "$STOP_BOX/slow" ] || ( sleep 47; : )
	echo complete >"$1"
}
S
cat >"$T/init" <<'I'
#!/bin/ash
action="$1"
procd_open_instance() { :; }
procd_set_param() { :; }
procd_close_instance() {
	"$STOP_BOX/xraywrt" run-service 7>&- </dev/null >/dev/null 2>&1 &
	echo $! >"$STOP_BOX/instance"
}
. "$STOP_BOX/init.body"
# rc.common takes procd_lock after it has loaded the script.
exec 7>>"$STOP_BOX/procd.lock"
flock 7
do_stop() { stop_service; kill "$(cat "$STOP_BOX/instance")" 2>/dev/null; service_stopped; }
case "$action" in
stop) do_stop ;;
start) start_service ;;
restart) do_stop; start_service ;;
esac
I
chmod +x "$T/init" "$T/xraywrt"

wait_until() { # <seconds> <command...>
	local end=$((SECONDS + $1))
	shift
	until "$@"; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 0.1; done
}
lock_free() { ( exec 9>>"$T/$1"; flock -n 9 ); }
no_download() { ! pgrep -f '^sleep 47$' >/dev/null; }
idle() { no_download && lock_free procd.lock && lock_free run/runtime.flock; }
begin() { # a slow <command...> that has reached its download; the policy is in place
	rm -rf "$T/building" "$T/run/stopped"
	: >"$T/policy"
	: >"$T/slow"
	"$@" 9>&- >/dev/null 2>&1 &
	wait_until 10 test -s "$T/building" || fail "$*: the preparation did not start"
}
supervised() { pgrep -f "^/bin/ash $T/xraywrt run-service\$" >/dev/null; }
unsupervised() { ! supervised; }
assert_stopped() {
	wait_until 6 idle || fail "$1: the preparation or a lock survived Stop"
	wait_until 6 unsupervised || fail "$1: the supervisor survived Stop"
	assert_false "$1: the policy is gone" test -e "$T/policy"
	assert_true "$1: stays stopped" test -f "$T/run/stopped"
	assert_false "$1: no error is shown" test -e "$T/run/last_error"
	assert_false "$1: no partial config" test -e "$T/tmp/config.json"
	assert_false "$1: no downloads in RAM" test -e "$T/tmp/geodata"
}
trap 'pkill -f "^/bin/ash $T/" || :; pkill -f "^sleep 4[79]\$" || :; rm -rf "$tmpdir"' EXIT

for op in 'init start' 'init restart' 'xraywrt job-start service restart'; do
	# shellcheck disable=SC2086
	begin "$T/"$op
	assert_true "$op keeps the policy while it prepares" test -f "$T/policy"
	since=$SECONDS
	assert_eq '{}' "$("$T/xraywrt" stop-now)" "stop-now answers during $op"
	assert_true "stop-now answers at once during $op" test $((SECONDS - since)) -le 2
	assert_stopped "Stop during $op"
	pass "Stop during a slow $op"
done

rm -f "$T/slow"
"$T/init" start
wait_until 10 test -f "$T/run/running" || fail 'Start after Stop does not become ready'
assert_eq complete "$(cat "$T/tmp/config.json")" 'Start after a killed preparation builds the config again'
assert_false 'Start takes the stop file' test -e "$T/run/stopped"
assert_true 'Start applies the policy' test -f "$T/policy"
"$T/init" stop
assert_false 'Stop removes the policy' test -e "$T/policy"
assert_false 'Stop ends the supervisor' supervised
pass 'Start after Stop, then Stop of a running service'
