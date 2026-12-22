#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
[[ -f "$XRAYWRT_LIB_DIR/job.sh" ]] || fail 'job.sh backend is missing'
cp -R "$XRAYWRT_LIB_DIR" "$tmpdir/lib"
export XRAYWRT_LIB_DIR="$tmpdir/lib" JOB_TEST_DIR="$tmpdir"
cat >>"$tmpdir/lib/constants.sh" <<'C'
PKG_STATE_DIR="$JOB_TEST_DIR/run"
JOBS_DIR="$PKG_STATE_DIR/jobs"
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
USER_STOP_FILE="$PKG_STATE_DIR/stopped"
GEODATA_TMP_DIR="$JOB_TEST_DIR/geodata"
C
cp "$ROOT_DIR/rootfs/usr/bin/xraywrt" "$tmpdir/xraywrt"
# Substitute external process boundaries only; use the real CLI and job module.
sed -i "s|/usr/bin/xraywrt job-run|$tmpdir/xraywrt job-run|g" "$tmpdir/lib/job.sh"
sed -i "s|/etc/init.d/xraywrt|$tmpdir/init|g" "$tmpdir/lib/subscription.sh" "$tmpdir/lib/job.sh" "$tmpdir/lib/core.sh" "$tmpdir/xraywrt"
chmod +x "$tmpdir/xraywrt"
cat >"$tmpdir/init" <<'I'
#!/bin/ash
# An init child takes a NEW lock fd: holding the runtime lock here deadlocks.
exec 9>>"$JOB_TEST_DIR/run/runtime.flock"
flock -n 9 || { echo 'init inherited runtime lock' >&2; exit 1; }
exec 8>>"$JOB_TEST_DIR/run/jobs/state.flock"
# Status polling may briefly own this lock; waiting must not deadlock init.
flock 8
echo "init $*" >>"$JOB_TEST_DIR/order"
exit 0
I
chmod +x "$tmpdir/init"
cat >>"$tmpdir/lib/service.sh" <<'S'
service_wait_started() { echo wait-started >>"$JOB_TEST_DIR/order"; }
lists_refresh() {
 echo entered >"$JOB_TEST_DIR/entered"
 sleep "$(cat "$JOB_TEST_DIR/delay")"
 case "$(cat "$JOB_TEST_DIR/mode")" in
 error) echo 'Error: Xray rejected the configuration [E:config_rejected]' >&2; return 1 ;;
 silent-error) return 1 ;;
 text) echo not-json ;;
 empty) ;;
 lines) i=0; while [ "$i" -lt 25 ]; do echo "Error: line $i" >&2; i=$((i + 1)); done; return 1 ;;
 hugeline) awk 'BEGIN { printf "%0300000d\n", 1 }' >&2; return 1 ;;
 big)
  awk 'BEGIN { for (i = 1; i <= 2100; i++) printf "%099d\n", i; print "last-out-line" }'
  awk 'BEGIN { for (i = 1; i <= 2100; i++) printf "%099d\n", i; print "last-err-line" }' >&2
  return 1
  ;;
 *) echo '{"changed":true}' ;;
 esac
}
subscription_update() {
 echo "subscription_update $*" >>"$JOB_TEST_DIR/order"
 [ "$(cat "$JOB_TEST_DIR/mode")" != error ] || { err 'Update failed'; return 1; }
 case "$(cat "$JOB_TEST_DIR/mode")" in
 connect-saved) echo '{"action":"saved","apply_status":"saved","pending_reason":"stopped","warnings":[]}' ;;
 connect-partial) echo '{"action":"saved","apply_status":"partial","warnings":["retry routing"]}' ;;
 *) echo '{"action":"saved"}' ;;
 esac
}
config_lock_check() {
 if (exec 7>>"$RUNTIME_LOCK_FILE"; flock -n 7); then
  err 'Config operation lacks runtime lock'; return 1
 fi
}
config_save() { config_lock_check || return 1; echo save >>"$JOB_TEST_DIR/order"; echo '{"action":"saved"}'; }
config_restore() { config_lock_check || return 1; echo restore >>"$JOB_TEST_DIR/order"; echo '{"action":"restored"}'; }
config_check_json() {
 config_lock_check || return 1
 case "$(cat "$JOB_TEST_DIR/check")" in
 ok) rm -f "$1"; echo '{"ok":true,"error":null,"output":null}' ;;
 bad) rm -f "$1"; echo '{"ok":false,"error":"Xray rejected the configuration [E:config_rejected]","output":"bad outbound"}'; return 1 ;;
 broken) err 'Settings are damaged'; return 1 ;;
 esac
}
lists_apply() { echo '{"changed":false}'; }
package_update() { echo '{"changes":"app core"}'; }
geodata_update() {
 ! config_lock_check 2>/dev/null || { err 'Geodata download holds the runtime lock'; return 1; }
 echo "$*" >"$JOB_TEST_DIR/geodata-args"
 echo '{"warnings":["Unverified files"]}'
}
service_running() { [ "$(cat "$JOB_TEST_DIR/mode")" = core-restart ]; }
S
mkdir -p "$tmpdir/run"
echo 0.3 >"$tmpdir/delay"; echo ok >"$tmpdir/mode"
cli() { "$tmpdir/xraywrt" "$@"; }
start_job() { local reply; reply="$(cli job-start "$@")"; id="$(jq -r .id <<<"$reply")"; [[ "$id" =~ ^[0-9]+-[0-9]+$ ]] || fail "invalid start reply: $reply"; }
job_settled() {
 status="$(cli job-status "$id")"
 [[ "$(jq -r .state <<<"$status")" != running ]]
}
wait_job() { wait_until 200 job_settled || fail "job $id did not finish"; }
# Seed a live process id with an independent fake /proc command line.
job_liveness_fixture() {
 mkdir -p "$tmpdir/run/jobs" "$tmpdir/proc/$$"
 rm -f "$tmpdir/run/jobs/active"
 local fixture_id=1-4242
 jq -nc --arg id "$fixture_id" '{id:$id,op:"update-lists",state:"running",started:1,finished:null,result:null,error:null}' >"$tmpdir/run/jobs/$fixture_id.json"
 echo "$$" >"$tmpdir/run/jobs/$fixture_id.pid"
 ln -s "$fixture_id" "$tmpdir/run/jobs/active"
 printf '%s\0' "$@" >"$tmpdir/proc/$$/cmdline"
}

