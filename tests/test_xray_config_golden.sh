#!/usr/bin/env bash
# Generated runtime configs and profiles, including invented provider samples
# (spec 6); UPDATE_GOLDEN=1 rewrites them. Also determinism (A5.13).

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"
golden="$FX/out"

command -v xray-test >/dev/null || fail 'xray-test missing from the test image'
assets="$tmpdir/assets"
mkdir "$assets"
cp /usr/local/share/xray-test/*.dat "$assets/"

# Generate the shared single-node baseline before checking provider samples.
sources=() providers=()
for src in "$FX"/src/*.json; do
	if [[ ${src##*/} == sample-* ]]; then providers+=("$src"); else sources+=("$src"); fi
done
for src in "${sources[@]}" "${providers[@]}"; do
	name="$(basename "$src" .json)"
	for mode in core fake-ip; do
		cat "$FX/lst/golden_rules.txt" >"$tmpdir/rules.txt"
		# Own direct sites come first, as the owner would type them.
		[ "$name" != direct-domains ] || cat "$FX/lst/direct_rules.txt" "$FX/lst/golden_rules.txt" >"$tmpdir/rules.txt"
		filter=".mode_override = true | .mode = \"$mode\" | .rules_file = \"$tmpdir/rules.txt\""
		# One named address pins My rules between service and provider rules.
		if [[ "$name" == sample-* ]]; then
			printf '203.0.113.100 %s\n' "$(jq -r '.outbounds[-1].tag' "$src")" >"$tmpdir/rules.txt"
			filter+=" | .from_subscription = true"
		fi
		if [[ $mode == fake-ip && $name != direct-domains && $name != fakedns && $name != sample-fake-ip ]]; then
			gen_fails "$src" 'config: fake-ip requires FakeDNS and a regular DNS server' "$filter"
			continue
		fi
		gen "$src" "$filter"
		assert_eq 0 "$rc" "$name $mode: $errtxt"
		cp "$tmpdir/out.json" "$tmpdir/first.json"
		cp "$tmpdir/out.json.profile" "$tmpdir/first.profile"
		gen "$src" "$filter"
		cmp -s "$tmpdir/out.json" "$tmpdir/first.json" || fail "$name $mode: runtime differs between runs"
		cmp -s "$tmpdir/out.json.profile" "$tmpdir/first.profile" || fail "$name $mode: profile differs between runs"
		XRAY_LOCATION_ASSET="$assets" xray-test run -test -c "$tmpdir/out.json" >"$tmpdir/log" 2>&1 ||
			fail "$name $mode: $(tail -3 "$tmpdir/log")"
		if [[ "$name" == sample-* ]]; then
			expected=$(jq -er --arg mode "$mode" --slurpfile src "$src" --slurpfile fake "$golden/fakedns.core.json" \
				-f "$ROOT_DIR/tests/provider_sample.jq" <<<"$out") || fail "$name $mode: provider runtime"
			assert_eq "$expected" "$prof" "$name $mode profile"
			continue
		fi
		base="$golden/$name.$mode"
		if [ "${UPDATE_GOLDEN:-0}" = 1 ]; then
			mkdir -p "$golden"
			jq -S . "$tmpdir/out.json" >"$base.json"
			cp "$tmpdir/out.json.profile" "$base.profile"
			continue
		fi
		assert_eq "$(cat "$base.json")" "$(jq -S . "$tmpdir/out.json")" "$name $mode runtime"
		assert_eq "$(cat "$base.profile")" "$prof" "$name $mode profile"
	done
done
pass 'golden runtime configs'
pass 'golden configs pass run -test'

mkdir "$tmpdir/empty"
cfg="$golden/fakedns.core.json"
if XRAY_LOCATION_ASSET="$tmpdir/empty" xray-test run -test -c "$cfg" >"$tmpdir/log" 2>&1; then
	fail 'geosite without geosite.dat must fail'
fi
grep -q 'geosite.dat' "$tmpdir/log" || fail "missing geodata error: $(tail -3 "$tmpdir/log")"
pass 'missing geodata fails run -test'
