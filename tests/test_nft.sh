#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh lists.sh nft.sh route.sh

# Every rendered ruleset goes through the real nft (-c needs NET_ADMIN).
# The path is kept because the tests below fake nft() to spy on apply.
nft_bin="$(type -P nft || :)"
if [ -z "$nft_bin" ]; then
	[ "${XRAY_TEST_REQUIRED:-}" != 1 ] || fail 'nft syntax check: nft missing'
	printf 'skip - nft syntax check (nft missing; set XRAY_TEST_REQUIRED=1 to fail)\n'
fi
nft_syntax_check() {
	[ -z "$nft_bin" ] || "$nft_bin" -c -f "$1" || fail "nft rejects the ruleset (POLICY_MODE=$POLICY_MODE DNS_MODE=$DNS_MODE)"
}
# fw4 includes the fragment inside its input chain; check it in a throwaway one.
fw4_include_syntax_check() {
	printf 'table inet xraywrt_test {\nchain input {\ntype filter hook input priority filter;\n%s\n}\n}\n' \
		"$(cat "$FW4_INPUT_INCLUDE")" >"$tmpdir/fw4-include.nft"
	nft_syntax_check "$tmpdir/fw4-include.nft"
}
assert_eq '/usr/share/nftables.d/chain-pre/input/30-xraywrt.nft' "$FW4_INPUT_INCLUDE" 'fw4 include path constant'
setup_runtime_paths "$tmpdir"

assert_eq "$tmpdir/proc" "${ROUTE_PROC_ROOT:-}" 'runtime paths isolate route proc checks'
assert_true 'fixture IPv6 is enabled' route_ipv6_enabled
for scope in all lo; do
 assert_file_contains "$ROUTE_PROC_ROOT/sys/net/ipv6/conf/$scope/disable_ipv6" 0 "fixture enables $scope IPv6"
done
pass 'runtime paths provide host-independent IPv6 state'

(
 nft() { printf '%s\n' "$*" >"$tmpdir/active.calls"; }
 nft_active
 assert_eq '-t list table inet xraywrt' "$(cat "$tmpdir/active.calls")" 'nft_active skips set elements'
)
pass 'nft active check omits set elements'

(
 content='first inputs'
 nft_input_hash() { printf '%s\n' "$content" | busybox sha256sum; }
 nft_render() { printf 'transaction\n' >"$1"; }
 nft_active() { return 0; }
 nft() { [ "$*" = 'list table inet fw4' ] || printf '%s\n' "$*" >>"$tmpdir/hash.calls"; }
 fw4() { :; }
 nft_apply
 printf stale >"$NET_FP_FILE"
 nft_apply
 assert_eq 1 "$(wc -l <"$tmpdir/hash.calls" | tr -d ' ')" 'unchanged inputs skip apply'
 assert_false 'skipped apply invalidates network fingerprint' test -e "$NET_FP_FILE"
 content='changed inputs'
 nft_apply
 nft_apply
 assert_eq 2 "$(wc -l <"$tmpdir/hash.calls" | tr -d ' ')" 'changed inputs apply once'
)
pass 'unchanged inputs skip the apply'

# One rule per family for the set of plain addresses, then the port rules.
(
 list="$tmpdir/some_set"; rules="$tmpdir/list-rules.nft"
 list_rules() { nft_list_rules "$list" "$@" >"$rules"; }
 chain='add rule inet xraywrt prerouting_policy'
 rm -f "$list" "${list}6"
 list_rules prerouting_policy daddr return
 assert_eq '' "$(cat "$rules")" 'missing lists emit no rules'
 : >"$list"; : >"${list}6"
 list_rules prerouting_policy daddr return
 assert_eq '' "$(cat "$rules")" 'empty lists emit no rules'

 printf '1.1.1.1;443;udp\n' >"$list"
 printf '2001:db8::1;;tcp\n2001:db8::2\n' >"${list}6"
 list_rules prerouting_policy daddr accept 'meta l4proto { tcp, udp } '
 assert_eq "$chain ip6 daddr @some_set6 meta l4proto { tcp, udp } accept
$chain ip daddr { 1.1.1.1 } meta l4proto udp th dport { 443 } accept
$chain ip6 daddr { 2001:db8::1 } meta l4proto tcp accept" "$(cat "$rules")" 'set rule only for plain addresses, transports kept'

 : >"${list}6"
 awk 'BEGIN { for (i = 0; i < 1200; i++) print "10.0." i ".0/24;443" }' >"$list"
 list_rules prerouting_policy daddr accept
 assert_eq 3 "$(grep -Fc 'th dport { 443 } accept' "$rules")" 'all chunks retain the port spec and action'
 assert_eq $'512\n512\n176' "$(awk -F '[{}]' '{ print split($2, addresses, ",") }' "$rules")" '512-address chunks'
 awk -F '[{}]' '{ gsub(/ /, "", $2); n = split($2, addresses, ","); for (i = 1; i <= n; i++) print addresses[i] ";443" }' "$rules" >"$tmpdir/chunk-addresses.txt"
 assert_eq "$(cat "$list")" "$(cat "$tmpdir/chunk-addresses.txt")" 'chunks preserve every address in order'

 printf '1.1.1.1;443\n2.2.2.2;80,443\n3.3.3.3;443\n;53\n' >"$list"
 printf '2001:db8::1;400-500\n;53\n2001:db8::2;400-500\n;53\n;400-500\n' >"${list}6"
 list_rules prerouting_policy saddr return
 assert_eq "$chain ip saddr { 1.1.1.1, 3.3.3.3 } meta l4proto { tcp, udp } th dport { 443 } return
$chain ip saddr { 2.2.2.2 } meta l4proto { tcp, udp } th dport { 80,443 } return
$chain meta nfproto ipv4 meta l4proto { tcp, udp } th dport { 53 } return
$chain ip6 saddr { 2001:db8::1, 2001:db8::2 } meta l4proto { tcp, udp } th dport { 400-500 } return
$chain meta nfproto ipv6 meta l4proto { tcp, udp } th dport { 400-500 } return
$chain meta nfproto ipv6 meta l4proto { tcp, udp } th dport { 53 } return" "$(cat "$rules")" 'specs grouped in first-appearance order, one wildcard per spec'
)
pass 'list rules group addresses and ports'

# Real OpenWrt route formats, including delegated unreachable aggregates.
cat >"$tmpdir/routes.6" <<'ROUTES'
default via fe80::1 dev eth1
2a00:1::/64 dev eth1 proto kernel
unreachable 2001:db8:1::/48 dev lo
2001:db8:1:10::/64 dev br-lan
2001:db8:1:20::/64 dev br-guest
2000::/3 dev wg0
ROUTES
cat >"$tmpdir/routes.4" <<'ROUTES'
default via 10.0.2.2 dev eth1
10.0.2.0/24 dev eth1
203.0.113.0/24 dev br-dmz
0.0.0.0/1 dev wg0
5.0.0.0/8 dev wg1
ROUTES
ip() {
 case "$*" in
 '-4 route show table main') cat "$tmpdir/routes.4" ;;
 '-6 route show table main') cat "$tmpdir/routes.6" ;;
 *) fail "unexpected ip arguments: $*" ;;
 esac
}
connected() { nft_connected_prefixes | sed -n "s/^localv$1 //p"; }
assert_eq $'2001:db8:1:10::/64\n2001:db8:1:20::/64\n2001:db8:1::/48' "$(connected 6)" 'connected v6'
pass 'connected v6'
assert_eq '203.0.113.0/24' "$(connected 4)" 'connected v4'
pass 'connected v4'
(
 cat >>"$tmpdir/routes.6" <<'ROUTES'
default from 2001:db8::/48 via fe80::2 dev pppoe-wan proto static metric 512 pref medium
2a00:2::/64 dev pppoe-wan proto kernel
unreachable 2001:db8:2::/48 dev pppoe-wan proto static metric 2147483647 pref medium
2001:db8:3::/64 via fe80::3 dev br-lan
2001:db8:4::1 dev br-lan
blackhole 2001:db8:5::/48
ROUTES
 assert_eq $'2001:db8:1:10::/64\n2001:db8:1:20::/64\n2001:db8:1::/48\n2001:db8:2::/48\n2001:db8:4::1' "$(connected 6)" 'source-specific defaults, unreachable WAN routes, via routes and hosts'
 sed '/^default/d' "$tmpdir/routes.4" >"$tmpdir/routes.boot"
 mv "$tmpdir/routes.boot" "$tmpdir/routes.4"
 assert_eq $'10.0.2.0/24\n203.0.113.0/24' "$(connected 4)" 'no default at boot keeps link subnets'
)
# Restore the exact v4 vector after the boot case.
sed -i '1i default via 10.0.2.2 dev eth1' "$tmpdir/routes.4"


