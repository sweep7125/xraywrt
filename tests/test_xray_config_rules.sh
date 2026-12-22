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
direct_ob='{"tag":"xwrt-direct","protocol":"freedom"}'
# Provider standard: site lines need these DNS servers (dns_routes).
dns_d='{"address":"192.0.2.53","tag":"xwrt-dns-to-direct"}'
dns_p='{"address":"192.0.2.54","tag":"xwrt-dns-to-proxy"}'
tagged_dns='"fakedns",'"$dns_d,$dns_p"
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
	# Empty it here: the background core may do so only after the loop below has read "started" of the previous call.
	: >"$tmpdir/selector-core.log"
	"$XRAY_TEST_BIN" run -c "$tmpdir/selector-runtime.json" >"$tmpdir/selector-core.log" 2>&1 &
	core=$!
	for _ in {1..100}; do
		grep -q 'started' "$tmpdir/selector-core.log" && break
		kill -0 "$core" 2>/dev/null || fail "selector core start: $(cat "$tmpdir/selector-core.log")"
		sleep .05
	done
	grep -q 'started' "$tmpdir/selector-core.log" || fail "selector core not started in time: $(cat "$tmpdir/selector-core.log")"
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
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob,$second_ob],\"routing\":{\"balancers\":[{\"tag\":\"pool\",\"selector\":[\"proxy\",\"second\"]}]},$sniffing}"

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
  {domain:["domain:overlap.example"],port:"443",network:"udp",outboundTag:"xwrt-direct",balancerTag:null},
  {domain:["domain:overlap.example"],port:"443",network:"tcp",outboundTag:"proxy",balancerTag:null},
  {domain:["domain:other.example"],port:null,network:"udp",outboundTag:null,balancerTag:"pool"}]' <<<"$out" >/dev/null || fail "$mode: qualified site tuples: $(own_rules)"
 assert_eq "[$tagged_dns]" "$(dns_servers)" "$mode: qualified sites do not add DNS entries"
 core_test "$mode qualified sites"
done
gen_rules fake-ip $'example.com;443;udp proxy\nexample.com direct'
jq -e '[.[] | {domain,port,network,outboundTag}] == [{domain:["domain:example.com"],port:"443",network:"udp",outboundTag:"proxy"},{domain:["domain:example.com"],port:null,network:null,outboundTag:"xwrt-direct"}]' <<<"$(own_rules)" >/dev/null || fail 'qualified route precedes unqualified route'
gen_rules fake-ip $'example.com direct\nexample.com;443;udp proxy'
jq -e '[.[] | .outboundTag] == ["xwrt-direct","proxy"]' <<<"$(own_rules)" >/dev/null || fail 'an unqualified route stays ahead of a later qualified route'
gen_rules fake-ip $'domain:example.com core\ndomain:example.com;443;udp proxy\nfull:api.example.com;443;udp proxy'
jq -e '[.[] | .domain] == [["domain:example.com","full:api.example.com"]]' <<<"$(own_rules)" >/dev/null || fail 'a core site gives way to later qualified lines'
gen_rules fake-ip 'regexp:^foo;bar$ proxy'
assert_eq '[{"domain":["regexp:^foo;bar$"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-1"}]' "$(own_rules)" 'regexp semicolon remains literal legacy syntax'
pass 'My rules: qualified sites use native tuple routing without DNS changes'

# Interleaved blocks: a change of target starts a new rule and a new DNS entry, in line order.
for mode in fake-ip core; do
	gen_rules "$mode" $'a.test direct\nb.test direct\nc.test proxy\nd.test pool\ne.test direct\n# comment\n\nf.test direct'
	assert_eq '[{"domain":["domain:a.test","domain:b.test"],"outboundTag":"xwrt-direct","ruleTag":"xraywrt-rule-1"},{"domain":["domain:c.test"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-2"},{"domain":["domain:d.test"],"balancerTag":"pool","ruleTag":"xraywrt-rule-3"},{"domain":["domain:e.test","domain:f.test"],"outboundTag":"xwrt-direct","ruleTag":"xraywrt-rule-4"}]' "$(own_rules)" "$mode: runs become rules in line order"
	jq -e '[.routing.rules[] | .ruleTag // empty | select(endswith("-service") | not)] == ["xraywrt-rule-1","xraywrt-rule-2","xraywrt-rule-3","xraywrt-rule-4"]' <<<"$out" >/dev/null || fail "$mode: own rules are before the provider's"
	core_test "$mode interleaved"
done
gen_rules fake-ip $'a.test direct\nb.test direct\nc.test proxy\nd.test pool\ne.test direct'
assert_eq '[{"address":"192.0.2.53","tag":"xwrt-dns-to-direct","domains":["domain:a.test","domain:b.test"],"skipFallback":true,"finalQuery":true},{"address":"fakedns","domains":["domain:c.test"],"skipFallback":true},{"address":"192.0.2.54","tag":"xwrt-dns-to-proxy","domains":["domain:c.test"],"skipFallback":true,"finalQuery":true},{"address":"fakedns","domains":["domain:d.test"],"skipFallback":true},{"address":"192.0.2.54","tag":"xwrt-dns-to-proxy","domains":["domain:d.test"],"skipFallback":true,"finalQuery":true},{"address":"192.0.2.53","tag":"xwrt-dns-to-direct","domains":["domain:e.test"],"skipFallback":true,"finalQuery":true},"fakedns",'"$dns_d,$dns_p]" "$(dns_servers)" 'fake-ip: one DNS server entry per run, in line order'
gen_rules core $'a.test direct\nc.test proxy'
assert_eq '[{"address":"192.0.2.53","tag":"xwrt-dns-to-direct","domains":["domain:a.test"],"skipFallback":true,"finalQuery":true},{"address":"192.0.2.54","tag":"xwrt-dns-to-proxy","domains":["domain:c.test"],"skipFallback":true,"finalQuery":true},'"$tagged_dns]" "$(dns_servers)" 'core: copies only to the tagged DNS servers'
pass 'My rules: runs of sites'

# Model the provider's tagged DoH, including an overlapping FakeDNS domain.
resolver='{"address":"https://dns.example/dns-query","port":443,"tag":"xwrt-dns-to-direct","expectedIPs":["192.0.2.0/24"],"unexpectedIPs":["192.0.2.66"],"queryStrategy":"UseIP"}'
fake='{"address":"fakedns","domains":["domain:overlap.example"],"skipFallback":true,"queryStrategy":"UseIP"}'
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"servers\":[$fake,$resolver]},\"routing\":{\"rules\":[{\"inboundTag\":[\"xwrt-dns-to-direct\"],\"outboundTag\":\"xwrt-direct\"},{\"network\":\"tcp,udp\",\"outboundTag\":\"proxy\"}]},$sniffing}"
for mode in fake-ip core; do
 gen_rules "$mode" $'overlap.example;443;udp direct\noverlap.example;443;tcp proxy'
 jq -e --argjson resolver "$resolver" --argjson fake "$fake" '.dns.servers == [$fake, $resolver]' <<<"$out" >/dev/null || fail "$mode: qualified overlap preserves provider DNS"
 core_test "$mode qualified FakeDNS overlap"
done
for mode in fake-ip core; do
 gen_rules "$mode" 'overlap.example direct'
 jq -e --argjson resolver "$resolver" --argjson fake "$fake" '
  .dns.servers == [($resolver + {domains:["domain:overlap.example"],skipFallback:true,finalQuery:true}), $fake, $resolver]
  and any(.routing.rules[]; .inboundTag == ["xwrt-dns-to-direct"] and .outboundTag == "xwrt-direct")
 ' <<<"$out" >/dev/null || fail "$mode: tagged resolver policy kept, DNS selection ends after the match"
 core_test "$mode tagged direct DoH"
