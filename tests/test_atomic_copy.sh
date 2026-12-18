#!/usr/bin/env bash

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
exec 3>&2
load_modules constants.sh helpers.sh validate.sh xray-config.sh lists.sh dns.sh subscription.sh service.sh
random_hex() { printf 0a1b2c3d; }

# Exercise the primitive in BusyBox ash, including partially written staging.
for outcome in success cp-failure mv-failure; do
 mkdir -p "$tmpdir/$outcome/source" "$tmpdir/$outcome/destination"
 printf 'new content\n' >"$tmpdir/$outcome/source/input"
 printf 'old content\n' >"$tmpdir/$outcome/destination/output"
 XRAYWRT_LIB_DIR="$XRAYWRT_LIB_DIR" ash -s -- "$tmpdir/$outcome" "$outcome" <<'ASH'
 . "$XRAYWRT_LIB_DIR/helpers.sh"
 src="$1/source/input"
 dst="$1/destination/output"
 outcome="$2"
 command -v atomic_copy >/dev/null || { echo 'FAIL: atomic_copy helper missing' >&2; exit 1; }
 cp() {
  [ "$2" = "$dst.new.$$" ] || exit 2
  [ "$(cat "$dst")" = 'old content' ] || exit 3
  if [ "$outcome" = cp-failure ]; then printf partial >"$2"; return 1; fi
  command cp "$@"
 }
 mv() {
  [ "$1" = -f ] && [ "$2" = "$dst.new.$$" ] && [ "$3" = "$dst" ] || exit 4
  [ "$outcome" != mv-failure ] || return 1
  command mv "$@"
 }
 rc=0
 atomic_copy "$src" "$dst" || rc=$?
 case "$outcome" in
 success) [ "$rc" = 0 ] && [ "$(cat "$dst")" = 'new content' ] || exit 5 ;;
 *) [ "$rc" = 1 ] && [ "$(cat "$dst")" = 'old content' ] || exit 6 ;;
 esac
 [ ! -e "$dst.new.$$" ] || exit 7
ASH
 pass "atomic_copy $outcome preserves atomic sibling publication"
done

printf 'old\n' >"$tmpdir/output"
atomic_output "$tmpdir/output" printf 'new\n' || fail 'atomic_output failed'
assert_eq new "$(cat "$tmpdir/output")" 'atomic_output publishes the output'
assert_false 'atomic_output reports a failing command' atomic_output "$tmpdir/output" false
assert_eq new "$(cat "$tmpdir/output")" 'a failing command keeps the old file'
assert_false 'atomic_output leaves no staging file' test -e "$tmpdir/output.tmp.$$"
pass 'atomic_output replaces the file only when the command succeeds'

for consumer in remote metadata list dns; do
 for outcome in success cp-failure mv-failure; do
 (
  setup_runtime_paths "$tmpdir/$consumer-$outcome"
  fake_uci_reset
  target="$PKG_PERSIST_DIR/output"
  : >"$tmpdir/warnings"
  warn() { echo "$*" >>"$tmpdir/warnings"; }
  case "$consumer" in
  dns)
   target="$PKG_PERSIST_DIR/$DNS_CONF_NAME"
   settings_require() { :; }
   dns_confdirs() { echo "$PKG_PERSIST_DIR"; }
   dns_render() { echo no-resolv >"$1"; }
   dns_restart_dnsmasq() { :; }
   publish() { dns_apply; }
   expected=no-resolv
   ;;
  remote)
   POLICY_CACHE_DIR="$PKG_PERSIST_DIR/cache"
   mkdir -p "$POLICY_CACHE_DIR"
   target="$(lists_cache_file https://lists.example/test)"
   lists_urls() { echo https://lists.example/test; }
   lists_cache_gc() { :; }
   http_fetch() { echo 9.9.9.9 >"$2"; }
   publish() { lists_update_remote 1; }
   expected=9.9.9.9
   ;;
  metadata)
   SUBSCRIPTION_META_FILE="$target"
   set_active_subscription https://subscription.example/config
   settings_load() { SUBSCRIPTION_URL=https://subscription.example/config; }
   http_fetch() { echo '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}' >"$2"; : >"$6"; }
   subscription_metadata_from_headers() { echo '{"profile_title":"new"}'; }
   with_lock() { "$@"; }
   config_install() { echo '{"action":"restarted"}'; }
   lists_urls() { echo https://lists.example/test; }
   lists_update_remote() { echo refresh >>"$PKG_TMP_DIR/events"; echo unchanged; }
   cron_update() { echo cron >>"$PKG_TMP_DIR/events"; }
   publish() { subscription_update https://new.example/config; }
   expected='{"profile_title":"new"}'
   ;;
  list)
   RULES_FILE="$target"
   upload="/tmp/xraywrt-policy-list.atomic.$$"
   trap 'rm -f "$upload"' EXIT
   echo '9.9.9.9 core' >"$upload"
   settings_load() { :; }
   cron_update() { :; }
   publish() { lists_install "$upload" - -; }
   expected="9.9.9.9 core"
   ;;
  esac
  stage="$target.new.$$"
  if [ "$consumer" = dns ]; then stage="$PKG_PERSIST_DIR/.$DNS_CONF_NAME.new.$$"; fi
  echo old >"$target"
  cp() {
   if [ "${2:-}" = "$stage" ]; then
    assert_eq old "$(cat "$target")" "$consumer keeps target during copy"
    if [ "$outcome" = cp-failure ]; then echo partial >"$2"; return 1; fi
   fi
   command cp "$@"
  }
  mv() {
   if [ "${3:-}" = "$target" ]; then
    assert_eq "$stage" "$2" "$consumer renames a sibling stage" 2>&3
    [ "$outcome" != mv-failure ] || return 1
   fi
   command mv "$@"
  }
  rc=0
  publish >"$tmpdir/out" 2>"$tmpdir/err" || rc=$?
  if [ "$outcome" = success ]; then
   assert_eq 0 "$rc" "$consumer publishes successfully"
   assert_eq "$expected" "$(cat "$target")" "$consumer replaces content"
  else
   if [ "$consumer" = metadata ]; then
    assert_eq 0 "$rc" 'metadata failure does not fail the installed subscription'
    assert_eq "Cannot write $target" "$(cat "$tmpdir/warnings")" 'metadata failure warns'
   else
    assert_eq 1 "$rc" "$consumer propagates publish failure"
   fi
   assert_eq old "$(cat "$target")" "$consumer failure keeps old content"
   if [ "$consumer" = remote ]; then
    assert_eq 'Remote list cache write failed: lists.example' "$(cat "$tmpdir/warnings")" 'remote cache write failure warns with host'
   fi
  fi
  assert_eq '' "$(find "${target%/*}" -name '*.new.*' -print)" "$consumer removes staging files"
  if [ "$consumer" = metadata ]; then
   assert_eq https://new.example/config "$(active_subscription_url)" 'installed subscription saves the new URL'
   assert_true 'installed subscription advances update stamp' test -f "$PKG_STATE_DIR/subscription.stamp"
   assert_eq $'refresh\ncron' "$(cat "$PKG_TMP_DIR/events")" 'installed subscription refreshes lists and cron'
   assert_eq '{"action":"restarted"}' "$(cat "$tmpdir/out")" 'installed subscription returns result'
   assert_false 'metadata scratch removed' test -e "$PKG_TMP_DIR/subscription.json"
   assert_false 'subscription headers removed' test -e "$PKG_TMP_DIR/subscription.$$.headers"
  fi
 )
 pass "$consumer $outcome uses atomic_copy publication"
 done
done