setup_list_paths "$tmpdir"
lists_ensure_files
(
 unset SETTINGS_LOADED
 fake_uci_set xraywrt.settings.source_network_interfaces 'br-test wg-test'
 nft() { cp "$2" "$tmpdir/implicit.nft"; }
 nft_apply || fail "nft_apply must load settings implicitly"
 assert_file_contains "$tmpdir/implicit.nft" 'source_ifaces { "br-test" }' "implicit apply uses first UCI source interface"
 assert_file_contains "$tmpdir/implicit.nft" 'source_ifaces { "wg-test" }' "implicit apply uses second UCI source interface"
)
fake_uci_reset
settings_load
POLICY_MODE=fake-ip
out="$tmpdir/ruleset.nft"

# Legacy bare personal rules and port selectors in the provider list.
printf '1.1.1.1 core\n2001:db8::/32 core\n77.88.8.8 direct\n2a02:6b8::/32 direct\n' >"$RULES_FILE"
printf 'profile-schema 1\nhas proxy-ips\nproxy-ip 9.9.9.9;443\nproxy-ip 2606:4700::1;80-90\nproxy-ip ;53\n' >"$PROFILE_FILE"
printf '192.168.1.10\nfd00::10\n' >"$SRC_LIST_FILE"

render() {
	mkdir -p "$tmpdir/work"
	nft_render "$out" "$tmpdir/work"
	nft_syntax_check "$out"
}

(
 DISCORD_VOICE=1 POLICY_MODE=fake-ip
 mkdir -p "$ROUTE_PROC_ROOT/sys/net/netfilter"
 echo 0 >"$ROUTE_PROC_ROOT/sys/net/netfilter/nf_conntrack_acct"
 before="$(nft_input_hash)"
 echo 1 >"$ROUTE_PROC_ROOT/sys/net/netfilter/nf_conntrack_acct"
 after="$(nft_input_hash)"
 [ "$before" != "$after" ] || fail 'accounting changes nft input fingerprint'
)
pass 'Discord Voice readiness is an nft input'

(
 PROFILE_FILE="$tmpdir/source-profile"
 printf 'mode core\nsource aaa\n' >"$PROFILE_FILE"
 before="$(nft_input_hash)"
 printf 'mode core\nsource bbb\n' >"$PROFILE_FILE"
 assert_eq "$before" "$(nft_input_hash)" 'profile source digest is not an nft input'
 printf 'mode fake-ip\nsource bbb\n' >"$PROFILE_FILE"
 [ "$before" != "$(nft_input_hash)" ] || fail 'profile policy change must change nft input fingerprint'
)
pass 'nft fingerprint ignores the profile source record'

# The classifier is default-off and follows explicit policy decisions.
(
 DISCORD_VOICE=0
 DISABLE_QUIC=1
 render
 assert_file_not_contains "$out" 'ct original packets 1' 'Discord Voice is off by default'
 assert_file_not_contains "$out" 'ct mark & 0x01000000' 'Discord continuation is off by default'
 DISCORD_VOICE=1
 mkdir -p "$ROUTE_PROC_ROOT/sys/net/netfilter"
 echo 1 >"$ROUTE_PROC_ROOT/sys/net/netfilter/nf_conntrack_acct"
 render
 assert_file_not_contains "$out" '192.168.1.232' 'detector has no trial client'
 assert_file_contains "$out" 'meta nfproto ipv4 meta mark' 'detector is IPv4 scoped'
 assert_file_contains "$out" 'ct original packets 1' 'classifier detects first packet'
 assert_file_contains "$out" 'udp dport { 19294-19344, 50000-50099 } ct direction original ct original packets 1 udp length 82 @th,64,32 0x00010046 @th,128,128 0x0 @th,256,128 0x0 @th,384,128 0x0 @th,512,128 0x0 ct mark set ct mark | 0x01000000' 'classifier requires exact port ranges and discovery signature'
 assert_file_contains "$out" 'udp dport { 19294-19344, 50000-50099 } ct direction original ct mark & 0x01000000 == 0x01000000' 'marked continuation requires exact port ranges'
 foreign_mark=0x00020000
 assert_eq 0 "$((foreign_mark & NFT_DISCORD_VOICE_CT_MARK))" 'different foreign conntrack mark does not admit continuation'
 assert_eq "$((foreign_mark))" "$(((foreign_mark | NFT_DISCORD_VOICE_CT_MARK) & foreign_mark))" 'recognition preserves foreign conntrack mark'
 NFT_INTERCEPT_MARK=0x10000000 render
 assert_file_contains "$out" 'meta mark & 0x10000000 == 0 meta l4proto udp udp dport { 19294-19344, 50000-50099 } ct direction original ct original packets 1' 'classifier uses shared intercept mark'
 assert_file_contains "$out" 'meta mark & 0x10000000 == 0 meta l4proto udp udp dport { 19294-19344, 50000-50099 } ct direction original ct mark & 0x01000000' 'continuation uses shared intercept mark'
 awk '/prerouting_policy ip daddr @direct_dst return/ { personal = NR } /ct original packets 1/ { detector = NR } /prerouting_policy .*udp dport 443 meta mark set/ { quic = NR } END { exit !(personal && personal < detector && detector < quic) }' "$out"
 echo 0 >"$ROUTE_PROC_ROOT/sys/net/netfilter/nf_conntrack_acct"
 render
 assert_file_not_contains "$out" 'ct original packets 1' 'missing accounting skips only detector'
 POLICY_MODE=core
 render
 assert_file_not_contains "$out" 'ct original packets 1' 'core is unchanged'
 assert_file_not_contains "$out" 'ct mark & 0x01000000' 'core excludes continuation'
)
pass 'Discord Voice scope, ordering, accounting and off state'

# Full render keeps each provider selector in its address family and mode.
(
 PROFILE_FILE="$tmpdir/selector-profile"
 RULES_FILE="$tmpdir/selector-rules"
 : >"$RULES_FILE"
 printf 'profile-schema 1\nhas proxy-ips\nhas direct-ips\nproxy-ip 203.0.113.41;4567;udp\nproxy-ip 2001:db8::41;;tcp\ndirect-ip 203.0.113.42;4567;udp\ndirect-ip 2001:db8::42;;tcp\n' >"$PROFILE_FILE"
 for POLICY_MODE in fake-ip core; do
  render
  if [ "$POLICY_MODE" = fake-ip ]; then
   assert_file_contains "$out" 'ip daddr { 203.0.113.41 } meta l4proto udp th dport { 4567 }' 'fake-ip IPv4 UDP mark'
   assert_file_contains "$out" 'ip6 daddr { 2001:db8::41 } meta l4proto tcp' 'fake-ip IPv6 TCP mark'
   assert_file_not_contains "$out" '203.0.113.42 } meta l4proto' 'fake-ip ignores provider direct selector'
  else
   assert_file_contains "$out" 'ip daddr { 203.0.113.42 } meta l4proto udp th dport { 4567 } return' 'core IPv4 UDP bypass'
   assert_file_contains "$out" 'ip6 daddr { 2001:db8::42 } meta l4proto tcp return' 'core IPv6 TCP bypass'
   assert_file_not_contains "$out" '203.0.113.41 } meta l4proto' 'core ignores provider proxy selector'
  fi
 done
 pass 'full ruleset preserves selector families and mode applicability'
)