# polish: reused pid
(
 set -e
 job_liveness_fixture sleep 100
 liveness_status="$(JOB_PROC_DIR="$tmpdir/proc" cli job-status 1-4242)"
 assert_eq error "$(jq -r .state <<<"$liveness_status")" 'reused pid'
 assert_eq 'Interrupted: the operation was stopped before it finished. [E:operation_interrupted]' "$(jq -r .error <<<"$liveness_status")" 'reused pid interruption text'
 assert_false 'reused pid frees slot' test -L "$tmpdir/run/jobs/active"
)
pass 'reused pid'

# polish: live job
(
 set -e
 job_liveness_fixture /usr/bin/xraywrt job-run 1-2 update-lists
 liveness_status="$(JOB_PROC_DIR="$tmpdir/proc" cli job-status 1-4242)"
 assert_eq running "$(jq -r .state <<<"$liveness_status")" 'live job'
 assert_true 'live job keeps slot' test -L "$tmpdir/run/jobs/active"
)
pass 'live job'

(
 export JOB_PROC_DIR="$tmpdir/proc"
 job_liveness_fixture /usr/bin/xraywrt job-run 1-4242 update
 sed -i s/update-lists/update/ "$tmpdir/run/jobs/1-4242.json"
 printf '#!/bin/sh\nexit 1\n' >"$tmpdir/xraywrt-json"
 chmod +x "$tmpdir/xraywrt-json"
 PATH="$tmpdir:$PATH" assert_false 'poll fails during helper replacement' cli job-status 1-4242
 assert_eq 1-4242 "$(readlink "$tmpdir/run/jobs/active")" 'live worker keeps slot'
 assert_false 'another job rejected after helper recovery' cli job-start restore-config 2>"$tmpdir/busy.err"
 assert_file_contains "$tmpdir/busy.err" operation_busy 'slot remains busy'
 echo 99999999 >"$tmpdir/run/jobs/1-4242.pid"
 assert_eq error "$(cli job-status 1-4242 | jq -r .state)" 'dead worker reconciled'
 assert_false 'dead worker frees slot' test -L "$tmpdir/run/jobs/active"
)
pass 'failed status helper preserves live worker slot until worker dies'

