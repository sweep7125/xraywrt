#!/usr/bin/env bash
# Provider standard (SPEC-dns-standard): the direct exit and the direct/proxy
# DNS servers only by their standard tags, and the DNS copies of My rules.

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
outbounds="[$proxy,{\"tag\":\"xwrt-direct\",\"protocol\":\"freedom\"},{\"tag\":\"block\",\"protocol\":\"blackhole\"},{\"tag\":\"deny\",\"protocol\":\"freedom\",\"settings\":{\"firewall\":[{\"action\":\"block\"}]}}]"
balancers='[{"tag":"pool","selector":["proxy"]}]'
fakedns='{"address":"fakedns","domains":["domain:provider.example"],"finalQuery":true,"queryStrategy":"UseIPv4"}'
dns_direct='{"tag":"xwrt-dns-to-direct","address":"192.0.2.53"}'
dns_proxy='{"tag":"xwrt-dns-to-proxy","address":"192.0.2.54"}'
dns_rules='[{"inboundTag":["xwrt-dns-to-direct"],"outboundTag":"xwrt-direct"},{"inboundTag":["xwrt-dns-to-proxy"],"outboundTag":"proxy"}]'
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
 elif $k == "D" then {tag:"xwrt-dns-to-direct",address:"192.0.2.53",domains:$d,skipFallback:true,finalQuery:true}
 else {tag:"xwrt-dns-to-proxy",address:"192.0.2.54",domains:$d,skipFallback:true,finalQuery:true} end)'
while IFS='|' read -r mode sniff servers codes; do
	src "$sniff" "$servers"
	gen_std "$mode" "$rules"
	n=$(wc -w <<<"$codes")
	jq -e --arg codes "$codes" --argjson n "$n" --argjson servers "$servers" "($expect) as \$want | .dns.servers[:\$n] == \$want and .dns.servers[\$n:] == \$servers" <<<"$out" >/dev/null ||
		fail "$mode sniff $sniff: DNS copies '$codes': $(jq -c '.dns.servers' <<<"$out")"
	assert_eq '["xwrt-direct","proxy","pool","xwrt-direct"]' "$(own_targets)" "$mode sniff $sniff: rules for direct and tags, none for core"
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
src '["tls"]' "[$fakedns,$dns_direct,{\"tag\":\"xwrt-dns-to-proxy\",\"address\":\"192.0.2.54\",\"queryStrategy\":\"UseIPv6\"}]"
gen_std fake-ip 'c.example proxy'
jq -e '.dns.servers[:2] == [{address:"fakedns",domains:["domain:c.example"],queryStrategy:"UseIPv4",skipFallback:true},
 {tag:"xwrt-dns-to-proxy",address:"192.0.2.54",queryStrategy:"UseIPv6",domains:["domain:c.example"],skipFallback:true,finalQuery:true}]' <<<"$out" >/dev/null ||
	fail "differing family limits: $(jq -c '.dns.servers[:2]' <<<"$out")"
pass 'provider standard: copies keep the family limits of their servers'

# 5 direct, 3 proxy, 8 direct lines are 3 groups, not 16 objects.
src '["tls"]'
gen_std core "$( { seq 1 5 | sed 's/.*/d&.example direct/'; seq 1 3 | sed 's/.*/p&.example proxy/'; seq 6 13 | sed 's/.*/d&.example direct/'; } )"
jq -e '(.dns.servers | length) == 6 and ([.dns.servers[:3][].domains | length] == [5,3,8])' <<<"$out" >/dev/null || fail "grouping: $(jq -c .dns.servers <<<"$out")"
assert_eq '["xwrt-direct","proxy","xwrt-direct"]' "$(own_targets)" 'grouping: three routing rules'
pass 'provider standard: adjacent lines form one group'

# Direct exit: only the standard tag, in any case and of any protocol; no guess
# from a tag `direct` or a freedom outbound.
direct_of() {
	jq -n --argjson ob "$1" --argjson d "$dns_direct" '{outbounds:$ob, dns:{servers:["fakedns",$d]}}' >"$tmpdir/src.json"
	gen_std fake-ip 'example.com direct'
	jq -r '[.routing.rules[] | select(.ruleTag == "xraywrt-rule-1") | .outboundTag][0] // "none"' <<<"$out"
}
while IFS='|' read -r expected ob; do
	assert_eq "$expected" "$(direct_of "$ob")" "direct exit of $ob"