# The first matching personal action wins; legacy guards still control capture.
test_ordered_personal_addresses() {
 local PROFILE_FILE="$tmpdir/ordered-profile" RULES_FILE="$tmpdir/ordered-rules"
 local POLICY_CACHE_DIR="$tmpdir/ordered-cache" DIRECT_SRC_LIST_FILE="$tmpdir/ordered-devices"
 local DNS_MODE=redir-host POLICY_MODE action chain
 printf 'profile-schema 1\nhas direct-ips\ndirect-ip 192.0.2.0/24\nrules-target tagged\n' >"$PROFILE_FILE"
 printf '192.0.2.1/32;0443;udp tagged\n192.0.2.1 direct\n2001:db8::42;80-90;tcp direct\n2001:db8::42 core\n198.51.100.1 direct\nhttps://lists.example/selectors;4567;udp core\n' >"$RULES_FILE"
 mkdir -p "$POLICY_CACHE_DIR"
 printf '198.51.100.1\n' >"$(lists_cache_file https://lists.example/selectors)"
 printf 'fd00::10\n' >"$DIRECT_SRC_LIST_FILE"
 for POLICY_MODE in fake-ip core; do
  render
  action='return'
  [ "$POLICY_MODE" != fake-ip ] || action="meta mark set meta mark | $NFT_INTERCEPT_MARK return"
  assert_eq "$(printf '%s\n' "ip daddr { 192.0.2.1/32 } meta l4proto udp th dport { 443 } $action" 'ip daddr { 192.0.2.1 } accept' 'ip6 daddr { 2001:db8::42 } meta l4proto tcp th dport { 80-90 } accept' "ip6 daddr { 2001:db8::42 } meta l4proto { tcp, udp } $action" 'ip daddr { 198.51.100.1 } accept' "ip daddr { 198.51.100.1 } meta l4proto udp th dport { 4567 } $action")" \
   "$(sed -n 's/^add rule inet xraywrt personal_addresses //p' "$out")" "$POLICY_MODE ordered IPv4/IPv6 selector actions"
  for chain in prerouting_policy mangle_output; do
   assert_file_contains "$out" "$chain jump personal_addresses" "$POLICY_MODE/$chain executes personal policy"
   if [ "$POLICY_MODE" = core ]; then
    assert_true "$chain provider bypass remains first" awk -v chain="$chain" '
     $5 == chain && /ip daddr @direct_dst return/ { bypass = NR }
     $5 == chain && /jump personal_addresses/ { own = NR }
     END { exit !(bypass && own > bypass) }' "$out"
   fi
  done
  if [ "$POLICY_MODE" = core ]; then
   assert_true 'direct-device bypass precedes personal rules' awk '
    $5 == "prerouting_policy" && /jump personal_addresses/ { own = NR }
    $5 == "prerouting_policy" && /ip6 saddr @direct_src6 goto direct_device_policy/ { dev = NR }
    END { exit !(own && dev && dev < own) }' "$out"
  fi
 done
 printf 'skip-direct 1\n' >>"$PROFILE_FILE"
 render
 assert_file_not_contains "$out" 'personal_addresses ip daddr { 192.0.2.1 } accept' 'ordered personal direct skipped'
 assert_file_contains "$out" 'personal_addresses ip daddr { 192.0.2.1/32 } meta l4proto udp' 'named rule remains'
 printf '198.51.100.1 direct\n' >"$RULES_FILE"
 render
 assert_file_not_contains "$out" '198.51.100.1' 'plain personal direct skipped'
 assert_file_contains "$out" '192.0.2.0/24' 'provider direct list remains'
}
test_ordered_personal_addresses
pass 'personal selectors run in file order in both modes and chains'
# A list that alternates IPv4 and IPv6 must not become one rule per address.
(
 awk 'BEGIN { for (i = 0; i < 600; i++) printf "direct;ip;192.0.2.%d;443;tcp\ndirect;ip6;2001:db8::%x;443;tcp\n", i % 250, i }' >"$tmpdir/mixed"
 POLICY_MODE=core nft_render_personal_addresses "$tmpdir/mixed" >"$tmpdir/mixed.nft"
 assert_eq 6 "$(grep -c '^add rule' "$tmpdir/mixed.nft")" 'mixed families: 512 addresses per rule pair'
 assert_eq 1200 "$(grep -oE '192\.0\.2\.[0-9]+|2001:db8::[0-9a-f]+' "$tmpdir/mixed.nft" | wc -l | tr -d ' ')" 'every address is kept'
)
pass 'mixed IPv4 and IPv6 personal addresses share rules'
test_fakeip_direct_overlap() {
 local DNS_MODE=fake-ip DISABLE_QUIC=1 POLICY_MODE chain pool
 local RULES_FILE="$tmpdir/overlap-rules" PROFILE_FILE="$tmpdir/overlap-profile"
 printf '198.0.0.0/8 direct\nfc00::/7 direct\n192.0.2.1;80 tagged\n' >"$RULES_FILE"
 printf 'profile-schema 1\nhas direct-ips\ndirect-ip fc00::/7\nrules-target tagged\n' >"$PROFILE_FILE"
 for POLICY_MODE in fake-ip core; do
  render
  for chain in prerouting_policy mangle_output; do
   for pool in 198.18.0.0/15 2001:2::/48; do
    assert_true "$POLICY_MODE $chain $pool wins over overlapping direct rules" awk -v chain="$chain" -v pool="$pool" -v ports="$ROUTER_DIRECT_PORTS" '
     $5 == chain && $8 == pool && /udp dport 443 reject/ { quic = NR }
     $5 == chain && $8 == pool && /meta mark set .* accept/ { mark = NR }
     $5 == chain && /jump personal_addresses/ { own = NR }
     $5 == chain && /ip6 daddr @direct_dst6 return/ { bypass = NR }
     $5 == chain && /tcp sport/ && $8 == ports && /counter return$/ { router_direct = NR }
     END {
      # The router fallback ports skip every intercept except fake IPs.
      if (chain == "mangle_output" && !(mark < router_direct && router_direct < own)) exit 1
      exit !(quic && quic < mark && mark < own && (!bypass || mark < bypass))
     }' "$out"
   done
  done
 done
}
test_fakeip_direct_overlap

# Disabled IPv6 must never receive an intercept mark without a local route.
(
 ROUTE_PROC_ROOT="$tmpdir/no-ipv6"
 mkdir -p "$ROUTE_PROC_ROOT/net" "$ROUTE_PROC_ROOT/sys/net/ipv6/conf/all"
 : >"$ROUTE_PROC_ROOT/net/if_inet6"
 echo 1 >"$ROUTE_PROC_ROOT/sys/net/ipv6/conf/all/disable_ipv6"
 for POLICY_MODE in fake-ip core; do
  render
  assert_file_not_contains "$out" 'tproxy ip6' "$POLICY_MODE has no IPv6 TPROXY without route"
  for chain in prerouting_policy mangle_output; do
   assert_file_contains "$out" "$chain meta nfproto ipv6 return" "$POLICY_MODE/$chain skips disabled IPv6"
   assert_true "$POLICY_MODE/$chain IPv6 guard before marking" awk -v chain="$chain" '
    $5 != chain { next }
    /meta nfproto ipv6 return$/ { guarded = 1 }
    /meta mark set/ && !guarded { exit 1 }
   ' "$out"
  done
 done
 pass 'disabled IPv6 cannot be intercepted'
)

# Replies must leave every policy path before marks or IPv6 rejection.
(
 BLOCK_CLIENT_IPV6=1
 for POLICY_MODE in fake-ip core; do
  render
  for chain in prerouting_policy mangle_output client_ipv6_egress; do
   [ "$chain:$POLICY_MODE" != client_ipv6_egress:core ] || continue
   guard='ct direction reply ct mark & 0x02000000 == 0 return'
   assert_file_contains "$out" "$chain $guard" "$POLICY_MODE/$chain reply guard"
   assert_true "$POLICY_MODE/$chain reply guard before action" awk -v chain="$chain" '
    $5 != chain { next }
    /ct direction reply ct mark & 0x02000000 == 0 return$/ { guarded = 1 }
    /meta mark set| reject/ && !guarded { exit 1 }
   ' "$out"
  done
 done
 pass 'reply guards precede marking and client IPv6 rejection in both modes'
)

(
 render
 assert_file_contains "$out" "mangle_output meta mark & $XRAY_ROUTING_MARK == $XRAY_ROUTING_MARK return" 'Xray self-bypass ignores foreign mark bits'
 pass 'masked Xray self-bypass'
)

# The matched interception bit must not leak into ICMP's reverse route lookup.
(
 DISABLE_QUIC=1
 for test_intercept_mark in 0x08000000 0x10000000; do
  for POLICY_MODE in fake-ip core; do
   for DNS_MODE in redir-host fake-ip; do
    NFT_INTERCEPT_MARK="$test_intercept_mark" render
    for chain in prerouting_policy mangle_output; do
     expected="add rule inet xraywrt $chain meta mark & $test_intercept_mark == $test_intercept_mark udp dport 443 meta mark set meta mark ^ $test_intercept_mark reject"
     assert_file_contains "$out" "$expected" "$POLICY_MODE/$DNS_MODE/$chain clears only the matched interception bit before QUIC rejection"
    done
   done
  done
 done
 pass 'QUIC rejection clears only the matched interception bit before ICMP generation'
)

