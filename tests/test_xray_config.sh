#!/usr/bin/env bash
# xray-config.uc via `xraywrt-json gen`: source formats, profile selection,
# section ownership, provider keys, marks, inbounds, rules, server hosts,
# geodata and determinism (spec 5, 6, 10).

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"

# No provider blackhole: stale addresses still reach the bootstrap firewall.
src_json '{"outbounds":[{"tag":"wan","protocol":"freedom"}],"dns":{"servers":["fakedns","1.1.1.1"]}}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "DNS and freedom only: $errtxt"
jq -e 'all(.outbounds[]; .protocol != "blackhole") and
 .routing.rules[1] == {ip:["198.18.0.0/15","2001:2::/48"],outboundTag:"xraywrt-direct"} and
 any(.outbounds[]; .tag == "xraywrt-direct" and .settings.firewall == [
 {action:"block",reply:{type:"reject"}}])' <<<"$out" >/dev/null || fail 'stale fake IPs must reach bootstrap firewall'
pass 'stale fake IPs use bootstrap firewall'

# UX 4.1a: default to core unless the provider or user specifies a mode.
mode_case() {
 src_json "$1"
 gen "$tmpdir/src.json" "${4:-.mode_override = false | .mode = \"fake-ip\"}"
 assert_eq 0 "$rc" "mode generation: $errtxt"
 prof_has "mode $2"
 prof_has "mode-source $3"
 # The mode lines sit right after the provider keys and before sniff.
 assert_eq "mode $2
mode-source $3
sniff" "$(grep -A2 '^mode ' <<<"$prof" | cut -d' ' -f1-2 | sed 's/^sniff .*/sniff/')" 'mode placement in profile'
}
mode_case '{"outbounds":[{"protocol":"vless","tag":"proxy"}]}' core auto
mode_case '{"outbounds":[{"protocol":"freedom","tag":"direct"}],"dns":{"servers":[{"address":"fakedns","domains":["domain:a.test"]},"1.1.1.1"]}}' core auto
mode_case '{"outbounds":[{"protocol":"freedom","tag":"direct"}]}' core auto
for condition in '"network":"tcp,udp"' '"ip":["0.0.0.0/0","::/0"]' '"port":"0-65535"' '"port":"1-65535"' '"type":"field"'; do
 mode_case '{"outbounds":[{"protocol":"vless","tag":"proxy"},{"protocol":"freedom","tag":"direct"}],"xraywrt":{"proxy-ips":[]},"routing":{"rules":[{"domain":["a.test"],"outboundTag":"proxy"},{'"$condition"',"outboundTag":"direct"}]}}' core auto
done
for condition in '"inboundTag":["x"]' '"source":["10.0.0.0/8"]' '"user":["x"]' '"network":"tcp"' '"ip":["0.0.0.0/0"]' '"network":"tcp,udp","port":"0-65535"'; do
 mode_case '{"outbounds":[{"protocol":"vless","tag":"proxy"},{"protocol":"freedom","tag":"direct"}],"xraywrt":{"proxy-ips":[]},"routing":{"rules":[{'"$condition"',"outboundTag":"direct"}]}}' core auto
done
mode_case '{"outbounds":[{"protocol":"freedom","tag":"direct"}],"xraywrt":{"proxy-ips":[]},"routing":{"rules":[{"balancerTag":"pool"}]}}' core auto
mode_case '{"outbounds":[{"protocol":"freedom","streamSettings":{"sockopt":{"dialerProxy":"proxy"}}}],"xraywrt":{"proxy-ips":[]}}' core auto
mode_case '{"outbounds":[{"protocol":"freedom"}],"dns":{"servers":["fakedns","1.1.1.1"]},"xraywrt":{"mode":"fake-ip"}}' fake-ip provider
mode_case '{"outbounds":[{"protocol":"freedom"}],"xraywrt":{"mode":"fake-ip"}}' core user '.mode_override = true | .mode = "core"'
pass 'provider mode defaults'

# UX 4.2: own direct sites require provider HTTP/TLS/QUIC sniffing in core.
printf 'example.com direct\nexample.com direct # a repeat is written too\nvpn.test core\n' >"$tmpdir/rules.txt"
rules_filter() { printf '.rules_file = "%s"' "$tmpdir/rules.txt"; }
direct_rules() { jq -c '[.routing.rules[] | select(.ruleTag == "xraywrt-rule-1" and .outboundTag == "xwrt-direct")]' <<<"$out"; }
direct_dns='{"tag":"xwrt-dns-to-direct","address":"192.0.2.53"}'
for mode in core fake-ip; do
 jq --argjson d "$direct_dns" '.dns.servers=["fakedns",$d]' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json" '.mode_override = true | .mode = "'"$mode"'" | '"$(rules_filter)"
 assert_eq 0 "$rc" "direct sites generation: $errtxt"
 prof_has 'direct-domains 2'
 jq -e '.routing.rules[3] == {domain:["domain:example.com","domain:example.com"],outboundTag:"xwrt-direct",ruleTag:"xraywrt-rule-1"}'  <<<"$out" >/dev/null || fail 'direct site rule before provider rules'
 jq -e '.dns.servers[0] == {tag:"xwrt-dns-to-direct",address:"192.0.2.53",domains:["domain:example.com","domain:example.com"],skipFallback:true,finalQuery:true}' <<<"$out" >/dev/null || fail 'real DNS precedes fakedns'
 cp "$tmpdir/out.json" "$tmpdir/go-config.json"; XRAY_LOCATION_ASSET=/usr/local/share/xray-test xray-test run -test -c "$tmpdir/go-config.json" >"$tmpdir/direct-core.log" 2>&1 || fail "direct sites core test: $(cat "$tmpdir/direct-core.log")"
done
jq '.dns.servers = ["fakedns",{tag:"xwrt-dns-to-direct",address:"192.0.2.54",port:5353,domains:["domain:provider.test"],queryStrategy:"UseIPv4",skipFallback:false}]' "$FX/src/sniff-tproxy.json" >"$tmpdir/direct-dns.json"
gen "$tmpdir/direct-dns.json" '.mode_override = true | .mode = "fake-ip" | '"$(rules_filter)"
assert_eq 0 "$rc" "direct DNS object generation: $errtxt"
jq -e '.dns.servers[0] == {tag:"xwrt-dns-to-direct",address:"192.0.2.54",port:5353,domains:["domain:example.com","domain:example.com"],queryStrategy:"UseIPv4",skipFallback:true,finalQuery:true}' <<<"$out" >/dev/null || fail 'direct DNS keeps resolver policy and replaces its domains'
cp "$tmpdir/rules.txt" "$tmpdir/rules-before.txt"
for fixture in sniff-none sniff-disabled; do
 jq --argjson d "$direct_dns" '.dns.servers=[$d]' "$FX/src/$fixture.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json" '.mode_override = true | .mode = "core" | '"$(rules_filter)"
 prof_has 'warn direct domains ignored: the provider config has no sniffing'
 prof_has 'direct-domains 0'
 assert_eq '[]' "$(direct_rules)" 'no direct rule without sniffing'
 cmp -s "$tmpdir/rules.txt" "$tmpdir/rules-before.txt" || fail 'ignored list preserved'
done
# Fake-IP answers these names with real addresses: no recognition needed.
for fixture in sniff-none sniff-disabled; do
 jq --argjson d "$direct_dns" '.dns.servers=["fakedns",$d]' "$FX/src/$fixture.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json" '.mode_override = true | .mode = "fake-ip" | '"$(rules_filter)"
 assert_eq 0 "$rc" "fake-ip without sniffing: $errtxt"
 prof_lacks 'warn direct domains ignored: the provider config has no sniffing'
 prof_has 'direct-domains 2'
 jq -e '[.routing.rules[] | select(.ruleTag == "xraywrt-rule-1" and .outboundTag == "xwrt-direct")] | length == 1' <<<"$out" >/dev/null || fail 'fake-ip keeps the direct rule without sniffing'
 jq -e '.dns.servers[0].domains == ["domain:example.com","domain:example.com"]' <<<"$out" >/dev/null || fail 'fake-ip real DNS for direct sites without sniffing'
done
: >"$tmpdir/rules.txt"
gen "$FX/src/sniff-tproxy.json" "$(rules_filter)"
prof_lacks 'warn direct domains ignored: the provider config has no sniffing'
prof_has 'direct-domains 0'
assert_eq '[]' "$(direct_rules)" 'empty list has no rule'
awk 'BEGIN { for(i=0;i<10001;i++) print "host" i ".test direct" }' >"$tmpdir/rules.txt"
jq --argjson d "$direct_dns" '.dns.servers=[$d]' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" "$(rules_filter)"
prof_has 'direct-domains 10000'
prof_has 'warn My rules has more than 10000 sites, the rest is ignored'
pass 'own direct sites'

