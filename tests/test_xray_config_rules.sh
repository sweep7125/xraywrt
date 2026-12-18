#!/usr/bin/env bash
# xray-config.uc My rules (spec 11): one ordered list of sites and addresses, each
# with an optional target (direct, core or a tag). Adjacent lines of one target and kind make
# one DNS server entry and one routing rule; the first matching line wins.

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"
xray_test_bin 'My rules generation' || exit 0
export XRAY_LOCATION_ASSET="$XRAY_TEST_ASSETS"

proxy_ob='{"tag":"proxy","protocol":"socks","settings":{"servers":[{"address":"192.0.2.1","port":1080}]}}'
second_ob='{"tag":"second","protocol":"socks","settings":{"servers":[{"address":"192.0.2.2","port":1080}]}}'
direct_ob='{"tag":"direct","protocol":"freedom"}'
# gen_rules <mode> <rules text> [extra jq filter]
gen_rules() {
	printf '%s\n' "$2" >"$tmpdir/rules.txt"
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$1\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {} ${3:+| $3}"
	assert_eq 0 "$rc" "$1: generate: $errtxt"
}
own_rules() { jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | select((.ruleTag | endswith("-service")) | not) | if .inboundTag == ["xraywrt-tproxy4","xraywrt-tproxy6"] and (.port == null and .network == null) then del(.inboundTag) else . end]' <<<"$out"; }
dns_servers() { jq -c .dns.servers <<<"$out"; }
core_test() {
	cp "$tmpdir/out.json" "$tmpdir/go-config.json"
	"$XRAY_TEST_BIN" run -test -c "$tmpdir/go-config.json" >"$tmpdir/core.log" 2>&1 || fail "$1: core test: $(cat "$tmpdir/core.log")"
}
# Send both transports to the same original address and port on the real core.
selector_routes() (
	local core="" port=18948
	trap '[ -z "$core" ] || { kill "$core" 2>/dev/null || :; wait "$core" 2>/dev/null || :; }' EXIT
	jq --arg log "$tmpdir/access.log" --arg api "$tmpdir/api.sock,0600" --argjson port "$port" '
	 .routing.rules += [{ip:["198.20.22.2"],port:443,network:"tcp,udp",outboundTag:"second"}]
	 | (.outbounds[] | select(.protocol == "socks") | .settings.servers) = [{address:"127.0.0.1",port:1}]
	 | .inbounds = [{tag:"xraywrt-tproxy4",listen:"127.0.0.1",port:$port,protocol:"tunnel",settings:{address:"198.20.22.2",port:443,allowedNetwork:"tcp,udp"}}]
	 | .api.listen = $api
	 | .log = {access:$log,loglevel:"warning"}' <<<"$out" >"$tmpdir/selector-runtime.json"
	: >"$tmpdir/access.log"
	"$XRAY_TEST_BIN" run -c "$tmpdir/selector-runtime.json" >"$tmpdir/selector-core.log" 2>&1 &
	core=$!
	for _ in {1..100}; do
		grep -q 'started' "$tmpdir/selector-core.log" && break
		kill -0 "$core" 2>/dev/null || fail "selector core start: $(cat "$tmpdir/selector-core.log")"
		sleep .05
	done
	printf 'tcp\n' >/dev/tcp/127.0.0.1/$port
	printf 'udp\n' >/dev/udp/127.0.0.1/$port
	for _ in {1..100}; do
		if grep -Fq 'accepted tcp:198.20.22.2:443 [xraywrt-tproxy4 -> second]' "$tmpdir/access.log" &&
		   grep -Fq 'accepted udp:198.20.22.2:443 [xraywrt-tproxy4 -> proxy]' "$tmpdir/access.log"; then
			return 0
		fi
		sleep .05
	done
	fail "$1: expected provider TCP route and personal UDP route: $(cat "$tmpdir/access.log")"
)

sniffing='"inbounds":[{"tag":"in","protocol":"socks","listen":"127.0.0.1","port":1081,"sniffing":{"enabled":true,"destOverride":["tls"]}}]'
src_json "{\"dns\":{\"servers\":[\"fakedns\",\"192.0.2.53\"]},\"outbounds\":[$direct_ob,$proxy_ob,$second_ob],\"routing\":{\"balancers\":[{\"tag\":\"pool\",\"selector\":[\"proxy\",\"second\"]}]},$sniffing}"

