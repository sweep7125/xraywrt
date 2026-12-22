#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
load_modules constants.sh helpers.sh validate.sh xray-config.sh lists.sh nft.sh job.sh service.sh

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
setup_runtime_paths "$tmpdir"
lists_ensure_files
mkdir -p "$POLICY_CACHE_DIR" "$PKG_TMP_DIR"
settings_load() { :; }
service_ready() { return 0; }
service_running() { return 0; }
with_lock() { "$@"; }
nft_apply() { printf 'apply\n' >>"$tmpdir/applied"; }
http_fetch() {
 case "$mode:$1" in
 all-fail:* | mixed:*fail.example*) FETCH_ERROR=network; return 1 ;;
 esac
 printf '9.9.9.9\n' >"$2"
}

printf '%s core\n' https://ok.example/list https://fail.example/list >"$RULES_FILE"
ok_cache="$(lists_cache_file https://ok.example/list)"
fail_cache="$(lists_cache_file https://fail.example/list)"
for mode in mixed all-fail unchanged; do
 printf '9.9.9.9\n' >"$ok_cache"
 [ "$mode" = unchanged ] || printf '1.1.1.1\n' >"$ok_cache"
 printf '9.9.9.9\n' >"$fail_cache"
 [ "$mode" = unchanged ] || printf '8.8.8.8\n' >"$fail_cache"
 : >"$tmpdir/applied"
 rc=0
 lists_refresh >"$tmpdir/out" 2>"$tmpdir/err" || rc=$?
 case "$mode" in
 mixed)
  assert_eq 0 "$rc" 'accepted partial refresh returns compatible success'
  assert_eq partial "$(jq -r .apply_status "$tmpdir/out")" 'mixed refresh is partial, not ordinary success'
  assert_eq apply "$(cat "$tmpdir/applied")" 'partial refresh applies changed cache'
  assert_eq 9.9.9.9 "$(cat "$ok_cache")" 'successful URL cache updated'
  assert_eq 8.8.8.8 "$(cat "$fail_cache")" 'failed URL cache preserved'
  assert_eq 'Error: Failed to update 1 of 2 remote lists: Remote list fetch failed: fail.example (network) [E:lists_download|1|2|fail.example|network]' "$(cat "$tmpdir/err")" 'partial refresh reports count and first error'
  ;;
 all-fail)
  assert_eq 1 "$rc" 'all failed refresh returns failure'
  assert_eq '' "$(cat "$tmpdir/applied")" 'all failed refresh does not apply'
  assert_eq 1.1.1.1 "$(cat "$ok_cache")" 'first failed cache preserved'
  assert_eq 8.8.8.8 "$(cat "$fail_cache")" 'second failed cache preserved'
  assert_eq 'Error: Failed to update 2 of 2 remote lists: Remote list fetch failed: ok.example (network) [E:lists_download|2|2|ok.example|network]' "$(cat "$tmpdir/err")" 'all failed refresh reports first error'
  ;;
 unchanged)
  assert_eq 0 "$rc" 'unchanged successful refresh returns success'
  assert_eq false "$(jq -r .changed "$tmpdir/out")" 'unchanged successful refresh JSON'
  assert_eq '' "$(cat "$tmpdir/applied")" 'unchanged refresh does not apply'
  assert_eq '' "$(cat "$tmpdir/err")" 'unchanged refresh has no error'
  ;;
 esac
 pass "lists_refresh $mode"
done

# A changed core list can shadow a later tag even when that tag has no URL.
test_shadow_refresh() {
 local mode=unchanged PROFILE_FILE="$tmpdir/shadow.profile" RULES_FILE="$tmpdir/shadow.rules" POLICY_CACHE_DIR="$tmpdir/shadow-cache"
 mkdir -p "$POLICY_CACHE_DIR"
 printf 'rules-target proxy\n' >"$PROFILE_FILE"
 printf 'https://ok.example/list;443;udp core\n9.9.9.9 proxy\n' >"$RULES_FILE"
 printf '1.1.1.1\n' >"$(lists_cache_file https://ok.example/list)"
 (
  service_reload() { printf 'reload\n' >>"$tmpdir/applied"; }
  : >"$tmpdir/applied"
  lists_refresh >"$tmpdir/out" 2>"$tmpdir/err"
  assert_eq reload "$(cat "$tmpdir/applied")" 'refresh rebuilds a tag shadowed by a changed core URL'
 )
}
test_shadow_refresh
pass 'changed address shadow cache rebuilds the core routing config'