done
pass 'My rules: direct DNS keeps provider policy without FakeDNS fallback'

# Restore the common source for the remaining tests.
# Selector mechanics use non-overriding sniffing; overriding behavior has separate tests.
sniffing='"inbounds":[{"tag":"in","protocol":"socks","listen":"127.0.0.1","port":1081,"sniffing":{"enabled":true,"destOverride":["tls"],"routeOnly":true}}]'
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob,$second_ob],\"routing\":{\"balancers\":[{\"tag\":\"pool\",\"selector\":[\"proxy\",\"second\"]}]},$sniffing}"

# The target decides the rule; core makes none, so a later line of the name applies.
gen_rules fake-ip $'a.test core\nb.test core\nc.test proxy\na.test direct'
assert_eq '[{"domain":["domain:c.test"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-2"},{"domain":["domain:a.test"],"outboundTag":"xwrt-direct","ruleTag":"xraywrt-rule-3"}]' "$(own_rules)" 'core: no routing rule, a later direct line of the name has its rule'
assert_eq '[{"address":"fakedns","domains":["domain:a.test","domain:b.test"],"skipFallback":true},{"address":"fakedns","domains":["domain:c.test"],"skipFallback":true},{"address":"192.0.2.54","tag":"xwrt-dns-to-proxy","domains":["domain:c.test"],"skipFallback":true,"finalQuery":true},{"address":"192.0.2.53","tag":"xwrt-dns-to-direct","domains":["domain:a.test"],"skipFallback":true,"finalQuery":true},"fakedns",'"$dns_d,$dns_p]" "$(dns_servers)" 'core and a tag are fake-IP names'
prof_has 'fake-domains 3'
prof_has 'direct-domains 1'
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
# Cached rows take the link's qualifiers; rows with their own are of old caches and skipped.
cat >"$tmpdir/selectors.txt" <<'EOF'
198.20.22.2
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
  {ip:["198.20.22.2"],port:"443",network:"udp",outboundTag:"second"},
  {ip:["2001:db8::1/64"],port:"80-90",network:"tcp",balancerTag:"pool"}
 ]' <<<"$(own_rules)" >/dev/null || fail "$mode: link qualifiers and core shadows: $(own_rules)"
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


# Shadows off the path of every named row (192.0.2.0/24, the IPv6 one) change no rule; those above or below it cut ports.
gen_rules core $'10.0.0.0/8;443;tcp core\n10.1.2.0/24;80 core\n192.0.2.0/24;443 direct\n2001:db8::/32;53;udp core\n10.1.0.0/16;;tcp proxy\n10.1.2.3;80-90 second\n192.0.2.7 core\n198.51.100.0/24;443 proxy'
assert_eq '[{"ip":["10.1.0.0/23","10.1.3.0/24","10.1.4.0/22","10.1.8.0/21","10.1.16.0/20","10.1.32.0/19","10.1.64.0/18","10.1.128.0/17"],"port":"0-442,444-65535","network":"tcp","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-4"},{"ip":["10.1.2.0/24"],"port":"0-79,81-442,444-65535","network":"tcp","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-4-2"},{"ip":["10.1.2.3"],"port":"81-90","network":"tcp","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"second","ruleTag":"xraywrt-rule-5"},{"ip":["10.1.2.3"],"port":"81-90","network":"udp","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"second","ruleTag":"xraywrt-rule-5-2"},{"ip":["198.51.100.0/24"],"port":"443","inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-7"}]' "$(own_rules)" 'shadows on and off the path of named rows'
core_test 'shadows on and off the path of named rows'
pass 'My rules: only shadows on the path of a named row cut it'

# The first own rule that matches a packet is that of the first matching line; a core or direct
# line has none. Checked on random ordered policies at both edges of every typed range and next to
# them, and at both edges of every generated prefix.
cat >"$tmpdir/first-match.uc" <<'UCODE'
let gen = loadfile(getenv('XRAYWRT_LIB_DIR') + '/xray-config.uc')();
let configs = +ARGV[0], x = 20260727, checked = 0, routed = 0;
function r(n) { x = (x * 1103515245 + 12345) & 0x7fffffff; return (x >> 8) % n; }
function pick(list) { return list[r(length(list))]; }
function hex(bytes) { return join('', map(bytes, (b) => sprintf('%02x', b))); }
// First and last address of a prefix as bytes.
function bounds(value) {
	let p = split(value, '/'), lo = iptoarr(p[0]), hi = [...lo], bits = +(p[1] ?? length(lo) * 8);
	for (let i = 0; i < length(lo); i++) {
		let free = min(8, max(0, (i + 1) * 8 - bits)), mask = (1 << free) - 1;
		lo[i] &= 255 - mask;
		hi[i] |= mask;
	}
	return [lo, hi];
}
function step(bytes, by) {
	bytes = [...bytes];
	for (let i = length(bytes) - 1; i >= 0; i--) {
		bytes[i] += by;
		if (bytes[i] >= 0 && bytes[i] <= 255) break;
		bytes[i] = by > 0 ? 0 : 255;
	}
	return bytes;
}
function selector(value, ports, proto, target) {
	return {ranges: map(value, (v) => map(bounds(v), hex)), proto, target,
		ports: ports ? map(split(ports, ','), (p) => map(split(p, '-'), (n) => +n)) : [[0, 65535]]};
}
function target_of(rules, addr, port, proto) {
	for (let e in rules)
		if ((!e.proto || e.proto == proto) &&
			length(filter(e.ports, (p) => port >= p[0] && port <= (p[1] ?? p[0]))) &&
			length(filter(e.ranges, (a) => length(a[0]) == length(addr) && addr >= a[0] && addr <= a[1]))) return e.target;
	return null;
}
let src = sprintf('%J', {outbounds: [{tag: 'proxy', protocol: 'socks'}, {tag: 'second', protocol: 'socks'}, {tag: 'xwrt-direct', protocol: 'freedom'}],
	routing: {balancers: [{tag: 'pool', selector: ['proxy', 'second']}]}});