# The site run between address runs must split both consumers in the same order.
gen_rules fake-ip $'198.51.100.1;80;udp proxy\nfirst.test proxy\n198.51.100.2;80;udp proxy\nsecond.test direct'
jq -e '[.[] | .ruleTag] == ["xraywrt-rule-1","xraywrt-rule-2","xraywrt-rule-3","xraywrt-rule-4"]' <<<"$(own_rules)" >/dev/null || fail 'interleaved address/site run boundaries'
printf '{}\n' >"$tmpdir/remote.json"
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" >"$tmpdir/packet"
assert_eq $'proxy;ip;198.51.100.1;80;udp\nproxy;ip;198.51.100.2;80;udp' "$(cat "$tmpdir/packet")" 'packet address order across site run'
pass 'core and packet policies preserve interleaved run order'

# Qualified sites route only recognized traffic and never change DNS selection.
for mode in fake-ip core; do
 gen_rules "$mode" $'overlap.example;443;udp direct\noverlap.example;443;tcp proxy\nother.example;;udp pool'
 jq -e '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | {domain,port,network,outboundTag,balancerTag}] == [
  {domain:["domain:overlap.example"],port:"443",network:"udp",outboundTag:"direct",balancerTag:null},
  {domain:["domain:overlap.example"],port:"443",network:"tcp",outboundTag:"proxy",balancerTag:null},
  {domain:["domain:other.example"],port:null,network:"udp",outboundTag:null,balancerTag:"pool"}]' <<<"$out" >/dev/null || fail "$mode: qualified site tuples: $(own_rules)"
 assert_eq '["fakedns","192.0.2.53"]' "$(dns_servers)" "$mode: qualified sites do not add DNS entries"
 core_test "$mode qualified sites"
done
gen_rules fake-ip $'example.com;443;udp proxy\nexample.com direct'
jq -e '[.[] | {domain,port,network,outboundTag}] == [{domain:["domain:example.com"],port:"443",network:"udp",outboundTag:"proxy"},{domain:["domain:example.com"],port:null,network:null,outboundTag:"direct"}]' <<<"$(own_rules)" >/dev/null || fail 'qualified route precedes unqualified route'
gen_rules fake-ip $'example.com direct\nexample.com;443;udp proxy'
jq -e '[.[] | .outboundTag] == ["direct","proxy"]' <<<"$(own_rules)" >/dev/null || fail 'unqualified route precedes qualified route'
gen_rules fake-ip $'domain:example.com core\ndomain:example.com;443;udp proxy\nfull:api.example.com;443;udp proxy'
jq -e '[.[] | .domain] == [["full:api.example.com"]]' <<<"$(own_rules)" >/dev/null || fail 'legacy core shadows its same matcher but not overlapping different matchers'
gen_rules fake-ip 'regexp:^foo;bar$ proxy'
assert_eq '[{"domain":["regexp:^foo;bar$"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-1"}]' "$(own_rules)" 'regexp semicolon remains literal legacy syntax'
pass 'My rules: qualified sites use native tuple routing without DNS changes'

# Interleaved blocks: a change of target starts a new rule and a new DNS entry, in line order.
for mode in fake-ip core; do
	gen_rules "$mode" $'a.test direct\nb.test direct\nc.test proxy\nd.test pool\ne.test direct\n# comment\n\nf.test direct'
	assert_eq '[{"domain":["domain:a.test","domain:b.test"],"outboundTag":"direct","ruleTag":"xraywrt-rule-1"},{"domain":["domain:c.test"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-2"},{"domain":["domain:d.test"],"balancerTag":"pool","ruleTag":"xraywrt-rule-3"},{"domain":["domain:e.test","domain:f.test"],"outboundTag":"direct","ruleTag":"xraywrt-rule-4"}]' "$(own_rules)" "$mode: runs become rules in line order"
	jq -e '[.routing.rules[] | .ruleTag // empty | select(endswith("-service") | not)] == ["xraywrt-rule-1","xraywrt-rule-2","xraywrt-rule-3","xraywrt-rule-4"]' <<<"$out" >/dev/null || fail "$mode: own rules are before the provider's"
	core_test "$mode interleaved"
