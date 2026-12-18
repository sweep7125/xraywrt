#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"
printf 'example.com direct\n' >"$tmpdir/rules.txt"
filter='.mode_override = true | .mode = "fake-ip" | .rules_file = "'"$tmpdir"'/rules.txt"'
for strategy in ForceIP ForceIPv4 ForceIPv6; do
 src_json '{"outbounds":[{"tag":"proxy","protocol":"vless"},{"tag":"DiReCt","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"'"$strategy"'"}}}],"dns":{"servers":[{"address":"fakedns","domains":["domain:a.test"]},"localhost"]}}'
 gen "$tmpdir/src.json" "$filter"
 assert_eq 0 "$rc" "generation: $errtxt"
 assert_eq DiReCt "$(jq -r '.routing.rules[] | select(.inboundTag == ["xraywrt-fakeip-direct","xraywrt-fakeip-direct6"]) | .outboundTag' <<<"$out")" 'fakeip uses provider'
 assert_eq DiReCt "$(jq -r '.routing.rules[] | select(.ruleTag == "xraywrt-rule-1") | .outboundTag' <<<"$out")" 'personal rule uses provider'
 assert_eq xraywrt-direct "$(jq -r '.routing.rules[] | select(.inboundTag == ["xraywrt-dns-internal"] and .port == 53) | .outboundTag' <<<"$out")" 'bootstrap retains fallback'