# A5.1 source formats (spec 5.1).
share='config: share links are not supported, use the Xray JSON subscription URL'
gen_fails "$FX/src/bad-share.txt" "$share"
gen_fails "$FX/src/bad-base64.txt" "$share"
gen_fails "$FX/src/bad-yaml.txt" 'config: Clash/Mihomo YAML is not supported'
gen_fails "$FX/src/bad-notjson.txt" 'config: not JSON'
# A web page is recognised by its content; JSON that is broken or mentions HTML is not one.
for body in '<!DOCTYPE html><html></html>' $'\xef\xbb\xbf\r\n <!-- login -->\n<HTML lang="en">\nhttps://example.com/\n' '<head><title>x</title>' $'<?xml version="1.0"?>\n<!doctype html>'; do
	printf '%s' "$body" >"$tmpdir/src.json"
	gen_fails "$tmpdir/src.json" 'config: a web page, not JSON'
	[[ "$errtxt" == *'[E:config_web_page]' ]] || fail "web page code: $errtxt"
done
for body in '{"outbounds":[' '{"a":"<html>"' 'see <html>' '<config><a/></config>' '<'; do
	printf '%s' "$body" >"$tmpdir/src.json"
	gen_fails "$tmpdir/src.json" 'config: not JSON'
	[[ "$errtxt" == *'[E:config_json]' ]] || fail "JSON code: $errtxt"
done
gen_fails "$FX/src/bad-nooutbounds.txt" 'config: no outbounds'
gen_fails "$FX/src/bad-emptyoutbounds.txt" 'config: no outbounds'
src_json '"text"'
gen_fails "$tmpdir/src.json" 'config: no outbounds'
src_json '[]'
gen_fails "$tmpdir/src.json" 'config: no outbounds'
: >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: not JSON'
head -c 8388609 /dev/zero | tr '\0' ' ' >"$tmpdir/big.json"
gen_fails "$tmpdir/big.json" 'config: larger than 8 MiB'
printf '\357\273\277' | cat - "$FX/src/single.json" >"$tmpdir/bom.json"
gen "$tmpdir/bom.json"
assert_eq 0 "$rc" "BOM JSON: $errtxt"
gen "$FX/src/single.json"
assert_eq 0 "$rc" "single.json: $errtxt"
jq -e '.outbounds[0].tag == "proxy"' <<<"$out" >/dev/null || fail "runtime config: $out"
pass 'source formats'

# A5.2 profile selection (spec 5.1, 5.3).
arr="$FX/src/remnawave-array.json"
gen "$arr"
assert_eq 0 "$rc" "array: $errtxt"
jq -e '.outbounds[0].settings.vnext[0].address == "nl1.example.com"' <<<"$out" >/dev/null || fail 'empty profile: first element'
prof_has 'profile NL Amsterdam'
gen "$arr" '.profile = "DE Frankfurt"'
jq -e '.outbounds[0].settings.vnext[0].address == "de1.example.com"' <<<"$out" >/dev/null || fail 'profile by remarks'
prof_has 'profile DE Frankfurt'
prof_lacks 'profile NL Amsterdam'
gen "$arr" '.profile = "XX"'
assert_eq 0 "$rc" 'unknown profile still generates'
jq -e '.outbounds[0].settings.vnext[0].address == "nl1.example.com"' <<<"$out" >/dev/null || fail 'unknown profile: first element'
prof_has 'warn profile "XX" not found, using "NL Amsterdam"'
prof_has 'profile NL Amsterdam'
gen "$FX/src/single.json" '.profile = "Other"'
prof_has 'profile Node'
! grep -q '^warn profile' <<<"$prof" || fail 'object source: no profile warning'
src_json '[{"remarks": "a", "outbounds": [{"protocol": "freedom"}]}, {"remarks": "b"}]'
gen_fails "$tmpdir/src.json" 'config: no outbounds' '.profile = "b"'
src_json '[{"outbounds": [{"protocol": "freedom"}]}]'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "no remarks: $errtxt"
! grep -q '^profile ' <<<"$prof" || fail 'no remarks: no profile line'
# Equal names: the first keeps its name, a repeat gets a number no other profile uses.
names() { xraywrt-json profiles "$tmpdir/src.json" | jq -c .; }
picks() { # <stored name> <outbound tag> <shown name>
 gen "$tmpdir/src.json" ".profile = $(jq -n --arg n "$1" '$n')"
 assert_eq "$2" "$(jq -r '.outbounds[0].tag' <<<"$out")" "stored name '$1' selects $2"
 prof_has "profile $3"
}
jq -n '["Германия 🇩🇪","Германия 🇩🇪","Германия 🇩🇪 (2)","Польша","Германия 🇩🇪"] | to_entries | map({remarks:.value,outbounds:[{tag:"s\(.key)",protocol:"freedom"}]})' >"$tmpdir/src.json"
assert_eq '["Германия 🇩🇪","Германия 🇩🇪 (3)","Германия 🇩🇪 (2)","Польша","Германия 🇩🇪 (4)"]' "$(names)" 'repeated names are numbered'
picks 'Германия 🇩🇪' s0 'Германия 🇩🇪'
picks 'Германия 🇩🇪 (3)' s1 'Германия 🇩🇪 (3)'
picks 'Германия 🇩🇪 (2)' s2 'Германия 🇩🇪 (2)'
picks 'Германия 🇩🇪 (4)' s4 'Германия 🇩🇪 (4)'
jq '.[1].xraywrt = {"hide-config":true}' "$tmpdir/src.json" >"$tmpdir/hidden.json"
assert_eq true "$(xraywrt-json config-hidden "$tmpdir/hidden.json" 'Германия 🇩🇪 (3)')" 'the hidden check reads the numbered server'
assert_eq false "$(xraywrt-json config-hidden "$tmpdir/hidden.json" 'Германия 🇩🇪')" 'the hidden check reads the first server'
# Entries equal in every field are still two servers with two names.
jq -n '[range(3) | {remarks:"X",outbounds:[{tag:"same",protocol:"freedom"}]}]' >"$tmpdir/src.json"
assert_eq '["X","X (2)","X (3)"]' "$(names)" 'identical entries are numbered'
picks X same X
picks 'X (2)' same 'X (2)'
picks 'X (3)' same 'X (3)'
# Names with control bytes are not offered, but a choice stored earlier still works.
jq -n '["A\nxraywrt.settings.update_channel=beta","B\u0000","C\tx","D"] | to_entries | map({remarks:.value,outbounds:[{tag:"s\(.key)",protocol:"freedom"}]})' >"$tmpdir/src.json"
assert_eq '["D"]' "$(names)" 'names with control bytes are not offered'
picks $'C\tx' s2 'C x'
pass 'equal and unsafe profile names'

# The sniff record goes into one argument of status-json: no repeats, a limited length.
jq '.inbounds[0].sniffing = {enabled:true,destOverride:([range(40000) | "tls"] + ["https","http"])}' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 'sniff tls,http' "$(grep '^sniff ' <<<"$prof" | cut -c1-200)" 'sniff record has each protocol once'
jq '.inbounds[0].sniffing = {enabled:true,destOverride:[range(40000) | "p\(.)"]}' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
[ "$(grep '^sniff ' <<<"$prof" | wc -c)" -lt 500 ] || fail 'sniff record is limited'
pass 'sniff record is limited'
# Provider-pinned profile: xraywrt.router-profile names the remarks to use. The
# provider repeats the key in every element, so the first non-empty string counts.
pin='"xraywrt":{"router-profile":"b"}'
src_json '[{"remarks":"a",'"$pin"',"outbounds":[{"protocol":"freedom","tag":"a"}]},{"remarks":"b",'"$pin"',"outbounds":[{"protocol":"freedom","tag":"b"}]},{"remarks":"c",'"$pin"',"outbounds":[{"protocol":"freedom","tag":"c"}]}]'
gen "$tmpdir/src.json" '.profile = "a"'
assert_eq 0 "$rc" "pinned profile: $errtxt"
jq -e '.outbounds[0].tag == "b"' <<<"$out" >/dev/null || fail 'the named profile beats the saved profile'
prof_has 'profile b'
prof_has 'profile-pinned 1'
! grep -q '^warn.*profile' <<<"$prof" || fail "pinned profile: no profile warning: $prof"
gen "$tmpdir/src.json" '.profile = "XX"'
! grep -q '^warn.*profile' <<<"$prof" || fail 'pinned profile: unknown saved profile is not a warning'
! grep -q '^ignored router-profile' <<<"$prof" || fail 'router-profile is accepted silently'
src_json '[{"remarks":"a","outbounds":[{"protocol":"freedom","tag":"a"}]},{"remarks":"b","xraywrt":{"router_profile":"b"},"outbounds":[{"protocol":"freedom","tag":"b"}]}]'
gen "$tmpdir/src.json" '.profile = "a"'
prof_has 'profile-pinned 1'
for value in '"nope"' 'true' '""' '7' 'null'; do
 src_json '[{"remarks":"a","xraywrt":{"router-profile":'"$value"'},"outbounds":[{"protocol":"freedom","tag":"a"}]},{"remarks":"b","outbounds":[{"protocol":"freedom","tag":"b"}]}]'
 gen "$tmpdir/src.json" '.profile = "b"'
 jq -e '.outbounds[0].tag == "b"' <<<"$out" >/dev/null || fail "router-profile $value does not pin"
 prof_lacks 'profile-pinned 1'
 ! grep -q '^ignored router-profile' <<<"$prof" || fail "router-profile $value is accepted silently"
