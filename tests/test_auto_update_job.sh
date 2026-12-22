#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
cp -R "$XRAYWRT_LIB_DIR" "$tmpdir/lib"
export XRAYWRT_LIB_DIR="$tmpdir/lib" AUTO_JOB_TEST_DIR="$tmpdir"
cat >>"$tmpdir/lib/constants.sh" <<'CONSTANTS'
PKG_STATE_DIR="$AUTO_JOB_TEST_DIR/run"
JOBS_DIR="$PKG_STATE_DIR/jobs"
SUBSCRIPTION_ERROR_FILE="$PKG_STATE_DIR/subscription.error"
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
SUBSCRIPTION_META_FILE="$AUTO_JOB_TEST_DIR/subscription.json"
UPDATE_STATE="$AUTO_JOB_TEST_DIR/update.json"
XRAY_BIN="$AUTO_JOB_TEST_DIR/xray"
CORE_VERSION_CACHE="$PKG_STATE_DIR/core.version"
SERVICE_PID_FILE="$PKG_STATE_DIR/xray.pid"
XRAY_CONFIG="$AUTO_JOB_TEST_DIR/config.json"
RULES_FILE="$AUTO_JOB_TEST_DIR/rules.txt"
CONSTANTS
# A healthy router outside the 04 hour, checked just now: no package work is due.
healthy() {
 printf '#!/bin/sh\necho "Xray 26.11.1 (Xray)"\n' >"$tmpdir/xray"
 chmod +x "$tmpdir/xray"
 state_age 0 0
}
# state_age <hours since the last check> <hours since the last success>
state_age() {
 local now
 now="$(date +%s)"
 printf '{"last_check":%s,"last_success":%s}\n' "$((now - $1 * 3600))" "$((now - $2 * 3600))" >"$tmpdir/update.json"
}
cp "$ROOT_DIR/rootfs/usr/bin/xraywrt" "$tmpdir/xraywrt"
sed -i '2i [ "${1:-}" != job-run ] || echo spawned >>"$AUTO_JOB_TEST_DIR/spawns"' "$tmpdir/xraywrt"
sed -i "s|/usr/bin/xraywrt job-run|$tmpdir/xraywrt job-run|g" "$tmpdir/lib/job.sh"
sed -i "s|/usr/bin/xraywrt-json|$(command -v xraywrt-json)|g" "$tmpdir/lib/job.sh"
chmod +x "$tmpdir/xraywrt"
mkdir -p "$tmpdir/bin"
cat >"$tmpdir/bin/logger" <<'LOGGER'
#!/bin/sh
echo "$*" >>"$AUTO_JOB_TEST_DIR/log"
LOGGER
cat >"$tmpdir/bin/date" <<DATE
#!/bin/sh
[ "\$1" != +%H ] || { echo "\${AUTO_TEST_HOUR:-05}"; exit; }
exec $(command -v date) "\$@"
DATE
chmod +x "$tmpdir/bin/logger" "$tmpdir/bin/date"
healthy
export PATH="$tmpdir/bin:$PATH"
cat >>"$tmpdir/lib/service.sh" <<'SERVICE'
settings_load() {
 SUBSCRIPTION_URL="${AUTO_TEST_SUB_URL-https://sub.example/config}"
 LISTS_INTERVAL="${AUTO_TEST_LISTS_INTERVAL:-0}"
}
settings_subscription_interval() { echo "${AUTO_TEST_SUB_INTERVAL:-1}"; }
lists_source() {
 [ "$1" != dst ] || printf '%s\n' "${AUTO_TEST_LIST_URL:-}"
 return 0
}
auto_update() {
 [ ! -e /proc/$$/fd/8 ] && [ ! -e /proc/$$/fd/9 ] || { err 'operation inherited lock'; return 1; }
 held_operation
}
held_operation() {
 local i=0
 echo entered >>"$AUTO_JOB_TEST_DIR/operations"
 while [ -f "$AUTO_JOB_TEST_DIR/hold" ] && [ "$i" -lt 200 ]; do
  sleep 0.02
  i=$((i + 1))
 done
 printf '{}\n'
}
lists_refresh() { auto_update; }
# Runs under the runtime lock, so fd 9 is open here.
config_check_json() { held_operation; }
SERVICE
cli() { "$tmpdir/xraywrt" "$@"; }
wait_entered() {
 wait_until 100 test -f "$tmpdir/operations" || fail 'job operation did not start'
}
job_settled() {
 status="$(cli job-status "$id")"
 [ "$(jq -r .state <<<"$status")" != running ]
}
wait_finished() {
 wait_until 200 job_settled || fail 'job did not finish'
 assert_eq ok "$(jq -r .state <<<"$status")" "job finished successfully: $status"
}