# polish: starter
(
 set -e
 job_liveness_fixture /usr/bin/xraywrt job-start update-lists
 liveness_status="$(JOB_PROC_DIR="$tmpdir/proc" cli job-status 1-4242)"
 assert_eq running "$(jq -r .state <<<"$liveness_status")" 'starter'
 assert_true 'starter keeps slot' test -L "$tmpdir/run/jobs/active"
)
rm -rf "$tmpdir/run/jobs"
pass 'starter'

start_job update-lists
assert_eq running/dev-rdev "$(cli job-status "$id" | jq -r '.state + "/" + .app')" 'running status with the running app version'
wait_job
jq -e '.state == "ok" and .result.changed == true and .error == null and .finished >= .started and .now >= .finished and .app == "dev-rdev" and (keys | sort) == (["id","op","state","started","finished","result","error","now","app"] | sort)' <<<"$status" >/dev/null || fail "finished status: $status"
assert_eq null "$(jq .app "$tmpdir/run/jobs/$id.json")" 'the app version is printed, not stored'
assert_eq 700 "$(stat -c %a "$tmpdir/run/jobs")" 'private jobs directory'
pass 'start and finish'

rm -f "$tmpdir/entered"
echo 1 >"$tmpdir/delay"
start_job update-lists
wait_until 100 test -f "$tmpdir/entered" || fail 'delayed job did not start'
kill -KILL "$(cat "$tmpdir/run/jobs/$id.pid")"
wait_job
jq -e '.state == "error" and (.error | contains("[E:operation_interrupted]"))' <<<"$status" >/dev/null || fail "killed job: $status"
assert_false 'killed job frees slot' test -L "$tmpdir/run/jobs/active"
sleep 1.5
assert_eq "$(jq -c 'del(.now)' <<<"$status")" "$(cli job-status "$id" | jq -c 'del(.now)')" 'interrupted status after operation delay'
echo 0.3 >"$tmpdir/delay"
pass 'killing the recorded worker PID preserves interrupted status'

echo error >"$tmpdir/mode"; start_job update-lists; wait_job
assert_eq error "$(jq -r .state <<<"$status")" 'failed state'
assert_eq 'Xray rejected the configuration [E:config_rejected]' "$(jq -r .error <<<"$status")" 'clean error text'
echo silent-error >"$tmpdir/mode"; start_job update-lists; wait_job
assert_eq error "$(jq -r .state <<<"$status")" 'silent failure state'
assert_eq 'The operation failed.' "$(jq -r .error <<<"$status")" 'silent failure fallback'
for mode in text empty lines; do
 echo "$mode" >"$tmpdir/mode"; start_job update-lists; wait_job
 assert_eq null "$(jq -c .result <<<"$status")" "$mode null result"
 if [[ "$mode" == lines ]]; then
  assert_eq 20 "$(jq -r .error <<<"$status" | wc -l | tr -d ' ')" 'last 20 error lines'
  assert_eq 'line 5' "$(jq -r .error <<<"$status" | head -n 1)" 'old errors dropped'
 fi
done
pass 'error text and invalid/empty stdout'

# A config check (Validate): the verdict is the result, and the user's last real job stays the last.
echo ok >"$tmpdir/mode"; echo 0 >"$tmpdir/delay"
start_job update-lists; wait_job
real="$id"
for check in ok bad ok bad ok bad; do
 echo "$check" >"$tmpdir/check"
 upload="$(mktemp /tmp/xraywrt-config.XXXXXX)"
 start_job config-check "$upload"; wait_job
 assert_eq ok "$(jq -r .state <<<"$status")" "finished check ($check): $(jq -r .error <<<"$status")"
 assert_eq "$([ "$check" = ok ] && echo true || echo false)" "$(jq -r .result.ok <<<"$status")" "verdict: $check"
 assert_false 'the check drops its upload' test -e "$upload"
 assert_eq "$real" "$(cli job-status | jq -r .id)" 'a finished check does not hide the last real job'