for (let n = 0; n < configs; n++) {
	let text = '', lines = [], addrs = [], ports = [0, 443, 65535];
	for (let i = 4 + r(20); i >= 0; i--) {
		let wide = !r(8), v6 = r(2), near = r(2);
		let value = v6 ? sprintf('2001:db8:%x::%x', near ? 0 : r(65536), r(32)) : near ? '10.0.0.' + r(256) : join('.', [r(224), r(256), r(256), r(256)]);
		if (wide) value = v6 ? '::/0' : '0.0.0.0/0';
		else if (r(2)) value += '/' + (v6 ? near ? 120 + r(9) : r(129) : near ? 24 + r(9) : r(33));
		// The last line has a port: without one the policy has no order in the core.
		let port = i ? pick(['', '', '443', '80,443', '80-90', '85-500,8443', '1-65535']) : '443', proto = pick(['', 'tcp', 'udp']);
		let target = i ? pick(['direct', 'core', 'proxy', 'second', 'pool']) : 'proxy';
		text += value + ';' + port + (proto ? ';' + proto : '') + ' ' + target + '\n';
		text = replace(text, /; /, ' ');
		push(lines, selector([value], port, proto, target in ['direct', 'core'] ? null : target));
		let b = bounds(value);
		push(addrs, b[0], b[1], step(b[0], -1), step(b[1], 1), map(b[0], () => r(256)));
		for (let p in lines[-1].ports) push(ports, max(0, p[0] - 1), p[0], p[1] ?? p[0], min(65535, (p[1] ?? p[0]) + 1));
	}
	let config = gen.generate(src, {mode: 'core', mode_override: true, ports: {}, rules_file: 'rules', rules_remote: {}}, {parse: json, readfile: () => text}).config;
	// Rules for the other inbounds of a cut row do not see these packets.
	let rules = map(filter(config.routing.rules, (e) => substr(e.ruleTag ?? '', 0, 13) == 'xraywrt-rule-' && (!e.inboundTag || 'xraywrt-tproxy4' in e.inboundTag)),
		(e) => selector(e.ip, e.port, e.network, e.outboundTag ?? e.balancerTag));
	let samples = [];
	for (let bytes in addrs) { let addr = hex(bytes); push(samples, addr, addr, addr, addr); }
	for (let e in rules) for (let range in e.ranges) push(samples, ...range);
	for (let addr in samples) {
		let port = pick(ports), proto = pick(['tcp', 'udp']);
		let want = target_of(lines, addr, port, proto), got = target_of(rules, addr, port, proto);
		if (want != got) die(sprintf('%s port %d %s: %s, expected %s\n%s', addr, port, proto, got, want, text));
		checked++;
		if (want) routed++;
	}
}
if (routed * 4 < checked || routed * 10 > checked * 9) die(sprintf('one-sided sample: %d of %d packets routed\n', routed, checked));
print('ok\n');
UCODE
assert_eq ok "$(ucode "$tmpdir/first-match.uc" 60)" 'random ordered policies: the first matching line decides'
pass 'My rules: first match at every range edge'

# Scattered direct addresses before a port rule: one object per prefix bit took 208 MB for 3000.
scattered() { awk -v n="$1" 'BEGIN { for (i = 0; i < n; i++) { x = (i * 2654435 + 12345) % 16777216; printf "%d.%d.%d.%d\n", 11 + i % 100, int(x / 65536), int(x / 256) % 256, x % 256 } }'; }
printf '%s\n' 'https://list.test/scattered direct' '0.0.0.0/0;443;tcp proxy' >"$tmpdir/rules.txt"
scattered 3000 >"$tmpdir/scattered.txt"
(
	ulimit -v 49152
	gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/scattered\": \"$tmpdir/scattered.txt\"}"
	assert_eq 0 "$rc" "3000 scattered addresses must fit in 48 MiB: $errtxt"
)
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/scattered\": \"$tmpdir/scattered.txt\"}"
assert_eq 0 "$rc" "3000 scattered addresses: $errtxt"
core_test '3000 scattered addresses'
# 70000 neighbours, about a full list: no direct address is lost, all others stay on the rule.
awk 'BEGIN { for (i = 0; i < 70000; i++) printf "10.%d.%d.%d\n", int(i / 65536), int(i / 256) % 256, i % 256 }' >"$tmpdir/scattered.txt"
(
	ulimit -v 131072
	gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/scattered\": \"$tmpdir/scattered.txt\"}"
	assert_eq 0 "$rc" "70000 addresses must fit in 128 MiB: $errtxt"
	# 10.0.0.0 to 10.1.17.111 is direct: the rule goes on at 10.1.17.112.
	assert_eq '["0.0.0.0/5","8.0.0.0/7","10.1.17.112/28","10.1.17.128/25","10.1.18.0/23","10.1.20.0/22","10.1.24.0/21","10.1.32.0/19","10.1.64.0/18","10.1.128.0/17","10.2.0.0/15","10.4.0.0/14","10.8.0.0/13","10.16.0.0/12","10.32.0.0/11","10.64.0.0/10","10.128.0.0/9","11.0.0.0/8","12.0.0.0/6","16.0.0.0/4","32.0.0.0/3","64.0.0.0/2","128.0.0.0/1"]' "$(own_rules | jq -c '.[0].ip')" '70000 addresses are cut from the rule'
)
pass 'My rules: memory of a long direct list before a port rule'

# A direct list claims rows only of a later named run that can have addresses: a list of
# sites has none; a list with an IPv6 row (its first ':' where full: has it) or a typed address has.
printf '%s\n' 2001:db8::1 9.9.9.9 >"$tmpdir/direct-list.txt"
printf '%s\n' domain:a.example full:b.example >"$tmpdir/site-list.txt"
printf '%s\n' full:c.example 2001:db8::1 2001:db8::2 >"$tmpdir/mixed-list.txt"
remote="{\"https://list.test/direct\": \"$tmpdir/direct-list.txt\", \"https://list.test/sites\": \"$tmpdir/site-list.txt\", \"https://list.test/mixed\": \"$tmpdir/mixed-list.txt\"}"
sites_rule='{"domain":["domain:a.example","full:b.example"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-3"}'
gen_rules core $'https://list.test/direct direct\nhttps://list.test/sites proxy' ".rules_remote = $remote"
assert_eq "[$sites_rule]" "$(own_rules)" 'a direct list before a list of sites'
gen_rules core $'https://list.test/direct direct\nhttps://list.test/sites proxy\nhttps://list.test/mixed proxy' ".rules_remote = $remote"
assert_eq "[$sites_rule"',{"ip":["2001:db8::2"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-4"},{"domain":["full:c.example"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-5"}]' "$(own_rules)" 'a later list with addresses loses those of the direct list'
gen_rules core $'https://list.test/direct direct\nhttps://list.test/sites proxy\n9.9.9.9 second' ".rules_remote = $remote"
assert_eq "[$sites_rule]" "$(own_rules)" 'a later typed address of the direct list is claimed'
pass 'My rules: a direct list is read for later named addresses only'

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
	assert_eq '[{"ip":["1.2.3.0/24","2001:db8::/32","9.9.9.0/24","2001:db8:9::/48"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-1"},{"ip":["0.0.0.0/24"],"balancerTag":"pool","ruleTag":"xraywrt-rule-4"}]' "$(own_rules)" "$mode: address rules: typed and fetched entries of a tag run, none for direct and core; qualified rows of an old cache skipped"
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
assert_eq '[{"domain":["domain:a.test"],"outboundTag":"xwrt-direct","ruleTag":"xraywrt-rule-1"}]' "$(own_rules)" 'only valid explicit routes are emitted'
pass 'My rules: bad lines and unknown targets'

# direct and core are reserved targets: a provider tag of that name is no target, nor the direct exit.
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,{\"tag\":\"direct\",\"protocol\":\"vless\",\"settings\":{\"vnext\":[{\"address\":\"10.0.0.9\",\"port\":443,\"users\":[{\"id\":\"11111111-1111-1111-1111-111111111111\",\"encryption\":\"none\"}]}]}},{\"tag\":\"core\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"192.0.2.8\",\"port\":1}]}},$proxy_ob],\"routing\":{\"balancers\":[{\"tag\":\"core\",\"selector\":[\"proxy\"]}]},$sniffing}"
gen_rules fake-ip $'example.com direct\nexample.org core\nexample.net proxy'
assert_eq '[{"domain":["domain:example.com"],"outboundTag":"xwrt-direct","ruleTag":"xraywrt-rule-1"},{"domain":["domain:example.net"],"outboundTag":"proxy","ruleTag":"xraywrt-rule-3"}]' "$(own_rules)" 'a tag direct is no target or exit; core is no tag'
prof_has 'rules-target proxy'
prof_lacks 'rules-target direct'
prof_lacks 'rules-target core'
prof_has 'rules-reserved direct'
prof_has 'rules-reserved core'
core_test 'reserved tags'
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob]}"
gen_rules fake-ip 'example.com direct'
prof_lacks 'rules-reserved direct'
pass 'My rules: reserved targets'

