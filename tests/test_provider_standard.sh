#!/usr/bin/env bash
# Provider standard (SPEC-dns-standard): standard tags, guessing of the direct
# exit and of the direct/proxy DNS servers, and the DNS copies of My rules.

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"
xray_test_bin 'provider standard core validation' || XRAY_TEST_BIN=''

# gen_std <mode> <rules text>: generates $tmpdir/src.json with My rules.
gen_std() {
	printf '%s\n' "$2" >"$tmpdir/rules.txt"
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$1\" | .rules_file = \"$tmpdir/rules.txt\""
	assert_eq 0 "$rc" "$1: generate: $errtxt"
}
core_test() {
	[ -z "$XRAY_TEST_BIN" ] || "$XRAY_TEST_BIN" run -test -c "$tmpdir/out.json" >"$tmpdir/core.log" 2>&1 || fail "$1: core test: $(cat "$tmpdir/core.log")"
}
own_targets() { jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | .outboundTag // .balancerTag]' <<<"$out"; }

proxy='{"tag":"proxy","protocol":"socks","settings":{"servers":[{"address":"192.0.2.1","port":1080}]}}'
outbounds="[$proxy,{\"tag\":\"direct\",\"protocol\":\"freedom\"},{\"tag\":\"block\",\"protocol\":\"blackhole\"},{\"tag\":\"deny\",\"protocol\":\"freedom\",\"settings\":{\"firewall\":[{\"action\":\"block\"}]}}]"
balancers='[{"tag":"pool","selector":["proxy"]}]'
fakedns='{"address":"fakedns","domains":["domain:provider.example"],"finalQuery":true,"queryStrategy":"UseIPv4"}'
dns_direct='{"tag":"dns-d","address":"192.0.2.53"}'
dns_proxy='{"tag":"dns-p","address":"192.0.2.54"}'
dns_rules='[{"inboundTag":["dns-d"],"outboundTag":"direct"},{"inboundTag":["dns-p"],"outboundTag":"proxy"}]'
# src <sniffing destOverride JSON> [dns servers JSON]
src() {
	jq -n --argjson ob "$outbounds" --argjson b "$balancers" --argjson rules "$dns_rules" --argjson sniff "$1" \
		--argjson servers "${2:-[$fakedns,$dns_direct,$dns_proxy]}" \
		'{outbounds:$ob, routing:{balancers:$b, rules:$rules}, dns:{servers:$servers},
		  inbounds:[{tag:"in",protocol:"socks",listen:"127.0.0.1",port:1081,sniffing:{enabled:true,destOverride:$sniff}}]}' >"$tmpdir/src.json"
}

# Every table cell: three site groups of direct, a tag, a balancer, core and
# direct again. F = fake copy, D = direct-DNS copy, P = proxy-DNS copy.
rules=$'a.example direct\nb.example direct\nc.example proxy\nd.example pool\ne.example core\nf.example direct'
expect='$codes | split(" ") | map(split(":") as [$k, $v] | ($v | split("") | map("domain:\(.).example")) as $d |
 if $k == "F" then {address:"fakedns",queryStrategy:"UseIPv4",domains:$d,skipFallback:true}
 elif $k == "D" then {tag:"dns-d",address:"192.0.2.53",domains:$d,skipFallback:true,finalQuery:true}
 else {tag:"dns-p",address:"192.0.2.54",domains:$d,skipFallback:true,finalQuery:true} end)'
while IFS='|' read -r mode sniff servers codes; do
	src "$sniff" "$servers"
	gen_std "$mode" "$rules"
	n=$(wc -w <<<"$codes")
	jq -e --arg codes "$codes" --argjson n "$n" --argjson servers "$servers" "($expect) as \$want | .dns.servers[:\$n] == \$want and .dns.servers[\$n:] == \$servers" <<<"$out" >/dev/null ||
		fail "$mode sniff $sniff: DNS copies '$codes': $(jq -c '.dns.servers' <<<"$out")"
	assert_eq '["direct","proxy","pool","direct"]' "$(own_targets)" "$mode sniff $sniff: rules for direct and tags, none for core"
	core_test "$mode sniff $sniff"
done <<EOF
fake-ip|["tls"]|[$fakedns,$dns_direct,$dns_proxy]|D:ab F:c P:c F:d P:d F:e D:f
fake-ip|["fakedns","tls"]|[$fakedns,$dns_direct,$dns_proxy]|D:ab F:c P:c F:d P:d F:e D:f
core|["fakedns","tls"]|[$fakedns,$dns_direct,$dns_proxy]|F:ab D:ab F:c P:c F:d P:d F:f D:f
core|["fakedns+others","tls"]|[$fakedns,$dns_direct,$dns_proxy]|F:ab D:ab F:c P:c F:d P:d F:f D:f
core|["tls"]|[$fakedns,$dns_direct,$dns_proxy]|D:ab P:c P:d D:f
core|["fakedns","tls"]|[$dns_direct,$dns_proxy]|D:ab P:c P:d D:f
EOF
src '["fakedns"]'
gen_std core "$rules"
prof_lacks 'warn direct domains ignored: the provider config has no sniffing'
jq -e '.dns.servers[0].domains == ["domain:a.example","domain:b.example"] and .dns.servers[0].address == "fakedns"' <<<"$out" >/dev/null || fail 'FakeDNS sniffing recognizes direct sites in core'
pass 'provider standard: My rules DNS copies for every table cell'