done
src_json '[{"remarks":"a","xraywrt":{"router-profile":"nope"},"outbounds":[{"protocol":"freedom","tag":"a"}]}]'
gen "$tmpdir/src.json"
prof_has 'warn router-profile "nope" not found'
src_json '{"remarks":"a","xraywrt":{"router-profile":"x"},"outbounds":[{"protocol":"freedom","tag":"a"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "object source: $errtxt"
prof_lacks 'profile-pinned 1'
! grep -q '^warn.*profile\|^ignored' <<<"$prof" || fail "object source ignores router-profile silently: $prof"
pass 'profile selection'

# A5.3 section ownership (spec 6.2).
gen "$FX/src/full.json"
assert_eq 0 "$rc" "full.json: $errtxt"
for k in geodata observatory burstObservatory policy transport vendorExtension routing.balancers routing.domainStrategy; do
	assert_eq "$(jq -S ".$k" "$FX/src/full.json")" "$(jq -S ".$k" <<<"$out")" "provider section $k kept"
done
jq -e '(has("remarks") or has("xraywrt")) | not' <<<"$out" >/dev/null ||
	fail "router-removed sections: $out"
jq -e '.log == {loglevel: "debug", access: "/tmp/access.log"}' <<<"$out" >/dev/null || fail "log: $(jq -c .log <<<"$out")"
gen "$FX/src/full.json" '.log_level = "error" | .log_level_override = true'
jq -e '.log.loglevel == "error"' <<<"$out" >/dev/null || fail 'log level from params'
assert_eq "$(jq -c .inbounds "$FX/src/full.json")" "$(jq -c '.inbounds[:2]' <<<"$out")" 'provider inbounds kept as is, router inbounds follow'
! grep -q 'inbound' <<<"$prof" || fail "provider inbounds: no warning: $prof"
src_json '{"outbounds":[{"protocol":"freedom"}],"inbounds":[{"tag":"xraywrt-lan","port":1080,"protocol":"socks"}]}'
gen_fails "$tmpdir/src.json" 'config: tag "xraywrt-lan" uses reserved prefix xraywrt-'
for p in 7894 '"1000-7894"' '"80,7894"'; do
	src_json "{\"outbounds\":[{\"protocol\":\"freedom\"}],\"inbounds\":[{\"port\":$p,\"protocol\":\"socks\"}]}"
	gen_fails "$tmpdir/src.json" "config: inbound #1 port $(tr -d '"' <<<"$p") collides with a router port"
done
src_json '{"outbounds":[{"protocol":"freedom","tag":"wan"}],"inbounds":[{"port":7895,"protocol":"socks"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" '7895 is available without FakeDNS'
jq '.dns.servers=["fakedns","1.1.1.1"]' "$tmpdir/src.json" >"$tmpdir/fake.json"
gen_fails "$tmpdir/fake.json" 'config: inbound #1 port 7895 collides with a router port' ".rules_file = \"$FX/lst/golden_rules.txt\""
src_json '{"outbounds":[{"protocol":"freedom"}],"inbounds":[{"port":"7000-7873","protocol":"socks"},{"listen":"/run/x.sock","protocol":"socks"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "inbound ports next to router ports: $errtxt"
src_json '{"outbounds":[{"protocol":"freedom"}],"inbounds":"x"}'
gen_fails "$tmpdir/src.json" 'config: inbounds is not an array'
gen "$FX/src/full.json" '.log_level = "error" | .log_level_override = true'
jq -e '.fakeDns == [{ipPool: "100.64.0.0/10", poolSize: 1000}] and .fakedns == null' <<<"$out" >/dev/null || fail 'provider fakedns kept in the core spelling'
gen "$FX/src/single.json"
! grep -q '^warn' <<<"$prof" || fail "single.json: no warnings: $prof"
pass 'section ownership'

# UX 4.1b: client tun listeners are replaced by the router's TPROXY listeners.
src_json '{"outbounds":[{"protocol":"freedom"}],"inbounds":[{"tag":"tun-in","protocol":"tun","port":7894},{"tag":"socks-in","protocol":"socks","port":1080},{"protocol":"tun"},{"protocol":"TUN"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "tun removal: $errtxt"
jq -e '[.inbounds[] | select(.protocol == "tun" or .tag == "tun-in")] == []' <<<"$out" >/dev/null || fail 'tun listeners removed'
assert_eq "$(jq -S '.inbounds[1]' "$tmpdir/src.json")" "$(jq -S '.inbounds[0]' <<<"$out")" 'socks listener kept unchanged'
prof_has 'warn inbound tun-in (tun) removed: the router uses TPROXY'
prof_has 'warn inbound #3 (tun) removed: the router uses TPROXY'
prof_has 'warn inbound #4 (tun) removed: the router uses TPROXY'
pass 'provider tun inbounds removed'

# A subscription must not open ports on the network or make the core write files
# as root; a hand-written config keeps what it says.
src_json '{"outbounds":[{"protocol":"freedom","streamSettings":{"security":"tls","tlsSettings":{"masterKeyLog":"/etc/config/network","serverName":"a.test"}}}],"inbounds":[{"tag":"open","protocol":"http","port":10809},{"tag":"lan","protocol":"socks","listen":"0.0.0.0","port":1080},{"tag":"v6","protocol":"socks","listen":"::","port":1081},{"tag":"lo","protocol":"socks","listen":"127.0.0.1","port":1082},{"tag":"lo6","protocol":"socks","listen":"::1","port":1083},{"tag":"sock","protocol":"socks","listen":"/run/x.sock"},{"tag":"abs","protocol":"socks","listen":"@x"},{"tag":"log","protocol":"socks","listen":"127.0.0.1","port":1084,"streamSettings":{"security":"tls","tlsSettings":{"masterKeyLog":"/tmp/k"}}}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "hand-written inbounds: $errtxt"
assert_eq "$(jq -S '.inbounds' "$tmpdir/src.json")" "$(jq -S '.inbounds[0:8]' <<<"$out")" 'hand-written inbounds unchanged'
assert_eq '"/etc/config/network"' "$(jq -c '.outbounds[0].streamSettings.tlsSettings.masterKeyLog' <<<"$out")" 'hand-written masterKeyLog kept'
gen "$tmpdir/src.json" '.from_subscription = true'
assert_eq 0 "$rc" "subscription inbounds: $errtxt"
assert_eq '["lo:127.0.0.1","lo6:::1","log:127.0.0.1"]' "$(jq -c '[.inbounds[0:3][] | .tag + ":" + .listen]' <<<"$out")" 'subscription inbounds listen on loopback only; unix sockets removed'
assert_eq 'null' "$(jq -c '[.. | .masterKeyLog? // empty] | first' <<<"$out")" 'masterKeyLog removed everywhere'
assert_eq 'a.test' "$(jq -r '.outbounds[0].streamSettings.tlsSettings.serverName' <<<"$out")" 'tls settings otherwise kept'
prof_has 'warn inbound open removed: a subscription must not open ports on the network'
prof_has 'warn inbound sock removed: a subscription must not listen on a file'
prof_has 'warn inbound abs removed: a subscription must not listen on a file'
prof_has 'warn masterKeyLog removed: a subscription must not make Xray write files'
prof_lacks 'warn inbound lo removed: a subscription must not open ports on the network'
prof_lacks 'warn inbound lo6 removed: a subscription must not open ports on the network'
pass 'subscription inbounds and file keys are limited'

for addr in '0.0.0.0:9090' '/tmp/metrics' '127.0.0.1:9090' '[::1]:9090'; do
 jq --arg addr "$addr" '.metrics.listen=$addr | .log.error="/tmp/error" | .log.dnsLog=true' "$FX/src/full.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json" '.from_subscription=true'
 jq -e '.stats == {} and .log == {dnsLog:true,loglevel:"debug"}' <<<"$out" >/dev/null || fail 'keep stats and log options, not file paths'
 case $addr in
  127*|'[::1]'*) assert_eq "$addr" "$(jq -r .metrics.listen <<<"$out")" 'loopback metrics kept' ;;
  *) assert_eq null "$(jq -r .metrics <<<"$out")" 'unsafe metrics removed' ;;
 esac