# A null inbound is the provider's mistake for Xray to reject: a named-address rule must not crash on it.
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob],\"inbounds\":[null]}"
gen_rules fake-ip '1.2.3.4 proxy'
assert_eq '["xraywrt-rule-1"]' "$(own_rules | jq -c '[.[].ruleTag]')" 'named-address rule with a null inbound'
pass 'My rules: null inbound'

# Inbound scope, packet fallback and per-run expansion limits.
wan_outbounds='"outbounds":['"$direct_ob,$proxy_ob"']'
src_json "{\"dns\":{\"servers\":[$tagged_dns]},$wan_outbounds}"
for mode in fake-ip core; do
 gen_rules "$mode" $'resolver.test;443 proxy\nunqualified.test proxy'
 jq -e '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | .inboundTag] == [["xraywrt-tproxy4","xraywrt-tproxy6"],null]' <<<"$out" >/dev/null || fail "$mode qualified site inbound scope"
done
pass 'qualified domains apply only to packet inbounds'

awk 'BEGIN { for (i = 0; i < 10001; i++) printf "10.%d.%d.%d\n", int(i / 65536), int(i / 256) % 256, i % 256 }' >"$tmpdir/large"
printf '%s\n' 'https://list.test/large;443;udp proxy' '10.0.0.1;443;udp direct' >"$tmpdir/rules.txt"
printf '{"https://list.test/large":"%s/large"}\n' "$tmpdir" >"$tmpdir/remote.json"
for mode in fake-ip core; do
 gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/large\": \"$tmpdir/large\"}"
 assert_eq 0 "$rc" "$mode large generation"
 jq -e '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-"))] | length == 0' <<<"$out" >/dev/null || fail "$mode oversized Xray run skipped"
 prof_has 'warn My rules: the rule "proxy" has more than 10000 addresses and is skipped'
done
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/packet"
assert_eq 'direct;ip;10.0.0.1;443;udp' "$(cat "$tmpdir/packet")" "oversized nft run skipped, later direct retained"
printf '%s\n' 'https://list.test/large;443;udp proxy' >"$tmpdir/rules.txt"
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/packet"
assert_true 'oversized-only policy disables legacy fallback' test -s "$tmpdir/packet"
pass 'oversized named run skipped by both renderers'
printf '%s\n' 'https://list.test/large proxy' >"$tmpdir/rules.txt"
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/packet"
grep -q '^# skipped oversized run$' "$tmpdir/packet" || fail 'a list of 10001 rows alone must be skipped'
head -10000 "$tmpdir/large" >"$tmpdir/exact"
printf '{"https://list.test/large":"%s/exact"}\n' "$tmpdir" >"$tmpdir/exact.json"
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/exact.json" >"$tmpdir/packet"
assert_eq '' "$(cat "$tmpdir/packet")" 'a list of exactly 10000 rows is not skipped'
pass 'packet-addresses limit boundary'
printf '{damaged' >"$tmpdir/damaged.json"
printf '%s\n' '203.0.113.1 proxy' >"$tmpdir/rules.txt"
for runtime in damaged missing; do
 printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/$runtime.json" >"$tmpdir/packet" || fail "nothing to do must not read a $runtime runtime config"
 assert_eq '' "$(cat "$tmpdir/packet")" "nothing to do with a $runtime runtime config"
done
printf '%s\n' '203.0.113.1;443;udp proxy' >"$tmpdir/rules.txt"
if printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/damaged.json" >/dev/null 2>&1; then fail 'ports need sniffing: a damaged runtime config must fail'; fi
pass 'packet-addresses reads the runtime config only when needed'
printf '%s\n' 'https://list.test/large;443;udp proxy' 'https://list.test/large;443;udp direct' >"$tmpdir/rules.txt"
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

src_json '{"dns":{"servers":['"$tagged_dns"']},"inbounds":[{"tag":"provider","protocol":"socks","port":1081,"sniffing":{"enabled":true,"destOverride":["http","tls"]}}],'"$wan_outbounds}"
printf '%s\n' '203.0.113.8;443;tcp proxy' '203.0.113.9;443;udp proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\""
jq -e '[.routing.rules[] | select(.outboundTag == "proxy") | .ip[]?] | (index("203.0.113.8") == null and index("203.0.113.9") != null)' <<<"$out" >/dev/null || fail 'sniff-overridden named TCP skipped, safe UDP retained'
prof_has 'warn My rules: qualified named address selectors incompatible with sniffing are skipped'
pass 'sniff-overridden named TCP skipped, safe UDP retained'
# Uppercase overrides and partially filtered cached URLs must leave fallback tuples eligible.
src_json '{"dns":{"servers":['"$tagged_dns"']},"inbounds":[{"tag":"provider","protocol":"socks","port":1081,"sniffing":{"enabled":true,"destOverride":["TLS"]}}],'"$wan_outbounds}"
printf '203.0.113.10\n' >"$tmpdir/mixed-tcp"
printf '203.0.113.11\n' >"$tmpdir/mixed-udp"
printf '%s\n' 'https://list.test/tcp;443;tcp proxy' 'https://list.test/udp;443;udp proxy' 'https://list.test/tcp;443;tcp direct' >"$tmpdir/rules.txt"
printf '{"https://list.test/tcp":"%s/mixed-tcp","https://list.test/udp":"%s/mixed-udp"}\n' "$tmpdir" "$tmpdir" >"$tmpdir/remote.json"
gen "$tmpdir/src.json" ".rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $(cat "$tmpdir/remote.json")"
jq -e '[.routing.rules[] | select(.outboundTag == "proxy") | .ip[]?] | index("203.0.113.10") == null and index("203.0.113.11") != null' <<<"$out" >/dev/null || fail 'uppercase TLS filters only TCP'
grep -qx 'rules-sniff-skipped-target proxy' <<<"$prof" || fail 'profile identifies affected target'
core_test 'uppercase TLS'
printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" >"$tmpdir/packet"
grep -q '^direct;ip;203.0.113.10;443;tcp$' "$tmpdir/packet" || fail 'filtered URL tuple permits direct fallback'
pass 'uppercase sniffing and partial URL fallback'

# Sniff-incompatible rows do not consume the named-run limit.
awk 'BEGIN { for (i = 0; i < 10000; i++) printf "10.%d.%d.%d\n", int(i / 65536), int(i / 256) % 256, i % 256 }' >"$tmpdir/mixed-limit"
printf '%s\n' 'https://list.test/mixed-limit;443;tcp proxy' 'https://list.test/udp;443;udp proxy' >"$tmpdir/rules.txt"
printf '203.0.113.200\n' >"$tmpdir/mixed-udp"
printf '{"https://list.test/mixed-limit":"%s/mixed-limit","https://list.test/udp":"%s/mixed-udp"}\n' "$tmpdir" "$tmpdir" >"$tmpdir/remote.json"
for mode in fake-ip core; do
 gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $(cat "$tmpdir/remote.json")"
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
# One more read: list_sites reads each cache once for its sites.
assert_eq 4 "$(ucode "$tmpdir/read-count.uc")" 'identical URL selectors read once per run, distinct selectors and later runs read again'
pass 'URL selector reads deduplicated per run'