done
gen_rules fake-ip $'a.test direct\nb.test direct\nc.test proxy\nd.test pool\ne.test direct'
assert_eq '[{"address":"192.0.2.53","domains":["domain:a.test","domain:b.test"],"skipFallback":true,"finalQuery":true},{"address":"fakedns","domains":["domain:c.test"],"skipFallback":true},{"address":"fakedns","domains":["domain:d.test"],"skipFallback":true},{"address":"192.0.2.53","domains":["domain:e.test"],"skipFallback":true,"finalQuery":true},"fakedns","192.0.2.53"]' "$(dns_servers)" 'fake-ip: one DNS server entry per run, in line order'
gen_rules core $'a.test direct\nc.test proxy'
assert_eq '["fakedns","192.0.2.53"]' "$(dns_servers)" 'core: no DNS copies without FakeDNS sniffing or a classified DNS server'
pass 'My rules: runs of sites'

# Model the provider's tagged DoH, including an overlapping FakeDNS domain.
resolver='{"address":"https://dns.example/dns-query","port":443,"tag":"dns-direct","expectedIPs":["192.0.2.0/24"],"unexpectedIPs":["192.0.2.66"],"queryStrategy":"UseIP"}'
fake='{"address":"fakedns","domains":["domain:overlap.example"],"skipFallback":true,"queryStrategy":"UseIP"}'
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"servers\":[$fake,$resolver]},\"routing\":{\"rules\":[{\"inboundTag\":[\"dns-direct\"],\"outboundTag\":\"direct\"},{\"network\":\"tcp,udp\",\"outboundTag\":\"proxy\"}]},$sniffing}"
for mode in fake-ip core; do
 gen_rules "$mode" $'overlap.example;443;udp direct\noverlap.example;443;tcp proxy'
 jq -e --argjson resolver "$resolver" --argjson fake "$fake" '.dns.servers == [$fake, $resolver]' <<<"$out" >/dev/null || fail "$mode: qualified overlap preserves provider DNS"
 core_test "$mode qualified FakeDNS overlap"
done
for mode in fake-ip core; do
 gen_rules "$mode" 'overlap.example direct'
 jq -e --argjson resolver "$resolver" --argjson fake "$fake" '
  .dns.servers == [($resolver + {domains:["domain:overlap.example"],skipFallback:true,finalQuery:true}), $fake, $resolver]
  and any(.routing.rules[]; .inboundTag == ["dns-direct"] and .outboundTag == "direct")
 ' <<<"$out" >/dev/null || fail "$mode: tagged resolver policy kept, DNS selection ends after the match"
 core_test "$mode tagged direct DoH"
done
pass 'My rules: direct DNS keeps provider policy without FakeDNS fallback'

# A resolver sharing the provider DNS tag must follow the provider route.
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"tag\":\"dns-direct\",\"servers\":[$fake,$resolver]},\"routing\":{\"rules\":[{\"inboundTag\":[\"dns-direct\"],\"outboundTag\":\"direct\"},{\"network\":\"tcp,udp\",\"outboundTag\":\"proxy\"}]},$sniffing}"
for mode in fake-ip core; do
 gen_rules "$mode" 'overlap.example direct'
 jq -e --argjson resolver "$resolver" --argjson fake "$fake" '
  .dns.servers == [($resolver + {tag:"dns-direct",domains:["domain:overlap.example"],skipFallback:true,finalQuery:true}), $fake, $resolver]
  and any(.routing.rules[]; .inboundTag == ["dns-direct"] and .outboundTag == "direct")
 ' <<<"$out" >/dev/null || fail "$mode: shared resolver tag follows provider DNS route without changing provider records"
 core_test "$mode shared DNS tag"
done
pass 'My rules: shared DNS tag follows provider route'

# Restore the common source for the remaining tests.
# Selector mechanics use non-overriding sniffing; overriding behavior has separate tests.
sniffing='"inbounds":[{"tag":"in","protocol":"socks","listen":"127.0.0.1","port":1081,"sniffing":{"enabled":true,"destOverride":["tls"],"routeOnly":true}}]'
src_json "{\"dns\":{\"servers\":[\"fakedns\",\"192.0.2.53\"]},\"outbounds\":[$direct_ob,$proxy_ob,$second_ob],\"routing\":{\"balancers\":[{\"tag\":\"pool\",\"selector\":[\"proxy\",\"second\"]}]},$sniffing}"

# The target decides the rule; core makes none; the first line of a name wins.
gen_rules fake-ip $'a.test core\nb.test core\nc.test proxy\na.test direct'
assert_eq '[{"domain":["domain:c.test"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-2"}]' "$(own_rules)" 'core: no routing rule, a repeated name keeps its first line'
assert_eq '[{"address":"fakedns","domains":["domain:a.test","domain:b.test"],"skipFallback":true},{"address":"fakedns","domains":["domain:c.test"],"skipFallback":true},"fakedns","192.0.2.53"]' "$(dns_servers)" 'core and a tag are fake-IP names'
prof_has 'fake-domains 3'
prof_lacks 'direct-domains 1'
pass 'My rules: core target'