done

# C-01: a subscription log keeps only keys that cannot write files.
src_json '{"outbounds":[{"protocol":"freedom"}],"log":{"loglevel":"info","access":"none","error":"/etc/passwd","dnsLog":true,"maskAddress":"half","outputs":[{"type":"file","path":"/etc/config/network"}],"other":1}}'
gen "$tmpdir/src.json" '.from_subscription=true'
jq -e '.log == {loglevel: "info", access: "none", dnsLog: true, maskAddress: "half"}' <<<"$out" >/dev/null || fail "subscription log: $out"
prof_has 'warn log outputs removed: a subscription must not choose where Xray writes logs'
gen "$tmpdir/src.json"
jq -e '.log.outputs[0].path == "/etc/config/network" and .log.error == "/etc/passwd"' <<<"$out" >/dev/null || fail "hand-written log: $out"
prof_lacks 'warn log outputs removed: a subscription must not choose where Xray writes logs'
pass 'subscription log cannot write files'

# C-03: a VLESS reverse bridge would carry the provider's connections into the router.
src_json '{"outbounds":[{"tag":"v","protocol":"vless","settings":{"address":"a.test","port":443,"id":"5b1b4b1e-0000-0000-0000-000000000001","encryption":"none","Reverse":{"tag":"r"}}},{"protocol":"vless","settings":{"address":"a.test","port":443,"id":"5b1b4b1e-0000-0000-0000-000000000001","encryption":"none"}}]}'
gen "$tmpdir/src.json" '.from_subscription=true'
assert_eq 0 "$rc" "reverse: $errtxt"
jq -e '[.outbounds[0:2][].settings | keys] == [["address","encryption","id","port"],["address","encryption","id","port"]]' <<<"$out" >/dev/null || fail "subscription reverse: $out"
prof_has 'warn outbound v reverse removed: a subscription must not open a path into the router'
prof_lacks 'warn outbound #2 reverse removed: a subscription must not open a path into the router'
gen "$tmpdir/src.json"
jq -e '.outbounds[0].settings.reverse == {tag: "r"}' <<<"$out" >/dev/null || fail "hand-written reverse: $out"
pass 'subscription VLESS reverse removed'

# C-02: the core reads a key in any case unless the exact key is set, so the generator does too.
src_json '{"Outbounds":[{"Protocol":"freedom","Tag":"out","streamSettings":{"TlsSettings":{"MasterKeyLog":"/tmp/k"}}}],"Log":{"Access":"/tmp/a","LogLevel":"debug"},"log":null,"METRICS":{"Listen":"0.0.0.0:9090"},"inbounds":[{"Protocol":"tun","tag":"t"}],"DNS":{"Servers":["1.1.1.1"]},"Routing":{"Rules":[{"Domain":["a.test"],"OutboundTag":"out"}]},"rOUTING":{"domainStrategy":"IPOnDemand"}}'
gen "$tmpdir/src.json" '.from_subscription=true'
assert_eq 0 "$rc" "case variants: $errtxt"
jq -e '.log == {loglevel: "debug"} and .metrics == null and ([.. | objects | keys[] | ascii_downcase | select(. == "masterkeylog")] == [])
 and all(.inbounds[]; .tag != "t") and .dns.servers == ["1.1.1.1"] and .routing.domainStrategy == null
 and (keys - ["api", "dns", "inbounds", "log", "outbounds", "routing"] == [])
 and any(.routing.rules[]; . == {domain: ["a.test"], outboundTag: "out"}) and .outbounds[0].streamSettings.sockopt.mark == 268435456' <<<"$out" >/dev/null ||
	fail "case variants: $out"
prof_has 'set core_log_level debug'
prof_has 'warn metrics removed: a subscription must listen on loopback'
prof_has 'warn masterKeyLog removed: a subscription must not make Xray write files'
prof_has 'warn inbound t (tun) removed: the router uses TPROXY'
prof_lacks 'dns-passthrough'
src_json '[{"remarks":"a","outbounds":[{"tag":"a","protocol":"freedom"}]},{"remarks":"b","Outbounds":[{"Tag":"b","Protocol":"freedom"}]}]'
gen "$tmpdir/src.json" '.profile="b"'
assert_eq 0 "$rc" "case variants in the second profile: $errtxt"
assert_eq b "$(jq -r '.outbounds[0].tag' <<<"$out")" 'case variants in the second profile'
# Data maps are not walked in any case of their name: their keys stay as written.
src_json '{"outbounds":[{"tag":"p","protocol":"freedom","streamSettings":{"network":"ws","wsSettings":{"Headers":{"Tag":"x"}}}}]}'
gen "$tmpdir/src.json"
assert_eq '{"Tag":"x"}' "$(jq -c '.outbounds[0].streamSettings.wsSettings.Headers' <<<"$out")" 'keys inside a data map spelled Headers stay'
src_json '{"outbounds":[{"protocol":"freedom","Tag":"xraywrt-direct"}]}'
gen_fails "$tmpdir/src.json" 'config: tag "xraywrt-direct" uses reserved prefix xraywrt-'
pass 'case variants of keys are read like the core reads them'

# UX 4.1: provider sniffing is copied whole; only fake-IP augments runtime.
sniff_warn='warn the provider config has no sniffing: domain rules see only IP addresses'
for fixture in sniff-tproxy sniff-disabled; do
	gen "$FX/src/$fixture.json"
	assert_eq 0 "$rc" "$fixture: $errtxt"
	assert_eq "$(jq -S '.inbounds[0].sniffing' "$FX/src/$fixture.json")" "$(jq -S '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing' <<<"$out")" "$fixture sniffing copied whole"
	assert_eq "$(jq -S '.inbounds[0]' "$FX/src/$fixture.json")" "$(jq -S '.inbounds[0]' <<<"$out")" 'provider inbound unchanged'
done
prof_has 'sniff 0'
prof_has "$sniff_warn"
gen "$FX/src/sniff-tproxy.json"
prof_has 'sniff tls'
prof_lacks "$sniff_warn"
printf 'example.com core\n' >"$tmpdir/sniff-fake.txt"
jq '.dns.servers=["fakedns","1.1.1.1"]' "$FX/src/sniff-tproxy.json" >"$tmpdir/sniff.json"
gen "$tmpdir/sniff.json" '.rules_file = "'"$tmpdir/sniff-fake.txt"'"'
prof_has 'sniff tls'
assert_eq "$(jq -S '.inbounds[0].sniffing | .destOverride = ["fakedns", "tls"]' "$FX/src/sniff-tproxy.json")" "$(jq -S '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing' <<<"$out")" 'fake-IP only prepends fakedns'
assert_eq "$(jq -S '.inbounds[0]' "$FX/src/sniff-tproxy.json")" "$(jq -S '.inbounds[0]' <<<"$out")" 'fake-IP does not mutate provider inbound'
# C-07: the core also reads destOverride as a comma-separated string.
jq '.dns.servers=["fakedns","1.1.1.1"] | .inbounds[0].sniffing.destOverride="http,TLS"' "$FX/src/sniff-tproxy.json" >"$tmpdir/sniff.json"
gen "$tmpdir/sniff.json" '.mode_override = true | .mode = "fake-ip"'
assert_eq 0 "$rc" "string destOverride: $errtxt"
prof_has 'sniff http,tls'
assert_eq '["fakedns","http","TLS"]' "$(jq -c '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing.destOverride' <<<"$out")" 'fake-IP prepends fakedns to a string destOverride'
assert_eq '"http,TLS"' "$(jq -c '.inbounds[0].sniffing.destOverride' <<<"$out")" 'provider inbound keeps its string'
# The core reads https and ssl as tls, fakedns+others as fakedns.
jq '.dns.servers=["fakedns","1.1.1.1"] | .inbounds[0].sniffing.destOverride=["fakedns+others","SSL","https"]' "$FX/src/sniff-tproxy.json" >"$tmpdir/sniff.json"
gen "$tmpdir/sniff.json" '.mode_override = true | .mode = "fake-ip"'
assert_eq 0 "$rc" "destOverride aliases: $errtxt"
prof_has 'sniff fakedns,tls'
assert_eq '["fakedns+others","SSL","https"]' "$(jq -c '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing.destOverride' <<<"$out")" 'fakedns+others already sniffs fake-IP; aliases stay as written'
for fake in false true; do
	filter='.'
	[ "$fake" = false ] || filter='.rules_file = "'"$tmpdir/sniff-fake.txt"'"'
	jq --arg fake "$fake" 'if $fake=="true" then .dns.servers=["fakedns","1.1.1.1"] else . end' "$FX/src/sniff-none.json" >"$tmpdir/src.json"
	gen "$tmpdir/src.json" "$filter"
	prof_has 'sniff 0'
	prof_has "$sniff_warn"
	if [ "$fake" = false ]; then
		jq -e '[.inbounds[] | select(.tag == "xraywrt-tproxy4" or .tag == "xraywrt-tproxy6") | has("sniffing") | not] | all' <<<"$out" >/dev/null || fail 'no provider sniffing: no runtime key'
		cp "$tmpdir/out.json" "$tmpdir/go-config.json"; XRAY_LOCATION_ASSET=/usr/local/share/xray-test xray-test run -test -c "$tmpdir/go-config.json" >"$tmpdir/sniff-core.log" 2>&1 ||
			fail "no sniffing/no fake-IP core test: $(cat "$tmpdir/sniff-core.log")"
	else
		jq -e '[.inbounds[] | select(.tag == "xraywrt-tproxy4" or .tag == "xraywrt-tproxy6") | .sniffing == {enabled:true,destOverride:["fakedns"],routeOnly:true}] | all' <<<"$out" >/dev/null || fail 'fake-IP synthesizes only fakedns sniffing'
	fi