# The prescribed successful retry clears only its own warning, even if unchanged.
mode=unchanged
printf 'Fetch failed [E:apply_lists]\n' >"$APPLY_WARNING_FILE"
lists_refresh >/dev/null
assert_false 'successful remote-list retry clears fetch warning' test -e "$APPLY_WARNING_FILE"
printf 'Routing failed [E:apply_partial]\n' >"$APPLY_WARNING_FILE"
lists_refresh >/dev/null
assert_true 'remote-list retry retains unrelated routing warning' test -s "$APPLY_WARNING_FILE"
(
 lists_install() { echo 0; }
 cron_update() { :; }
 printf 'Fetch failed [E:apply_lists]\n' >"$APPLY_WARNING_FILE"
 lists_apply - - - - >/dev/null
 assert_false 'successful list apply clears fetch warning' test -e "$APPLY_WARNING_FILE"
)
printf '%s\n' 'Routing failed [E:apply_partial]' 'Saved [E:subscription_lists]' 'Refused [E:lists_refused|1|2|ok.example]' >"$APPLY_WARNING_FILE"
lists_refresh >/dev/null
assert_eq 'Routing failed [E:apply_partial]' "$(cat "$APPLY_WARNING_FILE")" 'a retry removes only the list lines'
# Every list code is a list warning: it must not count as unapplied work. lists_update is the form of 0.2.4.
for code in 'lists_download|1|2|ok.example|http_500' 'lists_storage|1|2|ok.example' 'lists_core_missing|1|2|ok.example' \
 'lists_unread|1|2|ok.example' 'lists_regexp|1|2|ok.example' 'lists_large|1|2' 'lists_refused|1|2|ok.example' 'lists_update|1|2|old text'; do
 printf 'Failed [E:%s]\n' "$code" >"$APPLY_WARNING_FILE"
 assert_false "$code is not pending work" apply_warning_pending
 lists_refresh >/dev/null
 assert_false "$code is cleared by a good refresh" test -e "$APPLY_WARNING_FILE"
done
pass 'successful list retry clears only its own warning'

# The start after Connect reloads: a list that is still refused stays on Home, applied changes do not.
(
 settings_require() { :; }
 cron_update() { :; }
 service_live() { :; }
 runtime_refresh() { :; }
 route_setup() { :; }
 dns_apply() { :; }
 NFT_LOADED=0
 list_lines=$'Saved [E:subscription_lists]\nRefused [E:lists_refused|1|1|ok.example]'
 printf '%s\n' 'Routing failed [E:apply_partial]' "$list_lines" 'Backup [E:apply_backup]' >"$APPLY_WARNING_FILE"
 service_reload
 assert_eq "$list_lines" "$(cat "$APPLY_WARNING_FILE")" 'a reload keeps only the list lines'
 policy_apply() { :; }
 printf '%s\n' "$list_lines" 'Backup [E:apply_backup]' >"$APPLY_WARNING_FILE"
 service_reload
 assert_eq "$list_lines" "$(cat "$APPLY_WARNING_FILE")" 'service_reload itself keeps the list lines too'
 echo 'Routing failed [E:apply_partial]' >"$APPLY_WARNING_FILE"
 service_reload
 assert_false 'no file when nothing is left' test -e "$APPLY_WARNING_FILE"
)
pass 'a reload keeps the warning about a refused list'

# Saving a link to an error page keeps the save and names the reason in the result and on Home.
(
 mode=page
 http_fetch() { printf '<html>Not a list</html>\n' >"$2"; }
 lists_install() { echo 1; }
 rm -f "$APPLY_WARNING_FILE" "$ok_cache" "$fail_cache"
 lists_apply - - - >"$tmpdir/out" 2>"$tmpdir/err"
 assert_eq true:partial "$(jq -r '"\(.changed):\(.apply_status)"' "$tmpdir/out")" 'the lists are saved, the result is partial'
 reason='Failed to update 2 of 2 remote lists: Remote list has no valid entries, not used: ok.example [E:lists_refused|2|2|ok.example]'
 assert_eq "$reason" "$(jq -r '.warnings[1]' "$tmpdir/out")" 'the result names the reason'
 assert_file_contains "$APPLY_WARNING_FILE" "$reason" 'the reason stays on Home'
 assert_eq "Error: $reason" "$(cat "$tmpdir/err")" 'the error is still printed'
 printf '1.1.1.1\n' >"$ok_cache"
 lists_refresh >/dev/null 2>"$tmpdir/err" || :
 assert_file_contains "$tmpdir/err" 'Remote list has no valid entries, not used: ok.example [E:lists_refused|2|2|ok.example]' 'a kept copy names the refused list'
 rm -f "$ok_cache"
 http_fetch() { printf '9.9.9.9\n' >"$2"; }
 lists_apply - - - >"$tmpdir/out" 2>/dev/null
 assert_eq null "$(jq -c .warnings "$tmpdir/out" | sed 's/^\[\]$/null/')" 'a repaired link has no warning'
 assert_false 'a repaired link clears the warning' test -e "$APPLY_WARNING_FILE"
)
pass 'a refused first download is visible after a save'