done
assert_eq 'bad outbound' "$(jq -r .result.output <<<"$status")" 'core output reaches the page'
assert_true 'checks do not push out real jobs' test -f "$tmpdir/run/jobs/$real.json"
assert_eq 5 "$(grep -l config-check "$tmpdir/run/jobs/"*.json | wc -l | tr -d ' ')" 'old checks are pruned'
echo broken >"$tmpdir/check"
upload="$(mktemp /tmp/xraywrt-config.XXXXXX)"
start_job config-check "$upload"; wait_job
assert_eq 'error Settings are damaged' "$(jq -r '.state + " " + .error' <<<"$status")" 'a check without a verdict fails'
assert_false 'failed check drops its upload' test -e "$upload"
pass 'config-check job'
rm -rf "$tmpdir/run/jobs"
echo ok >"$tmpdir/mode"; echo 3 >"$tmpdir/delay"
# A pipe reader must see EOF within one second, not after the operation ends.
cli job-start update-lists | { IFS= read -r -t 1 reply || fail 'start did not return immediately'; IFS= read -r -t 1 extra && fail "extra stdout: $extra"; rc=$?; [[ "$rc" == 1 ]] || fail 'background job inherited stdout'; echo "$reply" >"$tmpdir/reply"; }
id="$(jq -r .id "$tmpdir/reply")"
up="/tmp/xraywrt-geodata.t$$"; : >"$up"
rc=0; cli job-start geodata-update --file "$up" --name x.dat >"$tmpdir/busy.out" 2>"$tmpdir/busy.err" || rc=$?
assert_eq 1 "$rc" 'busy rejected'
assert_false 'rejected job drops its browser upload' test -e "$up"
assert_eq 'Error: Another operation is running: update-lists [E:operation_busy|update-lists]' "$(cat "$tmpdir/busy.err")" 'busy error'
assert_false 'busy rejects update' cli job-start update 2>"$tmpdir/busy.err"
assert_file_contains "$tmpdir/busy.err" '[E:operation_busy|update-lists]' 'update shares the job slot'
cfg_up="/tmp/xraywrt-config.t$$"; list_up="/tmp/xraywrt-policy-list.t$$"; : >"$cfg_up"; : >"$list_up"
for other in "$cfg_up" "$list_up"; do
 assert_false 'busy rejects geodata with a caller-owned file' cli job-start geodata-update --file "$other" --name x.dat 2>/dev/null
 assert_true 'geodata rejection preserves other upload prefixes' test -f "$other"
done
for op in save-config config-check; do
 : >"$cfg_up"
 rc=0; cli job-start "$op" "$cfg_up" >/dev/null 2>&1 || rc=$?
 assert_eq 1 "$rc" "busy rejects $op"
 assert_false "rejected $op drops its config upload" test -e "$cfg_up"
done
rc=0; cli job-start apply-lists "$list_up" - - >/dev/null 2>&1 || rc=$?
assert_eq 1 "$rc" 'busy rejects apply-lists'
assert_false 'rejected apply-lists drops its list upload' test -e "$list_up"
wait_job
pass 'detached stdio and busy slot'

# A stopped starter cannot leave fd 9 held by its detached job.
sh -c 'exec 9>>"$1/run/runtime.flock"; flock -n 9; "$1/xraywrt" job-start update-lists' sh "$tmpdir" >"$tmpdir/reply"
id="$(jq -r .id "$tmpdir/reply")"
assert_true 'job child closes lock fd 9' sh -c 'exec 9>>"$1"; flock -n 9' sh "$tmpdir/run/runtime.flock"
wait_job
pass 'detached lock fd'

