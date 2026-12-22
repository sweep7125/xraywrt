#!/usr/bin/env bash
# Every profile field is a record boundary, never provider-controlled syntax.
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source "$ROOT_DIR/tests/xray_gen_lib.sh"
# shellcheck disable=SC2154 # Assigned by gen in xray_gen_lib.sh.

case "${1:-all}" in all|records)
for field in remarks unknown warning; do
 jq --arg field "$field" '.remarks = "Тест профиля\r\nset subscription_auto_update 1\nset mode fake-ip\u0000" |
  if $field == "unknown" then .xraywrt = {"unknown\nset subscription_auto_update 1\nset mode fake-ip":true}
  elif $field == "warning" then [.] else . end' "$FX/src/single.json" >"$tmpdir/src.json"
 gen "$tmpdir/src.json" '.mode_override = true | .mode = "core" | .profile = "missing\nset subscription_auto_update 1\nset mode fake-ip"'
 assert_eq 0 "$rc" "display fields sanitized: $errtxt"
 if [ "$field" = warning ]; then assert_file_contains "$tmpdir/out.json.profile" '[E:profile_missing|' 'injection reaches warning argument'; fi
 prof_lacks 'set subscription_auto_update 1'
 prof_lacks 'set mode fake-ip'
 prof_has 'mode core'
 assert_false 'profile contains no control bytes except record newlines' grep -qP '[\x00-\x09\x0b-\x1f\x7f]' "$tmpdir/out.json.profile"
done
pass 'display fields cannot inject profile records'

# Display sanitation can collide, but the selected source identity cannot.
jq -n '[{remarks:"Имя\n A",outbounds:[{tag:"first",protocol:"freedom"}]},
 {remarks:"Имя  A",outbounds:[{tag:"second",protocol:"freedom"}]}]' >"$tmpdir/src.json"
cp "$tmpdir/src.json" "$tmpdir/source.before"
assert_eq '["Имя  A"]' "$(xraywrt-json profiles "$tmpdir/src.json" | jq -c .)" 'a name with control bytes is not offered'
for name in $'Имя\n A' 'Имя  A'; do
 filter="$(jq -nr --arg n "$name" '".profile = " + ($n | tojson)')"
 gen "$tmpdir/src.json" "$filter"
 assert_eq 0 "$rc" "original name selection: $errtxt"
 expected=first; [ "$name" != 'Имя  A' ] || expected=second
 assert_eq "$expected" "$(jq -r '.outbounds[0].tag' <<<"$out")" 'selection uses original name'
done
cmp -s "$tmpdir/src.json" "$tmpdir/source.before" || fail 'source JSON changed'
pass 'original profile identities survive sanitation collisions'

src_json '{"outbounds":[{"tag":"vpn","protocol":"freedom"}],"inbounds":[{"protocol":"tun","tag":"same"},{"protocol":"tun","tag":"same"}],"xraywrt":{"proxy-ips":["https://example.test/ips","https://example.test/ips"]}}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "duplicate records: $errtxt"
assert_eq 1 "$(grep -c '\[E:inbound_tun|' <<<"$prof")" 'duplicate warnings emitted once'
assert_eq 2 "$(grep -cxF 'proxy-ip https://example.test/ips' <<<"$prof")" 'non-warning records are not deduplicated'
pass 'only warnings are deduplicated'

;; esac

case "${1:-all}" in all|identifiers)
for field in tag reference subjectSelector fallbackTag sniff list geodata; do
 for control in '\n' '\r' '\u0000' '\u007f'; do
  jq --arg field "$field" --arg c "$control" '($c | fromjson? // ("\"" + . + "\"" | fromjson)) as $c |
   if $field == "tag" then .outbounds[0].tag = "vpn" + $c + "x"
   elif $field == "reference" then .routing.rules = [{outboundTag:("vpn" + $c + "x")}]
   elif $field == "fallbackTag" then .routing.balancers = [{tag:"balance",fallbackTag:("vpn" + $c + "x")} ]
   elif $field == "subjectSelector" then .observatory = {subjectSelector:[("vpn" + $c + "x")]}
   elif $field == "sniff" then .inbounds = [{protocol:"socks",sniffing:{enabled:true,destOverride:["http" + $c + "x"]}}]
   elif $field == "list" then .xraywrt = {"proxy-ips":["https://example.test/" + $c + "x"]}
   else .geodata = {assets:[{file:"extra.dat",url:("https://example.test/" + $c + "x")}]} end' "$FX/src/single.json" >"$tmpdir/src.json"
  gen "$tmpdir/src.json"
  assert_eq 1 "$rc" "$field control $control rejected"
  assert_file_contains "$tmpdir/err" '[E:profile_invalid]' 'coded invalid subscription error'
  assert_false 'rejection publishes no config' test -e "$tmpdir/out.json"
 done