# Only newly intercepted traffic reaches the terminal QUIC reject. Earlier
# returns/goto keep their existing bypass semantics.
(
 DISABLE_QUIC=1
 DIRECT_LISTENER=1
 printf '192.168.1.50\n' >"$DIRECT_SRC_LIST_FILE"
 for POLICY_MODE in fake-ip core; do
  for DNS_MODE in redir-host fake-ip; do
   render
   for chain in prerouting_policy mangle_output; do
    expected="add rule inet xraywrt $chain meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK udp dport 443 meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"
    assert_eq "$expected" "$(grep "^add rule inet xraywrt $chain " "$out" | tail -n1)" "$POLICY_MODE/$DNS_MODE/$chain terminal QUIC reject"
    count=1
    [ "$DNS_MODE" != fake-ip ] || count=3
    assert_eq "$count" "$(grep -c "^add rule inet xraywrt $chain .*udp dport 443 .*reject$" "$out")" 'terminal and active fake pool QUIC rejects'
   done
   if [ "$POLICY_MODE:$DNS_MODE" = core:fake-ip ]; then
    assert_file_contains "$out" 'direct_device_policy ip daddr 198.18.0.0/15 udp dport 443 reject' 'direct-device QUIC reject retained before accept'
    assert_file_contains "$out" 'prerouting_policy ip saddr @direct_src goto direct_device_policy' 'goto bypasses terminal policy reject'
   fi
  done
 done
 DISABLE_QUIC=0
 render
 assert_file_not_contains "$out" 'udp dport 443 ' 'QUIC toggle removes all QUIC rejects'
 pass 'terminal QUIC rejects preserve bypass and direct-device paths'
)

(
 DNS_MODE=fake-ip DNS_HIJACK=1 PROFILE_FILE="$tmpdir/private-pools"
 printf 'profile-schema 1\nfake-ip 10.23.0.0/18\nfake-ip6 fd23::/64\n' >"$PROFILE_FILE"
 render
 for chain in dns_hijack prerouting_policy; do
  assert_file_contains "$out" "$chain ip daddr != 10.23.0.0/18 ip daddr @localv4 return" "$chain keeps private IPv4 fake pool eligible for DNS"
  assert_file_contains "$out" "$chain ip6 daddr != fd23::/64 ip6 daddr @localv6 return" "$chain keeps private IPv6 fake pool eligible for DNS"
 done
)

# Router-owned DNS must stay at dnsmasq even outside the discovered local sets.
# 2a00:1::1 is the router's WAN GUA in this fixture; its eth1 prefix is
# deliberately excluded by connected-prefix discovery (unlike RFC1918 LAN IPs).
(
 router_gua=2a00:1::1
 for POLICY_MODE in fake-ip core; do
  for DNS_MODE in fake-ip redir-host; do
   for DNS_HIJACK in 0 1; do
    for BLOCK_CLIENT_IPV6 in 0 1; do
     label="$POLICY_MODE/$DNS_MODE/hijack=$DNS_HIJACK/block=$BLOCK_CLIENT_IPV6"
     render
     assert_file_not_contains "$out" 'localv6 { 2a00:1::/64 }' "$label WAN prefix excluded from localv6"
     assert_file_not_contains "$out" "localv6 { $router_gua }" "$label router WAN GUA not statically excluded"
     grep '^add rule inet xraywrt dns_hijack ' "$out" >"$tmpdir/dns-chain.nft"
     expected="add rule inet xraywrt dns_hijack fib daddr type local return"
     assert_true "$label router DNS guard precedes every redirect" awk '
      $0 == "add rule inet xraywrt dns_hijack fib daddr type local return" { guarded = 1 }
      / redirect to / && !guarded { exit 1 }
     ' "$tmpdir/dns-chain.nft"
     if [ "$DNS_HIJACK" = 1 ]; then
      exclude4='' exclude6=''
      if [ "$DNS_MODE" = fake-ip ]; then
       exclude4='ip daddr != 198.18.0.0/15 '
       exclude6='ip6 daddr != 2001:2::/48 '
      fi
      expected="$expected
add rule inet xraywrt dns_hijack ${exclude4}ip daddr @localv4 return
add rule inet xraywrt dns_hijack ${exclude6}ip6 daddr @localv6 return
add rule inet xraywrt dns_hijack iifname @source_ifaces udp dport 53 udp length >= 20 @th,80,7 0 @th,96,16 1 @th,112,32 0 @th,144,16 < 4 redirect to :53"
     fi
     assert_eq "$expected" "$(cat "$tmpdir/dns-chain.nft")" "$label DNS redirects otherwise unchanged"
    done
   done
  done
 done
 pass 'router DNS guard precedes redirect'
)

# Fail closed without the local route: every variant carries the guard in its own transaction.
check_guard() {
 local NFT_INTERCEPT_MARK="$1" POLICY_MODE DNS_MODE DIRECT_LISTENER ipv6_off expected
 expected="add chain inet xraywrt postrouting_guard { type filter hook postrouting priority mangle; policy accept; }
add rule inet xraywrt postrouting_guard meta mark & $1 == $1 oifname != \"lo\" counter drop
add rule inet xraywrt postrouting_guard ip daddr 127.0.0.0/8 oifname != \"lo\" counter drop
add rule inet xraywrt postrouting_guard ip6 daddr ::1 oifname != \"lo\" counter drop"
 for POLICY_MODE in fake-ip core; do
  for DNS_MODE in fake-ip redir-host; do
   for DIRECT_LISTENER in 0 1; do
    for ipv6_off in 0 1; do
     render
     nft_syntax_check "$out"
     assert_eq "$expected" "$(grep ' postrouting_guard ' "$out")" "$POLICY_MODE/$DNS_MODE/direct=$DIRECT_LISTENER/ipv6_off=$ipv6_off guard"
    done
   done
  done
 done
}
(
 printf '192.168.1.50\n' >"$DIRECT_SRC_LIST_FILE"
 route_ipv6_enabled() { [ "$ipv6_off" = 0 ]; }
 check_guard 0x08000000
 check_guard 0x01000000
 : >"$DIRECT_SRC_LIST_FILE"
 pass 'marked and loopback packets leave only by lo in every variant'
)

# The core's packet to a client or to a program on the router can open a conntrack entry in the
# reversed direction (LK-5): their packets then count as replies and must still reach the policy.
(
 printf '192.168.1.50\n' >"$DIRECT_SRC_LIST_FILE"
 route_ipv6_enabled() { [ "$ipv6_off" = 0 ]; }
 BLOCK_CLIENT_IPV6=1 DISABLE_QUIC=1
 echo 1 >"$tmpdir/proc/sys/net/netfilter/nf_conntrack_acct"
 swapped='add rule inet xraywrt mangle_output oifname @source_ifaces ct direction original meta l4proto { tcp, udp } fib saddr type != local ct mark set ct mark | 0x02000000
add rule inet xraywrt mangle_output oifname "lo" ct direction original meta l4proto { tcp, udp } fib saddr type != local ct mark set ct mark | 0x02000000'
 for POLICY_MODE in fake-ip core; do
  for DNS_MODE in fake-ip redir-host; do
   for DIRECT_LISTENER in 0 1; do
    for DISCORD_VOICE in 0 1; do
     for ipv6_off in 0 1; do
      variant="$POLICY_MODE/$DNS_MODE/direct=$DIRECT_LISTENER/voice=$DISCORD_VOICE/ipv6_off=$ipv6_off"
      render
      # Before the return of the core's own packets.
      assert_eq "$swapped" "$(grep '^add rule .* mangle_output ' "$out" | head -n 2)" "$variant marks a swapped entry first"
      assert_eq 'add rule inet xraywrt prerouting_policy ct direction reply ct mark & 0x02000000 == 0 return' \
       "$(grep '^add rule .* prerouting_policy ' "$out" | head -n 1)" "$variant only other replies skip the policy"
      assert_eq 0 "$(grep -c 'ct direction reply return$' "$out")" "$variant has no plain reply return"
      assert_eq '' "$(grep 'ct mark set' "$out" | grep -v 'ct mark set ct mark | ')" "$variant keeps the other conntrack mark bits"
     done
    done
   done
  done
 done
 assert_eq 0 "$((NFT_SWAPPED_CT_MARK & NFT_DISCORD_VOICE_CT_MARK))" 'conntrack mark bits are separate'
 : >"$DIRECT_SRC_LIST_FILE"
 pass 'a swapped conntrack entry stays in the policy in every variant'
)

# A package upgrade keeps the table and its hash files: a new renderer must not be skipped.
(
 before="$(nft_input_hash)"
 PKG_RELEASE=next
 [ "$before" != "$(nft_input_hash)" ] || fail 'package release must change the nft input fingerprint'
 pass 'nft fingerprint covers the package release'
)