# Each copy keeps its own server's family limit; the fake copy drops only finalQuery.
src '["tls"]' "[$fakedns,$dns_direct,{\"tag\":\"dns-p\",\"address\":\"192.0.2.54\",\"queryStrategy\":\"UseIPv6\"}]"
gen_std fake-ip 'c.example proxy'
jq -e '.dns.servers[:2] == [{address:"fakedns",domains:["domain:c.example"],queryStrategy:"UseIPv4",skipFallback:true},
 {tag:"dns-p",address:"192.0.2.54",queryStrategy:"UseIPv6",domains:["domain:c.example"],skipFallback:true,finalQuery:true}]' <<<"$out" >/dev/null ||
	fail "differing family limits: $(jq -c '.dns.servers[:2]' <<<"$out")"
pass 'provider standard: copies keep the family limits of their servers'

# 5 direct, 3 proxy, 8 direct lines are 3 groups, not 16 objects.
src '["tls"]'
gen_std core "$( { seq 1 5 | sed 's/.*/d&.example direct/'; seq 1 3 | sed 's/.*/p&.example proxy/'; seq 6 13 | sed 's/.*/d&.example direct/'; } )"
jq -e '(.dns.servers | length) == 6 and ([.dns.servers[:3][].domains | length] == [5,3,8])' <<<"$out" >/dev/null || fail "grouping: $(jq -c .dns.servers <<<"$out")"
assert_eq '["direct","proxy","direct"]' "$(own_targets)" 'grouping: three routing rules'
pass 'provider standard: adjacent lines form one group'

# Direct exit: standard tag, then `direct` of any protocol, then the first
# tagged freedom that does not block everything (firewall or finalRules).
direct_of() {
	jq -n --argjson ob "$1" '{outbounds:$ob, dns:{servers:["fakedns","192.0.2.53"]}}' >"$tmpdir/src.json"
	gen_std fake-ip 'example.com direct'
	jq -r '[.routing.rules[] | select(.ruleTag == "xraywrt-rule-1") | .outboundTag][0] // "none"' <<<"$out"
}
while IFS='|' read -r expected ob; do
	assert_eq "$expected" "$(direct_of "$ob")" "direct exit of $ob"