done
jq '.inbounds = [.inbounds[1]]' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
prof_has 'sniff http'
assert_eq "$(jq -S '.inbounds[0].sniffing' "$tmpdir/src.json")" "$(jq -S '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing' <<<"$out")" 'socks sniffing fallback'
jq '.inbounds |= reverse | .inbounds[1].protocol = "Dokodemo-Door" | .inbounds[1].streamSettings.sockopt.tproxy = "redirect"' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
prof_has 'sniff tls'
assert_eq "$(jq -S '.inbounds[1].sniffing' "$tmpdir/src.json")" "$(jq -S '.inbounds[] | select(.tag == "xraywrt-tproxy6").sniffing' <<<"$out")" 'redirect beats earlier socks'
jq '.dns.servers=["fakedns","1.1.1.1"] | .inbounds[0].sniffing.destOverride = ["tls", "fakedns"]' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" '.rules_file = "'"$tmpdir/sniff-fake.txt"'"'
assert_eq '["tls","fakedns"]' "$(jq -c '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing.destOverride' <<<"$out")" 'existing fakedns is not duplicated or reordered'
jq '.dns.servers=["fakedns","1.1.1.1"]' "$FX/src/sniff-disabled.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" '.rules_file = "'"$tmpdir/sniff-fake.txt"'"'
prof_has 'sniff 0'
assert_eq '{"enabled":true,"destOverride":["fakedns"],"routeOnly":true}' "$(jq -c '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing' <<<"$out")" 'fake-IP replaces disabled sniffing'
# An enabled block anywhere beats a disabled transparent listener.
jq '.inbounds[0].sniffing.enabled = false' "$FX/src/sniff-tproxy.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
prof_has 'sniff http'
assert_eq "$(jq -S '.inbounds[1].sniffing' "$tmpdir/src.json")" "$(jq -S '.inbounds[] | select(.tag == "xraywrt-tproxy4").sniffing' <<<"$out")" 'enabled sniffing beats disabled transparent'
pass 'provider sniffing'

# A5.4 provider key xraywrt (spec 5.2): same keys as x-mihowrt plus mode.
xr() {
	jq --argjson x "$1" '. + {xraywrt: $x,dns:{servers:["fakedns","1.1.1.1"]}}' "$FX/src/single.json" >"$tmpdir/src.json"
	gen "$tmpdir/src.json" "${2:-.}"
	assert_eq 0 "$rc" "xraywrt $1: $errtxt"
	jq -e 'has("xraywrt") | not' <<<"$out" >/dev/null || fail 'xraywrt key reaches the core'
	actual="$(grep -Ev '^(dns-passthrough|profile-schema |fake-ip6? |fake-enabled |profile |server-host |fake-domains |provider-fake-domains |set core_log_level |geodata|uses-wan-dns|sniff |mode |mode-source |direct-domains |rules-target |rules-reserved |balancer-choice )' <<<"$prof" || :)"
}
xr '{"mode": "fake-ip", "disable-quic": true, "dns-hijack": false, "bypass-ntp": "yes", "bypass-subscription-dns": 0, "block-client-ipv6": "off", "lists-interval": 12}'
assert_eq 'set mode fake-ip
set disable_quic 1
set dns_hijack 0
set block_client_ipv6 0
set lists_interval 12' "$actual" 'provider settings'
xr '{"package_auto_update":true,"update_mirrors":["http://invalid","https://assets.example.org/releases/","https://two","https://three","https://four","https://five"]}'
assert_eq 'ignored package-auto-update
update-mirror https://assets.example.org/releases
update-mirror https://two
update-mirror https://three
update-mirror https://four
warn update-mirrors: invalid or excess entries ignored' "$actual" 'provider update mirrors'
# _ reads as - in block keys; the first spelling wins.
xr '{"update-mirrors": "https://one", "dns_hijack": false, "hide_config": true, "lists_interval": 6, "lists-interval": 12}' '.from_subscription=true'
assert_eq 'update-mirror https://one
set dns_hijack 0
set hide_config 1
set lists_interval 6' "$actual" 'provider keys in either spelling'
xr '{"min_version": "999999999.0.3"}' '.from_subscription=true'
assert_eq 'min-version 999999999.0.3' "$actual" 'provider minimum app version'
xr '{"min-version": "0.3.0"}'
assert_eq '' "$actual" 'minimum app version only from a subscription'
for bad in '"0.3"' '"v0.3.0"' '"0.3.0-r1"' '3' '"0.3.0\n"' '"1234567890.0.0"' '"0.0.99999999999999999999"'; do
	xr "{\"min-version\": $bad}" '.from_subscription=true'
	assert_eq 'ignored min-version' "$actual" "invalid minimum app version $bad"
done
xr '{"hide-config": true}' '.from_subscription=true'
assert_eq 'set hide_config 1' "$actual" 'provider hides configuration'
xr '{"hide-config": false}' '.from_subscription=true'
assert_eq 'set hide_config 0' "$actual" 'provider allows configuration'
xr '{"hide-config": "maybe"}' '.from_subscription=true'
assert_eq 'ignored hide-config' "$actual" 'invalid hide-config boolean'
# A hand-entered config cannot hide itself from its owner.
xr '{"hide-config": true}'
assert_eq 'has hide-config' "$actual" 'hide-config needs a subscription, without a warning'
# config-hidden reads keys in any case, like generation does.
src_json '[{"remarks":"a","Outbounds":[{"protocol":"freedom"}],"xraywrt":{"hide-config":false}}]'
assert_eq false "$(xraywrt-json config-hidden "$tmpdir/src.json" a)" 'config-hidden reads Outbounds'
xr '{"discord-voice": true}'
assert_eq 'set discord_voice 1' "$actual" 'provider Discord Voice boolean'
xr '{"discord-voice": "maybe"}'
assert_eq 'ignored discord-voice' "$actual" 'invalid Discord Voice boolean'
xr '{"mode": "proxy-first", "lists-interval": "024"}'
assert_eq 'set mode core
set lists_interval 24' "$actual" 'string interval'
xr '{"proxy-ips": ["https://a.example/ips.txt", " https://b.example/x # note ", "#c", 5], "direct-ips": []}'
assert_eq 'ignored proxy-ips
has direct-ips' "$actual" 'non-string list item ignores the key'
xr '{"proxy-ips": ["https://a.example/ips.txt", " https://b.example/x # note ", "#c", ""], "direct-ips": null}'
assert_eq 'has proxy-ips
proxy-ip https://a.example/ips.txt
proxy-ip https://b.example/x
has direct-ips' "$actual" 'provider lists'
xr '{"mode": "unknown", "disable-quic": "maybe", "lists-interval": 8761, "lists-interval2": 1, "proxy-ips": "https://x", "direct-ips": {}, "dns-hijack": null}'
assert_eq 'ignored mode
ignored disable-quic
ignored lists-interval
ignored lists-interval2
ignored proxy-ips
ignored direct-ips
ignored dns-hijack' "$actual" 'invalid values'
xr '"fake-ip"'
assert_eq 'ignored xraywrt' "$actual" 'non-object key'
xr '{"lists-interval": 1.5}'
assert_eq 'ignored lists-interval' "$actual" 'fractional interval'
# One decimal elsewhere must not turn integers into decimal wrappers.
xr '{"lists-interval": 12, "frac": 1.5}'
assert_eq 'set lists_interval 12
ignored frac' "$actual" 'integer next to a decimal'
gen "$FX/src/single.json" '.extra = 1.5'
assert_eq 268435456 "$(jq .outbounds[0].streamSettings.sockopt.mark <<<"$out")" 'integer params stay integers next to a decimal'
jq --argjson x '{"mode": "fake-ip"}' '.[1].xraywrt = $x | .[1].dns.servers += ["fakedns"]' "$FX/src/remnawave-array.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" '.profile = "DE Frankfurt"'
prof_has 'set mode fake-ip'
prof_has 'mode fake-ip'
gen "$tmpdir/src.json" '.profile = "DE Frankfurt" | .mode_override = true'
prof_has 'mode core'
gen "$tmpdir/src.json"
prof_lacks 'set mode fake-ip'
prof_has 'mode core'
pass 'provider key xraywrt'