for mode in fake-ip core; do
 gen_rules "$mode" $'a.test # comment\ndirect\ncore\nproxy\n192.0.2.1\n192.0.2.0/24;443;tcp\nhttps://list.test/plain\nhttps://list.test/selectors;;udp'
 [ "$mode" = core ] || assert_eq '["domain:a.test","domain:direct","domain:core","domain:proxy"]' "$(dns_servers | jq -c '.[0].domains')" "$mode: bare names including reserved words and tags use core"
 assert_eq '[]' "$(own_rules)" "$mode: bare names do not force a route"
 assert_eq $'192.0.2.1\n192.0.2.0/24;443;tcp\nhttps://list.test/plain\nhttps://list.test/selectors;;udp' "$(xraywrt-json rules entries "$tmpdir/rules.txt" proxy </dev/null)" "$mode: bare addresses and URLs use core"
 assert_eq $'https://list.test/plain\nhttps://list.test/selectors' "$(xraywrt-json rules urls "$tmpdir/rules.txt")" "$mode: bare lists are fetched"
done
pass 'My rules: omitted targets default to core'

# Qualified addresses and cached rows form the same tuples as packet policy.
cat >"$tmpdir/selectors.txt" <<'EOF'
198.20.22.2;;udp
2001:db8::2;8443;udp
198.20.22.3;;tcp
EOF
printf '%s\n' '198.20.22.2;443;tcp core' 'https://list.test/selectors;0443;udp proxy' '198.20.22.2;443 second' '2001:DB8::1/064;080-090;tcp pool' '198.20.22.2;8443;;udp second' >"$tmpdir/rules.txt"
assert_eq 'https://list.test/selectors' "$(xraywrt-json rules urls "$tmpdir/rules.txt")" 'cache keyed by bare URL'
assert_eq $'198.20.22.2;443;tcp\nhttps://list.test/selectors;443;udp\n198.20.22.2;443\n2001:db8::1/64;80-90;tcp' "$(printf 'proxy\nsecond\npool\n' | xraywrt-json rules entries "$tmpdir/rules.txt" proxy)" 'canonical selectors and invalid entries excluded'
for mode in fake-ip core; do
 gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/selectors\": \"$tmpdir/selectors.txt\"}"
 assert_eq 0 "$rc" "$mode: $errtxt"
 jq -e 'all(.[]; .inboundTag == ["xraywrt-tproxy4","xraywrt-tproxy6"]) and [.[] | del(.ruleTag,.inboundTag)] == [
  {ip:["198.20.22.2"],port:"443",network:"udp",outboundTag:"proxy"},
  {ip:["2001:db8::2"],port:"8443",network:"udp",outboundTag:"proxy"},
  {ip:["198.20.22.2"],port:"443",network:"udp",outboundTag:"second"},
  {ip:["2001:db8::1/64"],port:"80-90",network:"tcp",balancerTag:"pool"}
 ]' <<<"$(own_rules)" >/dev/null || fail "$mode: qualified URL inheritance and core shadows: $(own_rules)"
 core_test "$mode selectors"
 selector_routes "$mode"
done
pass 'My rules: canonical address tuples and ordered core shadows'
for mode in fake-ip core; do
 gen_rules "$mode" $'2001:db8::1;81;tcp core\n2001:db8::/127;80-82;tcp proxy\n198.51.100.1 direct\n198.51.100.1;;udp second\n198.51.100.2 core\n198.51.100.2;;udp second'
 assert_eq '[{"ip":["2001:db8::"],"port":"80-82","network":"tcp","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-2"},{"ip":["2001:db8::1"],"port":"80,82","network":"tcp","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-2-2"}]' "$(own_rules)" "$mode: only intersecting IPv6 ports and plain IPv4 shadows are removed"
 core_test "$mode CIDR and port shadows"
 gen_rules "$mode" $'198.51.100.2;443;udp core\n198.51.100.2 second'
 jq -e '[.[] | select(.inboundTag == ["xraywrt-tproxy4","xraywrt-tproxy6"]) | {port,network}] == [{port:null,network:"tcp"},{port:"0-442,444-65535",network:"udp"}] and any(.[]; .ip == ["198.51.100.2"] and (.inboundTag | index("") != null and index("xraywrt-dns-internal") == null))' <<<"$(own_rules)" >/dev/null || fail "$mode: TCP and all other UDP ports remain eligible"
 core_test "$mode all-port shadow"