gen_rules core 'recognized.example direct'
prof_has 'sniff tls'
prof_lacks 'warn direct domains ignored: the provider config has no sniffing'
jq -e '[.routing.rules[] | select(.outboundTag == "xwrt-direct") | .domain[]?] | index("domain:recognized.example") != null' <<<"$out" >/dev/null || fail 'uppercase TLS recognizes bare direct site'
jq -e '[.inbounds[] | select(.tag == "provider") | .sniffing.destOverride] == [["TLS"]]' <<<"$out" >/dev/null || fail 'provider sniffing is unchanged'
pass 'uppercase sniff profile recognizes direct sites without mutating provider'

# Exactly 10,000 distinct admissible tuples remain valid; 10,001 stop expansion.
cat >"$tmpdir/cap-boundary.uc" <<'UCODE'
let gen = loadfile(getenv('XRAYWRT_LIB_DIR') + '/xray-config.uc')();
let entries = [];
for (let i = 0; i < 10001; i++) push(entries, sprintf('10.%d.%d.%d', int(i / 65536), int(i / 256) % 256, i % 256));
let reads = 0;
let remote = {'https://list.test/a': 'a', 'https://list.test/b': 'b'};
let text = 'https://list.test/a;443;udp proxy\nhttps://list.test/b;443;udp proxy\n';
let exact = gen.rule_packet_addresses(text, ['proxy'], remote, (p) => { reads++; return p == 'a' ? join('\n', slice(entries, 0, 10000)) : entries[0]; }, null);
// list_sites reads a and b once each before expansion.
if (length(exact) != 10000 || reads != 4) die('exact cap or duplicate handling failed\n');
reads = 0;
let over = gen.rule_packet_addresses(text, ['proxy'], remote, (p) => { reads++; return join('\n', entries); }, null);
if (reads != 3 || length(filter(over, (row) => row[0] == 'proxy'))) die('cap did not stop before next URL\n');
print('ok\n');
UCODE
assert_eq ok "$(ucode "$tmpdir/cap-boundary.uc")" 'unique cap boundary and early stop'
pass 'unique cap boundary and early stop'

# Fetched lists may hold sites (lists.sh lists_site_rows): each acts as if typed on
# the link's line, after the list's addresses.
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob],$sniffing}"
printf '%s\n' 203.0.113.5 'domain:example.com' 'full:www.example.org' 'keyword:video' 'regexp:^cdn[0-9]+\.example$' '2001:db8::/32' 'geosite:youtube' 'not a site' >"$tmpdir/sites.txt"
printf '%s\n' 203.0.113.5 '2001:db8::/32' >"$tmpdir/addrs.txt"
printf '%s\n' 'domain:direct.example' >"$tmpdir/direct-sites.txt"
awk 'BEGIN { for (i = 0; i < 10001; i++) printf "domain:s%d.example\n", i }' >"$tmpdir/many.txt"
# list_gen <mode> <rules text> [extra jq filter]
list_gen() {
	printf '%s\n' "$2" >"$tmpdir/rules.txt"
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"$1\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/sites\": \"$tmpdir/sites.txt\", \"https://list.test/addrs\": \"$tmpdir/addrs.txt\", \"https://list.test/direct\": \"$tmpdir/direct-sites.txt\", \"https://list.test/many\": \"$tmpdir/many.txt\"} ${3:+| $3}"
	assert_eq 0 "$rc" "$1: $errtxt"
}
for mode in fake-ip core; do
 for target in proxy direct core; do
  list_gen "$mode" $'a.test proxy\nhttps://list.test/sites '"$target"$'\nb.test core'
  listed="$out"
  list_gen "$mode" $'a.test proxy\nhttps://list.test/addrs '"$target"$'\nexample.com '"$target"$'\nfull:www.example.org '"$target"$'\nkeyword:video '"$target"$'\nregexp:^cdn[0-9]+\\.example$ '"$target"$'\nb.test core'
  assert_eq "$out" "$listed" "$mode $target: list sites give the config of typed sites"
 done
 [ "$mode" = core ] || assert_true "$mode: list sites reach FakeDNS" grep -qF 'domain:example.com' <<<"$(dns_servers)"
 core_test "$mode list sites"
done
list_gen fake-ip 'https://list.test/sites;443;tcp proxy'
assert_eq '[{"domain":["domain:example.com","full:www.example.org","keyword:video","regexp:^cdn[0-9]+\\.example$"],"inboundTag":["xraywrt-tproxy4","xraywrt-tproxy6"],"outboundTag":"proxy","port":"443","network":"tcp"}]' \
 "$(own_rules | jq -c '[.[] | select(.domain) | del(.ruleTag)]')" 'list sites take the qualifiers of the link'
list_gen fake-ip $'https://list.test/sites;443 core\nhttps://list.test/sites;8443 core'
assert_eq '[]' "$(own_rules | jq -c '[.[] | select(.domain)]')" 'a qualified link to core takes no sites'
assert_false 'no DNS copies of skipped list sites' grep -qF 'example.com' <<<"$(dns_servers)"
assert_eq 2 "$(grep -c '^warn .*rules_list_sites_core' <<<"$prof")" 'one warning per list, not per site'
prof_has 'warn My rules: line 1: the sites of this list are skipped; for sites with ports or a protocol, add direct or a named target'
list_gen fake-ip $'typed.example proxy\nhttps://list.test/many proxy'
assert_eq 10000 "$(own_rules | jq '[.[] | .domain // [] | .[]] | length')" 'list sites count towards the site limit'
assert_eq 1 "$(grep -c '^warn .*rules_limit' <<<"$prof")" 'the limit is reported once'
jq '.xraywrt = {locked: ["rules"]}' "$tmpdir/src.json" >"$tmpdir/locked.json"
printf '%s\n' 'https://list.test/sites proxy' 'https://list.test/direct direct' >"$tmpdir/rules.txt"
gen "$tmpdir/locked.json" ".from_subscription = true | .mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/sites\": \"$tmpdir/sites.txt\", \"https://list.test/direct\": \"$tmpdir/direct-sites.txt\"}"
assert_eq 0 "$rc" "locked rules: $errtxt"
assert_eq '[["domain:direct.example"]]' "$(own_rules | jq -c '[.[] | .domain]')" 'locked rules take only the sites of direct lists'
pass 'My rules: sites of fetched lists'

# Site rows never reach the packet policy.
printf '%s\n' '203.0.113.6' 'domain:example.com' 'keyword:video' 'include:other' >"$tmpdir/sel-sites.txt"
printf '%s\n' '203.0.113.6' >"$tmpdir/sel-addrs.txt"
printf '%s\n' 'https://list.test/sel;443;udp proxy' 'example.net direct' 'https://list.test/sel;443;udp direct' >"$tmpdir/rules.txt"
for cache in sel-sites sel-addrs; do
 printf '{"https://list.test/sel":"%s/%s.txt"}\n' "$tmpdir" "$cache" >"$tmpdir/remote.json"
 printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" >"$tmpdir/$cache.packet"
done
assert_eq 'proxy;ip;203.0.113.6;443;udp' "$(cat "$tmpdir/sel-sites.packet")" 'packet policy of a list with sites'
assert_true 'site rows do not change the packet policy' cmp -s "$tmpdir/sel-sites.packet" "$tmpdir/sel-addrs.packet"
pass 'list sites stay out of the packet policy'