# Routing failure must win when a partial fetch also fails.
(
 mode=mixed
 printf '1.1.1.1\n' >"$ok_cache"
 nft_apply() { return 1; }
 lists_refresh >"$tmpdir/routing-partial" 2>/dev/null
 assert_file_contains "$APPLY_WARNING_FILE" '[E:apply_partial]' 'routing failure is not hidden by failed fetch'
 mode=unchanged
 lists_refresh >/dev/null
 assert_file_contains "$APPLY_WARNING_FILE" '[E:apply_partial]' 'unchanged successful fetch does not erase unapplied routing'
)
pass 'mixed fetch and routing failures retain the routing warning'

# A publication error is a failed URL too, and leaves the old cache intact.
(
 mode=unchanged
 printf '1.1.1.1\n' >"$ok_cache"
 atomic_copy() { return 1; }
 assert_false 'cache write failure fails refresh' lists_refresh >"$tmpdir/out" 2>"$tmpdir/err"
 assert_eq 1.1.1.1 "$(cat "$ok_cache")" 'cache write failure preserves old cache'
 assert_eq 'Error: Failed to update 1 of 2 remote lists: Remote list cache write failed: ok.example [E:lists_storage|1|2|ok.example]' "$(cat "$tmpdir/err")" 'cache write failure counted'
)
pass 'lists_refresh cache write failure'

# Run the real job dispatcher and finalizer around the real failed refresh.
mode=all-fail
JOBS_DIR="$tmpdir/jobs"
job_dir_prepare
id=1-4242
jq -nc --arg id "$id" '{id:$id,op:"update-lists",state:"running",started:1,finished:null,result:null,error:null}' >"$JOBS_DIR/$id.json"
ln -s "$id" "$JOBS_DIR/active"
job_run "$id" update-lists
assert_eq error "$(jq -r .state "$JOBS_DIR/$id.json")" 'failed refresh finishes job with error'
assert_eq 'Failed to update 2 of 2 remote lists: Remote list fetch failed: ok.example (network) [E:lists_download|2|2|ok.example|network]' "$(jq -r .error "$JOBS_DIR/$id.json")" 'job exposes refresh failure'
assert_false 'failed refresh releases job slot' test -L "$JOBS_DIR/active"
pass 'lists_refresh failure reaches job status'

# Rejected rules: neither a changed list nor a degraded core may bring the advice to restart.
(
 mode=unchanged
 cron_update() { :; }
 runtime_refresh() { err_code config_rejected 'NOSUCH'; return 1; }
 profile_get() { :; }
 lists_install() { echo 1; }
 printf 'rules-target proxy\n' >"$PROFILE_FILE"
 printf 'https://ok.example/list proxy\n' >"$RULES_FILE"
 codes() { grep -o 'E:[a-z_]*' "$1" | tr '\n' ' '; }
 printf '1.1.1.1\n' >"$ok_cache"
 lists_refresh >"$tmpdir/out" 2>/dev/null
 assert_eq 'E:apply_rejected E:config_rejected ' "$(codes "$APPLY_WARNING_FILE")" 'changed list, rejected rules: the reason stays on Home'
 assert_eq 'E:apply_rejected E:config_rejected ' "$(codes "$tmpdir/out")" 'changed list, rejected rules: the result names the reason'
 rm -f "$APPLY_WARNING_FILE"
 service_ready() { return 1; }
 : >"$DEGRADED_FILE"
 printf 'a.example direct\n' >"$tmpdir/new"
 lists_apply "$tmpdir/new" - - >"$tmpdir/out" 2>/dev/null
 assert_eq 'E:apply_rejected E:config_rejected ' "$(codes "$tmpdir/out")" 'degraded core, rejected rules: the result names the reason'
 # Nothing stored, e.g. the lock stayed busy: still not a success.
 rm -f "$APPLY_WARNING_FILE"
 service_reload() { return 1; }
 lists_apply "$tmpdir/new" - - >"$tmpdir/out" 2>/dev/null
 assert_eq 'E:apply_partial ' "$(codes "$tmpdir/out")" 'a reload that did not start keeps the general text'
 rm -f "$DEGRADED_FILE" "$APPLY_WARNING_FILE"
)
pass 'rejected rules keep their reason'