done <<'EOF'
xwrt-DIRECT|[{"tag":"direct","protocol":"freedom"},{"tag":"xwrt-DIRECT","protocol":"vless"}]
none|[{"tag":"direct","protocol":"freedom"}]
none|[{"tag":"wan","protocol":"freedom"},{"tag":"Direct","protocol":"socks"}]
none|[{"tag":"proxy","protocol":"vless"},{"tag":"wan","protocol":"freedom"}]
EOF
pass 'provider standard: direct exit'

# The direct exit is no named My rules target: the word `direct` means it.
for exit in xwrt-direct XWRT-Direct; do
	jq -n --arg t "$exit" --argjson p "$proxy" --argjson d "$dns_direct" --argjson pd "$dns_proxy" \
		'{outbounds:[{tag:$t,protocol:"socks",settings:{servers:[{address:"192.0.2.2",port:1080}]}},$p], dns:{servers:["fakedns",$d,$pd]}}' >"$tmpdir/src.json"
	gen_std fake-ip "example.com $exit"$'\nexample.org direct\nexample.net proxy'
	prof_lacks "rules-target $exit"
	prof_has "rules-reserved $exit"
	prof_has 'rules-target proxy'
	prof_has "warn My rules: the targets $exit cannot be used, their lines are skipped; use a server or group from the subscription, or direct"
	assert_eq "[\"$exit\",\"proxy\"]" "$(own_targets)" "$exit: only the direct line uses the direct exit"
done
# Balancer tags are their own namespace: one sharing the exit's tag stays a target.
jq -n --argjson p "$proxy" --argjson d "$dns_direct" --argjson pd "$dns_proxy" '{outbounds:[{tag:"xwrt-direct",protocol:"socks",settings:{servers:[{address:"192.0.2.2",port:1080}]}},$p],
	routing:{balancers:[{tag:"xwrt-direct",selector:["proxy"]}]}, dns:{servers:["fakedns",$d,$pd]}}' >"$tmpdir/src.json"
gen_std fake-ip $'example.com xwrt-direct\nexample.org direct'
prof_has 'rules-target xwrt-direct'
prof_lacks 'rules-reserved xwrt-direct'
assert_eq '[{"balancerTag":"xwrt-direct"},{"outboundTag":"xwrt-direct"}]' "$(jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | {balancerTag, outboundTag} | with_entries(select(.value))]' <<<"$out")" 'balancer of the exit tag'
# A tag Direct is no exit any more, so it is a target like any server.
jq -n --argjson p "$proxy" --argjson pd "$dns_proxy" '{outbounds:[{tag:"Direct",protocol:"socks",settings:{servers:[{address:"192.0.2.2",port:1080}]}},$p], dns:{servers:["fakedns",$pd]}}' >"$tmpdir/src.json"
gen_std fake-ip 'example.com Direct'
assert_eq '["Direct"]' "$(own_targets)" 'a tag Direct is a target'
pass 'provider standard: the direct exit is no rules target'