# A5.5 marks and service outbounds (spec 6.2, 6.4).
jq '.outbounds += [
	{"tag": "chain", "protocol": "vless", "settings": {}, "streamSettings": {"network": "ws", "sockopt": {"mark": 255, "dialerProxy": "proxy"}}},
	{"protocol": "freedom", "streamSettings": {"sockopt": {"mark": 268435456, "tcpFastOpen": true}}},
	{"tag": "nostream", "protocol": "socks", "streamSettings": null}
]' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "marks: $errtxt"
assert_eq 'proxy xwrt-direct block chain - nostream' \
	"$(jq -r '[.outbounds[] | .tag // "-"] | join(" ")' <<<"$out")" 'outbound order'
jq -e '[.outbounds[] | select(.protocol != "blackhole") | .streamSettings.sockopt.mark == 268435456] | all' <<<"$out" >/dev/null ||
	fail "every outbound gets mark 268435456: $(jq -c '[.outbounds[].streamSettings]' <<<"$out")"
jq -e '.outbounds[0].streamSettings | .network == "tcp" and .security == "reality" and .realitySettings.shortId == "6ba85179e30d4fc2"' <<<"$out" >/dev/null ||
	fail 'existing streamSettings kept'
jq -e '.outbounds[3].streamSettings == {network: "ws", sockopt: {mark: 268435456, dialerProxy: "proxy"}}' <<<"$out" >/dev/null || fail 'chain sockopt kept'
jq -e '.outbounds[4].streamSettings.sockopt.tcpFastOpen == true' <<<"$out" >/dev/null || fail 'sockopt keys kept'
prof_has 'warn 1 outbounds had their own mark (first: "chain"), replaced with 268435456'
# A whole subscription with its own mark gives one line, not one per server.
jq '.outbounds = [range(1200) | {tag:"s\(.)",protocol:"freedom",streamSettings:{sockopt:{mark:255}}}]' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 1 "$(grep -c 'E:outbound_mark|' <<<"$prof")" 'one mark warning'
grep -qF '[E:outbound_mark|1200|s0|268435456]' <<<"$prof" || fail 'mark warning has the count and the first tag'
# Display text is cut at a character; the tag itself and the name the Home page compares are not.
jq '("🇩🇪" * 20000) as $tag | .remarks = ("Имя" * 100) | .outbounds[0].tag = $tag | .outbounds[0].streamSettings.sockopt.mark = 255 | .routing = {} | .xraywrt = {("я" * 3000): 1}' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "long tag: $errtxt"
assert_eq 160000 "$(jq -j '.outbounds[0].tag' <<<"$out" | wc -c | tr -d ' ')" 'identifiers are not cut'
[ "$(grep -E '^(warn|ignored) ' <<<"$prof" | LC_ALL=C awk '{ if (length($0) > n) n = length($0) } END { print n }')" -lt 1100 ] || fail 'warnings are short'
assert_eq 2 "$(grep -cE '^(warn|ignored) .*…' <<<"$prof")" 'cut text ends with an ellipsis'
iconv -f UTF-8 -t UTF-8 <<<"$prof" >/dev/null || fail 'the cut keeps UTF-8 characters whole'
prof_has "profile $(jq -r .remarks "$tmpdir/src.json")"
# Provider options remain on the provider outbound, not the fallback.
he='{"tryDelayMs":250,"prioritizeIPv6":true}'
jq --argjson he "$he" '.outbounds[1].streamSettings = {sockopt: {happyEyeballs: $he, domainStrategy: "UseIPv4"}}' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
jq -e --argjson he "$he" '.outbounds[1].streamSettings.sockopt == {happyEyeballs: $he, domainStrategy: "UseIPv4", mark: 268435456}' <<<"$out" >/dev/null || fail 'provider direct unchanged'
jq '.dns.servers=["localhost"] | .outbounds[1].settings={finalRules:[{action:"block",port:"25"}]}' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
jq -e '.outbounds[1].settings == {finalRules:[{action:"block",port:"25"}]} and any(.outbounds[]; .tag == "xraywrt-direct" and .settings == {firewall:[{action:"allow",network:"tcp,udp",ip:["192.0.2.53"],port:"53"},{action:"block",reply:{type:"reject"}}]})' <<<"$out" >/dev/null || fail 'only bootstrap receives the DNS firewall'
gen "$FX/src/single.json" '.mark = 7'
jq -e '.outbounds[0].streamSettings.sockopt.mark == 7 and .outbounds[-1].streamSettings.sockopt.mark == 7' <<<"$out" >/dev/null || fail 'mark from params'
reserved() { gen_fails "$tmpdir/src.json" "config: tag \"$1\" uses reserved prefix xraywrt-"; }
gen_fails "$FX/src/bad-reserved.txt" 'config: tag "xraywrt-x" uses reserved prefix xraywrt-'
jq '.routing.balancers = [{"tag": "xraywrt-auto", "selector": ["proxy"]}]' "$FX/src/single.json" >"$tmpdir/src.json"
reserved xraywrt-auto
jq '.routing.rules[0].ruleTag = "xraywrt-r"' "$FX/src/single.json" >"$tmpdir/src.json"
reserved xraywrt-r
jq '.reverse = {"portals": [{"tag": "xraywrt-p", "domain": "r.example.com"}]}' "$FX/src/single.json" >"$tmpdir/src.json"
reserved xraywrt-p
jq '.dns = {"servers": [{"address": "192.0.2.9", "tag": "xraywrt-x"}]}' "$FX/src/single.json" >"$tmpdir/src.json"
reserved xraywrt-x
jq '.outbounds = [{"protocol": "freedom"}, {"tag": 5, "protocol": "freedom"}]' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "non-string tag goes to run -test: $errtxt"
jq '.outbounds = ["x"]' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: outbound #1 is not an object'
pass 'marks and service outbounds'

# A5.6 router inbounds (spec 6.3), the same in both modes.
tp() {
	jq -nc --arg t "$1" --arg l "$2" --argjson p "$3" --argjson d "$4" '{tag: $t, protocol: "tunnel", listen: $l, port: $p,
		settings: {allowedNetwork: "tcp,udp", followRedirect: true}, streamSettings: {sockopt: {tproxy: "tproxy"}}} + if $d == null then {} else {sniffing: {enabled: true, destOverride: $d, routeOnly: true}} end'
}
dnsin='{"tag":"xraywrt-dns-in","protocol":"tunnel","listen":"127.0.0.1","port":7874,"settings":{"allowedNetwork":"tcp,udp"}}'
gen "$FX/src/single.json"
expected="$(jq -sc . <<<"$(tp xraywrt-tproxy4 127.0.0.1 7894 'null')$(tp xraywrt-tproxy6 ::1 7894 'null')")"
assert_eq "$expected" "$(jq -c .inbounds <<<"$out")" "core inbounds without fakedns"
for mode in core fake-ip; do
	jq '.dns = {"servers": [{"address": "fakedns", "domains": ["geosite:youtube"]}, "https://dns.example.net/dns-query"]}' "$FX/src/single.json" >"$tmpdir/src.json"
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\""
	fk='["fakedns"]'
	expected="$(jq -sc . <<<"$(tp xraywrt-tproxy4 127.0.0.1 7894 "$fk")$(tp xraywrt-tproxy6 ::1 7894 "$fk")$(tp xraywrt-fakeip-direct 127.0.0.1 7895 '["fakedns"]')$(tp xraywrt-fakeip-direct6 ::1 7895 '["fakedns"]')$dnsin")"
	assert_eq "$expected" "$(jq -c .inbounds <<<"$out")" "$mode inbounds with fakedns"
