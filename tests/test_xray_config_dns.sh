#!/usr/bin/env bash
# xray-config.uc DNS: internal DNS, no router bootstrap server, default resolver, loop
# guards (spec 7.3, 7.4), fake-IP (7.2) and the DNS outbound (7.5).

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"

# Activation is not a domain count: unrestricted FakeDNS is still active.
for server in '"fakedns"' '{"address":"fakedns"}' '{"address":"fakedns","domains":[]}'; do
 jq --argjson server "$server" '.dns.servers = [$server,"8.8.8.8"]' "$FX/src/single.json" >"$tmpdir/unrestricted.json"
 gen "$tmpdir/unrestricted.json"
 assert_eq 0 "$rc" "unrestricted FakeDNS: $errtxt"
 prof_has 'fake-domains 0'
 prof_has 'fake-enabled 1'
 jq -e '.fakedns == null and .routing.rules[1].ip == ["198.18.0.0/15","2001:2::/48"] and ([.inbounds[].tag] | index("xraywrt-fakeip-direct") != null)' <<<"$out" >/dev/null || fail 'IPv4 FakeDNS and direct listener active'
done
jq '.dns.servers = ["fakedns","1.1.1.1"] | .routing.domainStrategy = "IPIfNonMatch"' "$FX/src/single.json" >"$tmpdir/sniff-created.json"
gen "$tmpdir/sniff-created.json"
jq -e '[.inbounds[] | select(.tag | startswith("xraywrt-tproxy") or . == "xraywrt-fakeip-direct")] | (map(.tag) | sort) == ["xraywrt-fakeip-direct", "xraywrt-tproxy4", "xraywrt-tproxy6"] and all(.sniffing.routeOnly == true)' <<<"$out" >/dev/null || fail 'app-created FakeDNS sniffing is route-only'
jq -e '.routing.domainStrategy == "IPIfNonMatch"' <<<"$out" >/dev/null || fail 'routing domainStrategy remains provider-owned'
for value in true false absent; do
 jq --arg v "$value" '.inbounds = [{protocol:"socks", sniffing: ({enabled:true,destOverride:["tls"]} + if $v == "absent" then {} else {routeOnly: ($v == "true")} end)}]' "$tmpdir/sniff-created.json" >"$tmpdir/sniff-inherited.json"
 gen "$tmpdir/sniff-inherited.json"
 jq -e --arg v "$value" '[.inbounds[] | select(.tag == "xraywrt-tproxy4") | .sniffing] | length == 1 and (.[0] | type == "object" and (if $v == "absent" then (has("routeOnly") | not) else .routeOnly == ($v == "true") end))' <<<"$out" >/dev/null || fail "inherited routeOnly $value preserved"
done
pass 'FakeDNS activation independent of domain count'

bootrule() { jq -c '.routing.rules[] | select(.inboundTag == ["xraywrt-dns-internal"]) | .ip' <<<"$out"; }

fake_mode='.mode_override=true | .mode="fake-ip"'
missing='config: fake-ip requires FakeDNS and a regular DNS server'
gen_fails "$FX/src/single.json" "$missing" "$fake_mode"
[[ $errtxt == *'[E:fake_ip_dns]' ]] || fail 'missing Fake-IP DNS error code'
for servers in '["fakedns",null]' '["fakedns",{}]' '["fakedns"]' '["1.1.1.1"]' '[]'; do
 jq --argjson servers "$servers" '.dns.servers=$servers' "$FX/src/single.json" >"$tmpdir/src.json"
 gen_fails "$tmpdir/src.json" "$missing" "$fake_mode"