# Resolve only the selected mode's list kinds, even with fake-IP DNS.
(
 lists_resolve() { printf '%s\n' "$1" >>"$tmpdir/resolved-kinds"; }
 for POLICY_MODE in core fake-ip; do
  for DNS_MODE in redir-host fake-ip; do
   : >"$tmpdir/resolved-kinds"
   work="$tmpdir/resolve-$POLICY_MODE-$DNS_MODE"
   mkdir -p "$work"
   nft_render "$tmpdir/resolve.nft" "$work"
   case "$POLICY_MODE" in
    core) expected=$'direct\ndirect_src' ;;
    fake-ip) expected=$'dst\nsrc\ndirect\ndirect_src' ;;
   esac
   assert_eq "$expected" "$(cat "$tmpdir/resolved-kinds")" "$POLICY_MODE skips inactive lists ($DNS_MODE)"
  done
 done
 pass 'core skips dst src; fake-ip resolves direct devices'
)

# Goldens captured before selective resolution, with inactive lists empty.
# All lists are populated here: inactive data must not affect the ruleset.
(
 printf '192.168.1.50\nfd00::50\n' >"$DIRECT_SRC_LIST_FILE"
 DNS_MODE=redir-host
 for POLICY_MODE in fake-ip core; do
  work="$tmpdir/golden-$POLICY_MODE"
  mkdir -p "$work"
  nft_render "$tmpdir/golden.nft" "$work"
  nft_syntax_check "$tmpdir/golden.nft"
  grep '^add element inet xraywrt localv4 ' "$tmpdir/golden.nft" >"$tmpdir/localv4.nft"
  assert_file_contains "$tmpdir/localv4.nft" '192.88.99.0/24' '6to4 relay range bypassed'
  assert_file_not_contains "$tmpdir/localv4.nft" '198.18.0.0/15' 'benchmark range must not bypass fake-IP interception'
  [ -z "${UPDATE_GOLDEN:-}" ] || cp "$tmpdir/golden.nft" "$ROOT_DIR/tests/fixtures/nft/$POLICY_MODE.nft"
  diff -u "$ROOT_DIR/tests/fixtures/nft/$POLICY_MODE.nft" "$tmpdir/golden.nft"
  assert_file_not_contains "$tmpdir/golden.nft" "$tmpdir" 'ruleset contains no temporary paths'
  pass "$POLICY_MODE ruleset unchanged"
 done
 # Fake-IP (fakedns in the provider DNS): /15 intercepted, direct listener on.
 DNS_MODE=fake-ip DIRECT_LISTENER=1
 for POLICY_MODE in fake-ip core; do
  work="$tmpdir/golden-fake-$POLICY_MODE"
  mkdir -p "$work"
  nft_render "$tmpdir/golden.nft" "$work"
  nft_syntax_check "$tmpdir/golden.nft"
  [ -z "${UPDATE_GOLDEN:-}" ] || cp "$tmpdir/golden.nft" "$ROOT_DIR/tests/fixtures/nft/$POLICY_MODE-fakeip.nft"
  diff -u "$ROOT_DIR/tests/fixtures/nft/$POLICY_MODE-fakeip.nft" "$tmpdir/golden.nft"
  pass "$POLICY_MODE fake-IP ruleset unchanged"
 done
 : >"$DIRECT_SRC_LIST_FILE"
)

DISABLE_QUIC=1 DNS_HIJACK=1
render
assert_file_contains "$out" 'localv4 { 203.0.113.0/24 }' 'sets filled: connected v4'
for prefix in 2001:db8:1::/48 2001:db8:1:10::/64 2001:db8:1:20::/64; do
 assert_file_contains "$out" "localv6 { $prefix }" 'sets filled: overlapping delegated v6'
done
assert_file_contains "$out" 'localv4 { 0.0.0.0/8, 10.0.0.0/8,' 'fixed v4 ranges retained'
assert_file_contains "$out" 'localv6 { ::/127, fe80::/10, fc00::/7, ff00::/8 }' 'fixed v6 ranges retained'
pass 'sets filled'
assert_file_contains "$out" "add element inet xraywrt proxy_dst { 1.1.1.1 }" "v4 set element"
assert_file_contains "$out" "add element inet xraywrt proxy_dst6 { 2001:db8::/32 }" "v6 set element"
assert_file_contains "$out" "add element inet xraywrt proxy_src6 { fd00::10 }" "v6 source element"
assert_file_contains "$out" "ip daddr { 9.9.9.9 } meta l4proto { tcp, udp } th dport { 443 } meta mark set" "v4 port rule"
assert_file_contains "$out" "ip6 daddr { 2606:4700::1 } meta l4proto { tcp, udp } th dport { 80-90 } meta mark set" "v6 port rule"
assert_file_contains "$out" "meta nfproto ipv6 meta l4proto { tcp, udp } th dport { 53 }" "port-only v6 rule"
assert_file_contains "$out" "prerouting_policy meta mark & 0x08000000 == 0x08000000 udp dport 443 meta mark set meta mark ^ 0x08000000 reject" "QUIC reject after port entry marking"
assert_file_contains "$out" "tproxy ip6 to [::1]:7894 accept" "IPv6 TPROXY"
# A packet TPROXY did not take (core down) must not reach the router's own sockets.
# TCP gets a reset (ICMP leaves an open connection hanging), everything else ICMP.
assert_eq 'add rule inet xraywrt proxy_redirect meta mark & 0x08000000 == 0x08000000 meta l4proto tcp meta mark set meta mark ^ 0x08000000 reject with tcp reset
add rule inet xraywrt proxy_redirect meta mark & 0x08000000 == 0x08000000 meta mark set meta mark ^ 0x08000000 reject' \
 "$(grep '^add rule inet xraywrt proxy_redirect ' "$out" | tail -n 2)" 'untaken intercept rejected last'
assert_false 'every TPROXY rule ends the chain' grep -E 'tproxy .*[0-9]$' "$out"
assert_file_contains "$out" "fib daddr type local return" "local addresses excluded"
assert_file_contains "$out" "dns_hijack iifname @source_ifaces udp dport 53 udp length >= 20 @th,80,7 0 @th,96,16 1 @th,112,32 0 @th,144,16 < 4 redirect to :53" "IPv6 DNS hijack"
assert_file_contains "$out" "add rule inet xraywrt mangle_output meta l4proto { tcp, udp } th dport 53 return" "router DNS never intercepted"
# Own addresses that go direct bypass in fake-ip too, before the lists that go to the core.
assert_file_contains "$out" "ip6 daddr @direct_dst6 return" "own direct addresses bypass in fake-ip"
assert_true 'direct return precedes the core marks (prerouting_policy and mangle_output)' awk '
 /prerouting_policy ip daddr @direct_dst return/ { pre = NR } /prerouting_policy ip daddr @proxy_dst / { if (!pre) exit 1; pol = 1 }
 /mangle_output ip daddr @direct_dst return/ { outp = NR } /mangle_output ip daddr @proxy_dst / { if (!outp) exit 1; out = 1 }
 END { exit !(pol && out) }' "$out"
pass "ruleset v4 and v6"

POLICY_MODE=core
render
assert_file_contains "$out" "ip6 daddr @direct_dst6 return" "v6 direct returns"
assert_file_contains "$out" "add rule inet xraywrt prerouting_policy meta l4proto { tcp, udp } meta mark set meta mark | 0x08000000" "catch-all covers both families"
assert_file_not_contains "$out" "meta nfproto ipv4 meta l4proto { tcp, udp } meta mark set" "no IPv4-only catch-all"
pass "core both families"

# The router's own DHCP/DHCPv6 client must not be marked by the core catch-all.
(
 POLICY_MODE=core
 render
 dhcp="$(grep -n 'mangle_output udp dport { 67, 547 } return' "$out" | cut -d: -f1 || :)"
 catch="$(grep -n 'mangle_output meta l4proto { tcp, udp } meta mark set' "$out" | cut -d: -f1 || :)"
 assert_true 'router DHCP return precedes the output catch-all' test -n "$dhcp" -a -n "$catch" -a "${dhcp:-0}" -lt "${catch:-0}"
)
pass "router DHCP stays out of the proxy"