done
gen "$FX/src/single.json" '.ipv6 = false'
assert_eq 'xraywrt-tproxy4' "$(jq -r '[.inbounds[].tag] | join(" ")' <<<"$out")" 'no ::1 listener without IPv6'
src_json '{"outbounds": [{"protocol": "freedom","tag":"wan"}], "dns": {"servers": ["fakedns","1.1.1.1"]}}'
gen "$tmpdir/src.json"
jq -e '[.inbounds[].tag] | index("xraywrt-fakeip-direct") != null' <<<"$out" >/dev/null || fail 'string fakedns server'
gen "$FX/src/single.json" '.ports = {tproxy: 17894, direct: 17895, dns: 17874} | .api_listen = "/tmp/xraywrt-test.sock,0600"'
assert_eq '17894 17894' "$(jq -r '[.inbounds[].port] | join(" ")' <<<"$out")" 'ports from params'
assert_eq '/tmp/xraywrt-test.sock,0600' "$(jq -r .api.listen <<<"$out")" 'API socket from params'
pass 'router inbounds'

# A5.7 service routing rules before the provider's (spec 6.5).
dnsrule='{"inboundTag":["xraywrt-dns-in"],"outboundTag":"xraywrt-dns"}'
gen "$FX/src/single.json"
assert_eq "[{\"ip\":[\"geoip:private\"],\"outboundTag\":\"xwrt-direct\"}]" "$(jq -c .routing.rules <<<"$out")" 'rules without fakedns'
jq -e '.routing.domainStrategy == "AsIs"' <<<"$out" >/dev/null || fail 'routing keys kept'
jq '.dns = {"servers": ["fakedns","1.1.1.1"]} | del(.routing)' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" '.fakeip_range = "198.18.0.0/16"'
assert_eq "[$dnsrule,{\"ip\":[\"198.18.0.0/16\",\"2001:2::/48\"],\"outboundTag\":\"xraywrt-direct\"},{\"inboundTag\":[\"xraywrt-fakeip-direct\",\"xraywrt-fakeip-direct6\"],\"outboundTag\":\"xwrt-direct\"}]" \
	"$(jq -c .routing.rules <<<"$out")" 'rules with fakedns, no provider routing'
jq '.routing = {"rules": "x"}' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: routing.rules is not an array'
jq '.routing = "x"' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: routing is not an object'
pass 'service routing rules'

# A5.8 proxy server hosts for the dnsmasq bypass and bootstrap (spec 7.4).
gen "$FX/servers-hosts.json"
assert_eq 0 "$rc" "servers.json: $errtxt"
assert_eq 'server-host vless.example.com
server-host flat.example.com
server-host vmess.example.com
server-host trojan.example.com
server-host ss.example.com
server-host socks.example.com
server-host http.example.com
server-host hy.example.com
server-host masque.example.com
server-host wg.example.com' "$(grep '^server-host' <<<"$prof")" 'server hosts'
pass 'server hosts'

# A5.12 geodata (spec 10).
geo='{"cron":"0 4 * * *","outbound":"proxy-1","assets":[{"url":"https://geo.example.com/geosite.dat","file":"geosite.dat"},{"url":"https://geo.example.com/a/geoip.dat","file":"geoip.dat"}]}'
jq --argjson g "$geo" '.geodata = $g | .routing.rules += [{"domain": ["geosite:cn", "ext:extra.dat:ads"], "outboundTag": "xwrt-direct"}, {"source": ["geoip:ru"], "outboundTag": "xwrt-direct"}]
	| .dns = {"servers": [{"tag": "xwrt-dns-to-proxy", "address": "192.0.2.20", "domains": ["geosite:google"], "expectedIPs": ["geoip:us"]}]}' "$FX/src/single.json" >"$tmpdir/src.json"
printf 'ext:own.dat:x proxy\n' >"$tmpdir/fd.txt"
gen "$tmpdir/src.json" '.rules_file = "'"$tmpdir/fd.txt"'"'
assert_eq 0 "$rc" "geodata: $errtxt"
assert_eq "$geo" "$(jq -c .geodata <<<"$out")" 'geodata section kept'
assert_eq 'geodata-cron 0 4 * * *
geodata geosite.dat https://geo.example.com/geosite.dat
geodata geoip.dat https://geo.example.com/a/geoip.dat
geodata-ref extra.dat
geodata-ref geoip.dat
geodata-ref geosite.dat
geodata-ref own.dat' "$(grep '^geodata' <<<"$prof")" 'geodata profile lines'
gen "$FX/src/single.json"
assert_eq 'geodata-ref geoip.dat' "$(grep '^geodata' <<<"$prof")" 'no assets, one ref'
# C-08: the core also resolves references outside routing and dns; other strings are no references.
src_json '{"outbounds":[{"tag":"direct","protocol":"freedom","settings":{"firewall":[{"action":"block","ip":["geoip:private"]}]}},
 {"tag":"d","protocol":"dns","settings":{"rules":[{"action":"reject","domain":"ext:ads.dat:x"}]}},
 {"tag":"lo","protocol":"loopback","settings":{"inboundTag":"in","sniffing":{"enabled":true,"ipsExcluded":["ext:lo.dat:y"]}}},
 {"tag":"p","protocol":"trojan","settings":{"address":"a.test","port":443,"password":"ext:not:ref"}}],
 "inbounds":[{"tag":"in","protocol":"socks","listen":"127.0.0.1","port":1080,"sniffing":{"enabled":true,"destOverride":["tls"],"domainsExcluded":["geosite:apple"]}}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "geodata outside routing: $errtxt"
assert_eq 'geodata-ref ads.dat
geodata-ref geoip.dat
geodata-ref geosite.dat
geodata-ref lo.dat' "$(grep '^geodata' <<<"$prof")" 'refs from sniffing, freedom firewall and dns outbound rules'
# The core compiles dns.hosts keys as domain rules too (hosts read in any case).
jq '.dns = {Hosts: {"geosite:category-ads-all": "127.0.0.1", "ext:hosts.dat:x": ["127.0.0.1"]}}' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "geodata in dns.hosts keys: $errtxt"
assert_eq 'geodata-ref geoip.dat
geodata-ref geosite.dat
geodata-ref hosts.dat' "$(grep '^geodata' <<<"$prof")" 'refs from dns.hosts keys'
bad() {
	jq --argjson a "$1" '.geodata = {"assets": [$a]}' "$FX/src/single.json" >"$tmpdir/src.json"
	gen_fails "$tmpdir/src.json" "$2"
}
bad '{"url":"https://x.example/a.dat","file":"../a.dat"}' 'config: geodata file "../a.dat" is invalid'
bad '{"url":"https://x.example/a.dat","file":"a.txt"}' 'config: geodata file "a.txt" is invalid'
bad '{"url":"https://x.example/a.dat"}' 'config: geodata file "" is invalid'
bad '{"url":"http://x.example/a.dat","file":"a.dat"}' 'config: geodata url "http://x.example/a.dat" is not https'
bad '{"url":"https://x.example/a b.dat","file":"a.dat"}' 'config: geodata url "https://x.example/a b.dat" is not https'
jq '.geodata = {"assets": "x"}' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: geodata.assets is not an array'
jq '.geodata = "x"' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: geodata is not an object'
jq '.routing = {"rules": [{"domain": ["ext:a/b.dat:x"], "outboundTag": "direct"}]}' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: geodata file "a/b.dat" is invalid'
pass 'geodata'

# A null entry in a provider array is the core's to reject, not a generator TypeError.
jq '.observatory = {} | .routing.balancers = [null]' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "null balancer: $errtxt"
jq '.geodata = {"assets": [null]}' "$FX/src/single.json" >"$tmpdir/src.json"
gen_fails "$tmpdir/src.json" 'config: geodata file "" is invalid' '.geodata_asset = ["own.dat=https://own.example/a.dat"]'
pass 'null provider array entries'

# B1: router API cannot be replaced by a provider listener or API service.
src_json '{"outbounds":[{"tag":"direct","protocol":"freedom"}],"inbounds":[{"tag":"other","port":10086,"protocol":"http"}],"api":{"tag":"evil","services":["LoggerService"]}}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "provider API ownership: $errtxt"
jq -e '.api == {tag:"xraywrt-api", listen:"/var/run/xraywrt/api.sock,0600", services:["HandlerService","RoutingService","StatsService"]}' <<<"$out" >/dev/null || fail 'router API listens itself'
assert_eq '[]' "$(jq -c '[.inbounds[] | select(.tag == "xraywrt-api")]' <<<"$out")" 'no API inbound: provider routing cannot reach it'
assert_eq '[]' "$(jq -c '[.routing.rules[] | select(.outboundTag == "xraywrt-api" or (.inboundTag // [] | index("xraywrt-api")))]' <<<"$out")" 'no API routing rule'
src_json '{"outbounds":[{"protocol":"freedom"}],"inbounds":[{"tag":"xraywrt-api","listen":"0.0.0.0","port":10086,"protocol":"socks"}]}'
gen_fails "$tmpdir/src.json" 'config: tag "xraywrt-api" uses reserved prefix xraywrt-'
src_json '{"outbounds":[{"protocol":"freedom"}],"inbounds":[{"tag":"other","port":10085,"protocol":"http"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "old API port is no longer reserved: $errtxt"
src_json '{"outbounds":[{"tag":"xraywrt-api","protocol":"freedom"}]}'
gen_fails "$tmpdir/src.json" 'config: tag "xraywrt-api" uses reserved prefix xraywrt-'
pass 'router API ownership'

for level in debug info warning error none invalid absent; do
 src_json "{\"outbounds\":[{\"protocol\":\"freedom\"}],\"log\":{\"loglevel\":\"$level\"}}"
 [ "$level" != absent ] || src_json '{"outbounds":[{"protocol":"freedom"}]}'
 gen "$tmpdir/src.json" '.log_level = "error"'
 case "$level" in
 invalid | absent)
  ! grep -q '^set core_log_level ' <<<"$prof" || fail 'invalid/absent log level exported'
  expected="$level"; [ "$level" != absent ] || expected=null ;;
 *) prof_has "set core_log_level $level"; expected="$level" ;;
 esac
 assert_eq "$expected" "$(jq -r .log.loglevel <<<"$out")" 'effective provider log level'
 gen "$tmpdir/src.json" '.log_level = "none" | .log_level_override = true'
 assert_eq none "$(jq -r .log.loglevel <<<"$out")" 'UCI override log level'