done
gen "$FX/src/single.json" ".rules_file = \"$FX/lst/rules.txt\" | .wan_dns=[]"
prof_has 'fake-domains 0'
assert_eq 0 "$rc" "passthrough: $errtxt"
prof_has dns-passthrough
jq -e 'has("dns") == false and all(.inbounds[]; .tag != "xraywrt-dns-in") and all(.outbounds[]; .tag != "xraywrt-direct" and .tag != "xraywrt-dns")' <<<"$out" >/dev/null || fail 'no provider or fake DNS: no DNS services'
jq '.dns={tag:"prov",servers:[{address:"localhost",tag:"specific",domains:["domain:ru"],skipFallback:true,unexpectedIPs:["geoip:private"],finalQuery:true}]} | .routing.rules[0].inboundTag=["prov"]' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: no WAN DNS server to replace localhost' '.wan_dns=[]'
gen "$tmpdir/src.json" '.wan_dns=["192.0.2.53","8.8.8.8"]'
assert_eq "$(jq -S '.dns.servers[0] += {address:"192.0.2.53",port:53} | .dns' "$tmpdir/src.json")" "$(jq -S .dns <<<"$out")" 'localhost resets to DNS port'
assert_eq '["prov"]' "$(jq -c .routing.rules[-1].inboundTag <<<"$out")" 'provider tag unchanged'
assert_eq '["specific"]' "$(jq -c .routing.rules[1].inboundTag <<<"$out")" 'bootstrap includes replaced resolver tag'
prof_has uses-wan-dns
prof_has 'warn localhost DNS replaced with 192.0.2.53'
loop() {
 jq --argjson s "$1" '.dns.servers=[$s]' "$FX/src/single.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json"
 assert_eq 192.0.2.53 "$(jq -r '.dns.servers[0] | if type=="object" then .address else . end' <<<"$out")" "replace $2"
}
for resolver in '"LOCALHOST"' '{"address":"127.0.0.1","port":0}' '"[::1]"' '"tcp://[::1]"' '"UDP://[::1]"' '"udp+local://[::1]:53"' '{"address":"TCP://[::1]/","port":5353}'; do
 loop "$resolver" "$resolver"
 gen_fails "$tmpdir/src.json" 'config: no WAN DNS server to replace localhost' '.wan_dns=[]'
done
gen "$tmpdir/src.json" '.wan_dns=["192.0.2.53","2001:db8::53"]'
assert_eq '2001:db8::53' "$(jq -r '.dns.servers[0].address' <<<"$out")" 'bracketed IPv6 prefers IPv6 WAN DNS'
loop '"localhost"' localhost
loop '"127.0.0.1"' 127.0.0.1
loop '"udp://127.0.0.1:53"' udp://127.0.0.1:53
loop '"tcp://127.0.0.1:7874"' tcp://127.0.0.1:7874
loop '{"address": "127.0.0.1", "port": 7874}' 127.0.0.1:7874
loop '{"address": "localhost", "domains": []}' localhost
loop '"::1"' ::1
loop '{"address": "tcp+local://[::1]:53"}' 'tcp+local://[::1]:53'
jq '.dns = {"servers": [{"address": "127.0.0.1", "port": 53, "domains": ["domain:lan"]}, "127.0.0.1:5353", "https://127.0.0.1/dns-query"]}' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "restricted or other-port loopback: $errtxt"
jq -e '.dns.servers[1:] == ["127.0.0.1:5353","https://127.0.0.1/dns-query"]' <<<"$out" >/dev/null || fail 'other ports and DoH retained'
jq '.dns = "x"' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: dns is not an object'
jq '.dns = {"servers": "x"}' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: dns.servers is not an array'
pass 'DNS loop guards'

# A5.10 fake-IP (spec 7.2), both modes.
fd="$FX/lst/rules.txt"
own='{"address":"fakedns","domains":["geosite:youtube","domain:example.com","full:api.example.org","regexp:^cdn[0-9]+\\.example\\.net$","keyword:tracker","ext:extra.dat:video"],"queryStrategy":"UseIPv6","skipFallback":true}'
provfake='{"address":"fakedns","domains":["geosite:netflix"],"queryStrategy":"UseIPv6"}'
jq --argjson f "$provfake" '.dns = {"servers": [$f, "fakedns", "https://dns.example.net/dns-query"]}' "$FX/src/single.json" >"$tmpdir/fake.json"
gen "$tmpdir/fake.json" ".rules_file = \"$fd\""
prof_has 'fake-domains 1'
jq -e '.dns.tag == null and (.dns.servers|length)==3 and all(.routing.rules[]; .port != 53)' <<<"$out" >/dev/null || fail 'core keeps provider DNS without bootstrap'
gen "$tmpdir/fake.json" "$fake_mode | .rules_file = \"$fd\""
assert_eq "[$own,$provfake,\"fakedns\",\"https://dns.example.net/dns-query\"]" "$(jq -c .dns.servers <<<"$out")" 'only fake-ip adds own DNS'
prof_has 'fake-domains 7'
prof_has 'provider-fake-domains 1'
for strategy in UseIP{4,6,v4,v6} use_ip{4,6,v4,v6,_v4,_v6} use-ip{4,6,v4,v6,-v4,-v6} UseIP use_ip-v4; do
 jq --arg strategy "$strategy" '.dns.queryStrategy=$strategy' "$tmpdir/fake.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json" "$fake_mode"
 case $strategy in
 use_ip-v4|UseIP) expected='["198.18.0.0/15","2001:2::/48"]' ;;
 *4) expected='["198.18.0.0/15"]' ;;
 *6) expected='["2001:2::/48"]' ;;
 esac
 assert_eq "$expected" "$(jq -c .routing.rules[1].ip <<<"$out")" "global strategy $strategy"