done


# A tag gets IP rules for plain and scoped rows; direct and core need no outbound.
cat >"$tmpdir/cache.txt" <<'EOF'
9.9.9.0/24
2001:db8:9::/48
8.8.8.8;443
;53
aa:bb:cc:dd:ee:ff
not-an-address
10.0.0.0/33
EOF
printf '%s\n' $'1.2.3.0/24 proxy\n2001:DB8::/32 proxy\nhttps://list.test/a.txt proxy\n5.6.7.0/24 direct\n6.6.6.6 core\n0.0.0.0/24 pool\nhttps://list.test/b.txt direct' >"$tmpdir/rules.txt"
for mode in fake-ip core; do
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/a.txt\": \"$tmpdir/cache.txt\", \"https://list.test/b.txt\": \"$tmpdir/missing.txt\"}"
	assert_eq 0 "$rc" "$mode: $errtxt"
	assert_eq '[{"ip":["1.2.3.0/24","2001:db8::/32","9.9.9.0/24","2001:db8:9::/48"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-1"},{"ip":["8.8.8.8"],"port":"443","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-1-2"},{"ip":["0.0.0.0/0","::/0"],"port":"53","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-1-3"},{"ip":["0.0.0.0/24"],"balancerTag":"pool","ruleTag":"xraywrt-rule-4"}]' "$(own_rules)" "$mode: address rules: typed and fetched entries of a tag run, none for direct and core"
	core_test "$mode addresses"
done
# Too many addresses for one rule skip that rule with a warning: the config stays valid
# (a start after a reboot must not fail on a grown remote list); other rules are kept.
{ echo '7.7.7.7 second'; for i in $(seq 0 100); do for j in $(seq 0 99); do printf '10.%d.%d.0/24 proxy\n' "$i" "$j"; done; done; } >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {}"
assert_eq 0 "$rc" "a rule with more than 10000 addresses is skipped, not refused: $errtxt"
assert_eq '[{"ip":["7.7.7.7"],"outboundTag":"second","ruleTag":"xraywrt-rule-1"}]' "$(own_rules)" 'the other rules are kept'
prof_has 'warn My rules: the rule "proxy" has more than 10000 addresses and is skipped'
grep -qF '[E:rules_too_large|proxy|10000]' <<<"$prof" || fail "coded warning: $prof"
core_test 'too many addresses'
# A big fetched list is cut at the limit without a quadratic scan (the check runs at every start).
awk 'BEGIN { for (i = 0; i < 70000; i++) printf "10.%d.%d.%d\n", int(i / 65536), int(i / 256) % 256, i % 256 }' >"$tmpdir/big.txt"
printf '%s\n' 'https://list.test/big.txt proxy' >"$tmpdir/rules.txt"
started=$SECONDS
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/big.txt\": \"$tmpdir/big.txt\"}"
assert_eq 0 "$rc" "a big fetched list is skipped: $errtxt"
assert_eq '[]' "$(own_rules)" 'no rule from a list over the limit'
[ $((SECONDS - started)) -lt 20 ] || fail "a 70000-line list took $((SECONDS - started)) s"
pass 'My rules: addresses'

# Separated runs must release duplicate rows before expanding the next list.
head -n 4000 "$tmpdir/big.txt" >"$tmpdir/cache.txt"
for i in {1..20}; do
	printf 'https://list.test/repeated proxy\nsite%d.example proxy\n' "$i"
done >"$tmpdir/rules.txt"
(
	ulimit -v 49152
	gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/repeated\": \"$tmpdir/cache.txt\"}"
	assert_eq 0 "$rc" "repeated URL runs must fit in 48 MiB: $errtxt"
	assert_eq '[4000]' "$(own_rules | jq -c '[.[] | select(.ip) | .ip | length]')" 'first run claims all addresses'
)
pass 'My rules: repeated remote list memory bound'