echo 0 >"$tmpdir/delay"
old=1-99999999
jq -nc --arg id "$old" '{id:$id,op:"update-lists",state:"running",started:1,finished:null,result:null,error:null}' >"$tmpdir/run/jobs/$old.json"
echo 99999999 >"$tmpdir/run/jobs/$old.pid"
ln -s "$old" "$tmpdir/run/jobs/active"
status="$(cli job-status)"
assert_eq error "$(jq -r .state <<<"$status")" 'interrupted state'
assert_eq 'Interrupted: the operation was stopped before it finished. [E:operation_interrupted]' "$(jq -r .error <<<"$status")" 'interrupted error'
assert_false 'interrupted slot freed' test -L "$tmpdir/run/jobs/active"
start_job update-lists; wait_job
# Also reconcile during start, without a status poll.
cp "$tmpdir/run/jobs/$id.json" "$tmpdir/stale.json"
jq '.state="running" | .finished=null' "$tmpdir/stale.json" >"$tmpdir/run/jobs/$id.json"
echo 99999999 >"$tmpdir/run/jobs/$id.pid"; ln -s "$id" "$tmpdir/run/jobs/active"
start_job update-lists; wait_job
pass 'dead pid reconciliation from status and start'

# Reclaiming a dead slot must not remove a concurrent starter's new slot.
echo 3 >"$tmpdir/delay"
for round in {1..5}; do
 old="1-$round"
 jq -nc --arg id "$old" '{id:$id,op:"update-lists",state:"running",started:1,finished:null,result:null,error:null}' >"$tmpdir/run/jobs/$old.json"
 echo 99999999 >"$tmpdir/run/jobs/$old.pid"
 ln -s "$old" "$tmpdir/run/jobs/active"
 pids=()
 for contender in {1..12}; do
  (cli job-start update-lists >"$tmpdir/contender.$contender.out" 2>"$tmpdir/contender.$contender.err" || true) &
  pids+=("$!")
 done
 for pid in "${pids[@]}"; do wait "$pid"; done
 winners=0
 for contender in {1..12}; do
  if [[ -s "$tmpdir/contender.$contender.out" ]]; then
   id="$(jq -r .id "$tmpdir/contender.$contender.out")"
   winners=$((winners + 1))
  fi
 done
 assert_eq 1 "$winners" 'exactly one concurrent starter reclaims a dead slot'
 wait_job
done
echo 0 >"$tmpdir/delay"
pass 'concurrent dead slot reclamation'

for bad in 'x' 'service reboot' 'connect' 'update-lists extra' 'update-subscription a b' 'apply-lists - -' 'apply-lists - - - -' 'save-config' 'save-config /etc/passwd' 'config-check' 'config-check /etc/passwd' 'apply-lists /etc/passwd - -' 'apply-lists - - /etc/passwd' 'connect file:///tmp/x' 'update-subscription javascript:x' 'restore-config x' 'app-check' 'app-update' 'core-check' 'update-check x' 'update x' 'core-update x' 'core-update --file /etc/passwd' 'core-update --file /tmp/xraywrt-config.x' 'core-update --channel' 'core-update --file /tmp/xraywrt-core.job --channel a/b' 'geodata-update x' 'geodata-update --force --force' 'geodata-update --file /etc/passwd --name x.dat' 'geodata-update --file /tmp/nope --name x.dat'; do
 # shellcheck disable=SC2086
 assert_false "reject invalid operation: $bad" cli job-start $bad >/dev/null 2>"$tmpdir/invalid.err"
done
cli job-start x 2>"$tmpdir/invalid.err" && fail 'unknown op succeeded'
assert_file_contains "$tmpdir/invalid.err" 'Unknown operation: x' 'unknown op error'
cli job-start connect 2>"$tmpdir/invalid.err" && fail 'missing URL succeeded'
assert_file_contains "$tmpdir/invalid.err" 'Usage:' 'missing URL usage'
for bad in '../x' '1-2 x' '1-x' '-1' '1-2-3'; do
 # shellcheck disable=SC2086
 assert_false "invalid status: $bad" cli job-status $bad >/dev/null 2>&1
done
assert_false 'job-run rejects traversal' cli job-run ../x update-lists >/dev/null 2>&1
assert_false 'job-run rejects non-slot id' cli job-run 1-2 update-lists >/dev/null 2>&1
pass 'operation and id validation'