# Idle ticks must not create metadata or spawn a detached job-run.
if [ "${1:-all}" = all ] || [ "${1:-}" = idle ]; then
for scenario in disabled no_subscription_url fresh_subscription no_remote_lists remote_disabled; do
 export AUTO_TEST_SUB_INTERVAL=0 AUTO_TEST_SUB_URL=https://sub.example/config AUTO_TEST_LISTS_INTERVAL=0 AUTO_TEST_LIST_URL=''
 mkdir -p "$tmpdir/run"
 rm -f "$tmpdir/run/subscription.stamp"
 case "$scenario" in
 no_subscription_url) export AUTO_TEST_SUB_INTERVAL=1 AUTO_TEST_SUB_URL='' ;;
 fresh_subscription)
  export AUTO_TEST_SUB_INTERVAL=1
  touch "$tmpdir/run/subscription.stamp"
  ;;
 no_remote_lists) export AUTO_TEST_LISTS_INTERVAL=1 ;;
 remote_disabled) export AUTO_TEST_LIST_URL=https://lists.example/list.txt ;;
 esac
 cli auto-update >"$tmpdir/tick.out" 2>"$tmpdir/tick.err"
 assert_false "$scenario idle tick leaves jobs directory absent" test -e "$tmpdir/run/jobs"
 assert_false "$scenario idle tick spawns no job-run" test -e "$tmpdir/spawns"
 assert_false "$scenario idle tick runs no operation" test -e "$tmpdir/operations"
 assert_eq '' "$(cat "$tmpdir/tick.out")" "$scenario idle tick is silent"
 assert_eq '' "$(cat "$tmpdir/tick.err")" "$scenario idle tick has no error"
 pass "auto-update idle tick: $scenario"
done
rm -f "$tmpdir/run/subscription.stamp"
unset AUTO_TEST_SUB_INTERVAL AUTO_TEST_SUB_URL AUTO_TEST_LISTS_INTERVAL AUTO_TEST_LIST_URL
fi
[ "${1:-all}" != idle ] || exit 0

# A live LuCI operation keeps its slot; a due cron tick skips without an error exit.
if [ "${1:-all}" != cron ]; then
touch "$tmpdir/hold"
id="$(cli job-start update-lists | jq -r .id)"
wait_entered
cli auto-update >"$tmpdir/tick.out" 2>"$tmpdir/tick.err"
assert_eq "$id" "$(readlink "$tmpdir/run/jobs/active")" 'busy tick preserves active job'
assert_file_contains "$tmpdir/log" 'skipped: another operation is running' 'busy cron tick logs skip'
assert_eq 1 "$(wc -l <"$tmpdir/operations" | tr -d ' ')" 'busy cron tick runs no operation'
assert_eq '' "$(cat "$tmpdir/tick.out")" 'busy cron has no job result'
assert_eq '' "$(cat "$tmpdir/tick.err")" 'busy cron is not an error'
rm "$tmpdir/hold"
wait_finished
pass 'auto-update skips a live LuCI job'

# The same for a config check: a silent skip that leaves nothing behind, and the next tick runs.
rm -f "$tmpdir/operations"
touch "$tmpdir/hold"
upload="$(mktemp /tmp/xraywrt-config.XXXXXX)"
id="$(cli job-start config-check "$upload" | jq -r .id)"
wait_entered
before="$(find "$tmpdir/run" -type f | sort)"
cli auto-update >"$tmpdir/tick.out" 2>"$tmpdir/tick.err"
assert_eq '' "$(cat "$tmpdir/tick.out" "$tmpdir/tick.err")" 'tick skipped by a check is silent'
assert_eq "$before" "$(find "$tmpdir/run" -type f | sort)" 'tick skipped by a check leaves no job and no mark'
rm "$tmpdir/hold"
wait_finished
rm -f "$tmpdir/operations"
cli auto-update
wait_entered
id="$(cli job-status | jq -r .id)"
assert_eq auto-update "$(cli job-status "$id" | jq -r .op)" 'next tick runs the skipped update'
wait_finished
pass 'auto-update skips a config check and runs at the next tick'
fi
[ "${1:-all}" != busy ] || exit 0