# Bad lines are skipped with a warning; a target that is gone is named and skipped.
gen_rules fake-ip $'a.test direct\nb.test gone\n1.2.3.4\nnot a rule at all\nc.test proxy extra\nd.test gone\ne.test other\n1.2.3.0/33 core\nf.test core'
prof_lacks 'warn My rules: line 3 "1.2.3.4" ignored'
prof_has 'warn My rules: line 4 "not a rule at all" ignored'
prof_has 'warn My rules: line 5 "c.test proxy extra" ignored'
prof_has 'warn My rules: line 8 "1.2.3.0/33 core" ignored'
prof_has 'warn My rules: the targets gone, other cannot be used, their lines are skipped; use a server or group from the subscription, or direct'
assert_eq '[{"domain":["domain:a.test"],"outboundTag":"direct","ruleTag":"xraywrt-rule-1"}]' "$(own_rules)" 'only valid explicit routes are emitted'
pass 'My rules: bad lines and unknown targets'

# direct and core are reserved targets: a provider tag of that name is no target; a tag direct is the direct exit.
src_json "{\"dns\":{\"servers\":[\"fakedns\",\"192.0.2.53\"]},\"outbounds\":[{\"tag\":\"wan\",\"protocol\":\"freedom\"},{\"tag\":\"direct\",\"protocol\":\"vless\",\"settings\":{\"vnext\":[{\"address\":\"10.0.0.9\",\"port\":443,\"users\":[{\"id\":\"11111111-1111-1111-1111-111111111111\",\"encryption\":\"none\"}]}]}},{\"tag\":\"core\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"192.0.2.8\",\"port\":1}]}},$proxy_ob],\"routing\":{\"balancers\":[{\"tag\":\"core\",\"selector\":[\"proxy\"]}]},$sniffing}"
gen_rules fake-ip $'example.com direct\nexample.org core\nexample.net proxy'
assert_eq '[{"domain":["domain:example.com"],"outboundTag":"direct","ruleTag":"xraywrt-rule-1"},{"domain":["domain:example.net"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-3"}]' "$(own_rules)" 'tag direct is the exit; core is no tag'
prof_has 'rules-target proxy'
prof_lacks 'rules-target direct'
prof_lacks 'rules-target core'
prof_has 'rules-reserved direct'
prof_has 'rules-reserved core'
core_test 'reserved tags'
src_json "{\"dns\":{\"servers\":[\"fakedns\",\"192.0.2.53\"]},\"outbounds\":[$direct_ob,$proxy_ob]}"
gen_rules fake-ip 'example.com direct'
prof_lacks 'rules-reserved direct'
pass 'My rules: reserved targets'

# A null inbound is the provider's mistake for Xray to reject: a named-address rule must not crash on it.
src_json "{\"dns\":{\"servers\":[\"fakedns\",\"192.0.2.53\"]},\"outbounds\":[$direct_ob,$proxy_ob],\"inbounds\":[null]}"
gen_rules fake-ip '1.2.3.4 proxy'
assert_eq '["xraywrt-rule-1"]' "$(own_rules | jq -c '[.[].ruleTag]')" 'named-address rule with a null inbound'
pass 'My rules: null inbound'

# Inbound scope, packet fallback and per-run expansion limits.
wan_outbounds='"outbounds":[{"tag":"wan","protocol":"freedom"},'"$proxy_ob"']'
src_json "{\"dns\":{\"servers\":[\"fakedns\",\"192.0.2.53\"]},$wan_outbounds}"
for mode in fake-ip core; do
 gen_rules "$mode" $'resolver.test;443 proxy\nunqualified.test proxy'
 jq -e '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | .inboundTag] == [["xraywrt-tproxy4","xraywrt-tproxy6"],null]' <<<"$out" >/dev/null || fail "$mode qualified site inbound scope"
done
pass 'qualified domains apply only to packet inbounds'

awk 'BEGIN { for (i = 0; i < 10001; i++) printf "10.%d.%d.%d;443;udp\n", int(i / 65536), int(i / 256) % 256, i % 256 }' >"$tmpdir/large"
printf '%s\n' 'https://list.test/large proxy' '10.0.0.1;443;udp direct' >"$tmpdir/rules.txt"
printf '{"https://list.test/large":"%s/large"}\n' "$tmpdir" >"$tmpdir/remote.json"
for mode in fake-ip core; do
 gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/large\": \"$tmpdir/large\"}"
 assert_eq 0 "$rc" "$mode large generation"
 jq -e '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-"))] | length == 0' <<<"$out" >/dev/null || fail "$mode oversized Xray run skipped"
 prof_has 'warn My rules: the rule "proxy" has more than 10000 addresses and is skipped'
