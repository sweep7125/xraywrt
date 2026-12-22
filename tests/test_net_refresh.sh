#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh lists.sh nft.sh route.sh dns.sh service.sh
setup_runtime_paths "$tmpdir"
POLICY_MODE=fake-ip
SOURCE_INTERFACES=br-lan
DNS_AUTO_RESOLVFILE="$tmpdir/resolv"
NET_FP_FILE="$PKG_STATE_DIR/net.fp"
RUNNING_MARKER="$PKG_STATE_DIR/running"
touch "$RUNNING_MARKER"
service_running() { return 0; }
nft_active() { return 0; }
settings_load() { :; }
runtime_refresh() { :; }
printf 'nameserver 10.0.0.1\n' >"$DNS_AUTO_RESOLVFILE"
printf '203.0.113.0/24 dev br-lan\n' >"$tmpdir/routes.4"
printf '2001:db8:1::/64 dev br-lan\n' >"$tmpdir/routes.6"
ip() {
 case "$*" in
 '-4 route show table main') cat "$tmpdir/routes.4" ;;
 '-6 route show table main') cat "$tmpdir/routes.6" ;;
 '-4 route show default' | '-6 route show default') : ;;
 *) fail "unexpected ip arguments: $*" ;;
 esac
}
events="$tmpdir/events"
route_setup() { :; }
route_active() { return 0; }

check_wan_dns() (
 local scenario="$1"
 rm -f "$NET_FP_FILE" "$PROFILE_FILE"
 mkdir -p "${PROFILE_FILE%/*}"
 dns_apply() { :; }
 nft_apply() { :; }
 runtime_refresh() { echo runtime >>"$events"; }
 case "$scenario" in
 used) echo uses-wan-dns >"$PROFILE_FILE" ;;
 unused) : ;;
 esac
 net_refresh
 : >"$events"
 printf '198.51.100.0/24 dev br-guest\n' >>"$tmpdir/routes.4"
 net_refresh
 assert_eq '' "$(cat "$events")" "$scenario: prefix change keeps the core"
 printf 'nameserver 10.0.0.9\n' >"$DNS_AUTO_RESOLVFILE"
 net_refresh
 case "$scenario" in
 unused) assert_eq '' "$(cat "$events")" "$scenario: unused WAN DNS change keeps the core" ;;
 *) assert_eq runtime "$(cat "$events")" "$scenario: WAN DNS change refreshes the runtime config" ;;
 esac
 printf 'nameserver 10.0.0.1\n' >"$DNS_AUTO_RESOLVFILE"
 sed -i '$d' "$tmpdir/routes.4"
)
for s in used unused; do check_wan_dns "$s"; done
pass 'WAN DNS change restarts the core only when the config uses it'