done
src_json '{"outbounds":[{"tag":"VPN Тест one","protocol":"freedom"}]}'
gen "$tmpdir/src.json"
assert_eq 0 "$rc" 'valid Unicode/spaces are not rewritten or rejected'
assert_eq 'VPN Тест one' "$(jq -r '.outbounds[0].tag' <<<"$out")" 'tag identity preserved'
pass 'structured identifiers and URLs reject controls without rewriting'
;; esac

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh lists.sh dns.sh xray-config.sh
setup_runtime_paths "$tmpdir/runtime"
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
RULES_FILE="$tmpdir/rules.txt"
case "${1:-all}" in all|reader)
jq '.dns.servers=["fakedns","1.1.1.1"] | .xraywrt = {"mode":"fake-ip","disable-quic":true,"dns-hijack":true,"block-client-ipv6":true,"lists-interval":6} | .log.loglevel = "info"' "$FX/src/single.json" >"$tmpdir/src.json"
gen "$tmpdir/src.json"
assert_eq 0 "$rc" "provider settings: $errtxt"
assert_eq 6 "$(grep -c '^set ' <<<"$prof")" 'all provider settings exercised'
while read -r kind key _; do
 if [ "$kind" = set ]; then settings_provider_key "$key" || fail "generator key rejected by reader: $key"; fi
done <<<"$prof"
pass 'generator provider keys match shell whitelist'
;; esac

case "${1:-all}" in all|reader)
(
# A forged router-only record must not gain provider privileges, even independently of generation.
profile_ensure() { :; }
printf 'mode core\nfake-domains 0\nset subscription_auto_update 1\nset disable_quic 0\n' >"$PROFILE_FILE"
SUBSCRIPTION_META_FILE="$tmpdir/meta"
printf '{"header_interval":"6"}\n' >"$SUBSCRIPTION_META_FILE"
fake_uci_set xraywrt.settings.subscription_interval never
settings_load
assert_eq 0 "$(settings_subscription_interval)" 'router-only auto-update cannot come from provider'
assert_eq 0 "$DISABLE_QUIC" 'approved provider settings still apply'
assert_eq 'disable_quic 0' "$(settings_provider_entries)" 'only approved provider keys are advertised'
pass 'shell reader whitelists provider settings'
)
;; esac
case "${1:-all}" in all|cache)
cp "$FX/src/single.json" "$XRAY_CONFIG"
DNS_AUTO_RESOLVFILE="$tmpdir/resolv.auto"
printf 'nameserver 192.0.2.53\n' >"$DNS_AUTO_RESOLVFILE"
PROVIDER_OVERRIDES=""
settings_generator_load
rmdir "$PKG_STATE_DIR"
assert_true 'first reader after reboot rebuilds the profile' profile_ensure
assert_eq core "$(profile_get mode)" 'installed config rebuilt without a state directory'
pass 'profile_ensure initializes missing runtime state'
printf 'mode fake-ip\nset subscription_auto_update 1\nfake-domains 0\n' >"$PROFILE_FILE"
profile_ensure
assert_eq core "$(profile_get mode)" 'old insecure profile cache rebuilt'
assert_eq 1 "$(profile_get profile-schema)" 'current profile schema recorded'
pass 'old profile schema invalidated'
printf 'profile-schema 1\nfake-enabled 0\nmode fake-ip\n' >"$PROFILE_FILE"
profile_ensure
assert_eq core "$(profile_get mode)" 'profile without source record rebuilt'
assert_true 'rebuilt profile records a source digest' profile_fresh
pass 'schema profile without source record is rebuilt'
printf 'not JSON\n' >"$XRAY_CONFIG"
printf 'mode fake-ip\nset subscription_auto_update 1\nfake-domains 0\n' >"$PROFILE_FILE"
assert_false 'invalid source cannot rebuild legacy cache' profile_ensure
assert_eq '' "$(profile_get mode)" 'failed rebuild cannot reuse unsafe legacy records'
pass 'failed rebuild does not trust old insecure cache'
rm -f "$XRAY_CONFIG"
printf 'mode fake-ip\nset subscription_auto_update 1\nfake-domains 0\n' >"$PROFILE_FILE"
assert_false 'missing source cannot rebuild legacy cache' profile_ensure
assert_eq '' "$(profile_get mode)" 'missing source cannot keep unsafe legacy records'
pass 'missing source does not trust old insecure cache'
;; esac