done
jq '.fakeDns={ipPool:"10.23.0.0/18",poolSize:100}' "$tmpdir/fake.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" "$fake_mode"
jq -e '.routing.rules[1].ip == ["10.23.0.0/18"] and .fakeDns.poolSize == 100' <<<"$out" >/dev/null || fail 'provider single pool'
jq '.fakedns=[{ipPool:"10.0.0.0/8; flush ruleset",poolSize:20}]' "$tmpdir/fake.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: invalid FakeDNS pool'
gen "$FX/src/single.json" ".rules_file = \"$tmpdir/missing.txt\""
assert_eq 0 "$rc" "missing rules file: $errtxt"
prof_has 'fake-domains 0'
seq 1 10005 | sed 's/^/d/; s/$/.example.com core/' >"$tmpdir/many.txt"
gen "$tmpdir/fake.json" "$fake_mode | .rules_file = \"$tmpdir/many.txt\""
prof_has 'fake-domains 10001'
prof_has 'warn My rules has more than 10000 sites, the rest is ignored'
pass 'fake-IP'

jq '.xraywrt={"dns-forward-other-types":false,"block-https-svcb":true}' "$FX/src/full.json" >"$tmpdir/provider.json"
gen "$tmpdir/provider.json"
assert_eq '' "$(grep -E '^(warn|ignored) ' <<<"$prof" || :)" 'obsolete keys and minimal DNS fallback are silent'
jq -e '.outbounds[-1] == {tag:"xraywrt-dns",protocol:"dns"}' <<<"$out" >/dev/null || fail 'minimal DNS fallback'
for port in null 53 '"53"' '"1,50-60,80"' '"80,443"'; do
 jq --argjson port "$port" '.outbounds += [{tag:"first",protocol:"dns"},{tag:"second",protocol:"dns",settings:{rules:[{action:"resolve"}]}}] | .routing.rules=[{port:53,balancerTag:"auto"},{port:"1-65535",outboundTag:"proxy"},{port:$port,outboundTag:"second"}]' "$FX/src/full.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json"
 assert_eq second "$(jq -r .routing.rules[0].outboundTag <<<"$out")" "DNS port $port"
 jq -e '.outbounds[4].settings == {rules:[{action:"resolve"}]} and all(.outbounds[]; .tag != "xraywrt-dns")' <<<"$out" >/dev/null || fail 'provider DNS rules unchanged'
done
jq 'del(.routing.rules)' "$tmpdir/src.json" >"$tmpdir/no-rule.json"
gen "$tmpdir/no-rule.json"
assert_eq first "$(jq -r .routing.rules[0].outboundTag <<<"$out")" 'unreferenced DNS outbounds use first'
pass 'provider DNS selection'

# Settings and old cache readers use activation, never the count.
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh lists.sh dns.sh xray-config.sh
setup_runtime_paths "$tmpdir/runtime"
DNS_AUTO_RESOLVFILE="$tmpdir/resolv.auto"
printf 'nameserver 192.0.2.53\n' >"$DNS_AUTO_RESOLVFILE"
cp "$tmpdir/unrestricted.json" "$XRAY_CONFIG"
printf 'profile-schema 1\nmode core\nfake-domains 0\n' >"$PROFILE_FILE"
settings_load
assert_eq 1 "$(profile_get fake-enabled)" 'missing activation flag rebuilds cache'
assert_eq 'fake-ip:1' "$DNS_MODE:$DIRECT_LISTENER" 'zero-count active FakeDNS enables runtime policy'
jq 'del(.dns)' "$XRAY_CONFIG" >"$tmpdir/nodns.json" && cp "$tmpdir/nodns.json" "$XRAY_CONFIG"
rm -f "$PROFILE_FILE"
settings_load
assert_eq 'redir-host:0' "$DNS_MODE:$DIRECT_LISTENER" 'removing last FakeDNS disables runtime policy'
pass 'settings rebuild old cache and consume activation flag'
jq '.dns.servers=[{address:"127.1.2.3",port:7874},"::1","tcp://[::1]:53"]' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" '.wan_dns=["2001:db8::53","192.0.2.53","8.8.8.8"]'
assert_eq '[{"address":"192.0.2.53","port":53},"2001:db8::53","2001:db8::53"]' "$(jq -c .dns.servers <<<"$out")" 'family-aware replacement'
assert_eq '["192.0.2.53","2001:db8::53"]' "$(bootrule)" 'only bootstrap addresses'
gen "$tmpdir/src.json" '.wan_dns=["2001:db8::53"]'
assert_eq '2001:db8::53' "$(jq -r .dns.servers[0].address <<<"$out")" 'IPv6 fallback'