# A live owner must persist its actual startup error, not wait for reconciliation.
id="$(date +%s)-99999990"
jq -nc --arg id "$id" --argjson started "$(date +%s)" '{id:$id,op:"update-lists",state:"running",started:$started,finished:null,result:null,error:null}' >"$tmpdir/run/jobs/$id.json"
echo "$$" >"$tmpdir/run/jobs/$id.pid"
ln -s "$id" "$tmpdir/run/jobs/active"
assert_false 'job-run of another operation fails' cli job-run "$id" restore-config >/dev/null 2>"$tmpdir/run-error"
status="$(cat "$tmpdir/run/jobs/$id.json")"
assert_eq "Error: Job is not active: $id" "$(cat "$tmpdir/run-error")" 'mismatch stderr'
assert_eq "error Job is not active: $id" "$(jq -r '"\(.state) \(.error)"' <<<"$status")" 'mismatch persisted error'
jq -e '.finished >= .started and .result == null' <<<"$status" >/dev/null || fail 'mismatch final status'
assert_false 'mismatch slot freed' test -L "$tmpdir/run/jobs/active"
rm -f "$tmpdir/run/jobs/$id.json" "$tmpdir/run/jobs/$id.pid"
# A request for a different id must never finalize or release the active owner.
id=2-9
jq -nc --arg id "$id" '{id:$id,op:"update-lists",state:"running",started:2,finished:null,result:null,error:null}' >"$tmpdir/run/jobs/$id.json"
ln -s 2-10 "$tmpdir/run/jobs/active"
assert_false 'non-owner job-run fails' cli job-run "$id" restore-config >/dev/null 2>&1
assert_eq running "$(jq -r .state "$tmpdir/run/jobs/$id.json")" 'non-owner status untouched'
assert_eq 2-10 "$(readlink "$tmpdir/run/jobs/active")" 'non-owner slot untouched'
rm -f "$tmpdir/run/jobs/active" "$tmpdir/run/jobs/$id.json"
pass 'startup errors finalize only owned jobs'

: >"$tmpdir/order"; start_job connect https://example.com/sub; wait_job
assert_eq ok "$(jq -r .state <<<"$status")" "connect succeeds: $(jq -r .error <<<"$status")"
assert_eq $'subscription_update https://example.com/sub\ninit enable\ninit restart\nwait-started' "$(cat "$tmpdir/order")" 'connect order, init outside runtime lock'
assert_eq saved "$(jq -r .result.action <<<"$status")" 'connect preserves update result'
for outcome in saved partial; do
 echo "connect-$outcome" >"$tmpdir/mode"
 start_job connect https://example.com/sub; wait_job
 assert_eq ok "$(jq -r .state <<<"$status")" 'connect restart succeeds'
 if [ "$outcome" = saved ]; then
  assert_eq false "$(jq '.result | has("pending_reason")' <<<"$status")" 'post-restart connect cannot retain stopped pending reason'
  assert_eq false "$(jq '.result | has("apply_status")' <<<"$status")" 'post-restart connect defers to actual starting state, not applied'
 else
  assert_eq partial "$(jq -r .result.apply_status <<<"$status")" 'connect preserves partial warning'
 fi
