#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh xray-config.sh lists.sh service.sh
setup_runtime_paths "$tmpdir"
setup_list_paths "$tmpdir"
lists_ensure_files
settings_load() { :; }
subscription_due() { return 1; }
# No core in the fixture: keep the hourly core repair out of the list ticks.
packages_due() { :; }
LISTS_INTERVAL=1

# Even the refresh stub must not run on a URL-free cron tick.
(
 lists_update_remote() { echo refresh >>"$tmpdir/unexpected"; echo unchanged; }
 lists_cache_gc() { echo gc >>"$tmpdir/unexpected"; }
 http_fetch() { echo fetch >>"$tmpdir/unexpected"; }
 auto_update
 assert_false 'idle auto-update never refreshes, fetches or runs GC' test -e "$tmpdir/unexpected"
 assert_false 'idle auto-update creates no cache directory' test -d "$POLICY_CACHE_DIR"
)
pass 'auto-update skips remote lists entirely without URLs'

# Count across command substitutions and pipelines, using the real refresh/GC.
eval "$(declare -f lists_urls | sed '1s/lists_urls/original_lists_urls/')"
lists_urls() { echo call >>"$tmpdir/url-calls"; original_lists_urls "$@"; }
http_fetch() { echo fetch >>"$tmpdir/fetches"; printf '9.9.9.9\n' >"$2"; }
with_lock() { "$@"; }
service_ready() { :; }
lists_policy_apply() { echo apply >>"$tmpdir/applied"; }
printf 'https://one.example/list core\nhttps://one.example/list direct\n' >"$RULES_FILE"
printf 'https://two.example/list\n' >"$SRC_LIST_FILE"
mkdir -p "$POLICY_CACHE_DIR"
stale="$(lists_cache_file https://removed.example/list)"
printf '1.1.1.1\n' >"$stale"
auto_update
assert_eq 2 "$(wc -l <"$tmpdir/url-calls" | tr -d ' ')" 'auto-update computes URL set for the due check and once for the refresh with GC'
assert_eq 2 "$(wc -l <"$tmpdir/fetches" | tr -d ' ')" 'each distinct configured URL fetched once'
assert_eq apply "$(cat "$tmpdir/applied")" 'changed cache applies policy'
assert_false 'GC uses the same URL set' test -e "$stale"
pass 'auto-update reuses one URL set for fetch and GC'

# Standalone refresh also computes once; explicit empty input must not recompute.
: >"$tmpdir/url-calls"
lists_update_remote 1 >/dev/null
assert_eq 1 "$(wc -l <"$tmpdir/url-calls" | tr -d ' ')" 'standalone refresh computes URL set once'
: >"$tmpdir/url-calls"
lists_update_remote 0 '' >/dev/null
assert_false 'explicit empty URL set is reused' test -s "$tmpdir/url-calls"
pass 'standalone refresh reuses its URL set'

: >"$tmpdir/url-calls"
LISTS_INTERVAL=0
auto_update
assert_false 'disabled list interval does not compute URLs' test -s "$tmpdir/url-calls"
pass 'disabled interval skips URL collection'