# include: rows are not followed: one warning per list, nothing else.
printf '%s\n' 'domain:example.com' 'include:other' 'include:more' >"$tmpdir/inc.txt"
printf '%s\n' 'https://user@list.test:8443/inc proxy' 'https://user@list.test:8443/inc;443 direct' 'https://list.test/sites proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://user@list.test:8443/inc\": \"$tmpdir/inc.txt\", \"https://list.test/sites\": \"$tmpdir/sites.txt\"}"
assert_eq 0 "$rc" "include rows: $errtxt"
assert_eq 1 "$(grep -c '^warn .*rules_list_include' <<<"$prof")" 'one include warning per list'
prof_has 'warn The list on line 1 (list.test) refers to other lists (include:). They are not read, so the list is incomplete.'
assert_true 'the warning carries the line and the host for the page' grep -qF ' [E:rules_list_include|1|list.test]' <<<"$prof"
assert_false 'include rows reach neither rules nor DNS' grep -q 'include\|other' <<<"$(jq -c '.routing, .dns' <<<"$out")"
assert_eq '["domain:example.com","domain:example.com"]' "$(own_rules | jq -c '[.[] | select(.outboundTag == "proxy") | .domain[]?] | map(select(. == "domain:example.com"))')" 'the rows of the list itself are applied, and the same row of the next list'
core_test 'include rows'
printf '%s\n' 'domain:example.com' >"$tmpdir/inc.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://user@list.test:8443/inc\": \"$tmpdir/inc.txt\", \"https://list.test/sites\": \"$tmpdir/sites.txt\"}"
assert_false 'the warning goes once the list stops including' grep -q 'rules_list_include' <<<"$prof"
pass 'My rules: include rows warn once per list'

# Sites are written as typed (group_rule_runs): subdomains, full: rows, repeats
# and later lines of a site with another target all stay.
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob,$second_ob],$sniffing}"
domains() { own_rules | jq -c '[.[] | [.outboundTag // "-", .domain]]'; }
gen_rules fake-ip $'example.com proxy\na.example.com proxy\nfull:example.com proxy\nexample.com proxy\nexample.com direct'
assert_eq '[["proxy",["domain:example.com","domain:a.example.com","full:example.com","domain:example.com"]],["xwrt-direct",["domain:example.com"]]]' "$(domains)" 'subdomains, full rows, a repeat and a later target stay'
assert_eq '[{"address":"fakedns","domains":["domain:example.com","domain:a.example.com","full:example.com","domain:example.com"],"skipFallback":true},{"address":"192.0.2.54","tag":"xwrt-dns-to-proxy","domains":["domain:example.com","domain:a.example.com","full:example.com","domain:example.com"],"skipFallback":true,"finalQuery":true},{"address":"192.0.2.53","tag":"xwrt-dns-to-direct","domains":["domain:example.com"],"skipFallback":true,"finalQuery":true},"fakedns",'"$dns_d,$dns_p]" "$(dns_servers)" 'and get DNS copies'
# Every ordered pair of targets of one site generates a config the core accepts.
for mode in fake-ip core; do for first in core direct proxy; do for second in core direct proxy second; do
	[ "$first" != "$second" ] || continue
	gen_rules "$mode" "example.com $first"$'\n'"example.com $second"
	core_test "$mode: example.com $first, then $second"
done; done; done
gen_rules fake-ip $'example.com core\nexample.com second'
assert_eq '[["second",["domain:example.com"]]]' "$(domains)" 'a later server line of a core site has its rule'
awk 'BEGIN { for (i = 0; i < 10000; i++) printf "domain:s%d.example.com\n", i; print "domain:example.com" }' >"$tmpdir/subs.txt"
printf '%s\n' 'https://list.test/subs proxy' 'tail.example direct' >"$tmpdir/rules.txt"
started=$SECONDS
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/subs\": \"$tmpdir/subs.txt\"}"
assert_eq 0 "$rc" "subdomains and their parent: $errtxt"
[ $((SECONDS - started)) -lt 20 ] || fail "10001 sites took $((SECONDS - started)) s"
assert_eq '[10000,"domain:s0.example.com",false]' "$(own_rules | jq -c '[.[] | .domain // [] | .[]] | [length, .[0], any(. == "domain:example.com")]')" '10000 subdomains fill the site limit, their parent is over it'
prof_has 'warn My rules has more than 10000 sites, the rest is ignored'
core_test 'subdomains and their parent'
(
	ulimit -v 49152
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/subs\": \"$tmpdir/subs.txt\"}"
	assert_eq 0 "$rc" "10001 list sites must fit in 48 MiB: $errtxt"
)
pass 'My rules: sites are written as typed'

# A 1 MiB list of short names (list_sites reads FAKE_LIMIT rows): read up to the bound, the rest is over the site limit.
awk 'BEGIN { for (i = 0; size < 1048576; i++) { l = sprintf("domain:n%x.ru", i); print l; size += length(l) + 1 } }' >"$tmpdir/short.txt"
printf '%s\n' 'https://list.test/short proxy' >"$tmpdir/rules.txt"
printf '{"https://list.test/short": "%s"}\n' "$tmpdir/short.txt" >"$tmpdir/remote.json"
(
	ulimit -v 49152
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $(cat "$tmpdir/remote.json")"
	assert_eq 0 "$rc" "a 1 MiB list must fit in 48 MiB: $errtxt"
	assert_eq 10000 "$(own_rules | jq '[.[] | .domain // [] | .[]] | length')" 'the first sites of a big list apply'
	assert_eq 1 "$(grep -c '^warn .*rules_limit' <<<"$prof")" 'a big list reports the site limit'
	printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" >/dev/null ||
		fail 'packet addresses of a 1 MiB list must fit in 48 MiB'
)
# A link that cannot take sites reads only up to the first one: 16 such lists
# read in full took 25 MB.
: >"$tmpdir/rules.txt"
remote='{}'
for i in $(seq 16); do
	cp "$tmpdir/short.txt" "$tmpdir/short$i.txt"
	printf 'https://list.test/short%s;443 core\n' "$i" >>"$tmpdir/rules.txt"
	remote="$(jq -c --arg url "https://list.test/short$i" --arg path "$tmpdir/short$i.txt" '.[$url] = $path' <<<"$remote")"
done
printf '%s\n' "$remote" >"$tmpdir/remote.json"
(
	ulimit -v 16384
	gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $remote"
	assert_eq 0 "$rc" "1 MiB lists to core with ports must fit in 16 MiB: $errtxt"
	assert_eq 16 "$(grep -c '^warn .*rules_list_sites_core' <<<"$prof")" 'each core link with ports says its sites are skipped'
	printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" >/dev/null ||
		fail 'packet addresses of 1 MiB lists to core with ports must fit in 16 MiB'
)
# A later link to the same list still reads its sites.
printf '%s\n' 'https://list.test/short1;443 core' 'https://list.test/short1 proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $remote"
assert_eq 10000 "$(own_rules | jq '[.[] | .domain // [] | .[]] | length')" 'a list first linked to core with ports is read again in full'
# Without a direct outbound, direct lines are skipped before their lists are read.
awk 'BEGIN { for (i = 0; i < 15000; i++) printf "domain:d%d.ru\n", i }' >"$tmpdir/direct.txt"
awk 'BEGIN { for (i = 0; i < 8000; i++) printf "domain:p%d.com\n", i }' >"$tmpdir/proxy.txt"
printf '%s\n' 'https://list.test/direct direct' 'https://list.test/proxy proxy' >"$tmpdir/rules.txt"
printf '{"https://list.test/direct": "%s", "https://list.test/proxy": "%s"}\n' "$tmpdir/direct.txt" "$tmpdir/proxy.txt" >"$tmpdir/remote.json"
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$proxy_ob],$sniffing}"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $(cat "$tmpdir/remote.json")"
assert_eq 0 "$rc" "skipped direct list: $errtxt"
prof_has 'skip-direct 1'
assert_eq 8000 "$(own_rules | jq '[.[] | .domain // [] | .[]] | length')" 'all proxy sites apply after a skipped direct list'
assert_false 'no site limit warning after a skipped direct list' grep -q rules_limit <<<"$prof"
pass 'My rules: a big list is bounded'