done
echo error >"$tmpdir/mode"; : >"$tmpdir/order"; start_job connect https://example.com/sub; wait_job
assert_eq 'subscription_update https://example.com/sub' "$(cat "$tmpdir/order")" 'failed update stops connect'
assert_eq error "$(jq -r .state <<<"$status")" 'connect failure state'
echo ok >"$tmpdir/mode"
start_job service stop; wait_job
assert_eq '{}' "$(jq -c .result <<<"$status")" 'service result'
start_job restore-config; wait_job
assert_eq ok "$(jq -r .state <<<"$status")" "restore holds runtime lock: $(jq -r .error <<<"$status")"
assert_eq restored "$(jq -r .result.action <<<"$status")" 'restore result'
start_job update-check; wait_job
assert_eq 'app core' "$(jq -r .result.changes <<<"$status")" 'check returns pair'
assert_false 'update-check takes no arguments' cli job-start update-check x >/dev/null 2>&1
assert_false 'update takes no arguments' cli job-start update --no-rollback >/dev/null 2>&1
mkdir -p "$tmpdir/geodata.update/assets"
start_job geodata-update --force; wait_job
assert_false 'a new job frees the RAM of a killed geodata update' test -e "$tmpdir/geodata.update"
assert_eq ok "$(jq -r .state <<<"$status")" "geodata job takes the runtime lock itself: $(jq -r .error <<<"$status")"
assert_eq '--force' "$(cat "$tmpdir/geodata-args")" 'geodata job forwards --force'
assert_eq 'Unverified files' "$(jq -r '.result.warnings[0]' <<<"$status")" 'geodata job preserves unverified warning'
geo_upload="$(mktemp /tmp/xraywrt-geodata.XXXXXX)"
start_job geodata-update --file "$geo_upload" --name ext.dat; wait_job
assert_eq "--file $geo_upload --name ext.dat" "$(cat "$tmpdir/geodata-args")" 'geodata job forwards upload'
rm -f "$geo_upload"
echo ok >"$tmpdir/mode"
start_job apply-lists - - -; wait_job
assert_eq false "$(jq -r .result.changed <<<"$status")" 'apply result'
config_file="$(mktemp /tmp/xraywrt-config.XXXXXX)"
exec 7>>"$tmpdir/run/runtime.flock"
flock 7
: >"$tmpdir/order"; start_job save-config "$config_file"
other_file="$(mktemp /tmp/xraywrt-config.XXXXXX)"
assert_false 'second save-config rejected' cli job-start save-config "$other_file" 2>"$tmpdir/busy.err"
assert_file_contains "$tmpdir/busy.err" operation_busy 'it names the running job'
assert_false 'upload of the rejected job removed' test -e "$other_file"
flock -u 7
exec 7>&-
assert_true 'the accepted upload stays' test -f "$config_file"
wait_job
rm -f "$config_file"
assert_eq ok "$(jq -r .state <<<"$status")" "save holds runtime lock: $(jq -r .error <<<"$status")"
assert_eq saved "$(jq -r .result.action <<<"$status")" 'save result'
assert_eq save "$(cat "$tmpdir/order")" 'save runs once under the lock'
config_file="$(mktemp /tmp/xraywrt-config.XXXXXX)"; rm -f "$config_file"
: >"$tmpdir/order"; start_job restore-config; wait_job
assert_eq ok "$(jq -r .state <<<"$status")" "restore holds runtime lock: $(jq -r .error <<<"$status")"
assert_eq restore "$(cat "$tmpdir/order")" 'restore runs once under the lock'
pass 'whitelisted operation dispatch'

ids=()
for _ in {1..7}; do start_job update-lists; wait_job; ids+=("$id"); done
expected_ids="$(printf '%s\n' "${ids[@]: -5}" | sort)"
actual_ids="$(jq -r .id "$tmpdir/run/jobs/"*.json | sort)"
assert_eq "$expected_ids" "$actual_ids" 'retains the five newest ids'
assert_eq 5 "$(find "$tmpdir/run/jobs" -name '*.json' | wc -l | tr -d ' ')" 'keeps five finished jobs'
assert_eq "$id" "$(cli job-status | jq -r .id)" 'latest job without id'
for ext in pid out err; do
 assert_eq 5 "$(find "$tmpdir/run/jobs" -name "*.$ext" | wc -l | tr -d ' ')" "prunes $ext files"
done
rm -rf "$tmpdir/run/jobs"
assert_eq '{"state":"none","app":"dev-rdev"}' "$(cli job-status)" 'empty job history'
pass 'keeps five newest jobs'

# X8: job .out and .err capped at JOB_LOG_MAX bytes, keeping tail; small output untouched.
echo big >"$tmpdir/mode"
start_job update-lists; wait_job
out_size="$(wc -c <"$tmpdir/run/jobs/$id.out")"
err_size="$(wc -c <"$tmpdir/run/jobs/$id.err")"
assert_true "job .out capped at <= 65536 bytes (was $out_size)" test "$out_size" -le 65536
assert_true "job .err capped at <= 65536 bytes (was $err_size)" test "$err_size" -le 65536
assert_eq "last-out-line" "$(tail -n 1 "$tmpdir/run/jobs/$id.out")" "job .out ends with last line"
assert_eq "last-err-line" "$(tail -n 1 "$tmpdir/run/jobs/$id.err")" "job .err ends with last line"

echo ok >"$tmpdir/mode"
start_job update-lists; wait_job
small_out_size="$(wc -c <"$tmpdir/run/jobs/$id.out")"
assert_true "small output <= 65536" test "$small_out_size" -le 65536
assert_eq '{"changed":true}' "$(cat "$tmpdir/run/jobs/$id.out")" "small output untouched"
pass 'job log cap limits large output to JOB_LOG_MAX and keeps tail'