# Cron claims the same slot and exposes its job state while downloads run.
rm -f "$tmpdir/operations"
touch "$tmpdir/hold"
cli auto-update >"$tmpdir/tick.out"
assert_eq '' "$(cat "$tmpdir/tick.out")" 'cron job start is silent'
wait_entered
id="$(readlink "$tmpdir/run/jobs/active")"
status="$(cli job-status "$id")"
assert_eq auto-update "$(jq -r .op <<<"$status")" 'cron job operation name'
assert_eq running "$(jq -r .state <<<"$status")" 'cron job remains live'
assert_false 'LuCI job cannot run beside cron' cli job-start update-lists >"$tmpdir/busy.out" 2>"$tmpdir/busy.err"
assert_file_contains "$tmpdir/busy.err" 'Another operation is running: auto-update' 'LuCI sees cron slot'
assert_eq 1 "$(wc -l <"$tmpdir/operations" | tr -d ' ')" 'rejected LuCI job runs no operation'
rm "$tmpdir/hold"
wait_finished
assert_false 'cron completion releases slot' test -L "$tmpdir/run/jobs/active"
pass 'auto-update owns and completes a job without retaining lock fds'

# Remote lists alone also make a tick eligible once one of them is due.
rm -f "$tmpdir/operations"
touch "$tmpdir/hold"
AUTO_TEST_SUB_INTERVAL=0 AUTO_TEST_LISTS_INTERVAL=1 AUTO_TEST_LIST_URL=https://lists.example/list.txt cli auto-update
wait_entered
id="$(readlink "$tmpdir/run/jobs/active")"
assert_eq auto-update "$(cli job-status "$id" | jq -r .op)" 'remote lists tick claims auto-update job'
assert_true 'due tick spawns job-run' test -f "$tmpdir/spawns"
rm "$tmpdir/hold"
wait_finished
pass 'auto-update remote lists tick creates a job'

# Spec 4.4: a would-be core check alone (lists interval, no list URL) is idle.
rm -f "$tmpdir/operations" "$tmpdir/spawns"
AUTO_TEST_SUB_INTERVAL=0 AUTO_TEST_LISTS_INTERVAL=1 cli auto-update
assert_false 'no core tick job' test -e "$tmpdir/spawns"
pass 'auto-update has no core tick'

# Exercise the real auto_update through the detached job boundary.
XRAYWRT_LIB_DIR="$ROOT_DIR/rootfs/usr/lib/xraywrt" module_function auto_update >>"$tmpdir/lib/service.sh"
cat >>"$tmpdir/lib/service.sh" <<'SERVICE'
settings_load() { LISTS_INTERVAL=0; }
subscription_due() { return 0; }
subscription_update() { err 'subscription failed'; return 1; }
package_update() { :; }
SERVICE
id="$(cli job-start auto-update | jq -r .id)"
wait_until 200 job_settled || :
assert_eq error "$(jq -r .state <<<"$status")" 'failed subscription makes auto-update job error'
assert_eq 'subscription failed' "$(jq -r .error <<<"$status")" 'auto-update job preserves failure'
assert_eq 'Error: subscription failed' "$(cat "$tmpdir/run/subscription.error")" 'the scheduled failure is kept for Home'
assert_false 'failed auto-update job releases slot' test -L "$tmpdir/run/jobs/active"
pass 'failed auto-update is an error job'