# Caches come from lists.sh lists_site_rows: it keeps as many site rows as
# list_sites reads (FAKE_LIMIT and one more), so the cut is the same.
# Exact repeats count toward the limit.
src_json "{\"dns\":{\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob],$sniffing}"
site_rows() (load_modules constants.sh lists.sh; lists_site_rows "$1")
list_limit=$(sed -n 's/^RULES_SITES_LIMIT="\(.*\)"$/\1/p' "$XRAYWRT_LIB_DIR/constants.sh")
{
	awk -v n=$((list_limit - 1)) 'BEGIN { while (n--) print "same.example" }'
	printf '%s\n' last.example cut.example never.example
} >"$tmpdir/tie-body.txt"
site_rows "$tmpdir/tie-body.txt" >"$tmpdir/tie.txt"
assert_eq domain:cut.example "$(tail -n 1 "$tmpdir/tie.txt")" 'the cache keeps one row past the site limit'
printf '%s\n' 'https://list.test/tie proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/tie\": \"$tmpdir/tie.txt\"}"
assert_eq 0 "$rc" "tie: $errtxt"
assert_eq "[$list_limit,\"domain:last.example\"]" "$(own_rules | jq -c '[.[].domain[]] | [length, .[-1]]')" 'the last row read applies, the next is over the limit'
assert_eq 1 "$(grep -c '^warn .*rules_limit' <<<"$prof")" 'the cut list reports the site limit'
# A list is stored as validated: the config is that of typed sites.
printf '%s\n' Example.COM full:www.b.example keyword:video 'regexp:^cdn[0-9]+\.example$' 'domain:a.example' >"$tmpdir/plain-body.txt"
site_rows "$tmpdir/plain-body.txt" >"$tmpdir/plain.txt"
list_gen fake-ip 'https://list.test/sites proxy' ".rules_remote[\"https://list.test/sites\"] = \"$tmpdir/plain.txt\""
listed="$(domains; dns_servers)"
gen_rules fake-ip $'example.com proxy\nfull:www.b.example proxy\nkeyword:video proxy\nregexp:^cdn[0-9]+\\.example$ proxy\na.example proxy'
assert_eq "$(domains; dns_servers)" "$listed" 'a list gives the rules and DNS of its sites typed'
# A damaged cache: rows that lists_site_rows would not write are dropped, the rest
# holds only host name characters, which the core accepts.
printf 'domain:Upper.example\ndomain:sp ace.example\nfull:a:b.example\ndomain:\nfull:\nregexp:\nkeyword:sp ace\ndomain:\001bin.example\nnone:x.example\nok.example\ndomain:-odd-.example\nfull:1234\nkeyword:ok\ndomain:fine.example\n' >"$tmpdir/damaged.txt"
printf '%s\n' 'https://list.test/damaged proxy' >"$tmpdir/rules.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/damaged\": \"$tmpdir/damaged.txt\"}"
assert_eq 0 "$rc" "damaged cache: $errtxt"
assert_eq '[["proxy",["domain:-odd-.example","full:1234","keyword:ok","domain:fine.example"]]]' "$(domains)" 'only rows of host name characters apply'
core_test 'damaged cache'
# An address row is read up to a NUL, as the old regexp did.
printf '1.2.3.4/24\000x\n5.6.7.8\000x/24\n' >"$tmpdir/damaged.txt"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"fake-ip\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = {\"https://list.test/damaged\": \"$tmpdir/damaged.txt\"}"
assert_eq '["1.2.3.4/24","5.6.7.8"]' "$(own_rules | jq -c '.[0].ip')" 'damaged cache: address rows with NUL'
pass 'My rules: list caches as lists.sh writes them'

# Core without sniffing ignores direct sites: a later line of the same site applies.
src_json "{\"dns\":{\"servers\":[{\"address\":\"192.0.2.53\",\"tag\":\"xwrt-dns-to-proxy\"},$dns_d]},\"outbounds\":[$direct_ob,$proxy_ob]}"
gen_rules core $'example.com direct\nexample.com proxy'
prof_has 'warn direct domains ignored: the provider config has no sniffing'
assert_eq '[["proxy",["domain:example.com"]]]' "$(domains)" 'a later line of an ignored direct site keeps its rule'
assert_eq '[{"address":"192.0.2.53","tag":"xwrt-dns-to-proxy","domains":["domain:example.com"],"skipFallback":true,"finalQuery":true},{"address":"192.0.2.53","tag":"xwrt-dns-to-proxy"},'"$dns_d]" "$(dns_servers)" 'and its proxy-DNS copy'
# They still end an address run, in the config and the packet policy alike.
awk 'BEGIN { for (i = 0; i < 6000; i++) printf "10.0.%d.%d\n", int(i / 256), i % 256 }' >"$tmpdir/half.txt"
printf '%s\n' 'https://list.test/half proxy' 'x.example direct' 'https://list.test/half;443 proxy' >"$tmpdir/rules.txt"
printf '{"https://list.test/half": "%s"}\n' "$tmpdir/half.txt" >"$tmpdir/remote.json"
gen "$tmpdir/src.json" ".mode_override = true | .mode = \"core\" | .rules_file = \"$tmpdir/rules.txt\" | .rules_remote = $(cat "$tmpdir/remote.json")"
assert_eq 2 "$(own_rules | jq '[.[] | select(.ip)] | length')" 'two runs of 6000 addresses apply'
assert_eq 12000 "$(printf 'proxy\n' | xraywrt-json rules packet-addresses "$tmpdir/rules.txt" "$tmpdir/remote.json" "$tmpdir/out.json" | wc -l)" 'the packet policy has the same two runs'
pass 'My rules: direct sites ignored without sniffing take no later line'