echo hugeline >"$tmpdir/mode"
start_job update-lists; wait_job
assert_eq error "$(jq -r .state <<<"$status")" 'hugeline state'
assert_true 'hugeline diagnostic preserved' test "$(jq -r .error <<<"$status" | cut -c1)" = 0
assert_true 'hugeline truncated per line' test "$(jq -rj .error <<<"$status" | wc -c)" -le 1000
assert_false 'hugeline releases slot' test -L "$tmpdir/run/jobs/active"
assert_true 'hugeline error bounded' test "$(jq -rj .error <<<"$status" | wc -c)" -le 4096
pass 'hugeline error completes job and releases slot'

# The exact argument list traffic.js sends on Save & Apply (all three lists edited).
if command -v node >/dev/null 2>&1; then
 mapfile -t ui_args < <(node - "$ROOT_DIR" <<'NODE'
const h = require(require('path').join(process.argv[2], 'tests/js_luci_harness.js'));
let n = 0;
const sent = [];
const view = h.evaluateLuCIModule('rootfs/www/luci-static/resources/view/xraywrt/traffic.js', {
	api: { guardView: v => v, text: () => [], errorText: (e) => e.stack, notifyResult() {}, upload: async (prefix) => `/tmp/${prefix}.${++n}`, job: async (...args) => sent.push(...args), notify() {} },
	view: { extend: (v) => v }, form: {}, ui: {}, uci: { changes: async () => ({}) }, rpc: { declare: () => () => Promise.resolve({}) }
}).module;
view.lists = { rules: 'a', src: 'b', direct_src: 'c' };
view.map = { parse: async () => Object.assign(view.edited, { rules: 'x direct', src: '1.1.1.1', direct_src: '2.2.2.2' }), save: async () => {} };
view.handleSaveApply().then(() => console.log(sent.join('\n')));
NODE
 )
 assert_eq 4 "${#ui_args[@]}" 'UI sends the operation and three list paths'
 touch "${ui_args[@]:1}"
 start_job "${ui_args[@]}"; wait_job
 rm -f "${ui_args[@]:1}"
 assert_eq ok "$(jq -r .state <<<"$status")" "job accepts the UI apply-lists arguments: $(jq -r .error <<<"$status")"
 pass 'job accepts the apply-lists arguments the UI sends'
fi

assert_false 'removed channel rejected' cli job-start core-update --channel a/b

# Replace the job's installed helper, not the one used by status polling.
cp "$(command -v xraywrt-json)" "$tmpdir/xraywrt-json"
sed -i "s|/usr/bin/xraywrt-json|$tmpdir/xraywrt-json|g" "$tmpdir/lib/job.sh"
cat >>"$tmpdir/lib/pkg.sh" <<'APP'
package_update() {
 printf '#!/bin/sh\nexit 1\n' >"$JOB_TEST_DIR/xraywrt-json"
 touch "$JOB_TEST_DIR/replaced"
 xraywrt-json build object --argjson updated true --arg version 0.2.3-r1
}
APP
assert_false 'direct app-update rejected' cli app-update 2>"$tmpdir/usage"
assert_file_contains "$tmpdir/usage" 'Usage: xraywrt' 'obsolete app-update rejected'
# Only the detached job sees the replaceable helper first on PATH.
sed -i "/XRAYWRT_PACKAGE_HARDEN/a [ \"\$1\" != job-run ] || PATH=$tmpdir:\$PATH" "$tmpdir/xraywrt"
echo ok >"$tmpdir/mode"
start_job update; wait_job
assert_true 'helper replaced' test -f "$tmpdir/replaced"
jq -e '.op == "update" and .state == "ok" and .result.updated and .result.version == "0.2.3-r1"' <<<"$status" >/dev/null || fail "$status"
assert_false 'update releases slot' test -L "$tmpdir/run/jobs/active"
helper_removed() { ! compgen -G "$tmpdir/run/jobs/bin.*" >/dev/null; }
wait_until 100 helper_removed || fail 'update left staged helper behind'
pass 'update job publishes final status after JSON helper replacement'