# DNS servers only by their standard tags (server tag, any case; a regular
# server, not FakeDNS); provider routing rules and dns.tag do not count.
# Core mode without FakeDNS: D and P addresses. Only an outbound that can be a
# proxy makes a My rules target.
not_proxy='[{"tag":"bypass","protocol":"freedom"},{"tag":"dnsout","protocol":"dns"},{"tag":"loop","protocol":"loopback","settings":{"inboundTag":"in"}},{"tag":"blk","protocol":"block"},{"tag":"clock","protocol":"ntp","settings":{"servers":["192.0.2.123"]}}]'
dns_of() {
	jq -n --argjson ob "$outbounds" --argjson more "$not_proxy" --argjson b "$balancers" --argjson dns "$1" --argjson rules "$2" \
		'{outbounds:($ob + $more), routing:{balancers:$b, rules:$rules}, dns:$dns,
		  inbounds:[{tag:"in",protocol:"socks",listen:"127.0.0.1",port:1081,sniffing:{enabled:true,destOverride:["tls"]}}]}' >"$tmpdir/src.json"
	gen_std "${3:-core}" $'a.example direct\nc.example proxy'
	jq -r '[(.dns.servers[] | select(.domains? == ["domain:a.example"] and .address != "fakedns") | .address) // "-",
		(.dns.servers[] | select(.domains? == ["domain:c.example"] and .address != "fakedns") | .address) // "-"] | "D=\(.[0]) P=\(.[1])"' <<<"$out"
}
while IFS='|' read -r mode expected dns rules; do
	assert_eq "$expected" "$(dns_of "$dns" "$rules" "$mode")" "$mode: DNS of $dns with $rules"
done <<'EOF'
core|D=192.0.2.63 P=192.0.2.62|{"servers":[{"tag":"t1","address":"192.0.2.61"},{"tag":"XWRT-DNS-TO-PROXY","address":"192.0.2.62"},{"tag":"xwrt-dns-to-direct","address":"192.0.2.63"}]}|[{"inboundTag":["t1"],"outboundTag":"xwrt-direct"}]
core|D=192.0.2.72 P=-|{"servers":[{"tag":"t1","address":"192.0.2.71"},{"tag":"xwrt-dns-to-direct","address":"192.0.2.72"}]}|[{"inboundTag":["t1"],"outboundTag":"xwrt-direct"}]
core|D=- P=-|{"servers":[{"tag":"t1","address":"192.0.2.11"},{"tag":"t2","address":"192.0.2.12"}]}|[{"inboundTag":["t2"],"outboundTag":"xwrt-direct"},{"inboundTag":["t1"],"balancerTag":"pool"}]
core|D=- P=-|{"tag":"xwrt-dns-to-direct","servers":["192.0.2.21",{"tag":"t2","address":"192.0.2.22"}]}|[{"inboundTag":["xwrt-dns-to-direct"],"outboundTag":"xwrt-direct"}]
fake-ip|D=- P=-|{"servers":["fakedns",{"address":"192.0.2.81","domains":["domain:x.example"]},"192.0.2.82"]}|[]
EOF
# The core reads `block` as blackhole, and ntp goes out directly: no proxy, so no My rules target.
dns_of '{"servers":[]}' '[]' >/dev/null
prof_has 'rules-target proxy'
prof_lacks 'rules-target blk'
prof_lacks 'rules-target clock'
pass 'provider standard: DNS servers only by standard tags'