done
pass 'provider DIRECT reuse'
# Target strategy overrides legacy freedom, which overrides socket strategy.
for row in \
 '{"targetStrategy":"ForceIPv4","settings":{"domainStrategy":"UseIP"},"streamSettings":{"sockopt":{"domainStrategy":"AsIs"}}}|DiReCt' \
 '{"targetStrategy":"UseIP","settings":{"domainStrategy":"ForceIP"},"streamSettings":{"sockopt":{"domainStrategy":"ForceIP"}}}|DiReCt' \
 '{"settings":{"domainStrategy":"ForceIP"},"streamSettings":{"sockopt":{"domainStrategy":"AsIs"}}}|DiReCt' \
 '{"settings":{"domainStrategy":"UseIP"},"streamSettings":{"sockopt":{"domainStrategy":"ForceIP"}}}|DiReCt' \
 '{"streamSettings":{"sockopt":{"domainStrategy":"UseIPv4"}}}|DiReCt' \
 '{}|DiReCt' \
 '{"targetStrategy":"ForceIP","proxySettings":{"tag":"proxy"}}|DiReCt' \
 '{"targetStrategy":"ForceIP","streamSettings":{"sockopt":{"dialerProxy":"proxy"}}}|DiReCt'; do
 config=${row%|*}; expected=${row##*|}
 jq -n --argjson extra "$config" '{outbounds:[{tag:"proxy",protocol:"vless"},({tag:"DiReCt",protocol:"freedom"} + $extra)],dns:{servers:[{address:"fakedns",domains:["domain:a.test"]},"1.1.1.1"]}}' >"$tmpdir/src.json"
 gen "$tmpdir/src.json" "$filter"
 assert_eq 0 "$rc" "precedence generation: $errtxt"
 assert_eq "$expected" "$(jq -r '.routing.rules[] | select(.inboundTag == ["xraywrt-fakeip-direct","xraywrt-fakeip-direct6"]) | .outboundTag' <<<"$out")" "effective strategy: $config"
done
src_json '{"outbounds":[{"tag":"direct","protocol":"freedom","targetStrategy":"ForceIP"},{"tag":"DIRECT","protocol":"freedom","targetStrategy":"ForceIP"}],"dns":{"servers":[{"address":"fakedns","domains":["domain:a.test"]},"1.1.1.1"]}}'
gen "$tmpdir/src.json" "$filter"
assert_eq direct "$(jq -r '.routing.rules[] | select(.inboundTag == ["xraywrt-fakeip-direct","xraywrt-fakeip-direct6"]) | .outboundTag' <<<"$out")" 'prefer exact direct'
pass 'provider DIRECT precedence and exclusions'
src_json '{"outbounds":[{"tag":"proxy","protocol":"vless"},{"tag":"DIRECT","protocol":"freedom","targetStrategy":"ForceIP","settings":{"redirect":"198.51.100.5:443","custom":"kept"},"streamSettings":{"sockopt":{"happyEyeballs":{"tryDelayMs":250}}}}],"routing":{"balancers":[{"tag":"pool","selector":["xraywrt-d"]}]},"dns":{"servers":[{"address":"fakedns","domains":["domain:a.test"]},"1.1.1.1"]}}'
gen "$tmpdir/src.json" "$filter"
assert_eq 0 "$rc" "provider options generation: $errtxt"
jq -e '.outbounds[] | select(.tag == "DIRECT") | .targetStrategy == "ForceIP" and .settings.redirect == "198.51.100.5:443" and .settings.custom == "kept" and .streamSettings.sockopt.happyEyeballs.tryDelayMs == 250 and .streamSettings.sockopt.mark == 268435456' <<<"$out" >/dev/null || fail 'provider options preserved'
jq -e '[.outbounds[] | select(.tag == "xraywrt-direct")] | length == 1 and .[0].streamSettings.sockopt == {mark:268435456}' <<<"$out" >/dev/null || fail 'legacy prefix and bootstrap retain unmodified fallback'
pass 'provider options and legacy selector'
src_json '{"dns":{"servers":["fakedns","1.1.1.1"]},"outbounds":[{"tag":"direct","protocol":"socks"},{"tag":"wan","protocol":"freedom"}]}'
gen "$tmpdir/src.json" "$filter"
assert_eq direct "$(jq -r '.routing.rules[-1].outboundTag' <<<"$out")" 'tag direct of any protocol wins over a freedom'
src_json '{"dns":{"servers":["fakedns","1.1.1.1"]},"outbounds":[{"protocol":"freedom"},{"protocol":"freedom","tag":"later"}]}'
gen "$tmpdir/src.json" "$filter"
jq -e '.outbounds[0].tag == null and .routing.rules[-1].outboundTag == "later"' <<<"$out" >/dev/null || fail 'prefer tagged freedom without naming untagged outbounds'
pass 'first tagged freedom'

xray_test_bin 'missing direct outbound core validation' || XRAY_TEST_BIN=''
no_direct() {
 gen "$tmpdir/src.json" "$1"
 assert_eq 0 "$rc" "generation without tagged freedom: $errtxt"
 assert_eq 1 "$(grep -Fc '[E:direct_missing]' <<<"$prof")" 'one direct warning'
 prof_has 'direct-domains 0'
 jq -e 'all(.routing.rules[]; (.inboundTag // [] | index("xraywrt-fakeip-direct")) == null and .ruleTag == null)' <<<"$out" >/dev/null || fail 'no direct routes'
 [ -z "$XRAY_TEST_BIN" ] || "$XRAY_TEST_BIN" run -test -c "$tmpdir/out.json" >"$tmpdir/core.log" 2>&1 || fail "core test: $(cat "$tmpdir/core.log")"
}
src_json '{"outbounds":[{"tag":"proxy","protocol":"blackhole"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "generation without direct rules: $errtxt"
[[ "$prof" != *direct_missing* ]] || fail 'unused direct should not warn'
no_direct ".rules_file = \"$tmpdir/rules.txt\""
prof_has 'skip-direct 1'
src_json '{"outbounds":[{"tag":"proxy","protocol":"blackhole"}],"dns":{"servers":["fakedns","1.1.1.1"]}}'
no_direct '.'
jq -e 'any(.inbounds[]; .tag == "xraywrt-fakeip-direct")' <<<"$out" >/dev/null || fail 'keep fake-IP inbound'
src_json '{"dns":{"servers":["fakedns","1.1.1.1"]},"outbounds":[{"protocol":"freedom"}]}'
no_direct "$filter"
jq -e '.outbounds[0].tag == null' <<<"$out" >/dev/null || fail 'untagged freedom unchanged'
pass 'missing or untagged freedom does not prevent startup'