# The gate and the job share their due checks: a job starts exactly when it has work, and does that work.
cat >>"$tmpdir/lib/service.sh" <<'SERVICE'
settings_load() { LISTS_INTERVAL="${AUTO_TEST_LISTS_INTERVAL:-0}"; PACKAGE_UPDATE_INTERVAL=never; }
subscription_due() { return 1; }
package_update() { echo "$1" >>"$AUTO_JOB_TEST_DIR/work"; }
lists_update_remote() { echo lists >>"$AUTO_JOB_TEST_DIR/work"; echo unchanged; }
lists_cache_file() { echo "$AUTO_JOB_TEST_DIR/cache/${1##*/}"; }
SERVICE
no_active_job() { [ ! -L "$tmpdir/run/jobs/active" ]; }
# tick <expected work> <what>; TRIED names an operation already tried in this hour.
tick() {
 rm -f "$tmpdir/work" "$tmpdir/spawns" "$tmpdir"/run/tried-*
 [ -z "${TRIED:-}" ] || date +%s >"$tmpdir/run/tried-$TRIED"
 cli auto-update || fail "$2: tick failed"
 wait_until 200 no_active_job || fail "$2: job did not finish"
 assert_eq "$1" "$(tr '\n' ' ' 2>/dev/null <"$tmpdir/work" | sed 's/ $//')" "$2"
 if [ -n "$1" ]; then assert_true "$2: job" test -e "$tmpdir/spawns"
 else assert_false "$2: no job" test -e "$tmpdir/spawns"; fi
}
export AUTO_TEST_LISTS_INTERVAL=0 AUTO_TEST_LIST_URL=''
: >"$tmpdir/work"
tick '' 'healthy core, checked just now'
state_age 25 25
tick '' 'a day since a good check'
state_age 49 49
tick update-check 'off at night: two days since a good check'
TRIED=update-check tick '' 'failed check an hour ago'
healthy
AUTO_TEST_HOUR=04 tick update-check 'the 04 hour'
rm "$tmpdir/xray"
tick core-update 'missing core'
TRIED=core-update tick '' 'missing core, failed repair an hour ago'
healthy
echo cut >"$tmpdir/xray"
tick core-update 'damaged core'
# A running service proves the core file it was started from, whatever its version call says now.
# run_core returns after the exec: a subshell killed before it runs the EXIT trap, which removes tmpdir.
run_core() { rm -f "$tmpdir/xray"; cp "$(readlink -f "$(command -v bash)")" "$tmpdir/xray"; "$tmpdir/xray" -c 'sleep 60; :' >/dev/null 2>&1 & echo $! >"$tmpdir/run/xray.pid"; wait_until 100 test "/proc/$!/exe" -ef "$tmpdir/xray" || fail 'core did not start'; }
stop_core() { kill "$(cat "$tmpdir/run/xray.pid")"; wait "$(cat "$tmpdir/run/xray.pid")" 2>/dev/null || :; }
run_core
tick '' 'version fails while the service runs from this core'
rm "$tmpdir/xray"
tick core-update 'missing core, the deleted one still runs'
echo cut >"$tmpdir/xray"; chmod +x "$tmpdir/xray"
tick core-update 'damaged core, the deleted one still runs'
stop_core
run_core
stop_core
tick core-update 'version fails and the service is dead'
bash -c 'sleep 60; :' "$tmpdir/xray" >/dev/null 2>&1 & echo $! >"$tmpdir/run/xray.pid"
tick core-update 'the pid belongs to another process'
stop_core
rm "$tmpdir/run/xray.pid"
healthy
rm "$tmpdir/update.json"
tick update-check 'never checked'
rm -f "$tmpdir/spawns"
cli auto-update || fail 'tick after an unsaved first check'
assert_false 'an unsaved first check is not repeated every hour' test -e "$tmpdir/spawns"
healthy
pass 'hourly tick: missed checks and core repair'

mkdir -p "$tmpdir/cache"
export AUTO_TEST_LISTS_INTERVAL=1 AUTO_TEST_LIST_URL=$'https://l.example/a\nhttps://l.example/b'
tick lists 'lists never downloaded'
touch "$tmpdir/cache/a" "$tmpdir/cache/b"
id="$(cli job-start update-lists | jq -r .id)"
wait_until 200 no_active_job || fail 'user job did not finish'
for _ in 1 2 3 4 5 6; do tick '' 'no list is due'; done
assert_eq update-lists "$(cli job-status "$id" | jq -r .op)" 'idle ticks keep the result of a user job'
touch -d '2 hours ago' "$tmpdir/cache/b"
tick lists 'the second list is due'
touch "$tmpdir/cache/b"
rm "$tmpdir/cache/a"
export LISTS_REMOTE_MAX_URLS=1 AUTO_TEST_LIST_URL=$'https://l.example/b\nhttps://l.example/a'
tick '' 'a list beyond the limit is never downloaded, so never due'
pass 'hourly tick: a job only for lists that are due'