done <<'EOF'
xwrt-DIRECT|[{"tag":"direct","protocol":"freedom"},{"tag":"xwrt-DIRECT","protocol":"vless"}]
Direct|[{"tag":"wan","protocol":"freedom"},{"tag":"Direct","protocol":"socks"}]
wan|[{"tag":"proxy","protocol":"vless"},{"protocol":"freedom"},{"tag":"wan","protocol":"freedom"}]
wan|[{"tag":"proxy","protocol":"vless"},{"tag":"wan","protocol":"direct"}]
wan|[{"tag":"proxy","protocol":"vless"},{"tag":"wan","protocol":"Freedom"}]
none|[{"tag":"proxy","protocol":"vless"}]
wan|[{"tag":"proxy","protocol":"vless"},{"tag":"redir","protocol":"freedom","settings":{"redirect":"192.0.2.9:53"}},{"tag":"chain","protocol":"freedom","streamSettings":{"sockopt":{"dialerProxy":"proxy"}}},{"tag":"wan","protocol":"freedom","settings":{"redirect":"","fragment":{"packets":"tlshello"}}}]
direct|[{"tag":"direct","protocol":"freedom","settings":{"redirect":"192.0.2.9:53"}},{"tag":"wan","protocol":"freedom"}]
EOF
while IFS= read -r row; do
	[ -n "$row" ] || continue
	want=${row%%|*} settings=${row#*|}
	got="$(direct_of "[{\"tag\":\"first\",\"protocol\":\"freedom\",\"settings\":$settings},{\"tag\":\"ok\",\"protocol\":\"freedom\"}]")"
	assert_eq "$want" "$got" "freedom settings $settings"
	# A full blocker alone is no direct exit.
	[ "$want" = first ] || assert_eq none "$(direct_of "[{\"tag\":\"first\",\"protocol\":\"freedom\",\"settings\":$settings}]")" "only freedom settings $settings"
done <<'EOF'
ok|{"firewall":[{"action":"block"}]}
ok|{"finalRules":[{"action":"Block","reply":{"type":"reject"}}]}
ok|{"firewall":[{"action":"block","network":"UDP,tcp"}]}
ok|{"firewall":[{"action":"block","network":"tcp"},{"action":"block","network":"udp"}]}
ok|{"firewall":[{"action":"block","ip":["0.0.0.0/0","::/0"]}]}
ok|{"finalRules":[{"action":"block","ip":["0.0.0.0/0"]},{"action":"block","network":"tcp,udp","ip":["::/0"]}]}
ok|{"firewall":[{"action":"block"}],"finalRules":[]}
ok|{"firewall":null,"finalRules":[{"action":"block"}]}
ok|{"firewall":[{"action":"block","ip":"0.0.0.0/0,::/0"}]}
ok|{"firewall":[{"action":"block","ip":"::/0"},{"action":"block","ip":"0.0.0.0/0"}]}
ok|{"firewall":[{"action":"block","network":[]}]}
ok|{"firewall":[{"action":"block","ip":[]}]}
ok|{"firewall":[{"action":"block","port":""}]}
ok|{"firewall":[{"action":"block","port":0}]}
first|{"firewall":[{"action":"block","network":""}]}
first|{"firewall":[{"action":"block","network":"tcp, udp"}]}
first|{}
first|{"firewall":[]}
first|{"firewall":[],"finalRules":[{"action":"block"}]}
ok|{"firewall":[{"action":"block","port":"53"},{"action":"block"}]}
first|{"firewall":[{"action":"block","port":"1-65535"}]}
first|{"firewall":[{"action":"block","port":"53","network":"tcp"},{"action":"block","network":"udp"}]}
first|{"firewall":{"action":"block"}}
first|{"firewall":[{"action":"block","network":"tcp"}]}
first|{"firewall":[{"action":"block","ip":["0.0.0.0/0"]}]}
first|{"firewall":[{"action":"block","ip":"0.0.0.0/0"}]}
first|{"firewall":[{"action":"block","network":"tcp","ip":["0.0.0.0/0","::/0"]}]}
first|{"firewall":[{"action":"allow","ip":["192.0.2.1"]},{"action":"block"}]}
EOF
pass 'provider standard: direct exit'

# The direct exit is no named My rules target: the word `direct` means it.
for exit in Direct xwrt-direct; do
	jq -n --arg t "$exit" --argjson p "$proxy" '{outbounds:[{tag:$t,protocol:"socks",settings:{servers:[{address:"192.0.2.2",port:1080}]}},$p], dns:{servers:["fakedns","192.0.2.53"]}}' >"$tmpdir/src.json"
	gen_std fake-ip "example.com $exit"$'\nexample.org direct\nexample.net proxy'
	prof_lacks "rules-target $exit"
	prof_has "rules-reserved $exit"
	prof_has 'rules-target proxy'
	prof_has "warn My rules: the targets $exit cannot be used, their lines are skipped; use a server or group from the subscription, or direct"
	assert_eq "[\"$exit\",\"proxy\"]" "$(own_targets)" "$exit: only the direct line uses the direct exit"
done
# Balancer tags are their own namespace: one sharing the exit's tag stays a target.
jq -n --argjson p "$proxy" '{outbounds:[{tag:"Direct",protocol:"socks",settings:{servers:[{address:"192.0.2.2",port:1080}]}},$p],
	routing:{balancers:[{tag:"Direct",selector:["proxy"]}]}, dns:{servers:["fakedns","192.0.2.53"]}}' >"$tmpdir/src.json"
gen_std fake-ip $'example.com Direct\nexample.org direct'
prof_has 'rules-target Direct'
prof_lacks 'rules-reserved Direct'
assert_eq '[{"balancerTag":"Direct"},{"outboundTag":"Direct"}]' "$(jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | {balancerTag, outboundTag} | with_entries(select(.value))]' <<<"$out")" 'balancer of the exit tag'
pass 'provider standard: the direct exit is no rules target'

# DNS classification through the provider rule that names the server's tag
# (server tag, else dns.tag). Core mode without FakeDNS: D and P addresses.
# Only an outbound that can be a proxy makes proxy-DNS.
not_proxy='[{"tag":"bypass","protocol":"freedom"},{"tag":"dnsout","protocol":"dns"},{"tag":"loop","protocol":"loopback","settings":{"inboundTag":"in"}},{"tag":"blk","protocol":"block"},{"tag":"clock","protocol":"ntp","settings":{"servers":["192.0.2.123"]}}]'
dns_of() {
	jq -n --argjson ob "$outbounds" --argjson more "$not_proxy" --argjson b "$balancers" --argjson dns "$1" --argjson rules "$2" \
		'{outbounds:($ob + $more), routing:{balancers:$b, rules:$rules}, dns:$dns,
		  inbounds:[{tag:"in",protocol:"socks",listen:"127.0.0.1",port:1081,sniffing:{enabled:true,destOverride:["tls"]}}]}' >"$tmpdir/src.json"
	gen_std "${3:-core}" $'a.example direct\nc.example proxy'
	jq -r '[(.dns.servers[] | select(.domains? == ["domain:a.example"] and .address != "fakedns") | .address) // "-",
		(.dns.servers[] | select(.domains? == ["domain:c.example"] and .address != "fakedns") | .address) // "-"] | "D=\(.[0]) P=\(.[1])"' <<<"$out"
}
while IFS='|' read -r expected dns rules; do
	assert_eq "$expected" "$(dns_of "$dns" "$rules")" "DNS of $dns with $rules"
done <<'EOF'
D=192.0.2.12 P=192.0.2.11|{"servers":[{"tag":"t1","address":"192.0.2.11"},{"tag":"t2","address":"192.0.2.12"}]}|[{"inboundTag":["t2"],"outboundTag":"direct"},{"inboundTag":["t1"],"balancerTag":"pool"}]
D=192.0.2.22 P=192.0.2.21|{"tag":"dt","servers":["192.0.2.21",{"tag":"t2","address":"192.0.2.22"}]}|[{"inboundTag":["x","dt"],"outboundTag":"proxy"},{"inboundTag":["t2"],"outboundTag":"direct"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.31"}]}|[{"inboundTag":["t1"],"outboundTag":"block"},{"inboundTag":["t1"],"outboundTag":"direct"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.32"}]}|[{"inboundTag":["t1"],"outboundTag":"deny"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.33"}]}|[{"inboundTag":["t1"],"outboundTag":"gone"}]
D=192.0.2.92 P=192.0.2.91|{"servers":[{"tag":"t1","address":"192.0.2.91"},{"tag":"t2","address":"192.0.2.92"}]}|[{"inboundTag":"x,t2","outboundTag":"direct"},{"inboundTag":"t1","outboundTag":"proxy"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.34"}]}|[{"inboundTag":["t1"],"outboundTag":"bypass"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.35"}]}|[{"inboundTag":["t1"],"outboundTag":"dnsout"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.36"}]}|[{"inboundTag":["t1"],"outboundTag":"loop"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.39"}]}|[{"inboundTag":["t1"],"outboundTag":"blk"}]
D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.40"}]}|[{"inboundTag":["t1"],"outboundTag":"clock"}]
D=- P=192.0.2.38|{"servers":[{"tag":"t1","address":"192.0.2.37"},{"tag":"t2","address":"192.0.2.38"}]}|[{"inboundTag":["t1"],"outboundTag":"bypass"},{"inboundTag":["t2"],"outboundTag":"proxy"}]
D=192.0.2.41 P=-|{"servers":[{"tag":"t1","address":"192.0.2.41"},{"tag":"t2","address":"192.0.2.42"}]}|[{"inboundTag":["t2"],"outboundTag":"direct"},{"inboundTag":["t1"],"outboundTag":"direct"}]
D=192.0.2.63 P=192.0.2.62|{"servers":[{"tag":"t1","address":"192.0.2.61"},{"tag":"XWRT-DNS-TO-PROXY","address":"192.0.2.62"},{"tag":"xwrt-dns-to-direct","address":"192.0.2.63"}]}|[{"inboundTag":["t1"],"outboundTag":"direct"}]
D=192.0.2.72 P=-|{"servers":[{"tag":"t1","address":"192.0.2.71"},{"tag":"xwrt-dns-to-direct","address":"192.0.2.72"}]}|[{"inboundTag":["t1"],"outboundTag":"direct"}]
EOF
# The core reads `block` as blackhole, and ntp goes out directly: no proxy, so no My rules target.
dns_of '{"servers":[]}' '[]' >/dev/null
prof_has 'rules-target proxy'
prof_lacks 'rules-target blk'
prof_lacks 'rules-target clock'
pass 'provider standard: DNS classification by routing rule and standard tags'

# No server found: no resolver copy, except direct in fake-ip, which falls
# back to the first regular server without domains, else the first one.
while IFS='|' read -r mode expected dns; do
	assert_eq "$expected" "$(dns_of "$dns" '[]' "$mode")" "$mode fallback of $dns"
done <<'EOF'
fake-ip|D=192.0.2.82 P=-|{"servers":["fakedns",{"address":"192.0.2.81","domains":["domain:x.example"]},"192.0.2.82"]}
fake-ip|D=192.0.2.83 P=-|{"servers":["fakedns",{"address":"192.0.2.83","domains":["domain:x.example"]}]}
core|D=- P=-|{"servers":["fakedns",{"address":"192.0.2.81","domains":["domain:x.example"]},"192.0.2.82"]}
EOF
pass 'provider standard: fallbacks without a classified server'