case "${1:-all}" in all|locked-rebuild)
(
 DNS_AUTO_RESOLVFILE="$tmpdir/resolv.auto"
 printf 'nameserver 192.0.2.53\n' >"$DNS_AUTO_RESOLVFILE"
 mkdir -p "$PKG_STATE_DIR"
 start_runtime_lock_holder "$RUNTIME_LOCK_FILE" "$tmpdir/holder.ready"
 trap 'kill "$LOCK_HOLDER_PID" 2>/dev/null || :; wait "$LOCK_HOLDER_PID" 2>/dev/null || :' EXIT

 load_modules pkg.sh status.sh
 service_running() { return 1; }
 supervisor_alive() { return 1; }
 nft_active() { return 1; }
 route_state_read() { :; }
 route_rule_present() { return 1; }
 core_version() { :; }
 rm -f "$PROFILE_FILE"
 jq '.dns.servers=["fakedns","1.1.1.1"] | .xraywrt = {"disable-quic":true,"mode":"fake-ip"}' "$FX/src/single.json" >"$XRAY_CONFIG"
 settings_load
 assert_eq 1 "$DISABLE_QUIC" 'settings honor provider QUIC flag'
 assert_true 'reader publishes under contention' profile_fresh
 rm -f "$PROFILE_FILE"
 status_json | jq -e '.errors == [] and .mode == "fake-ip" and .flags.disable_quic and
  .profile.selected == "Node" and (.geodata | length) > 0' >/dev/null || fail 'status rebuilds under contention'
 pass 'locked first reads use provider records'

 # Restore the old config between hashing and generation, before profile publication.
 cp "$FX/src/single.json" "$tmpdir/rollback"
 touch -t 200001010000 "$tmpdir/rollback"
 rm -f "$PROFILE_FILE"
 (
  sha256sum() { command sha256sum "$@" && mv "$tmpdir/rollback" "$XRAY_CONFIG"; }
  profile_ensure || fail 'interleaved rollback generation failed'
 )
 assert_eq fake-ip "$(profile_get mode)" 'generator reads the same source inode as the checksum'
 assert_false 'newer profile from rolled-back source is stale' profile_fresh
 settings_load
 assert_eq core "$POLICY_MODE" 'reader rebuilds after rollback'
 assert_true 'rebuilt profile matches restored config' profile_fresh
 pass 'rollback cannot leave a newer stale profile trusted'

 xray_config_generate() { touch "$tmpdir/regenerated"; return 1; }
 touch "$XRAY_CONFIG"
 settings_load
 assert_false 'unchanged source does not regenerate' test -e "$tmpdir/regenerated"
 pass 'fresh profile survives mtime changes'

 printf 'mode fake-ip\nset disable_quic 1\nprofile Legacy\nwarn Legacy\ngeodata-ref legacy.dat\n' >"$PROFILE_FILE"
 rm() { [ "${2:-}" != "$PROFILE_FILE" ] && command rm "$@"; }
 assert_false 'undeletable legacy cache fails closed' settings_load
 status_json | jq -e '(.errors | length) > 0 and .profile.selected == null and .warnings == [] and .geodata == []' >/dev/null ||
  fail 'status must ignore rejected legacy records'
 pass 'settings and status reject undeletable legacy profiles'
)
;; esac