check_refresh() (
 local scenario="$1" rc=0
 rm -f "$NET_FP_FILE"
 : >"$events"
 dns_apply() { echo dns >>"$events"; }
 nft_apply() { echo nft >>"$events"; }
 net_refresh
 case "$scenario" in
 same)
  : >"$events"
  settings_load() { echo settings >>"$events"; }
  net_refresh
  assert_eq '' "$(cat "$events")" 'same fingerprint skips settings and both renderers'
  ;;
 ipv6_toggle)
  mkdir -p "$tmpdir/proc/net" "$tmpdir/proc/sys/net/ipv6/conf/all" "$tmpdir/proc/sys/net/ipv6/conf/lo"
  : >"$tmpdir/proc/net/if_inet6"
  echo 0 >"$tmpdir/proc/sys/net/ipv6/conf/all/disable_ipv6"
  echo 0 >"$tmpdir/proc/sys/net/ipv6/conf/lo/disable_ipv6"
  runtime_refresh() { echo runtime >>"$events"; }
  net_refresh
  : >"$events"
  echo 1 >"$tmpdir/proc/sys/net/ipv6/conf/all/disable_ipv6"
  net_refresh
  assert_eq $'runtime\ndns\nnft' "$(cat "$events")" 'IPv6 routing off refreshes the core config with nft'
  : >"$events"
  net_refresh
  assert_eq '' "$(cat "$events")" 'unchanged IPv6 state keeps the core'
  echo 0 >"$tmpdir/proc/sys/net/ipv6/conf/all/disable_ipv6"
  : >"$events"
  net_refresh
  assert_eq $'runtime\ndns\nnft' "$(cat "$events")" 'IPv6 routing on refreshes the core config with nft'
  ;;
 table_missing)
  : >"$events"
  nft_active() { return 1; }
  net_refresh
  assert_eq $'dns\nnft' "$(cat "$events")" 'missing policy table refreshes despite same fingerprint'
  ;;
 route_missing)
  : >"$events"
  route_active() { return 1; }
  route_setup() { echo route >>"$events"; }
  net_refresh
  assert_eq $'dns\nroute\nnft' "$(cat "$events")" 'missing policy route is repaired despite same fingerprint'
  ;;
 prefix4 | prefix6 | dns)
  : >"$events"
  case "$scenario" in
  prefix4) printf '198.51.100.0/24 dev br-guest\n' >>"$tmpdir/routes.4" ;;
  prefix6) printf '2001:db8:2::/64 dev br-guest\n' >>"$tmpdir/routes.6" ;;
  dns) printf 'nameserver 10.0.0.2\n' >"$DNS_AUTO_RESOLVFILE" ;;
  esac
  net_refresh
  assert_eq $'dns\nnft' "$(cat "$events")" 'changed inputs refresh both policies'
  assert_true 'successful refresh stores fingerprint' test -s "$NET_FP_FILE"
  : >"$events"
  net_refresh
  assert_eq '' "$(cat "$events")" 'stored changed fingerprint skips renderers'
  ;;
 failure)
  rm -f "$NET_FP_FILE"
  dns_apply() { echo dns >>"$events"; return 1; }
  net_refresh || rc=$?
  assert_eq 1 "$rc" 'failed refresh reports failure'
  assert_false 'failed refresh stores no fingerprint' test -e "$NET_FP_FILE"
  assert_eq $'dns\nnft\ndns\nnft' "$(cat "$events")" 'DNS failure still refreshes nft'
  ;;
 snapshot)
  rm -f "$NET_FP_FILE"
  dns_apply() { printf 'nameserver 10.0.0.3\n' >"$DNS_AUTO_RESOLVFILE"; }
  net_refresh
  dns_apply() { echo dns >>"$events"; }
  : >"$events"
  net_refresh
  assert_eq $'dns\nnft' "$(cat "$events")" 'network change during refresh is not cached early'
  ;;
 esac
)

check_ipv6_enable() (
 # Exercise the real idempotent route setup with a persisted v4-only allocation.
 load_modules route.sh
 settings_require() { :; }
 ROUTE_STATE_FILE="$PKG_STATE_DIR/route"
 printf 'TABLE=100\nPRIORITY=50\n' >"$ROUTE_STATE_FILE"
 echo 1 >"$ROUTE_PROC_ROOT/sys/net/ipv6/conf/all/disable_ipv6"
 rm -f "$NET_FP_FILE"
 : >"$events"
 rm -f "$tmpdir"/kernel.*
 ip() {
  case "$*" in
  *' route show table main' | *' route show default') : ;;
  *' rule show' | *' route show table 100') cat "$tmpdir/kernel.${1#-}.$2" 2>/dev/null || : ;;
  *)
   echo "$*" >>"$events"
   case "$*" in
   *' route replace local default dev lo table 100') echo 'local default dev lo scope host' >"$tmpdir/kernel.${1#-}.route" ;;
   *' rule add '*) printf '50:\tfrom all fwmark 0x8000000/0x8000000 lookup 100\n' >"$tmpdir/kernel.${1#-}.rule" ;;
   esac ;;
  esac
 }
 dns_apply() { :; }
 nft_apply() {
  if route_ipv6_enabled; then
   assert_true 'v6 routing installed before nft' test -s "$tmpdir/kernel.6.rule"
  fi
 }
 net_refresh
 assert_file_not_contains "$events" '-6 rule add' 'disabled IPv6 has no rule'
 echo 0 >"$ROUTE_PROC_ROOT/sys/net/ipv6/conf/all/disable_ipv6"
 net_refresh
 assert_file_contains "$events" '-6 route replace local default dev lo table 100' 'enabled IPv6 has local route'
 assert_file_contains "$events" '-6 rule add fwmark' 'enabled IPv6 has fwmark rule'
 : >"$events"
 net_refresh
 assert_eq '' "$(cat "$events")" 'unchanged fingerprint skips route setup too'
 for lost in 4.route 4.rule 6.route 6.rule; do
  rm "$tmpdir/kernel.$lost"
  net_refresh
  assert_true "lost $lost restored with an unchanged fingerprint" test -s "$tmpdir/kernel.$lost"
  : >"$events"
  net_refresh
  assert_eq '' "$(cat "$events")" "nothing to repair after $lost"
 done
)
check_ipv6_enable
pass 'net refresh restores IPv6 routing before nft on runtime enable'