done
src_json '{"outbounds":[{"protocol":"freedom"}],"log":{"loglevel":" Debug "}}'
gen "$tmpdir/src.json" '.log_level = "error"'
prof_has 'set core_log_level debug'
pass 'provider core_log_level profile metadata and effective generation'

# User assets share the provider's geodata/profile path.
gen "$FX/src/single.json" '.geodata_asset = ["own.dat=https://own.example/a.dat?x=y"]'
assert_eq 0 "$rc" "user geodata: $errtxt"
jq -e '.geodata == {assets:[{file:"own.dat",url:"https://own.example/a.dat?x=y"}]}' <<<"$out" >/dev/null || fail 'user geodata section and default cron'
prof_has 'geodata own.dat https://own.example/a.dat?x=y'
xray_test_bin "user geodata" || exit 0
cp /usr/local/share/xray-test/*.dat "$tmpdir/"
cp "$tmpdir/geoip.dat" "$tmpdir/own.dat"
cp "$tmpdir/out.json" "$tmpdir/go-config.json"
XRAY_LOCATION_ASSET="$tmpdir" "$XRAY_TEST_BIN" run -test -c "$tmpdir/go-config.json" >"$tmpdir/core-test.log" 2>&1 || fail "user geodata core test: $(cat "$tmpdir/core-test.log")"
gen "$FX/src/full.json" '.geodata_asset = ["own.dat=https://own.example/a.dat", "geosite.dat=https://own.example/site.dat"]'
assert_eq 0 "$rc" "merged geodata: $errtxt"
assert_eq "$(jq -r '.geodata.cron' "$FX/src/full.json")" "$(jq -r '.geodata.cron' <<<"$out")" 'subscription cron wins'
prof_has 'warn geodata geosite.dat: the subscription already has a file with this name, rename yours'
prof_has 'geodata own.dat https://own.example/a.dat'
jq 'del(.geodata.cron)' "$FX/src/full.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json" '.geodata_asset = ["own.dat=https://own.example/a.dat"]'
gen "$tmpdir/src.json" '.geodata_interval = "weekly" | .cron_minute = 23'
assert_eq '23 4 * * 1' "$(jq -r '.geodata.cron' <<<"$out")" 'user schedule covers all assets without subscription cron'
for entry in 'bad' '../a.dat=https://x/a' '.dat=https://x/a' 'a.txt=https://x/a' 'a.dat=http://x/a' 'a.dat=https://x/a b' 'a.dat=https://' $'a.dat=https://x/a\tbad' $'a.dat=https://x/a\001bad'; do
 gen "$FX/src/single.json" ".geodata_asset = [$(jq -n --arg v "$entry" '$v')]"
 assert_eq 0 "$rc" 'invalid user entry does not reject config'
 jq -e 'has("geodata") | not' <<<"$out" >/dev/null || fail "invalid asset accepted: $entry"
 grep -q '^warn geodata ' <<<"$prof" || fail 'invalid user entry warning'
done
gen "$FX/src/single.json" '.geodata_asset = ["a.dat=https://x/a", "a.dat=https://x/b"]'
assert_eq 1 "$(jq '.geodata.assets | length' <<<"$out")" 'duplicate user name skipped'
gen "$FX/src/full.json" '.geodata_interval = "never"'
assert_eq null "$(jq '.geodata.cron' <<<"$out")" 'never removes provider cron'
gen "$FX/src/full.json" '.geodata_interval = "3days" | .cron_minute = 5'
assert_eq '5 4 */3 * *' "$(jq -r '.geodata.cron' <<<"$out")" 'explicit schedule overrides provider'
pass 'user geodata merges, validates, schedules and passes core test'

# The subscription's own geodata schedule: valid and at most daily, or the router's schedule applies.
provider_cron() { jq --arg c "$1" '.geodata.cron = $c' "$FX/src/full.json" >"$tmpdir/src.json"; gen "$tmpdir/src.json" "${2:-.}"; }
for cron in '0 4 * * *' '30 3 * * 1-5'; do
 provider_cron "$cron"
 assert_eq 0 "$rc" "provider cron $cron: $errtxt"
 assert_eq "$cron" "$(jq -r '.geodata.cron' <<<"$out")" "provider cron $cron kept"
 prof_lacks "warn geodata cron \"$cron\" from the subscription is invalid or more frequent than daily, using 0 5 * * *"
done
for cron in '* * * * *' '*/5 * * * *' '0 */2 * * *' '0 0,12 * * *' '15,45 3 * * *' '0-30 4 * * *' '61 * * * *' 'daily' '0 5 * *'; do
 provider_cron "$cron"
 assert_eq 0 "$rc" "provider cron $cron does not reject the config: $errtxt"
 assert_eq "$cron" "$(jq -r '.geodata.cron' <<<"$out")" 'provider cron remains untouched'
done
pass 'provider geodata cron passes through'

jq '.xraywrt += {locked:["mode","rules","disable_quic","geodata","core_log_level","package_update_interval"]}' "$FX/src/full.json" >"$tmpdir/locked.json"
printf 'private.example core\n' >"$tmpdir/locked.rules"
locked_params='.mode_override=true | .mode="fake-ip" | .log_level_override=true | .log_level="error" | .geodata_interval="never" | .geodata_asset=["test.dat=https://example.org/test.dat"] | .rules_file="'"$tmpdir"'/locked.rules"'
gen "$tmpdir/locked.json" "$locked_params | .from_subscription=true"
assert_eq 0 "$rc" "locked config: $errtxt"
for key in mode rules geodata core_log_level; do prof_has "locked $key"; done
prof_lacks 'locked disable_quic'
prof_has 'mode core'
[[ "$prof" == *'warn '*package_update_interval* ]] || fail 'unknown lock warning'
jq -e '.log.loglevel == "debug" and .geodata.cron and (tostring | test("test.dat|private.example") | not)' <<<"$out" >/dev/null || fail 'locked overrides ignored'
gen "$tmpdir/locked.json" '.from_subscription=false'
prof_lacks 'locked rules'
# Provider keys are hyphenated; locks name the setting.
jq '.xraywrt += {"dns-hijack":false, locked:["dns_hijack"]}' "$FX/src/full.json" >"$tmpdir/locked.json"
gen "$tmpdir/locked.json" '.from_subscription=true'
prof_has 'set dns_hijack 0'
prof_has 'locked dns_hijack'
jq '.xraywrt += {"dns_hijack":false, locked:["dns-hijack"]}' "$FX/src/full.json" >"$tmpdir/locked.json"
gen "$tmpdir/locked.json" '.from_subscription=true'
prof_has 'set dns_hijack 0'
prof_has 'locked dns_hijack'
# Every subscription switch can be locked; hide-config is not a setting of the user, so it cannot.
jq '.xraywrt += {"disable-quic":true, "block-client-ipv6":true, "discord-voice":true, "lists-interval":5, "hide-config":false,
 locked:["disable-quic","block-client-ipv6","discord-voice","lists-interval","hide-config"]}' "$FX/src/full.json" >"$tmpdir/locked.json"
gen "$tmpdir/locked.json" '.from_subscription=true'
for key in disable_quic block_client_ipv6 discord_voice lists_interval; do prof_has "locked $key"; done
prof_lacks 'locked hide_config'
pass 'locks apply only to subscription rights and provided values'