DNS_MODE=redir-host
POLICY_MODE=core
printf '192.168.1.50\nfd00::50\n' >"$DIRECT_SRC_LIST_FILE"
render
assert_eq $'add table inet xraywrt\ndelete table inet xraywrt\nadd table inet xraywrt' "$(head -n3 "$out")" "atomic table replacement"
assert_file_contains "$out" 'ip saddr @direct_src goto direct_device_policy' "direct devices bypass"
assert_file_contains "$out" 'ip6 saddr @direct_src6 goto direct_device_policy' "IPv6 direct devices bypass"
a=$(grep -n 'prerouting_policy ip saddr @direct_src goto direct_device_policy' "$out" | cut -d: -f1)
b=$(grep -n 'prerouting_policy meta l4proto { tcp, udp } meta mark set' "$out" | cut -d: -f1)
assert_true "device return precedes catch-all" test "$a" -lt "$b"
DNS_MODE=fake-ip
DIRECT_LISTENER=1
render
assert_file_contains "$out" 'ip saddr @direct_src goto direct_device_policy' "fake-IP sends direct devices through split policy"
nft() { [ "$*" = 'list table inet fw4' ] || echo "$*" >>"$tmpdir/nft.calls"; }
fw4() { :; }
table_present=1
nft_active() { [ "$table_present" = 1 ]; }
nft_apply
nft_apply
assert_eq 1 "$(wc -l <"$tmpdir/nft.calls" | tr -d ' ')" "identical apply skipped"
table_present=0
nft_apply
assert_eq 2 "$(wc -l <"$tmpdir/nft.calls" | tr -d ' ')" "missing table reapplied"
table_present=1
printf '8.8.8.8 direct\n' >>"$RULES_FILE"
nft_apply
assert_eq 3 "$(wc -l <"$tmpdir/nft.calls" | tr -d ' ')" "changed list reapplied"
pass "direct devices, atomic and no-op nft apply"

POLICY_MODE=fake-ip
DISABLE_QUIC=1
printf 'AA:BB:CC:DD:EE:FF\n' >"$SRC_LIST_FILE"
render
assert_file_contains "$out" 'add set inet xraywrt proxy_src_mac { type ether_addr; }' 'proxy MAC set'
assert_file_contains "$out" 'add set inet xraywrt direct_src_mac { type ether_addr; }' 'direct MAC set'
assert_file_contains "$out" 'add element inet xraywrt proxy_src_mac { aa:bb:cc:dd:ee:ff }' 'MAC element'
a=$(grep -n 'prerouting_policy ether saddr @proxy_src_mac meta l4proto' "$out" | cut -d: -f1)
b=$(grep -n 'prerouting_policy meta mark & 0x08000000 == 0x08000000 udp dport 443 meta mark set meta mark \^ 0x08000000 reject' "$out" | cut -d: -f1)
assert_true 'MAC mark precedes terminal QUIC reject' test "$a" -lt "$b"
assert_file_not_contains "$out" 'mangle_output ether saddr' 'no Ethernet source matching for router output'
DISABLE_QUIC=0
render
assert_file_not_contains "$out" 'ether saddr @proxy_src_mac udp dport 443 reject' 'MAC QUIC reject disabled'
POLICY_MODE=core
DNS_MODE=redir-host
printf 'aa:bb:cc:dd:ee:ff\n' >"$DIRECT_SRC_LIST_FILE"
render
assert_file_contains "$out" 'add element inet xraywrt direct_src_mac { aa:bb:cc:dd:ee:ff }' 'direct MAC element'
a=$(grep -n 'prerouting_policy ether saddr @direct_src_mac goto direct_device_policy' "$out" | cut -d: -f1)
b=$(grep -n 'prerouting_policy meta l4proto { tcp, udp } meta mark set' "$out" | cut -d: -f1)
assert_true 'MAC return precedes catch-all' test "$a" -lt "$b"
DNS_MODE=fake-ip
render
assert_file_contains "$out" 'ether saddr @direct_src_mac goto direct_device_policy' 'fake-IP handles direct MAC devices'
pass 'MAC device nft rules'

# Spec 8: the direct listener serves fake-IP direct devices in fake-ip too.
# Device bypass precedes proxy and personal rules in both DNS styles.
(
 POLICY_MODE=fake-ip
 DNS_MODE=fake-ip
 DIRECT_LISTENER=1
 printf '192.168.1.60\naa:bb:cc:dd:ee:ff\n' >"$DIRECT_SRC_LIST_FILE"
 printf '192.168.1.70\n' >"$SRC_LIST_FILE"
 render
 assert_file_contains "$out" 'add element inet xraywrt direct_src_mac { aa:bb:cc:dd:ee:ff }' 'fake-ip direct MAC element'
 assert_file_contains "$out" 'add element inet xraywrt direct_src { 192.168.1.60 }' 'fake-ip direct IPv4 element'
 assert_file_contains "$out" 'prerouting_policy ether saddr @direct_src_mac goto direct_device_policy' 'fake-ip direct MAC device fake-IP split'
 assert_file_contains "$out" 'prerouting_policy ip saddr @direct_src goto direct_device_policy' 'fake-ip direct IPv4 device fake-IP split'
 assert_file_contains "$out" 'direct_device_policy ip daddr 198.18.0.0/15 meta l4proto { tcp, udp } meta mark set meta mark | 0x08000000 | 0x04000000 accept' 'fake-ip fake-IP direct mark'
 assert_file_contains "$out" 'proxy_redirect meta mark & 0x04000000 == 0x04000000 meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:7895 accept' 'fake-ip direct listener TPROXY'
 a=$(grep -n 'prerouting_policy ether saddr @direct_src_mac goto direct_device_policy' "$out" | cut -d: -f1)
 b=$(grep -n 'prerouting_policy ip saddr @proxy_src ' "$out" | head -n1 | cut -d: -f1)
 c=$(grep -n 'prerouting_policy ip daddr 198.18.0.0/15 meta l4proto' "$out" | cut -d: -f1)
 assert_true 'direct devices bypass proxy lists' test "$a" -lt "$b"
 assert_true 'direct devices precede the fake-IP mark' test "$a" -lt "$c"
 DNS_MODE=redir-host
 DIRECT_LISTENER=0
 render
 assert_file_contains "$out" 'direct_device_policy ip daddr 198.18.0.0/15 reject' 'fake-ip redir-host rejects stale fake-IP'
 assert_file_contains "$out" 'prerouting_policy ip saddr @direct_src goto direct_device_policy' 'fake-ip real-IP devices bypass proxy lists'
)
pass 'fake-ip fake-IP direct devices'

(
 : >"$SRC_LIST_FILE"
 : >"$DIRECT_SRC_LIST_FILE"
 DISABLE_QUIC=1
 for POLICY_MODE in fake-ip core; do
  for DNS_MODE in fake-ip redir-host; do
   render
   assert_file_not_contains "$out" 'ether saddr' "$POLICY_MODE/$DNS_MODE empty MAC lists emit no Ethernet source rule"
  done
 done
)
pass 'empty MAC lists emit no ether saddr rules'

# Enabling/disabling the boundary uses the same single atomic replacement.
(
 nft() {
  printf '%s\n' "$*" >>"$tmpdir/boundary-apply.calls"
  cp "$2" "$tmpdir/boundary-transaction.nft"
 }
 nft_active() { return 0; }
 rm -f "$NFT_APPLIED_FILE"
 : >"$tmpdir/boundary-apply.calls"
 POLICY_MODE=fake-ip
 for BLOCK_CLIENT_IPV6 in 0 1 0; do
  nft_apply
  assert_eq $'add table inet xraywrt\ndelete table inet xraywrt\nadd table inet xraywrt' "$(head -n3 "$tmpdir/boundary-transaction.nft")" 'toggle stays atomic'
  if [ "$BLOCK_CLIENT_IPV6" = 1 ]; then
   assert_file_contains "$tmpdir/boundary-transaction.nft" client_ipv6_egress 'enabled transaction includes boundary'
  else
   assert_file_not_contains "$tmpdir/boundary-transaction.nft" client_ipv6_egress 'disabled transaction removes boundary'
  fi
 done
 assert_eq 3 "$(wc -l <"$tmpdir/boundary-apply.calls" | tr -d ' ')" 'one nft invocation per toggle'
 assert_eq 3 "$(grep -c '^-f ' "$tmpdir/boundary-apply.calls")" 'only nft -f, no separate deletes'
 : >"$tmpdir/boundary-apply.calls"
 nft() { printf '%s\n' "$*" >>"$tmpdir/boundary-apply.calls"; return 1; }
 BLOCK_CLIENT_IPV6=1
 if nft_apply 2>"$tmpdir/boundary-apply.err"; then fail 'failed transaction must report failure'; fi
 assert_eq "-f $PKG_TMP_DIR/nft/ruleset.nft" "$(cat "$tmpdir/boundary-apply.calls")" 'failed transaction not retried or deleted'
 assert_file_contains "$tmpdir/boundary-apply.err" 'Failed to apply nftables policy' 'failure reported'
 assert_false 'failed apply invalidates comparison cache' test -e "$NFT_APPLIED_FILE"
 assert_true 'failed rendered transaction retained for diagnosis' test -s "$PKG_TMP_DIR/nft/ruleset.nft"
)
pass 'client IPv6 toggle and failed transaction stay atomic'