# A loopback outbound routes its flows again under its inboundTag: My rules without an
# inboundTag of their own get the tagged inbounds and DNS tags, never the loopback's.
loop_ob='{"tag":"loop","protocol":"Loopback","settings":{"inboundTag":"re-loop"}}'
loop_src() { src_json "{\"dns\":{$1\"servers\":[$tagged_dns]},\"outbounds\":[$direct_ob,$proxy_ob,$loop_ob],\"routing\":{\"balancers\":[{\"tag\":\"pool\",\"selector\":[\"loop\"]}],\"rules\":[{\"inboundTag\":[\"re-loop\"],\"outboundTag\":\"proxy\"}]},$sniffing}"; }
mine() { jq -c '[.routing.rules[] | select((.ruleTag // "") | startswith("xraywrt-rule-")) | {inboundTag, to: (.outboundTag // .balancerTag), port}]' <<<"$out"; }
rules_text=$'a.test loop\nb.test pool\n198.51.100.1 loop\n198.51.100.2;443;tcp loop\nc.test;443 pool'
loop_src ''
gen_rules fake-ip "$rules_text"
sources='["in","xraywrt-tproxy4","xraywrt-tproxy6","xraywrt-fakeip-direct","xraywrt-fakeip-direct6","xraywrt-dns-in","xwrt-dns-to-proxy","xwrt-dns-to-direct"]'
tproxy='["xraywrt-tproxy4","xraywrt-tproxy6"]'
assert_eq "[{\"inboundTag\":$sources,\"to\":\"loop\",\"port\":null},{\"inboundTag\":$sources,\"to\":\"pool\",\"port\":null},{\"inboundTag\":$sources,\"to\":\"loop\",\"port\":null},{\"inboundTag\":$tproxy,\"to\":\"loop\",\"port\":\"443\"},{\"inboundTag\":$tproxy,\"to\":\"pool\",\"port\":\"443\"}]" "$(mine)" 'loopback: sites, a group and addresses skip the loopback inbound'
assert_eq '{"inboundTag":["re-loop"],"outboundTag":"proxy"}' "$(jq -c '.routing.rules[-1]' <<<"$out")" 'loopback: the provider rule is kept'
core_test 'loopback: sources'
# The DNS client's tag is a source too; without the loopback nothing changes.
loop_src '"tag":"dns-client",'
gen_rules fake-ip "$rules_text"
assert_eq "[\"dns-client\",${sources#[}" "$(mine | jq -c '.[0].inboundTag')" 'loopback: the DNS tag is a source'
cp "$tmpdir/out.json" "$tmpdir/with-loop.json"
socks_loop='{"tag":"loop","protocol":"socks","settings":{"servers":[{"address":"192.0.2.3","port":1080}]}}'
src_json "$(jq -c --argjson ob "$socks_loop" '.outbounds[2] = $ob' "$tmpdir/src.json")"
gen_rules fake-ip "$rules_text"
assert_eq "[{\"inboundTag\":null,\"to\":\"loop\",\"port\":null},{\"inboundTag\":null,\"to\":\"pool\",\"port\":null},{\"inboundTag\":null,\"to\":\"loop\",\"port\":null},{\"inboundTag\":$tproxy,\"to\":\"loop\",\"port\":\"443\"},{\"inboundTag\":$tproxy,\"to\":\"pool\",\"port\":\"443\"}]" "$(mine)" 'no loopback: My rules keep no inboundTag'
assert_eq "$(jq -c '.routing.rules[] |= del(select((.ruleTag // "") | startswith("xraywrt-rule-")) | select(.port == null) | .inboundTag) | .routing' "$tmpdir/with-loop.json")" "$(jq -c .routing <<<"$out")" 'no loopback: the other rules are the same'
pass 'My rules: flows a loopback routes again skip them'

# Lines that did not make it into the config are named for the result of a save (lists_apply):
# how many, and the first five with number, text and the code of their warning.
skipped() { sed -n 's/^skipped-rules //p' <<<"$prof" | jq -c "${1:-.}"; }
brief='[.count] + [.rows[] | "\(.line) \(.code)"]'
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"servers\":[\"fakedns\",{\"address\":\"192.0.2.54\",\"tag\":\"xwrt-dns-to-proxy\"}]},$sniffing}"
gen_rules fake-ip $'# comment\na.test direct\nb.test proxy\n9.9.9.9 direct'
assert_eq '{"count":1,"rows":[{"line":2,"code":"rules_direct_tags","text":"a.test direct"}]}' "$(skipped)" 'a direct site without its DNS server'
gen_rules fake-ip $'a.test gone\nb..test\nc.test direct\nb.test proxy\nc.test;443\nd.test direct\ne.test direct'
assert_eq '[6,"1 rules_target_missing","2 rule_ignored","3 rules_direct_tags","5 rule_ignored","6 rules_direct_tags"]' "$(skipped "$brief")" 'every kind of line, in line order'
gen_rules fake-ip "$(seq 1 3000 | sed 's/.*/s&.test direct/')"
assert_eq '[3000,1,5]' "$(skipped '[.count, .rows[0].line, .rows[-1].line]')" 'thousands of lines: a count and five rows'
[ "$(skipped | wc -c)" -lt 500 ] || fail 'the record of thousands of lines is small'
gen_rules fake-ip "$(printf 'b.\177.\001"\\test%0600d direct' 0)"
assert_eq 1 "$(skipped .count)" 'control bytes and quotes do not break the record'
[ "$(skipped | wc -c)" -lt 700 ] || fail 'a long line is cut'
gen_rules fake-ip $'b.test proxy\n9.9.9.9 direct\n1.1.1.1'
assert_eq '' "$(skipped)" 'nothing skipped, no record'
# One link is one line, whatever its list holds.
printf '%s\n' domain:x.test domain:y.test 9.9.9.8 >"$tmpdir/skip-list.txt"
gen_rules fake-ip $'https://list.test/skip direct\nz.test proxy' ".rules_remote = {\"https://list.test/skip\": \"$tmpdir/skip-list.txt\"}"
assert_eq '[1,"1 rules_direct_tags"]' "$(skipped "$brief")" 'a link whose sites are skipped'
src_json "{\"outbounds\":[$proxy_ob],\"dns\":{\"servers\":[$tagged_dns]},$sniffing}"
gen_rules fake-ip $'a.test proxy\nb.test direct\n9.9.9.9 direct'
assert_eq '[2,"2 direct_missing","3 direct_missing"]' "$(skipped "$brief")" 'no direct exit'
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"servers\":[$tagged_dns]}}"
gen_rules core $'a.test proxy\nb.test direct'
assert_eq '[1,"2 direct_no_sniffing"]' "$(skipped "$brief")" 'core without sniffing'
gen_rules fake-ip "$(seq 1 10003 | sed 's/.*/s&.test proxy/')"
assert_eq '[3,"10001 rules_limit","10002 rules_limit","10003 rules_limit"]' "$(skipped "$brief")" 'lines past the site limit'
awk 'BEGIN { for (i = 0; i <= 10000; i++) printf "10.%d.%d.%d\n", i / 65536, i / 256 % 256, i % 256 }' >"$tmpdir/skip-list.txt"
gen_rules fake-ip $'9.9.9.9 direct\nhttps://list.test/skip proxy' ".rules_remote = {\"https://list.test/skip\": \"$tmpdir/skip-list.txt\"}"
assert_eq '[1,"2 rules_too_large"]' "$(skipped "$brief")" 'an oversized list'
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"servers\":[$tagged_dns]},\"inbounds\":[{\"tag\":\"provider\",\"protocol\":\"socks\",\"port\":1081,\"sniffing\":{\"enabled\":true,\"destOverride\":[\"http\",\"tls\"]}}]}"
gen_rules core $'203.0.113.8;443;tcp proxy\n203.0.113.9;443;udp proxy'
assert_eq '[1,"1 rules_sniff_override"]' "$(skipped "$brief")" 'a TCP line that sniffing overrides; the UDP line is used'
# Bytes that are no UTF-8 survive the profile and the merge into the result of the save.
src_json "{\"outbounds\":[$direct_ob,$proxy_ob],\"dns\":{\"servers\":[$tagged_dns]},$sniffing}"
gen_rules fake-ip "$(printf 'b.\377test direct')"
printf '%s\n' "$prof" >"$tmpdir/utf8.profile"
result="$(PROFILE_FILE="$tmpdir/utf8.profile"; load_modules constants.sh helpers.sh xray-config.sh; PROFILE_FILE="$tmpdir/utf8.profile"
	echo '{"changed":true}' | xraywrt-json merge object --argjson skipped "$(profile_get skipped-rules)")"
assert_eq '[true,1,1]' "$(jq -c '[.changed, .skipped.count, .skipped.rows[0].line]' <<<"$result")" 'invalid UTF-8 in a skipped line'
printf '%s' "$result" | iconv -f UTF-8 -t UTF-8 >/dev/null || fail 'the result is valid UTF-8'
pass 'My rules: skipped lines are named'