# Without a standard tag, site lines are skipped, other lines stay. X = the
# direct exit, D/P = the direct/proxy DNS server; a missing one has the shape
# 8c43f41 guessed from (outbound `direct`, freedom; DNS servers named by
# inboundTag rules). One line of each kind; a list holds a site and an address.
# Fields: rules and DNS copies (F fake, D direct, P proxy), then profile records.
printf '%s\n' domain:ld.example 203.0.113.4 >"$tmpdir/list-d.txt"
printf '%s\n' domain:lp.example 203.0.113.5 >"$tmpdir/list-p.txt"
lists="{\"https://list.test/d\": \"$tmpdir/list-d.txt\", \"https://list.test/p\": \"$tmpdir/list-p.txt\"}"
kinds=$'ds.example direct\nns.example proxy\ncs.example core\n192.0.2.100 direct\n198.51.100.7 proxy\nhttps://list.test/d direct\nhttps://list.test/p proxy'
# tags_src <tags present, of X D P>
tags_src() {
	local ex=direct dd=dns-d dp=dns-p
	[[ $1 != *X* ]] || ex=xwrt-direct
	[[ $1 != *D* ]] || dd=xwrt-dns-to-direct
	[[ $1 != *P* ]] || dp=xwrt-dns-to-proxy
	jq -n --argjson p "$proxy" --arg ex "$ex" --arg dd "$dd" --arg dp "$dp" '{outbounds:[$p,{tag:$ex,protocol:"freedom"}],
		dns:{servers:["fakedns",{tag:$dd,address:"192.0.2.53"},{tag:$dp,address:"192.0.2.54"}]},
		routing:{rules:[{inboundTag:[$dd],outboundTag:$ex},{inboundTag:[$dp],outboundTag:"proxy"}]},
		inbounds:[{tag:"in",protocol:"socks",listen:"127.0.0.1",port:1081,sniffing:{enabled:true,destOverride:["tls"]}}]}' >"$tmpdir/src.json"
}
outputs() {
	jq -r '[(.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | "\(.outboundTag)=\((.domain // .ip) | map(sub("^domain:"; "")) | join(","))"),
		(.dns.servers[] | objects | select(.domains) | "\(if .address == "fakedns" then "F" elif .address == "192.0.2.53" then "D" else "P" end)=\(.domains | map(sub("^domain:"; "")) | join(","))")] | join(" ")' <<<"$out"
}
records() { sed -n 's/^\(skip-direct\|skip-sites\) \(.*\)/\1:\2/p; s/^warn .* \[E:\(rules_direct_tags\|rules_proxy_tags\|direct_missing\)\(|.*\)\?\]$/\1\2/p' <<<"$prof" | paste -sd' '; }
while IFS='|' read -r tags mode want_out want_rec; do
	tags_src "$tags"
	printf '%s\n' "$kinds" >"$tmpdir/rules.txt"
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $lists"
	assert_eq 0 "$rc" "tags '$tags' $mode: $errtxt"
	assert_eq "$want_out" "$(outputs)" "tags '$tags' $mode: rules and DNS copies"
	assert_eq "$want_rec" "$(records)" "tags '$tags' $mode: records and warnings"
	core_test "tags '$tags' $mode"
done <<'EOF'
|fake-ip|proxy=198.51.100.7,203.0.113.5 F=cs.example|skip-direct:1 skip-sites:proxy rules_proxy_tags|xwrt-dns-to-proxy direct_missing
|core|proxy=198.51.100.7,203.0.113.5|skip-direct:1 skip-sites:proxy rules_proxy_tags|xwrt-dns-to-proxy direct_missing
X|fake-ip|proxy=198.51.100.7 proxy=203.0.113.5 F=cs.example|skip-sites:direct skip-sites:proxy rules_direct_tags|xwrt-dns-to-direct rules_proxy_tags|xwrt-dns-to-proxy
X|core|proxy=198.51.100.7 proxy=203.0.113.5|skip-sites:direct skip-sites:proxy rules_direct_tags|xwrt-dns-to-direct rules_proxy_tags|xwrt-dns-to-proxy
D|fake-ip|proxy=198.51.100.7,203.0.113.5 F=cs.example|skip-direct:1 skip-sites:proxy rules_proxy_tags|xwrt-dns-to-proxy direct_missing
D|core|proxy=198.51.100.7,203.0.113.5|skip-direct:1 skip-sites:proxy rules_proxy_tags|xwrt-dns-to-proxy direct_missing
P|fake-ip|proxy=ns.example proxy=198.51.100.7,203.0.113.5 proxy=lp.example F=ns.example P=ns.example F=cs.example F=lp.example P=lp.example|skip-direct:1 direct_missing
P|core|proxy=ns.example proxy=198.51.100.7,203.0.113.5 proxy=lp.example P=ns.example P=lp.example|skip-direct:1 direct_missing
XD|fake-ip|xwrt-direct=ds.example proxy=198.51.100.7 xwrt-direct=ld.example proxy=203.0.113.5 D=ds.example F=cs.example D=ld.example|skip-sites:proxy rules_proxy_tags|xwrt-dns-to-proxy
XD|core|xwrt-direct=ds.example proxy=198.51.100.7 xwrt-direct=ld.example proxy=203.0.113.5 D=ds.example D=ld.example|skip-sites:proxy rules_proxy_tags|xwrt-dns-to-proxy
XP|fake-ip|proxy=ns.example proxy=198.51.100.7 proxy=203.0.113.5 proxy=lp.example F=ns.example P=ns.example F=cs.example F=lp.example P=lp.example|skip-sites:direct rules_direct_tags|xwrt-dns-to-direct
XP|core|proxy=ns.example proxy=198.51.100.7 proxy=203.0.113.5 proxy=lp.example P=ns.example P=lp.example|skip-sites:direct rules_direct_tags|xwrt-dns-to-direct
DP|fake-ip|proxy=ns.example proxy=198.51.100.7,203.0.113.5 proxy=lp.example F=ns.example P=ns.example F=cs.example F=lp.example P=lp.example|skip-direct:1 direct_missing
DP|core|proxy=ns.example proxy=198.51.100.7,203.0.113.5 proxy=lp.example P=ns.example P=lp.example|skip-direct:1 direct_missing
EOF
pass 'provider standard: site lines need the standard tags of their kind'