# A late job holding the lock when Stop gave up on it must not bring the table back.
(
 : >"$tmpdir/late.calls"
 nft() { printf '%s\n' "$*" >>"$tmpdir/late.calls"; }
 nft_active() { return 1; }
 : >"$USER_STOP_FILE"
 if nft_apply 2>/dev/null; then fail 'apply after stop must not report success'; fi
 assert_false 'no nft transaction after stop' grep -q '^-f ' "$tmpdir/late.calls"
 rm -f "$USER_STOP_FILE"
 nft_apply || fail 'apply without a stop request'
 assert_true 'nft transaction without a stop request' grep -q '^-f ' "$tmpdir/late.calls"
)
pass 'nft apply re-checks the stop request before loading'

# List files of an earlier, failed render must not leak into the next ruleset.
(
 mkdir -p "$PKG_TMP_DIR/nft"
 printf '9.9.9.9\n' >"$PKG_TMP_DIR/nft/proxy_dst"
 POLICY_MODE=core
 nft() { cp "$2" "$tmpdir/stale.nft"; }
 nft_active() { return 1; }
 nft_apply || fail 'apply with a stale work directory'
 assert_file_not_contains "$tmpdir/stale.nft" 9.9.9.9 'stale list file is not loaded'
)
pass 'nft work directory is cleared before rendering'

# A missing include must not invoke cmp (BusyBox emits errors even with -s).
(
 rm -f "$FW4_INPUT_INCLUDE"
 SOURCE_INTERFACES=br-guest
 cmp() { printf 'called\n' >>"$tmpdir/include-cmp.calls"; busybox cmp "$@"; }
 fw4() { :; }
 nft_fw4_input_apply 2>"$tmpdir/include-first.err"
 assert_false 'missing include skips cmp' test -e "$tmpdir/include-cmp.calls"
 assert_false 'first include creation has no cmp stderr' test -s "$tmpdir/include-first.err"
 cmp() { printf 'cmp read error\n' >&2; return 1; }
 nft_fw4_input_apply 2>"$tmpdir/include-compare.err"
 assert_false 'include comparison suppresses cmp errors' test -s "$tmpdir/include-compare.err"
 rm -f "$FW4_INPUT_INCLUDE"
)
pass 'fw4 include compares only existing files without stderr noise'

# Empty source interfaces still need the mark accept, never an empty nft set.
(
 fw4() { :; }
 for SOURCE_INTERFACES in '' $' \t\n '; do
  nft_fw4_input_apply
  assert_eq "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK accept" "$(cat "$FW4_INPUT_INCLUDE")" 'empty interfaces emit only the mark accept'
  fw4_include_syntax_check
 done
 rm -f "$FW4_INPUT_INCLUDE"
)
pass 'fw4 include omits DNS rule for empty or whitespace-only interfaces'