check_invalidation() (
 local scenario="$1"
 printf stale >"$NET_FP_FILE"
 settings_require() { return 0; }
 nft_render() { printf 'transaction\n' >"$1"; }
 nft() { return 0; }
 route_setup() { :; }
 route_cleanup() { :; }
 dns_render() { : >"$1"; }
 dns_confdirs() { :; }
 case "$scenario" in
 start | settings) policy_apply ;;
 stop) policy_cleanup ;;
 lists) service_ready() { return 0; }; nft_apply_if_ready ;;
 dns) dns_apply ;;
 nft_failure) settings_require() { return 1; }; nft_apply || : ;;
 dns_failure) settings_require() { return 1; }; dns_apply || : ;;
 esac
 assert_false "$scenario invalidates fingerprint" test -e "$NET_FP_FILE"
)

failed=0
for scenario in same ipv6_toggle table_missing route_missing prefix4 prefix6 dns failure snapshot; do
 if check_refresh "$scenario"; then pass "net refresh fingerprint: $scenario"; else failed=1; fi
done
for scenario in start stop settings lists dns nft_failure dns_failure; do
 if check_invalidation "$scenario"; then pass "net fingerprint invalidation: $scenario"; else failed=1; fi
done

# Hotplug does not run on ifdown: settings refused during an outage meet the old fingerprint when the WAN is back.
check_refused() (
 local scenario="$1" reason='config: no WAN DNS server to replace localhost'
 rm -f "$NET_FP_FILE" "$PROFILE_FILE"
 mkdir -p "${PROFILE_FILE%/*}"
 dns_apply() { rm -f "$NET_FP_FILE"; }
 nft_apply() { :; }
 cron_update() { :; }
 service_ready() { return 0; }
 policy_apply() { dns_apply; apply_warning_lists -E; }
 net_refresh
 case "$scenario" in
 other) reason='new config failed to start, previous restored [E:config_start]' ;;
 changed) echo uses-wan-dns >"$PROFILE_FILE"; reason=other; printf 'nameserver 10.0.0.9\n' >"$DNS_AUTO_RESOLVFILE" ;;
 no_dns) : >"$DNS_AUTO_RESOLVFILE" ;;
 esac
 printf 'saved [E:apply_rejected]\n%s\n' "$reason" >"$APPLY_WARNING_FILE"
 runtime_refresh() { echo runtime >>"$events"; [ "$scenario" != fails ] || { err_code config_start 'did not start'; return 2; }; }
 : >"$events"
 net_refresh 2>/dev/null || :
 net_refresh 2>/dev/null || :
 case "$scenario" in
 back | changed)
  assert_eq runtime "$(cat "$events")" "$scenario: one new try"
  assert_false "$scenario: settings in use have no warning" test -e "$APPLY_WARNING_FILE"
  ;;
 fails)
  assert_eq runtime "$(cat "$events")" 'a config that does not start is tried once, not at every event'
  assert_eq 'E:apply_rejected E:config_start' "$(grep -o 'E:[a-z_]*' "$APPLY_WARNING_FILE" | tr '\n' ' ' | sed 's/ $//')" 'the new reason replaces the old one'
  ;;
 *)
  assert_eq '' "$(cat "$events")" "$scenario: no new try"
  assert_true "$scenario: warning kept" grep -q apply_rejected "$APPLY_WARNING_FILE"
  ;;
 esac
 rm -f "$APPLY_WARNING_FILE"
 printf 'nameserver 10.0.0.1\n' >"$DNS_AUTO_RESOLVFILE"
)
for s in back fails other no_dns changed; do check_refused "$s"; done
pass 'settings refused for lack of a WAN DNS server are tried again when it is back'
exit "$failed"