# Partial discovery must never be mistaken for the complete live URL set.
stale_guard="$(lists_cache_file https://guard.example/list)"
printf "1.1.1.1\n" >"$stale_guard"
(
 lists_source() { [ "$1" != src ] || return 1; printf '%s\n' 'https://partial.example/list'; }
 lists_rules_urls() { :; }
 if lists_update_remote 0 >/dev/null 2>&1; then fail 'partial URL discovery must fail'; fi
 assert_true 'failed discovery keeps existing cache' test -f "$stale_guard"
)
(
 lists_source() { printf '%s\n' 'https://partial.example/list'; }
 lists_rules_urls() { printf '%s\n' 'https://other.example/list'; return 1; }
 assert_false 'rules URL discovery failure reaches GC' lists_cache_gc >/dev/null 2>&1
 assert_true 'GC keeps cache after rules discovery failure' test -f "$stale_guard"
)
(
 profile_entries() { printf '%s\n' 'https://partial.example/list'; return 1; }
 assert_false 'profile failure reaches URL discovery' original_lists_urls >/dev/null 2>&1
 assert_false 'profile failure reaches standalone refresh' lists_update_remote 0 >/dev/null 2>&1
 assert_true 'profile failure keeps cache' test -f "$stale_guard"
)
(
 LISTS_INTERVAL=1
 lists_urls() { printf '%s\n' 'https://partial.example/list'; return 1; }
 lists_update_remote() { echo called >>"$tmpdir/unexpected-cron-refresh"; }
 assert_false 'cron reports URL discovery failure' auto_update >/dev/null 2>&1
 assert_false 'cron does not refresh after failed discovery' test -e "$tmpdir/unexpected-cron-refresh"
 assert_true 'cron keeps cache after failed discovery' test -f "$stale_guard"
)
(
 LISTS_INTERVAL=1
 lists_urls() { printf '%s\n' 'https://partial.example/list'; [ "${1:-}" = used ]; }
 if lists_due_urls >/dev/null; then fail 'a failed second read of the links must fail'; fi
)
(
 lists_source() { printf '%s\n' 'partial'; return 1; }
 assert_false 'resolve reports source failure' lists_resolve dst "$tmpdir/out4" "$tmpdir/out6" >/dev/null 2>&1
 assert_false 'resolve removes partial source' test -e "$PKG_TMP_DIR/list.dst.$$"
)
(
 lists_source() { :; }
 lists_rules_urls() { :; }
 lists_update_remote 0 >/dev/null
 assert_false 'successful empty discovery cleans stale cache' test -f "$stale_guard"
)
pass 'URL discovery fails closed without preventing empty-source cleanup'
stale_guard2="$(lists_cache_file https://guard2.example/list)"
printf "1.1.1.1\n" >"$stale_guard2"
(
 XRAY_CONFIG="$tmpdir/config-present"
 : >"$XRAY_CONFIG"
 profile_ensure() { return 1; }
 http_fetch() { echo called >>"$tmpdir/unexpected-profile-fetch"; }
 assert_false 'profile failure reaches refresh' lists_update_remote 1 >/dev/null 2>&1
 assert_false 'profile failure prevents fetch' test -e "$tmpdir/unexpected-profile-fetch"
 assert_true 'profile failure preserves cache' test -f "$stale_guard2"
)
(
 XRAY_CONFIG="$tmpdir/config-present"
 profile_ensure() { echo ensure >>"$tmpdir/ensure-calls"; }
 profile_get() { echo fake-ip; }
 profile_entries() { [ "$1" != direct-ip ] || echo https://provider-direct.example/list; }
 lists_rules_urls() { :; }
 # A switch to core downloads nothing: its list must already be here.
 assert_eq https://provider-direct.example/list "$(original_lists_urls | tail -n 1)" 'fake-ip also finds the direct list of core, after the lists it uses'
 # A dead link that fake-ip does not use is no error; in core it is.
 http_fetch() { FETCH_ERROR=http_404; return 1; }
 lists_urls() { original_lists_urls "$@"; }
 : >"$SRC_LIST_FILE"
 lists_update_remote 1 >/dev/null 2>&1 || fail 'a dead unused link fails the update in fake-ip'
 LISTS_INTERVAL=24
 assert_eq '' "$(lists_due_urls)" 'a missing unused list alone is not due in fake-ip'
 profile_get() { echo core; }
 assert_eq https://provider-direct.example/list "$(lists_due_urls)" 'it is due in core'
 if lists_update_remote 1 >/dev/null 2>"$tmpdir/dead.err"; then fail 'a dead direct link passes in core'; fi
 assert_file_contains "$tmpdir/dead.err" 'provider-direct.example (http_404)' 'core names the dead link'
 : >"$tmpdir/ensure-calls"
 http_fetch() { printf '9.9.9.9\n' >"$2"; }
 lists_update_remote 0 >/dev/null
 assert_eq 1 "$(wc -l <"$tmpdir/ensure-calls" | tr -d ' ')" 'profile ensured once before URL snapshot'
)
pass 'profile is checked before URL discovery'
printf "1.1.1.1\n" >"$stale_guard2"
(
 RULES_FILE="$tmpdir"
 assert_false 'rules read error reaches refresh' lists_update_remote 0 >/dev/null 2>&1
 assert_true 'rules read error preserves cache' test -f "$stale_guard2"
)
pass 'rules read error preserves cache'

(
 settings_require() { :; }
 cron_sync() { assert_eq 1 "$2" 'nightly checks keep hourly cron'; }
 LISTS_INTERVAL=0 CRON_MINUTE=17
 cron_update
)
pass 'nightly manifest check always scheduled'

(
 source "$XRAYWRT_LIB_DIR/subscription.sh"
 settings_load() { :; }
 cron_update() { :; }
 lists_urls() { echo call >>"$tmpdir/settled-urls"; printf '%s\n' 'https://one.example/list'; }
 lists_update_remote() { printf '%s\n' "$2" >"$tmpdir/settled-snapshot"; echo changed; }
 with_lock() { echo apply >>"$tmpdir/settled-applied"; }
 result="$(subscription_settled applied)"
 assert_eq applied "$result" 'subscription preserves result'
 assert_eq 1 "$(wc -l <"$tmpdir/settled-urls" | tr -d ' ')" 'subscription discovers URLs once'
 assert_eq 'https://one.example/list' "$(cat "$tmpdir/settled-snapshot")" 'subscription passes discovered snapshot'
 assert_eq apply "$(cat "$tmpdir/settled-applied")" 'changed lists applied'
 lists_update_remote() { echo changed; return 1; }
 : >"$tmpdir/settled-applied"
 result="$(subscription_settled '{"action":"updated"}')"
 assert_eq updated:partial "$(jq -r '"\(.action):\(.apply_status)"' <<<"$result")" 'partial refresh keeps the action and is reported'
 assert_eq apply "$(cat "$tmpdir/settled-applied")" 'partially changed lists still applied'
 lists_urls() { :; }
 lists_update_remote() { echo called >"$tmpdir/unexpected-settled-refresh"; }
 subscription_settled applied >/dev/null
 assert_false 'empty subscription URLs skip refresh' test -e "$tmpdir/unexpected-settled-refresh"
 lists_urls() { echo 'https://partial.example/list'; return 1; }
 subscription_settled applied >/dev/null
 assert_false 'failed subscription discovery skips refresh' test -e "$tmpdir/unexpected-settled-refresh"
)
pass 'subscription reuses discovered URL snapshot'