# fw4 input policy must admit intercepted guest traffic, without repeat writes.
(
 settings_require() { :; }
 SOURCE_INTERFACES='br-guest br-iot'
 NFT_INTERCEPT_MARK=0x10000000
 XRAY_DNS_PORT=8853
 nft_input_hash() { printf 'fixed inputs\n'; }
 nft_render() { printf 'fixed transaction\n' >"$1"; }
 nft_active() { return 0; }
 nft() { :; }
 fw4() {
  for fd in 6 7 8 9; do
   assert_false "fw4 does not inherit lock fd $fd" test -e "/proc/$BASHPID/fd/$fd"
  done
  printf '%s\n' "$*" >>"$tmpdir/fw4.calls"
 }
 exec 6>"$tmpdir/fw4.lock6" 7>"$tmpdir/fw4.lock7" 8>"$tmpdir/fw4.lock8" 9>"$tmpdir/fw4.lock9"
 nft_apply
 exec 6>&- 7>&- 8>&- 9>&-
 expected="meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK accept
iifname { \"br-guest\", \"br-iot\" } meta l4proto {tcp,udp} th dport 53 ct status dnat accept"
 assert_eq "$expected" "$(cat "$FW4_INPUT_INCLUDE" 2>/dev/null || :)" 'fw4 include uses intercept mark, source interfaces and DNS port'
 fw4_include_syntax_check
 assert_eq reload "$(cat "$tmpdir/fw4.calls")" 'changed include reloads fw4 once'
 touch -d '2024-01-01 00:00:00' "$FW4_INPUT_INCLUDE"
 before="$(stat -c '%i:%Y' "$FW4_INPUT_INCLUDE")"
 nft_apply
 assert_eq "$before" "$(stat -c '%i:%Y' "$FW4_INPUT_INCLUDE")" 'identical include is not rewritten'
 assert_eq reload "$(cat "$tmpdir/fw4.calls")" 'identical include does not reload fw4'
 rm "$FW4_INPUT_INCLUDE"
 nft_apply
 assert_eq "$expected" "$(cat "$FW4_INPUT_INCLUDE")" 'cached nft inputs repair a missing include'
 assert_eq 2 "$(wc -l <"$tmpdir/fw4.calls")" 'missing include reloads fw4 once'
 SOURCE_INTERFACES=br-new
 logger() { printf '%s\n' "$*" >>"$tmpdir/fw4.warnings"; }
 fw4() {
  printf '%s\n' "$*" >>"$tmpdir/fw4.calls"
  printf 'ignored stdout\n'
  printf 'reload rejected: test reason\nsecond error line\n' >&2
  return 1
 }
 nft_apply 2>"$tmpdir/fw4.err" || fail 'fw4 reload failure must not fail start'
 assert_false 'rejected include is rolled back off flash' test -e "$FW4_INPUT_INCLUDE"
 assert_eq 4 "$(wc -l <"$tmpdir/fw4.calls")" 'failed reload is followed by a reload without the include'
 assert_file_contains "$tmpdir/fw4.warnings" 'Failed to reload firewall4 input rules: reload rejected: test reason' 'fw4 reload failure warns with first stderr line'
 assert_file_not_contains "$tmpdir/fw4.warnings" 'second error line' 'reload warning omits later stderr lines'
 assert_file_not_contains "$tmpdir/fw4.warnings" 'ignored stdout' 'reload warning omits stdout'
 fw4() { printf '%s\n' "$*" >>"$tmpdir/fw4.calls"; }
 nft_apply
 assert_file_contains "$FW4_INPUT_INCLUDE" 'iifname { "br-new" }' 'changed interfaces update include'
 fw4() {
  printf '%s\n' "$*" >>"$tmpdir/fw4.calls"
  printf 'reload rejected: test reason\nsecond error line\n' >&2
  return 1
 }
 SOURCE_INTERFACES=br-failed
 before="$(cat "$FW4_INPUT_INCLUDE")"
 atomic_write() { return 1; }
 nft_apply || fail 'failed include write must not fail nft_apply'
 assert_file_contains "$tmpdir/fw4.warnings" 'Failed to write firewall4 input rules' 'failed include write warns'
 assert_eq "$before" "$(cat "$FW4_INPUT_INCLUDE")" 'failed include write preserves previous include'
 assert_eq 5 "$(wc -l <"$tmpdir/fw4.calls")" 'failed include write does not reload'
 : >"$tmpdir/fw4.warnings"
 nft_fw4_input_cleanup || fail 'cleanup reload failure must remain nonfatal'
 assert_false 'cleanup removes include despite reload failure' test -e "$FW4_INPUT_INCLUDE"
 assert_file_contains "$tmpdir/fw4.warnings" 'Failed to reload firewall4 input rules: reload rejected: test reason' 'cleanup warning carries first stderr line'
 assert_file_not_contains "$tmpdir/fw4.warnings" 'second error line' 'cleanup warning omits later stderr lines'
 rm -f "$NFT_APPLIED_FILE"
)
pass 'fw4 input include is dynamic, change-only and nonfatal on write or reload failure'

# A stopped firewall is not reloaded, but the include is still published for fw4 start.
(
 rm -f "$FW4_INPUT_INCLUDE" "$tmpdir/stopped-fw4.calls"
 SOURCE_INTERFACES=br-guest
 nft() { printf '%s\n' "$*" >>"$tmpdir/stopped-nft.calls"; return 1; }
 fw4() { printf '%s\n' "$*" >>"$tmpdir/stopped-fw4.calls"; }
 nft_fw4_input_apply
 assert_file_contains "$FW4_INPUT_INCLUDE" 'iifname { "br-guest" }' 'include is published while fw4 is stopped'
 assert_false 'apply does not reload a stopped fw4' test -e "$tmpdir/stopped-fw4.calls"
 assert_file_contains "$tmpdir/stopped-nft.calls" 'list table inet fw4' 'fw4 state is read from its nft table'
 nft_fw4_input_cleanup
 assert_false 'cleanup removes the include' test -e "$FW4_INPUT_INCLUDE"
 assert_false 'cleanup does not reload a stopped fw4' test -e "$tmpdir/stopped-fw4.calls"
)
pass 'stopped fw4 is not reloaded by apply or cleanup'
[ -z "$nft_bin" ] || pass 'nft accepts the rulesets from render(), the golden rulesets and the fw4 input include'

# Old direct DNS flows and offloaded flows miss new rules until their conntrack entry is deleted.
(
 ROUTE_PROC_ROOT="$tmpdir/ct-proc"
 mkdir -p "$ROUTE_PROC_ROOT/net"
 ct="$ROUTE_PROC_ROOT/net/nf_conntrack"
 # /proc prints IPv6 in full, `ip` prints it short.
 own4='    inet 192.168.1.1/24 brd 192.168.1.255 scope global br-lan'
 ip() { [ -n "$own4" ] && echo "$own4"; }
 echo 'fd000000000000000000000000000001 02 40 00 80   br-lan' >"$ROUTE_PROC_ROOT/net/if_inet6"
 cat >"$ct" <<'CT'
ipv4     2 udp      17 50 src=192.168.1.50 dst=8.8.8.8 sport=40000 dport=53 packets=1 bytes=60 src=8.8.8.8 dst=10.0.0.2 sport=53 dport=40000 packets=1 bytes=60 mark=0 zone=0 use=2
ipv4     2 udp      17 50 src=192.168.1.51 dst=8.8.8.8 sport=40001 dport=53 packets=1 bytes=60 src=8.8.8.8 dst=10.0.0.2 sport=53 dport=40001 packets=1 bytes=60 mark=0 zone=0 use=2
ipv4     2 udp      17 50 src=192.168.1.50 dst=192.168.1.1 sport=40002 dport=53 src=192.168.1.1 dst=192.168.1.50 sport=53 dport=40002 mark=0 use=2
ipv4     2 tcp      6 7000 ESTABLISHED src=192.168.1.50 dst=192.168.1.1 sport=50000 dport=22 src=192.168.1.1 dst=192.168.1.50 sport=22 dport=50000 [ASSURED] mark=0 use=2
ipv4     2 tcp      6 7000 ESTABLISHED src=192.168.1.50 dst=9.9.9.9 sport=50001 dport=53 src=9.9.9.9 dst=10.0.0.2 sport=53 dport=50001 [ASSURED] mark=0 use=2
ipv4     2 udp      17 50 src=192.168.1.1 dst=192.168.1.60 sport=53 dport=5353 src=192.168.1.60 dst=192.168.1.1 sport=5353 dport=53 mark=0 use=2
ipv6     10 udp      17 50 src=fd00:0000:0000:0000:0000:0000:0000:0050 dst=2001:4860:4860:0000:0000:0000:0000:8888 sport=40000 dport=53 src=2001:4860:4860:0000:0000:0000:0000:8888 dst=fd00:0000:0000:0000:0000:0000:0000:0050 sport=53 dport=40000 mark=0 use=2
ipv6     10 udp      17 50 src=fd00:0000:0000:0000:0000:0000:0000:0050 dst=fd00:0000:0000:0000:0000:0000:0000:0001 sport=40000 dport=53 src=fd00:0000:0000:0000:0000:0000:0000:0001 dst=fd00:0000:0000:0000:0000:0000:0000:0050 sport=53 dport=40000 mark=0 use=2
ipv4     2 tcp      6 src=192.168.1.50 dst=203.0.113.1 sport=50002 dport=443 packets=9 bytes=900 src=203.0.113.1 dst=10.0.0.2 sport=443 dport=50002 packets=9 bytes=900 [OFFLOAD] mark=0 zone=0 use=3
ipv4     2 udp      17 src=192.168.1.50 dst=203.0.113.2 sport=50003 dport=443 packets=9 bytes=900 src=203.0.113.2 dst=10.0.0.2 sport=443 dport=50003 packets=9 bytes=900 [HW_OFFLOAD] mark=0 zone=0 use=3
ipv4     2 tcp      6 7000 ESTABLISHED src=192.168.1.50 dst=203.0.113.3 sport=50004 dport=443 src=203.0.113.3 dst=10.0.0.2 sport=443 dport=50004 [ASSURED] mark=0 use=2
ipv4     2 tcp      6 src=203.0.113.4 dst=192.168.1.1 sport=50005 dport=8443 src=192.168.1.60 dst=203.0.113.4 sport=443 dport=50005 [OFFLOAD] mark=0 use=3
ipv6     10 tcp      6 src=fd00:0000:0000:0000:0000:0000:0000:0050 dst=2001:0db8:0000:0000:0000:0000:0000:0001 sport=50006 dport=443 src=2001:0db8:0000:0000:0000:0000:0000:0001 dst=fd00:0000:0000:0000:0000:0000:0000:0050 sport=443 dport=50006 [OFFLOAD] mark=0 use=3
CT
 cp "$ct" "$tmpdir/ct-table"
 # A plain file keeps every write, unlike /proc: only the added lines count.
 nft_flows_clear
 assert_eq $'2001:0db8:0000:0000:0000:0000:0000:0001\n2001:4860:4860:0000:0000:0000:0000:8888\n203.0.113.1\n203.0.113.2\n8.8.8.8\n9.9.9.9' \
  "$(tail -n +"$(($(wc -l <"$tmpdir/ct-table") + 1))" "$ct" | sort)" 'foreign resolvers and offloaded destinations once, no own address, no client, no plain flow'
 # Without its own addresses the router cannot tell SSH and LuCI clients apart.
 cp "$tmpdir/ct-table" "$ct"
 own4=""
 nft_flows_clear
 assert_eq "$(cat "$tmpdir/ct-table")" "$(cat "$ct")" 'unknown own addresses: nothing is cleared'
 own4='    inet 192.168.1.1/24'
 # The kernel refuses the write: one attempt, no error.
 (
  ip() { printf '%s\n' "$own4"; }
  echo() { printf 'try\n' >>"$tmpdir/ct-tries"; return 1; }
  nft_flows_clear
 ) || fail 'a refused write is no error'
 assert_eq try "$(cat "$tmpdir/ct-tries")" 'stops at the first refused write'
 rm "$ct"
 assert_true 'no conntrack table' nft_flows_clear
 assert_false 'a missing table is not created' test -e "$ct"
 mkdir "$ct"
 assert_eq '' "$(nft_flows_clear 2>&1)" 'an unusable table is silent'
 assert_true 'an unusable table is no error' nft_flows_clear
 rmdir "$ct"
 # Time on a busy router's table.
 awk 'BEGIN { for (i = 0; i < 10000; i++) printf "ipv4     2 udp      17 50 src=192.168.1.%d dst=10.%d.%d.8 sport=%d dport=%d packets=1 bytes=60 src=8.8.8.8 dst=10.0.0.2 sport=53 dport=%d packets=1 bytes=60 mark=0 zone=0 use=2\n", i % 250, i % 7, i % 5, i, (i % 10 ? 443 : 53), i }' >"$ct"
 t0="$(date +%s%N)"
 nft_flows_clear
 echo "10000 conntrack lines: $((($(date +%s%N) - t0) / 1000000)) ms"
 awk 'BEGIN { for (i = 0; i < 1000; i++) printf "ipv4     2 tcp      6 src=192.168.1.50 dst=203.0.%d.%d sport=%d dport=443 src=203.0.113.1 dst=10.0.0.2 sport=443 dport=%d [OFFLOAD] mark=0 use=3\n", i % 300 / 250, i % 300 % 250, i, i }' >"$ct"
 t0="$(date +%s%N)"
 nft_flows_clear
 echo "1000 offloaded flows, 300 addresses: $((($(date +%s%N) - t0) / 1000000)) ms"
 assert_eq 1300 "$(wc -l <"$ct" | tr -d ' ')" 'each offloaded destination once'
)
pass 'old direct DNS flows and offloaded flows are cleared by address'

# Only a really loaded ruleset clears flows, once its rules are active.
(
 events="$tmpdir/clear.events" content=first load=0
 rm -f "$NFT_APPLIED_FILE"
 nft_input_hash() { echo "$content"; }
 nft_render() { : >"$1"; }
 nft_active() { return 0; }
 nft() { [ "$1" != -f ] || { echo load >>"$events"; return "$load"; }; }
 fw4() { :; }
 nft_flows_clear() { echo clear >>"$events"; }
 nft_apply
 nft_apply
 assert_eq $'load\nclear' "$(cat "$events")" 'cleared after a load, not after an unchanged apply'
 content=second load=1
 assert_false 'refused ruleset' nft_apply 2>/dev/null
 assert_eq $'load\nclear\nload' "$(cat "$events")" 'a failed load clears nothing'
 rm -f "$NFT_APPLIED_FILE"
)
pass 'flows are cleared only after a real load'
