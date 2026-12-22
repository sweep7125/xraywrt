#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/full" "$tmpdir/service" "$tmpdir/job" "$tmpdir/bin" "$tmpdir/state/jobs"
cp "$XRAYWRT_LIB_DIR"/*.sh "$tmpdir/full/"
cp "$XRAYWRT_LIB_DIR/xray-config.uc" "$tmpdir/full/"
for set in service job; do cp "$XRAYWRT_LIB_DIR/"{constants,helpers,validate}.sh "$tmpdir/$set/"; done
cp "$XRAYWRT_LIB_DIR/"{service,nft,route,status}.sh "$tmpdir/service/"
cp "$XRAYWRT_LIB_DIR/job.sh" "$tmpdir/job/"
# Keep all filesystem reads/writes isolated; both loaders use these constants.
for set in full service job; do
 cat >>"$tmpdir/$set/constants.sh" <<EOF
PKG_STATE_DIR='$tmpdir/state'
RUNTIME_LOCK_FILE='$tmpdir/state/runtime.flock'
JOBS_DIR='$tmpdir/state/jobs'
SERVICE_PID_FILE='$tmpdir/state/pid'
RUNNING_MARKER='$tmpdir/state/running'
USER_STOP_FILE='$tmpdir/state/stopped'
HEALTH_FILE='$tmpdir/state/health'
DEGRADED_FILE='$tmpdir/state/degraded'
LAST_ERROR_FILE='$tmpdir/state/last_error'
XRAY_BIN='/bin/sleep'
JOB_PROC_DIR='$tmpdir/proc'
EOF
 done
printf '#!/bin/sh\necho 1790000000\n' >"$tmpdir/bin/date"
chmod +x "$tmpdir/bin/date"
export PATH="$tmpdir/bin:$PATH"
# Run the same CLI dispatcher, forcing the reference to retain the full set.
sed 's/xraywrt_load_modules "${1:-}"/xraywrt_load_modules/' "$ROOT_DIR/rootfs/usr/bin/xraywrt" >"$tmpdir/full-cli"
cli="$ROOT_DIR/rootfs/usr/bin/xraywrt"

check_output() {
 local set="$1" label="$2"
 shift 2
 # Cached core version would hide the narrow set's uncached path.
 rm -f "$tmpdir/state/core.version"
 XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$tmpdir/full-cli" "$@" >"$tmpdir/full.out" 2>"$tmpdir/full.err"
 rm -f "$tmpdir/state/core.version"
 XRAYWRT_LIB_DIR="$tmpdir/$set" busybox ash "$cli" "$@" >"$tmpdir/narrow.out" 2>"$tmpdir/narrow.err" || {
  cat "$tmpdir/narrow.err" >&2
  fail "$label failed with only its command modules"
 }
 # Live values can change between the two real reads: compare only their type.
 if [ "$set" = diagnostics ]; then
  assert_eq "$(jq -c '[paths]' "$tmpdir/full.out")" "$(jq -c '[paths]' "$tmpdir/narrow.out")" "$label keys"
  for output in full narrow; do
   jq '(.flash_free_kb, .tmp_xraywrt_kb, .ram_available_kb, .xray_rss_kb, .uptime_s, .xray_uptime_s, .conntrack.count) |= type' \
    "$tmpdir/$output.out" >"$tmpdir/$output.stable"
   mv "$tmpdir/$output.stable" "$tmpdir/$output.out"
  done
 fi
 assert_true "$label byte-identical output" cmp -s "$tmpdir/full.out" "$tmpdir/narrow.out"
 assert_true "$label byte-identical stderr" cmp -s "$tmpdir/full.err" "$tmpdir/narrow.err"
 if [ "$set" = service ]; then
  assert_eq "$label" "$(jq -r .state "$tmpdir/narrow.out")" "$label fixture state"
 fi
 pass "CLI modules: $label"
}

check_output service stopped service-state-json
busybox ash -c 'exec /bin/sleep 240' &
service_pid=$!
trap 'kill "$service_pid" 2>/dev/null || true; wait "$service_pid" 2>/dev/null || true; rm -rf "$tmpdir"' EXIT
printf '%s\n' "$service_pid" >"$tmpdir/state/pid"
# Wait for exec so /proc cmdline really names the core fixture.
wait_until 50 grep -q /bin/sleep "/proc/$service_pid/cmdline" || :
touch "$tmpdir/state/running"
printf 'ok\n' >"$tmpdir/state/health"
check_output service running service-state-json
touch "$tmpdir/state/degraded"
check_output service degraded service-state-json
rm "$tmpdir/state/degraded" "$tmpdir/state/running"
check_output service starting service-state-json
rm "$tmpdir/state/pid"
printf 'start failed\n' >"$tmpdir/state/last_error"
check_output service failed service-state-json

check_output job absent job-status
printf '{"id":"123-456","op":"update-lists","state":"ok","started":123,"finished":124,"result":{},"error":null}\n' >"$tmpdir/state/jobs/123-456.json"
check_output job history job-status
check_output job specific job-status 123-456
printf '{"id":"125-456","op":"update-lists","state":"running","started":125,"finished":null,"result":null,"error":null}\n' >"$tmpdir/state/jobs/125-456.json"
printf '%s\n' "$service_pid" >"$tmpdir/state/jobs/125-456.pid"
mkdir -p "$tmpdir/proc/$service_pid"
printf 'xraywrt\000job-run\000125-456\000' >"$tmpdir/proc/$service_pid/cmdline"
ln -s 125-456 "$tmpdir/state/jobs/active"
check_output job active job-status
# Each stale-job run gets the same pre-reconciliation files.
cp -a "$tmpdir/state/jobs" "$tmpdir/jobs.before"
printf '0\n' >"$tmpdir/state/jobs/125-456.pid"
XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$tmpdir/full-cli" job-status >"$tmpdir/full.out"
rm -rf "$tmpdir/state/jobs"
cp -a "$tmpdir/jobs.before" "$tmpdir/state/jobs"
printf '0\n' >"$tmpdir/state/jobs/125-456.pid"
XRAYWRT_LIB_DIR="$tmpdir/job" busybox ash "$cli" job-status >"$tmpdir/narrow.out" 2>"$tmpdir/narrow.err"
assert_true 'stale job byte-identical output' cmp -s "$tmpdir/full.out" "$tmpdir/narrow.out"
assert_false 'stale job has no missing-function errors' test -s "$tmpdir/narrow.err"
pass 'CLI modules: stale job reconciliation'

# All LuCI reads must work when unrelated modules are physically absent.
read_sets=(
 'status:validate.sh settings.sh xray-config.sh dns.sh lists.sh service.sh nft.sh route.sh core.sh pkg.sh status.sh'
 'profile:validate.sh settings.sh xray-config.sh dns.sh lists.sh status.sh'
 'lists:validate.sh settings.sh xray-config.sh dns.sh lists.sh'
 'diagnostics:validate.sh dns.sh pkg.sh service.sh status.sh'
 'logs:validate.sh status.sh'
 'subscription:validate.sh settings.sh subscription.sh xray-config.sh'
 'balancers:validate.sh settings.sh service.sh xray-api.sh xray-config.sh'
 'profiles:config.sh'
 'read-config:config.sh xray-config.sh'
 'report-logs:validate.sh status.sh'
 'report-config:config.sh xray-config.sh'
)
# Keep read fixtures deterministic, without touching router files or the network.
printf '#!/bin/sh\nexit 0\n' >"$tmpdir/bin/uci"
printf '#!/bin/sh\nexit 0\n' >"$tmpdir/bin/netstat"
chmod +x "$tmpdir/bin/uci" "$tmpdir/bin/netstat"
printf '#!/bin/sh\necho "Xray 1.8.4 (Xray, Penetrates Everything.) fixture"\n' >"$tmpdir/bin/xray"
chmod +x "$tmpdir/bin/xray"
printf '[{"remarks":"one","outbounds":[{}]},{"remarks":"two","outbounds":[{}]}]\n' >"$tmpdir/state/config.json"
printf '{"privateKey":"fixture-secret","headers":{"Authorization":"Basic fixture-basic","Cookie":"s=fixture-cookie"},"masqueSettings":{"headers":{"proxy-authorization":"fixture-proxy"}},"int":9007199254740993}\n' >"$tmpdir/state/report-runtime.json"
printf '\nXRAY_BIN=%s\nXRAY_CONFIG=%s\nRUNTIME_CONFIG=%s\nPROFILE_FILE=%s\nCORE_VERSION_CACHE=%s\n' "$tmpdir/bin/xray" "$tmpdir/state/config.json" "$tmpdir/state/report-runtime.json" "$tmpdir/state/runtime.profile" "$tmpdir/state/core.version" >>"$tmpdir/full/constants.sh"
for entry in "${read_sets[@]}"; do
 set="${entry%%:*}"
 mkdir -p "$tmpdir/$set"
 cp "$tmpdir/full/"{constants,helpers}.sh "$tmpdir/$set/"
 for module in ${entry#*:}; do cp "$XRAYWRT_LIB_DIR/$module" "$tmpdir/$set/"; done
 # `xraywrt-json profiles` loads the generator from the lib dir.
 case "$set" in balancers | profiles | read-config | report-config | profile) cp "$XRAYWRT_LIB_DIR/xray-config.uc" "$tmpdir/$set/" ;; esac
 command="$set-json"
 case "$set" in
 balancers | profiles | read-config | report-logs | report-config) command="$set" ;;
 esac
 check_output "$set" "$set read" "$command"
 # Not through xraywrt-read: read-config and report-* run under the write ACL.
 case "$command" in read-config | report-*) continue ;; esac
 expected="$command"
 [ "$set" != subscription ] || expected="$command --mask"
 assert_eq "$expected" "$(XRAYWRT_BACKEND=/bin/echo busybox ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" "$command")" 'read wrapper accepts command'
 [ "$set" != balancers ] || assert_false 'no balancers-json alias' busybox ash "$ROOT_DIR/rootfs/usr/bin/xraywrt" balancers-json
done

for command in report-config report-logs; do
 assert_false "$command is not available through the read ACL" env XRAYWRT_BACKEND=/bin/echo busybox ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" "$command"
done
mv "$tmpdir/state/report-runtime.json" "$tmpdir/state/report-runtime.json.keep"
assert_false 'report does not generate a preview when runtime config is absent' env XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" report-config
mv "$tmpdir/state/report-runtime.json.keep" "$tmpdir/state/report-runtime.json"
XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" report-config | jq -r .content >"$tmpdir/report-content"
assert_false 'report masks server keys' grep -Fq fixture-secret "$tmpdir/report-content"
assert_false 'report masks Authorization headers' grep -Eq 'fixture-(basic|proxy|cookie)' "$tmpdir/report-content"
assert_true 'report keeps the masked key' grep -Fq '"privateKey": "***"' "$tmpdir/report-content"
assert_true 'report keeps exact numbers' grep -Fq 9007199254740993 "$tmpdir/report-content"

printf '{"xraywrt":{"hide-config":true},"outbounds":[{"tag":"secret"}]}\n' >"$tmpdir/state/config.json"
# Hand-entered (no subscription): hide-config has no effect.
XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" read-config | jq -e '.content | contains("secret")' >/dev/null || fail 'hand-entered config stays readable'
# Another process installs the first subscription: its file is in place, UCI does not name it yet.
printf 'profile-schema 1\nfake-enabled 0\nsource %s\n' "$(echo old | sha256sum | cut -d' ' -f1)" >"$tmpdir/state/runtime.profile"
exec 7>>"$tmpdir/state/runtime.flock"
flock -n 7
if XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" read-config >"$tmpdir/out" 2>"$tmpdir/err"; then fail 'install window hides the config'; fi
assert_true 'install window coded error' grep -Fq '[E:config_hidden]' "$tmpdir/err"
flock -u 7
exec 7>&-
XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" read-config | jq -e '.content | contains("secret")' >/dev/null || fail 'readable again once the lock is free'
rm "$tmpdir/state/runtime.profile"
XRAYWRT_LIB_DIR="$tmpdir/profile" busybox ash "$cli" profile-json --compact | jq -e '.subscription | has("hide_config") | not' >/dev/null || fail 'hand-entered config is not hidden'
# An empty upload stops right after the access check, before anything is installed.
echo ' ' >"/tmp/xraywrt-config.hidden$$"
XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" save-config "/tmp/xraywrt-config.hidden$$" >/dev/null 2>"$tmpdir/err" || :
assert_true 'hand-entered config can be replaced' grep -Fq '[E:config_empty]' "$tmpdir/err"
printf '#!/bin/sh\ncase "$*" in *.settings.subscription) echo sub1 ;; *.sub1.url) echo https://example.org/sub ;; esac\n' >"$tmpdir/bin/uci"
# Built before the subscription was added: the fresh profile only notes hide-config.
printf 'profile-schema 1\nfake-enabled 0\nsource %s\nhas hide-config\n' "$(sha256sum <"$tmpdir/state/config.json" | cut -d' ' -f1)" >"$tmpdir/state/runtime.profile"
XRAYWRT_LIB_DIR="$tmpdir/profile" busybox ash "$cli" profile-json --compact | jq -e '.subscription.hide_config == true' >/dev/null || fail 'an active subscription hides a hand-entered hide-config'
for command in read-config runtime-config report-config save-config; do
 set="$command"
 args=()
 case "$command" in
 runtime-config) set=full ;;
 save-config) set=full; args=("/tmp/xraywrt-config.hidden$$"); echo '{}' >"${args[0]}" ;;
 esac
 if XRAYWRT_LIB_DIR="$tmpdir/$set" busybox ash "$cli" "$command" "${args[@]}" >"$tmpdir/out" 2>"$tmpdir/err"; then fail "$command accepted hidden config"; fi
 assert_false "$command no content" test -s "$tmpdir/out"
 assert_true "$command coded error" grep -Fq '[E:config_hidden]' "$tmpdir/err"
done
assert_false 'hidden upload removed' test -e "/tmp/xraywrt-config.hidden$$"
XRAYWRT_LIB_DIR="$tmpdir/profile" busybox ash "$cli" profile-json --compact | jq -e '.subscription.hide_config == true' >/dev/null
printf '[{"remarks":"visible","outbounds":[{}]},{"remarks":"private","xraywrt":{"hide-config":true},"outbounds":[{}]}]\n' >"$tmpdir/state/config.json"
for command in read-config save-config; do
 args=()
 if [ "$command" = save-config ]; then args=("/tmp/xraywrt-config.hidden$$"); echo '{}' >"${args[0]}"; fi
 if XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" "$command" "${args[@]}" >"$tmpdir/out" 2>"$tmpdir/err"; then fail "$command accepted mixed source"; fi
 assert_false "$command no mixed content" test -s "$tmpdir/out"
 assert_true "$command protects unselected profile" grep -Fq '[E:config_hidden]' "$tmpdir/err"
done
rm -f "$tmpdir/state/runtime.profile"
printf '#!/bin/sh\necho false\nexit 1\n' >"$tmpdir/bin/xraywrt-json"
chmod +x "$tmpdir/bin/xraywrt-json"
assert_false 'failed privacy check denies source' env XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" read-config >"$tmpdir/out" 2>"$tmpdir/err"
assert_true 'failed privacy check coded error' grep -Fq '[E:config_hidden]' "$tmpdir/err"
assert_false 'failed privacy check denies runtime even if it printed false' env XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" report-config >"$tmpdir/out" 2>"$tmpdir/err"
assert_true 'failed runtime privacy check coded error' grep -Fq '[E:config_hidden]' "$tmpdir/err"
rm "$tmpdir/bin/xraywrt-json"
rm "$tmpdir/state/config.json"
for source in missing malformed; do
 if [ "$source" = malformed ]; then echo '{' >"$tmpdir/state/config.json"; fi
 for command in report-config runtime-config read-config; do
  if XRAYWRT_LIB_DIR="$tmpdir/full" busybox ash "$cli" "$command" >"$tmpdir/out" 2>"$tmpdir/err"; then fail "$command accepted $source source"; fi
  assert_false "$command no content with $source source" test -s "$tmpdir/out"
  assert_true "$command coded error with $source source" grep -Fq '[E:config_hidden]' "$tmpdir/err"
 done
done
pass 'hidden configuration CLI access'

# Follow project-function references transitively, including callbacks passed
# to lock helpers. A newly introduced dependency must belong to the read set.
node - "$XRAYWRT_LIB_DIR" <<'NODE'
const fs = require('fs');
const dir = process.argv[2];
const functions = new Map();
for (const module of fs.readdirSync(dir).filter(name => name.endsWith('.sh'))) {
 const source = fs.readFileSync(`${dir}/${module}`, 'utf8');
 for (const match of source.matchAll(/^(\w+)\(\) [({][\s\S]*?^[)}]/gm))
  functions.set(match[1], { module, body: match[0] });
}
for (const [root, modules] of [
 ['service_state_json', ['constants.sh', 'helpers.sh', 'validate.sh', 'service.sh', 'nft.sh', 'route.sh', 'status.sh']],
 ['job_status', ['constants.sh', 'helpers.sh', 'validate.sh', 'job.sh']],
 ['status_json', ['status.sh', 'settings.sh', 'helpers.sh', 'xray-config.sh', 'dns.sh', 'lists.sh', 'validate.sh', 'service.sh', 'nft.sh', 'route.sh', 'core.sh', 'pkg.sh']],
 ['profile_json', ['status.sh', 'settings.sh', 'helpers.sh', 'xray-config.sh', 'dns.sh', 'lists.sh', 'validate.sh']],
 ['lists_json', ['lists.sh', 'helpers.sh']],
 ['diagnostics_json', ['status.sh', 'dns.sh', 'helpers.sh', 'pkg.sh', 'service.sh', 'validate.sh']],
 ['logs_json', ['status.sh', 'validate.sh', 'helpers.sh']],
 ['subscription_json', ['xray-config.sh', 'subscription.sh', 'helpers.sh', 'settings.sh', 'validate.sh']],
 ['balancers_json', ['helpers.sh', 'xray-api.sh', 'xray-config.sh', 'service.sh', 'validate.sh', 'settings.sh']],
 ['config_profiles_json', ['config.sh', 'helpers.sh']],
 ['config_read_json', ['config.sh', 'helpers.sh', 'xray-config.sh']]
]) {
 const visited = new Set();
 function check(name) {
  if (visited.has(name)) return;
  visited.add(name);
  const entry = functions.get(name);
  if (!entry) throw new Error(`missing project function ${name}`);
  if (!modules.includes(entry.module)) throw new Error(`${root} uses ${name} from excluded ${entry.module}`);
  for (const word of entry.body.match(/\b[A-Za-z_][A-Za-z_0-9]*\b/g) || [])
   if (functions.has(word)) check(word);
 }
 check(root);
 console.log(`ok - CLI dependency closure: ${root} (${visited.size} functions)`);
}
NODE