done
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/packet"
assert_eq 'direct;ip;10.0.0.1;443;udp' "$(cat "$tmpdir/packet")" "oversized nft run skipped, later direct retained"
printf '%s\n' 'https://list.test/large proxy' >"$tmpdir/rules.txt"
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/packet"
assert_true 'oversized-only policy disables legacy fallback' test -s "$tmpdir/packet"
pass 'oversized named run skipped by both renderers'
printf '%s\n' 'https://list.test/large proxy' 'https://list.test/large direct' >"$tmpdir/rules.txt"
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/packet"
grep -q '^direct;ip;10.0.0.1;443;udp$' "$tmpdir/packet" || fail 'skipped URL must not claim later direct URL'
pass 'oversized URL does not claim later direct URL'

printf '%s\n' '203.0.113.12 proxy' '203.0.113.12 direct' 'https://list.test/large proxy' >"$tmpdir/rules.txt"
printf '{}\n' >"$tmpdir/missing.json"
for cache in missing remote; do
 printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/$cache.json" >"$tmpdir/packet"
done
grep -q '^direct;ip;203.0.113.12;;$' "$tmpdir/packet" || fail 'legacy duplicate direct precedence after cap'
pass 'legacy duplicate precedence after cap'

printf '%s\n' '203.0.113.7;8443;udp core' '203.0.113.7 proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\""
jq -e '[.routing.rules[] | select(.outboundTag == "proxy" and (.ip // [] | index("203.0.113.7")) and (.inboundTag // [] | index("") != null and index("xraywrt-dns-internal") == null))] | length > 0' <<<"$out" >/dev/null || fail 'bare route retained for internal DNS after packet shadow'
pass 'bare route retained for internal DNS after packet shadow'
src_json '{"dns":{"tag":"provider-dns","servers":[{"address":"192.0.2.53","tag":"resolver-dedicated"}]},"inbounds":[{"tag":"provider-listener","protocol":"socks","port":1081}],'"$wan_outbounds}"
printf '%s\n' '203.0.113.7;8443;udp core' '203.0.113.7 proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\""
jq -e '[.routing.rules[] | select(.outboundTag == "proxy" and (.ip // [] | index("203.0.113.7"))) | .inboundTag[]?] | (index("resolver-dedicated") != null and index("provider-dns") != null and index("provider-listener") != null)' <<<"$out" >/dev/null || fail 'carved bare route keeps resolver, internal and provider tags'
pass 'carved bare route keeps explicit resolver tags'

src_json '{"dns":{"servers":["fakedns","192.0.2.53"]},"inbounds":[{"tag":"provider","protocol":"socks","port":1081,"sniffing":{"enabled":true,"destOverride":["http","tls"]}}],'"$wan_outbounds}"
printf '%s\n' '203.0.113.8;443;tcp proxy' '203.0.113.9;443;udp proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\""
jq -e '[.routing.rules[] | select(.outboundTag == "proxy") | .ip[]?] | (index("203.0.113.8") == null and index("203.0.113.9") != null)' <<<"$out" >/dev/null || fail 'sniff-overridden named TCP skipped, safe UDP retained'
prof_has 'warn My rules: qualified named address selectors incompatible with sniffing are skipped'
pass 'sniff-overridden named TCP skipped, safe UDP retained'
# Uppercase overrides and partially filtered cached URLs must leave fallback tuples eligible.
src_json '{"dns":{"servers":["fakedns","192.0.2.53"]},"inbounds":[{"tag":"provider","protocol":"socks","port":1081,"sniffing":{"enabled":true,"destOverride":["TLS"]}}],'"$wan_outbounds}"
printf '%s\n' '203.0.113.10;443;tcp' '203.0.113.11;443;udp' >"$tmpdir/mixed"
printf '%s\n' 'https://list.test/mixed proxy' 'https://list.test/mixed direct' >"$tmpdir/rules.txt"
printf '{"https://list.test/mixed":"%s/mixed"}\n' "$tmpdir" >"$tmpdir/remote.json"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/mixed\": \"$tmpdir/mixed\"}"
jq -e '[.routing.rules[] | select(.outboundTag == "proxy") | .ip[]?] | index("203.0.113.10") == null and index("203.0.113.11") != null' <<<"$out" >/dev/null || fail 'uppercase TLS filters only TCP'
grep -qx 'rules-sniff-skipped-target proxy' <<<"$prof" || fail 'profile identifies affected target'
core_test 'uppercase TLS'
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" >"$tmpdir/packet"
grep -q '^direct;ip;203.0.113.10;443;tcp$' "$tmpdir/packet" || fail 'filtered URL tuple permits direct fallback'
pass 'uppercase sniffing and partial URL fallback'