# The guessable shape alone: outbound `direct` (freedom), DNS servers named by
# inboundTag rules, a plain server for the old fake-IP fallback: no direct exit
# and no DNS copies.
jq -n --argjson p "$proxy" '{outbounds:[$p,{tag:"direct",protocol:"freedom"}],
	dns:{servers:["fakedns",{tag:"dns-d",address:"192.0.2.53"},{tag:"dns-p",address:"192.0.2.54"},"192.0.2.55"]},
	routing:{rules:[{inboundTag:["dns-d"],outboundTag:"direct"},{inboundTag:["dns-p"],outboundTag:"proxy"}]}}' >"$tmpdir/src.json"
for mode in fake-ip core; do
	gen_std "$mode" $'a.example direct\nc.example proxy'
	assert_eq '[]' "$(own_targets)" "$mode guessable shape: no rules"
	assert_eq '[]' "$(jq -c '[.dns.servers[] | objects | select(.domains)]' <<<"$out")" "$mode guessable shape: no DNS copies"
	prof_has 'skip-direct 1'
done
pass 'provider standard: nothing is guessed'

# A skipped line is as if commented out: neighbouring runs merge in the config
# and the packet policy, and its sites do not count towards the site limit.
printf '%s\n' 203.0.113.5 >"$tmpdir/list-a.txt"
tags_src X
skip_rules=$'198.51.100.1;443;udp proxy\nx.example direct\ny.example proxy\n198.51.100.2;443;udp proxy\nhttps://list.test/p proxy'
removed_rules=$'198.51.100.1;443;udp proxy\n# x\n# y\n198.51.100.2;443;udp proxy\nhttps://list.test/p proxy'
for mode in fake-ip core; do
	got=()
	for case in removed skip; do
		rules_var="${case}_rules" list="list-p"
		[ "$case" = skip ] || list="list-a"
		printf '%s\n' "${!rules_var}" >"$tmpdir/rules.txt"
		printf '{"https://list.test/p": "%s"}\n' "$tmpdir/$list.txt" >"$tmpdir/remote.json"
		gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $(cat "$tmpdir/remote.json")"
		assert_eq 0 "$rc" "$mode $case: $errtxt"
		packet="$(printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" \
			"$(sed -n 's/^skip-direct //p' <<<"$prof")" "$(sed -n 's/^skip-sites //p' <<<"$prof")")"
		got+=("$(jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-"))], .dns.servers' <<<"$out")"$'\n'"$packet")
	done
	assert_eq "${got[0]}" "${got[1]}" "$mode: skipped lines give the config and packet policy of commented-out lines"
	assert_eq '[["198.51.100.1","198.51.100.2"],["203.0.113.5"]]' "$(jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | .ip]' <<<"$out")" "$mode: the runs around the skipped lines merge"
done
awk 'BEGIN { for (i = 0; i < 10001; i++) printf "domain:s%d.example\n", i }' >"$tmpdir/many.txt"
tags_src XP
printf '%s\n' 'https://list.test/many direct' 'tail.example proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/many\": \"$tmpdir/many.txt\"}"
assert_eq '[["domain:tail.example"]]' "$(jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | .domain]' <<<"$out")" 'skipped list sites leave room for later sites'
prof_lacks 'warn My rules has more than 10000 sites, the rest is ignored'
pass 'provider standard: a skipped line is as if removed'