# Sniff-incompatible rows do not consume the named-run limit.
awk 'BEGIN { for (i = 0; i < 10000; i++) printf "10.%d.%d.%d;443;tcp\n", int(i / 65536), int(i / 256) % 256, i % 256; print "203.0.113.200;443;udp" }' >"$tmpdir/mixed-limit"
printf '%s\n' 'https://list.test/mixed-limit proxy' >"$tmpdir/rules.txt"
printf '{"https://list.test/mixed-limit":"%s/mixed-limit"}\n' "$tmpdir" >"$tmpdir/remote.json"
for mode in fake-ip core; do
 gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/mixed-limit\": \"$tmpdir/mixed-limit\"}"
 assert_eq 0 "$rc" "$mode mixed limit generation"
 jq -e '[.routing.rules[] | select(.outboundTag == "proxy") | .ip[]?] | index("203.0.113.200") != null' <<<"$out" >/dev/null || fail "$mode safe UDP survives incompatible rows at limit"
 prof_has 'warn My rules: qualified named address selectors incompatible with sniffing are skipped'
 printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" >"$tmpdir/packet"
 grep -qx 'proxy;ip;203.0.113.200;443;udp' "$tmpdir/packet" || fail "$mode packet safe UDP survives incompatible rows at limit"
done
pass 'sniff filtering precedes unique run cap'

# Count reads directly: dedupe identical selectors only within each run.
cat >"$tmpdir/read-count.uc" <<'UCODE'
let gen = loadfile(getenv('XRAYWRT_LIB_DIR') + '/xray-config.uc')();
let reads = 0;
let text = 'https://list.test/a proxy\nhttps://list.test/a proxy\nhttps://list.test/a;443;udp proxy\nhttps://list.test/a direct\n';
let rows = gen.rule_packet_addresses(text, ['proxy'], {'https://list.test/a': 'cache'}, (path) => { reads++; return '203.0.113.1\n'; }, null);
print(reads, '\n');
UCODE
assert_eq 3 "$(ucode "$tmpdir/read-count.uc")" 'identical URL selectors read once per run, distinct selectors and later runs read again'
pass 'URL selector reads deduplicated per run'

gen_rules core 'recognized.example direct'
prof_has 'sniff tls'
prof_lacks 'warn direct domains ignored: the provider config has no sniffing'
jq -e '[.routing.rules[] | select(.outboundTag == "wan") | .domain[]?] | index("domain:recognized.example") != null' <<<"$out" >/dev/null || fail 'uppercase TLS recognizes bare direct site'
jq -e '[.inbounds[] | select(.tag == "provider") | .sniffing.destOverride] == [["TLS"]]' <<<"$out" >/dev/null || fail 'provider sniffing is unchanged'
pass 'uppercase sniff profile recognizes direct sites without mutating provider'

# Exactly 10,000 distinct admissible tuples remain valid; 10,001 stop expansion.
cat >"$tmpdir/cap-boundary.uc" <<'UCODE'
let gen = loadfile(getenv('XRAYWRT_LIB_DIR') + '/xray-config.uc')();
let entries = [];
for (let i = 0; i < 10001; i++) push(entries, sprintf('10.%d.%d.%d;443;udp', int(i / 65536), int(i / 256) % 256, i % 256));
let reads = 0;
let remote = {'https://list.test/a': 'a', 'https://list.test/b': 'b'};
let text = 'https://list.test/a proxy\nhttps://list.test/b proxy\n';
let exact = gen.rule_packet_addresses(text, ['proxy'], remote, (p) => { reads++; return p == 'a' ? join('\n', slice(entries, 0, 10000)) : entries[0]; }, null);
if (length(exact) != 10000 || reads != 2) die('exact cap or duplicate handling failed\n');
reads = 0;
let over = gen.rule_packet_addresses(text, ['proxy'], remote, (p) => { reads++; return join('\n', entries); }, null);
if (reads != 1 || length(filter(over, (row) => row[0] == 'proxy'))) die('cap did not stop before next URL\n');
print('ok\n');
UCODE
assert_eq ok "$(ucode "$tmpdir/cap-boundary.uc")" 'unique cap boundary and early stop'
pass 'unique cap boundary and early stop'
