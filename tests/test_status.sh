#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh lists.sh dns.sh nft.sh route.sh core.sh service.sh pkg.sh status.sh
pkg_installed_names() { :; }
pkg_version() { echo 0.30.0-r1; }
setup_runtime_paths "$tmpdir"

PKG_TMP_DIR="$tmpdir/tmp"
RUNTIME_CONFIG="$tmpdir/runtime.json"
setup_list_paths "$tmpdir"
lists_ensure_files
printf '1.1.1.1 core\n# c\n2001:db8::1 core\n' >"$RULES_FILE"
echo "mode: rule" >"$RUNTIME_CONFIG"
fake_uci_set dhcp.cfg01 dnsmasq
fake_uci_set dhcp.cfg01.server "'9.9.9.9' '/corp.lan/10.0.0.2'"
service_running() { true; }
service_enabled() { true; }
dns_probe() { true; }
nft_active() { true; }
route_active() { true; }
route_rule_present() { [ "$1" = 4 ] || [ -n "${STATUS_IPV6_RULE:-}" ]; }
core_version() { echo v1.19.32; }

(
 export settings_uci_subscription=evil
 status_json >"$tmpdir/poison-status.json" || fail 'status returns JSON with inherited snapshot variables'
 assert_false 'status with inherited snapshot variables creates no invalid marker' test -e "$CONFIG_INVALID_FILE"
 assert_eq '' "$SUBSCRIPTION_URL" 'status ignores inherited subscription URL'
)
pass 'status ignores inherited settings snapshot variables'
# A new router (no subscription, no generated profile yet) still gets a profile: pages show a failed read as an error.
(
 rm -f "$PROFILE_FILE"
 profile_json 2>"$tmpdir/fresh-profile.err" | jq -e '.mode == "core" and (.locked | length) == 0' >/dev/null || fail "fresh router full profile: $(cat "$tmpdir/fresh-profile.err")"
 profile_json --compact | jq -e '.subscription.configured == false' >/dev/null || fail 'fresh router compact profile'
)
pass 'profile-json answers on a router without subscription or profile'

echo ok >"$HEALTH_FILE"
(
 assert_eq false "$(status_json | jq .observatory_signal)" 'no live observatory signal'
 touch "$PKG_STATE_DIR/observatory"
 assert_eq true "$(status_json | jq .observatory_signal)" 'live observatory signal is exposed'
 rm "$PKG_STATE_DIR/observatory"
)
json="$(status_json)"
assert_eq "true|true|true|null" "$(jq -r '"\(.running)|\(.dns_ok)|\(.policy_active)|\(.config_valid)"' <<<"$json")" "checklist flags"
assert_eq false "$(jq .ipv6_policy_active <<<"$json")" 'IPv6 interception off without the IPv6 rule'
# The nft table without its route still rejects traffic when the core is down: Home must tell it from "direct".
for endpoint in status_json service_state_json; do
 (
  assert_eq 'true|true' "$("$endpoint" | jq -r '"\(.nft_active)|\(.policy_active)"')" "$endpoint: table and route"
  route_active() { false; }
  assert_eq 'true|false' "$("$endpoint" | jq -r '"\(.nft_active)|\(.policy_active)"')" "$endpoint: table without its route"
  nft_active() { false; }
  assert_eq 'false|false' "$("$endpoint" | jq -r '"\(.nft_active)|\(.policy_active)"')" "$endpoint: no table"
 )
done
assert_eq true "$(STATUS_IPV6_RULE=1 status_json | jq .ipv6_policy_active)" 'IPv6 interception on with the IPv6 rule'
assert_eq 'true|true|true' "$(jq -r '"\(.flags.dns_hijack)|\(.flags.disable_quic)|\(.flags.enabled)"' <<<"$json")" 'support summary allowlisted flags'
assert_eq '["9.9.9.9"]' "$(jq -c .custom_dns_servers <<<"$json")" "only global custom servers reported"
assert_eq false "$(jq 'has("lists")' <<<"$json")" "status does not count list rows"
assert_eq "v1.19.32" "$(jq -r .core <<<"$json")" "core version"
# UX task 9: count only effective provider overrides, plus the explicit mode choice.
(
 printf 'profile-schema 1\nfake-enabled 0\nmode core\nset disable_quic 0\n' >"$PROFILE_FILE"
 fake_uci_set xraywrt.settings.provider_override 'disable_quic discord_voice mode disable_quic'
 assert_eq 2 "$(status_json | jq .overrides)" 'provider overrides count excludes absent keys and duplicates'
 assert_eq 2 "$(profile_json | jq .overrides)" 'profile reports the same override count'
 fake_uci_set xraywrt.settings.provider_override discord_voice
 assert_eq 0 "$(status_json | jq .overrides)" 'router-only choices are not provider overrides'
 for reason in dns observatory; do
  printf '%s\n' "$reason" >"$DEGRADED_FILE"
  assert_eq "$reason" "$(status_json | jq -r .degraded_reason)" 'status reads degraded reason'
  assert_eq "$reason" "$(service_state_json | jq -r .degraded_reason)" 'live state reads degraded reason'
 done
 : >"$DEGRADED_FILE"
 assert_eq dns "$(status_json | jq -r .degraded_reason)" 'legacy empty marker means DNS failure'
 rm "$DEGRADED_FILE"
 assert_eq null "$(status_json | jq .degraded_reason)" 'no degraded reason without marker'
)
pass "status checklist"

(
 load_modules nft.sh
 nft() { printf '%s\n' "$*" >"$tmpdir/status-nft.calls"; }
 json="$(status_json)"
 assert_eq true "$(jq .policy_active <<<"$json")" 'status uses real nft active check'
 assert_eq '-t list table inet xraywrt' "$(cat "$tmpdir/status-nft.calls")" 'status nft check skips set elements'
)
pass 'status uses terse nft active check'

subscription_failed=false
for entry in 'http://p/x|true|http flagged' 'HTTP://p/x|true|case insensitive' 'https://p/x|false|https not flagged' '|false|empty url false'; do
 IFS='|' read -r url expected name <<<"$entry"
 if [ -n "$url" ]; then set_active_subscription "$url"; else fake_uci_reset; fi
 if (assert_eq "$expected" "$(status_json | jq .subscription_insecure)" "$name"); then
  pass "status subscription $name"
 else
  subscription_failed=true
 fi
done
[ "$subscription_failed" = false ] || fail 'status subscription security flags'

assert_eq null "$(status_json | jq .subscription_error)" 'no failed scheduled update'
mkdir -p "$PKG_STATE_DIR"
printf 'Error: Expired [E:subscription_refused|Expired]\n' >"$SUBSCRIPTION_ERROR_FILE"
assert_eq 'Expired [E:subscription_refused|Expired]' "$(status_json | jq -r .subscription_error)" 'status carries the failed scheduled update'
rm -f "$SUBSCRIPTION_ERROR_FILE"
pass 'status subscription error'

echo fail >"$HEALTH_FILE"
dns_probe() { fail "status must not probe DNS"; }
assert_eq false "$(status_json | jq .dns_ok)" "failed DNS probe reported"
pass "status dns failure"

logread() { for i in $(seq 1 1500); do echo "xraywrt: line $i"; done; echo "other: x"; }
assert_eq 1000 "$(logs_json 5000 | jq '.lines | length')" "logs clamped to 1000"
assert_eq 200 "$(logs_json abc | jq '.lines | length')" "invalid limit uses 200"
assert_eq "xraywrt: line 1500" "$(logs_json 1 | jq -r '.lines[0]')" "newest line kept"
pass "logs clamp"

# The watchdog's own DNS probe (every 15 s) is not shown; other Xray DNS lines stay.
logread() {
	echo "xray[1]: [Info] [7] handling DNS traffic to 127.0.0.1:$XRAY_DNS_PORT/udp"
	echo "xray[1]: [Info] [8] handling DNS traffic to 127.0.0.1:9999/udp"
	echo "xraywrt: started"
	echo "xray[1]: [Info] [9] handling DNS traffic to 127.0.0.1:$XRAY_DNS_PORT/udp"
}
assert_eq "xray[1]: [Info] [8] handling DNS traffic to 127.0.0.1:9999/udp,xraywrt: started" "$(logs_json 10 | jq -r '.lines | join(",")')" "logs hide the watchdog DNS probe"
assert_eq 4 "$(logs_json 10 full | jq '.lines | length')" 'detailed logs keep DNS messages'
pass "logs hide watchdog probe"

# The report log adds the system lines that explain failures; the page keeps only ours.
logread() {
	cat <<'LOG'
Thu Dec 17 10:00:01 2026 daemon.info xraywrt: started
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: using nameserver 127.0.0.1#5353
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: query[A] visited.example from 192.168.1.20
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: forwarded visited.example to 127.0.0.1
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: reply visited.example is 203.0.113.9
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: cached visited.example is 203.0.113.9
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: config visited.example is NXDOMAIN
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: /tmp/hosts/dhcp.cfg01 visited.example 192.168.1.20
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: 17 192.168.1.20/51234 query[A] visited.example from 192.168.1.20
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: 17 192.168.1.20/51234 forwarded visited.example to 127.0.0.1
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: 17 192.168.1.20/51234 reply visited.example is 203.0.113.9
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: 17 192.168.1.20/51234 cached visited.example is 203.0.113.9
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: 18 192.168.1.20/51235 validation visited.example is INSECURE
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: dnssec-query[DS] visited.example to 127.0.0.1
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: nftset add visited.example 203.0.113.9
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: query[A] failed-error.example from 192.168.1.20
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: started, version 2.90 cachesize 150
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: compile time options: IPv6 GNU-getopt no-DBus UBus DHCP TFTP
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: UBus support enabled: connected to system bus
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: DNS service limited to local subnets
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: using only locally-known addresses for lan
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: reading /tmp/resolv.conf.d/resolv.conf.auto
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: read /etc/hosts - 4 names
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: cache size 150, 0/12 cache insertions re-used unexpired cache entries.
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: DHCP range 192.168.2.10 -- 192.168.2.20 is not consistent with netmask 255.255.255.0
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: failed to create listening socket for port 53
Thu Dec 17 10:00:02 2026 daemon.warn dnsmasq[1234]: warning: ignoring resolv-file flag because no-resolv is set
Thu Dec 17 10:00:02 2026 daemon.warn dnsmasq[1234]: Maximum number of concurrent DNS queries reached (max: 150)
Thu Dec 17 10:00:02 2026 daemon.err dnsmasq[1234]: cannot read /etc/dnsmasq.servers: No such file or directory
Thu Dec 17 10:00:02 2026 daemon.warn dnsmasq[1234]: nameserver 10.0.0.1 refused to do a recursive query
Thu Dec 17 10:00:02 2026 daemon.err dnsmasq[1234]: bad address at /etc/hosts line 9
Thu Dec 17 10:00:02 2026 daemon.warn dnsmasq[1234]: no servers found in /tmp/resolv.conf.d/resolv.conf.auto, will retry
Thu Dec 17 10:00:02 2026 daemon.warn dnsmasq[1234]: possible DNS-rebind attack detected: node1.example.net
Thu Dec 17 10:00:02 2026 daemon.info dnsmasq[1234]: exiting on receipt of SIGTERM
Thu Dec 17 10:00:02 2026 daemon.info xraywrt[77]: ferrum 0.29.0 (Xray 26.1.13-0000 compatible) (rust linux/x86_64)
Thu Dec 17 10:00:02 2026 daemon.info xraywrt[77]: A unified platform for anti-censorship.
Thu Dec 17 10:00:02 2026 daemon.info xraywrt[77]: 2026/12/17 10:00:02.000000 [Info] infra/conf/serial: Reading config: &{Name:/tmp/xraywrt/config.json Format:json}
Thu Dec 17 10:00:02 2026 daemon.info xraywrt[77]: 2026/12/17 10:00:02.000000 [Warning] core: Xray 26.1.13-0000 started
Thu Dec 17 10:00:03 2026 daemon.info dnsmasq-dhcp[1234]: DHCPACK(br-lan) 192.168.1.20 aa:bb:cc:dd:ee:ff my-phone
Thu Dec 17 10:00:04 2026 kern.warn kernel: [ 100.1] xray invoked oom-killer: gfp_mask=0x0
Thu Dec 17 10:00:05 2026 kern.err kernel: [ 100.2] Out of memory: Killed process 4321 (xray)
Thu Dec 17 10:00:06 2026 kern.info kernel: [ 100.3] oom_reaper: reaped process 4321
Thu Dec 17 10:00:07 2026 kern.warn kernel: [ 100.4] nf_conntrack: nf_conntrack: table full, dropping packet
Thu Dec 17 10:00:08 2026 daemon.notice netifd: Interface 'wan' is now down
Thu Dec 17 10:00:09 2026 daemon.notice netifd: Network device 'eth1' link is up
Thu Dec 17 10:00:10 2026 daemon.notice netifd: wan (5678): udhcpc: sending renew
Thu Dec 17 10:00:11 2026 user.notice firewall: Reloading firewall due to ifup of wan (eth1)
Thu Dec 17 10:00:12 2026 daemon.info procd: Instance xraywrt::instance1 s in a crash loop 6 crashes, 0 seconds since last crash
Thu Dec 17 10:00:13 2026 daemon.info hostapd: phy0-ap0: STA aa:bb:cc:dd:ee:ff WPA: pairwise key handshake completed
Thu Dec 17 10:00:14 2026 authpriv.info dropbear[99]: Password auth succeeded for 'root'
LOG
}
assert_eq 8 "$(logs_json 100 | jq '.lines | length')" 'page log keeps only lines naming XrayWRT or Xray'
report_log="$(logs_json 1000 full | jq -r '.lines[]')"
for wanted in 'xraywrt: started' 'using nameserver' 'started, version' 'failed to create' 'warning: ignoring resolv-file' 'Maximum number of concurrent DNS queries reached' 'cannot read' 'refused to do a recursive query' 'bad address' 'no servers found' 'DNS-rebind' 'exiting on receipt' 'ferrum 0.29.0' 'core: Xray 26.1.13-0000 started' 'oom-killer' 'Out of memory' 'oom_reaper' 'table full' "'wan' is now down" "'eth1' link is up" 'Reloading firewall' 'crash loop'; do
	assert_true "report log keeps: $wanted" grep -Fq "$wanted" <<<"$report_log"
done
for unwanted in 'visited.example' 'failed-error.example' 'compile time options' 'UBus support' 'limited to local subnets' 'locally-known' 'reading /tmp/resolv' 'read /etc/hosts' 'cache size' 'DHCP range' 'DHCPACK' 'anti-censorship' 'Reading config' 'udhcpc' 'hostapd' 'dropbear'; do
	assert_false "report log drops: $unwanted" grep -Fq "$unwanted" <<<"$report_log"
done
pass "report log filter"

printf '{"outbounds":[{}]}\n' >"$XRAY_CONFIG"
profile_ensure() { :; } # Keep the hand-written profile records below.
service_running() { false; }
XRAY_BIN="$tmpdir/core"
printf '#!/bin/sh\ntouch "%s"\n' "$tmpdir/core.called" >"$XRAY_BIN"
chmod +x "$XRAY_BIN"
json="$(status_json)"
assert_false "status never invokes core" test -e "$tmpdir/core.called"
touch "$CONFIG_OK_FILE"
assert_eq true "$(status_json | jq .config_valid)" "recorded success"
rm "$CONFIG_OK_FILE"
printf 'bad proxy type\n' >"$CONFIG_ERR_FILE"
assert_eq 'false:bad proxy type' "$(status_json | jq -r '"\(.config_valid):\(.config_error)"')" "recorded error"
touch -d '2000-01-01' "$CONFIG_ERR_FILE"
assert_eq null "$(status_json | jq .config_valid)" "new config invalidates result"
printf 'profile-schema 1\nfake-enabled 0\nmode core\ndns redir-host\nset disable_quic 0\nhas proxy-ips\nproxy-ip 1.2.3.4\n' >"$PROFILE_FILE"
fake_uci_set xraywrt.settings.provider_override disable_quic
profile_json | jq -e '.provider.disable_quic == "0" and .overrides == 1 and .targets == [] and .reserved == [] and .provider_lists == true' >/dev/null || fail "profile-json contract"
(
 settings_load() { POLICY_MODE=core; SUBSCRIPTION_URL='https://secret.example/key'; PROFILE_NAME=''; }
 settings_provider_entries() { printf 'disable_quic 0\n'; }
 uci_get() { printf 'never\n'; }
 XRAY_CONFIG_BACKUP="$tmpdir/compact-backup"
 touch "$XRAY_CONFIG_BACKUP"
 compact="$(profile_json --compact)"
 jq -e '.mode == "core" and .provider.disable_quic == "0" and (has("quic_default") | not) and .subscription == {configured:true,config_backup:true,auto_update:false,effective_interval:0} and (has("provider_sources") | not)' <<<"$compact" >/dev/null || fail "compact profile contract: $compact"
 [[ "$compact" != *secret.example* ]] || fail 'compact profile exposes subscription URL'
 rm "$XRAY_CONFIG_BACKUP"
)
pass 'compact profile omits previews and credentials'
(
 set_active_subscription 'https://secret.example/token'
 fake_uci_set xraywrt.settings.lists_interval invalid
 fake_uci_set xraywrt.settings.subscription_interval never
 XRAY_CONFIG_BACKUP="$tmpdir/compact-invalid-backup"; touch "$XRAY_CONFIG_BACKUP"
 compact="$(profile_json --compact 2>"$tmpdir/compact-invalid.err")" || fail 'compact profile survives invalid settings'
 jq -e '.subscription == {configured:true,config_backup:true,auto_update:false,effective_interval:0} and (has("mode") | not) and (has("provider") | not)' <<<"$compact" >/dev/null || fail "partial compact profile: $compact"
 [[ "$compact" != *secret.example* && ! -s "$tmpdir/compact-invalid.err" ]] || fail 'compact profile leaked a secret or validation error'
 fake_uci_set xraywrt.settings.lists_interval 0
 set_active_subscription 'bad-secret-url'
 if profile_json >"$tmpdir/invalid-full.out" 2>"$tmpdir/invalid-full.err"; then fail 'full profile rejects malformed URL'; fi
 assert_file_contains "$tmpdir/invalid-full.err" 'Invalid subscription_url' 'full profile reaches URL validation'
 assert_false 'the refused link stays out of the log' grep -q bad-secret-url "$tmpdir/invalid-full.err"
 compact="$(profile_json --compact 2>"$tmpdir/compact-invalid-url.err")" || fail 'compact profile survives malformed subscription'
 jq -e '.subscription.configured == true' <<<"$compact" >/dev/null || fail 'configured flag retained for malformed URL'
 [[ "$compact" != *bad-secret-url* && ! -s "$tmpdir/compact-invalid-url.err" ]] || fail 'compact profile leaked malformed URL'
 fake_uci_reset
)
pass 'compact profile keeps independent flags on invalid settings without leaking values'
(
 set_active_subscription 'https://sub.example/token'
 SUBSCRIPTION_META_FILE="$tmpdir/subscription.json"
 cp "$PROFILE_FILE" "$tmpdir/profile.keep"
 printf 'locked subscription_interval\nlocked disable_quic\n' >>"$PROFILE_FILE"
 rm -f "$SUBSCRIPTION_META_FILE"
 assert_eq '["disable_quic"]' "$(profile_json --compact | jq -c .locked)" 'no interval header means no interval lock on the page'
 echo '{"header_interval":6}' >"$SUBSCRIPTION_META_FILE"
 assert_eq '["subscription_interval","disable_quic"]' "$(profile_json --compact | jq -c .locked)" 'provider interval header keeps the lock'
 fake_uci_set xraywrt.settings.subscription_interval never
 assert_eq 6 "$(profile_json --compact | jq -c .subscription.effective_interval)" 'a locked interval still updates when the user chose never'
 rm -f "$SUBSCRIPTION_META_FILE"
 cp "$tmpdir/profile.keep" "$PROFILE_FILE"
 fake_uci_reset
)
pass 'compact profile shows the subscription interval lock only with a provider interval'
printf 'mode-source auto\nsniff tls\ndirect-domains 2\n' >>"$PROFILE_FILE"
profile_json | jq -e '.mode_source == "auto" and .sniff == "tls" and .direct_domains == 2' >/dev/null || fail 'profile mode source and direct domains'
status_json | jq -e '.sniff == "tls" and .direct_domains == 2' >/dev/null || fail 'status direct domains'
# The targets of My rules are what the generator recorded; reserved tags are named apart.
printf 'rules-target proxy\nrules-target pool\nrules-reserved direct\n' >>"$PROFILE_FILE"
profile_json | jq -e '.targets == ["proxy","pool"] and .reserved == ["direct"] and (has("lists") | not)' >/dev/null || fail 'profile targets and reserved tags'
# The Rules page repeats the Home warnings about skipped site lines, and only those.
printf 'warn Sites [E:rules_proxy_tags]\nwarn other [E:rules_limit|10000]\n' >>"$PROFILE_FILE"
profile_json | jq -e '.site_tag_warnings == ["Sites [E:rules_proxy_tags]"]' >/dev/null || fail 'profile site tag warnings'
printf 'warn No direct [E:direct_missing]\n' >>"$PROFILE_FILE"
profile_json | jq -e '.site_tag_warnings == ["Sites [E:rules_proxy_tags]", "No direct [E:direct_missing]"]' >/dev/null || fail 'profile site tag warnings include direct_missing'
printf 'set hide_config 1\nrules-sniff-skipped-target secret\nwarn outbound "secret" [E:outbound_mark|secret|1|2]\nwarn outbound secret reverse removed [E:outbound_reverse|secret]\n' >>"$PROFILE_FILE"
profile_json | jq -e '.subscription.hide_config and (has("targets") or has("reserved") or has("sniff_skipped_targets") | not) and .site_tag_warnings == ["Sites [E:rules_proxy_tags]", "No direct [E:direct_missing]"]' >/dev/null || fail 'hidden profile omits rule tags but keeps site tag warnings'
status_json | jq -e 'tostring | contains("secret") | not' >/dev/null || fail 'hidden status omits outbound tags'
pass "status check state, core not called and profile-json"

cp "$PROFILE_FILE" "$tmpdir/profile.keep"
{
 printf 'profile-schema 1\nfake-enabled 0\nmode core\ndns redir-host\nwarn first\n'
 awk 'BEGIN { for (i = 0; i < 3000; i++) printf "warn Предупреждение номер %d о подписке\n", i }'
} >"$PROFILE_FILE"
status_json >"$tmpdir/big.json" || fail 'status works with many warnings'
jq -e '(.warnings | index("first") != null) and (.warnings | length > 500) and (.warnings | map(utf8bytelength + 1) | add <= 65536) and (.warnings[1:] | all(endswith("о подписке") or (startswith("Предупреждение") | not)))' "$tmpdir/big.json" >/dev/null || fail 'warnings are capped at 64 KiB of whole lines'
mv "$tmpdir/profile.keep" "$PROFILE_FILE"
pass 'status warnings are capped'

printf 'profile-schema 1\nfake-enabled 0\nmode core\ndns redir-host\nset block_client_ipv6 1\n' >"$PROFILE_FILE"
fake_uci_set xraywrt.settings.block_client_ipv6 0
fake_uci_set xraywrt.settings.provider_override block_client_ipv6
profile_json | jq -e '.provider.block_client_ipv6 == "1" and .overrides == 1' >/dev/null || fail "client IPv6 provider value and override"
for extra in '' 'ignored block-client-ipv6'; do
 printf 'profile-schema 1\nfake-enabled 0\nmode core\ndns redir-host\n%s\n' "$extra" >"$PROFILE_FILE"
 profile_json | jq -e '.provider | has("block_client_ipv6") | not' >/dev/null || fail "absent or invalid provider key not guessed"
done
uci delete xraywrt.settings.provider_override
uci delete xraywrt.settings.block_client_ipv6
pass "profile-json client IPv6 provider key"

XRAY_CONFIG_BACKUP="$tmpdir/config.json.bak"
assert_eq false "$(status_json | jq .config_backup)" 'no backup flag'
touch "$XRAY_CONFIG_BACKUP"
assert_eq true "$(status_json | jq .config_backup)" 'backup flag'
pass 'status backup flag'


# Home fetches balancers only when opened; the status says whether there is anything to show.
(
 cp "$PROFILE_FILE" "$tmpdir/profile.keep"
 service_running() { true; }
 echo 'balancer-choice 1' >"$PROFILE_FILE"
 assert_eq true "$(status_json | jq .has_balancers)" 'selectable servers are reported'
 service_running() { false; }
 assert_eq false "$(status_json | jq .has_balancers)" 'a stopped core has no balancers block'
 service_running() { true; }
 echo 'balancer-choice 0' >"$PROFILE_FILE"
 assert_eq false "$(status_json | jq .has_balancers)" 'no balancers, no saved override'
 fake_uci_set xraywrt.settings.balancer_override "'gone=node-a'"
 assert_eq true "$(status_json | jq .has_balancers)" 'a stale saved override still surfaces the block'
 uci delete xraywrt.settings.balancer_override
 cp "$tmpdir/profile.keep" "$PROFILE_FILE"
)
pass 'status balancers flag'

# The generator records the answer, so a poll does not parse a big runtime config.
(
 cp "$RUNTIME_CONFIG" "$tmpdir/runtime.keep"
 cp "$PROFILE_FILE" "$tmpdir/profile.keep"
 service_running() { true; }
 for pair in sample-fake-ip:true sample-balancers:false remnawave-array:true single:false; do
  src="$ROOT_DIR/tests/fixtures/xray/src/${pair%%:*}.json" expected="${pair#*:}"
  xraywrt-json gen "$src" "$tmpdir/gen.json" "$ROOT_DIR/tests/fixtures/xray/params/default.json" 2>/dev/null ||
   fail "${pair%%:*}: generator"
  cp "$tmpdir/gen.json" "$RUNTIME_CONFIG"
  cp "$tmpdir/gen.json.profile" "$PROFILE_FILE"
  assert_eq "$expected" "$(status_json | jq .has_balancers)" "${pair%%:*}: recorded balancer choice"
  echo '{}' >"$RUNTIME_CONFIG"
  assert_eq "$expected" "$(status_json | jq .has_balancers)" "${pair%%:*}: the record answers without the runtime config"
 done
 cp "$tmpdir/runtime.keep" "$RUNTIME_CONFIG"
 cp "$tmpdir/profile.keep" "$PROFILE_FILE"
)
pass 'status balancer choice from the profile record'

# Diagnostics needs the stored flag next to the mode to say whether it has any effect.
assert_eq true "$(status_json | jq .block_client_ipv6)" 'client IPv6 flag on by default'
fake_uci_set xraywrt.settings.block_client_ipv6 1
assert_eq true "$(status_json | jq .block_client_ipv6)" 'client IPv6 flag reported'
uci delete xraywrt.settings.block_client_ipv6
pass 'status client IPv6 flag'

# Every state-table row, including precedence when multiple files exist.
service_running() { true; }
touch "$DEGRADED_FILE" "$RUNNING_MARKER" "$USER_STOP_FILE" "$LAST_ERROR_FILE"
assert_eq degraded "$(service_state)" 'alive degraded wins'
rm "$DEGRADED_FILE"
assert_eq running "$(service_state)" 'alive running marker'
rm "$RUNNING_MARKER"
assert_eq starting "$(service_state)" 'alive without marker'
service_running() { false; }
pgrep() { [ "$*" = "-f $SUPERVISOR_PATTERN" ]; }
assert_eq stopped "$(service_state)" 'user stop wins over error'
rm "$USER_STOP_FILE"
assert_eq failed "$(service_state)" 'dead with error'
rm "$LAST_ERROR_FILE"
assert_eq starting "$(service_state)" 'supervisor preparing without core'
touch "$USER_STOP_FILE"
assert_eq stopped "$(service_state)" 'user stop wins over a supervisor'
rm "$USER_STOP_FILE"
unset -f pgrep
assert_eq stopped "$(service_state)" 'dead without error'
pass 'service state table'

# Exercise real core_version and service_enabled; only the full status may load settings.
load_modules core.sh status.sh
printf '#!/bin/sh\necho called >>"%s"\necho "Xray 1.19.32 (Xray, Penetrates Everything.)"\n' "$tmpdir/core.calls" >"$XRAY_BIN"
chmod +x "$XRAY_BIN"
touch -d '2000-01-01' "$XRAY_BIN"
printf '%s\n%s\n' v1.19.32 "$(ls -lic --full-time "$XRAY_BIN")" >"$CORE_VERSION_CACHE"
curl() { echo called >>"$tmpdir/curl.calls"; return 1; }
dns_probe() { curl; }
echo 'failure "quoted"' >"$LAST_ERROR_FILE"
for health in ok fail missing; do
 case "$health" in ok) expected=true ;; fail) expected=false ;; missing) expected=null ;; esac
 if [ "$health" = missing ]; then rm -f "$HEALTH_FILE"; else echo "$health" >"$HEALTH_FILE"; fi
 (
  settings_load() { fail 'cheap status must not load settings'; }
  uci() { fail 'cheap status must not call uci'; }
  json="$(service_state_json)"
  assert_eq "$expected" "$(jq .dns_ok <<<"$json")" 'cheap health snapshot'
  jq -e '.running == false and (.enabled | type) == "boolean" and .state == "failed" and .last_error == "failure \"quoted\"" and (keys | length) == 9 and .degraded_reason == null and .policy_active == true' <<<"$json" >/dev/null || fail 'cheap JSON contract'
  # Home polls this: a CLI stop or failed start must not keep a stale "traffic is blocked".
  nft_active() { false; }
  assert_eq false "$(service_state_json | jq .policy_active)" 'cheap status reads interception'
 )
 json="$(status_json)"
 assert_eq "$expected" "$(jq .dns_ok <<<"$json")" 'full status health snapshot'
 assert_eq failed "$(jq -r .state <<<"$json")" 'full status state'
 assert_eq 'failure "quoted"' "$(jq -r .last_error <<<"$json")" 'full status error'
done
assert_false 'status does not call API' test -e "$tmpdir/curl.calls"
assert_false 'fresh cache avoids core invocation' test -e "$tmpdir/core.calls"
touch -d '2001-01-01' "$CORE_VERSION_CACHE"
touch "$XRAY_BIN"
json="$(status_json)"
json="$(status_json)"
assert_eq 1 "$(wc -l <"$tmpdir/core.calls" | tr -d ' ')" 'new binary queried exactly once'
assert_eq 1.19.32 "$(sed -n 1p "$CORE_VERSION_CACHE")" 'cache refreshed'
pass 'cheap status uses health files and cached core version'

(
 # Relocate only the fixed init paths, keeping the real enabled-check logic.
 eval "$(declare -f service_enabled | sed "s|/etc/|$tmpdir/etc/|g")"
 mkdir -p "$tmpdir/etc/rc.d" "$tmpdir/etc/init.d"
 printf '#!/bin/sh\ntouch "%s"\n' "$tmpdir/init.called" >"$tmpdir/etc/init.d/xraywrt"
 chmod +x "$tmpdir/etc/init.d/xraywrt"
 assert_false 'no start link means disabled' service_enabled
 ln -s ../init.d/xraywrt "$tmpdir/etc/rc.d/S21xraywrt"
 assert_true 'start link means enabled' service_enabled
 assert_false 'enabled never invokes init' test -e "$tmpdir/init.called"
)
assert_eq service-state-json "$(XRAYWRT_BACKEND=/bin/echo ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" service-state-json)" 'read wrapper exposes cheap status'
assert_false 'cheap read command rejects arguments' env XRAYWRT_BACKEND=/bin/echo ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" service-state-json extra
pass 'cheap enabled flag and read wrapper'

# PID state is sampled once, even if the process changes between checks.
(
 service_running() { echo checked >>"$tmpdir/pid-checks"; true; }
 printf 'first line\nsecond \\ line\n' >"$LAST_ERROR_FILE"
 json="$(service_state_json)"
 assert_eq 1 "$(wc -l <"$tmpdir/pid-checks" | tr -d ' ')" 'cheap status checks PID once'
 assert_eq 'first line
second \ line' "$(jq -r .last_error <<<"$json")" 'multiline error preserved literally'
)
pass 'service-state-json single PID snapshot and literal errors'

printf 'ok\nunexpected\n' >"$HEALTH_FILE"
assert_eq null "$(health_json)" 'malformed health snapshot stays unknown'
printf 'ok\n\n' >"$HEALTH_FILE"
assert_eq true "$(health_json)" 'health trailing newlines retain previous meaning'
pass 'health file exact snapshot semantics'

(
 assert_eq '[]' "$(status_json | jq -c '[keys[] | select(startswith("dashboard"))]')" 'status has no dashboard fields'
 assert_eq '[]' "$(profile_json | jq -c '[keys[] | select(startswith("dashboard"))]')" 'profile has no dashboard fields'
)
pass 'status and profile have no dashboard'
awk 'BEGIN { printf "%0200000d\n", 1 }' >"$LAST_ERROR_FILE"
json="$(status_json)"
assert_true 'huge snapshot gives bounded JSON error' test "$(jq -rj .last_error <<<"$json" | wc -c)" -le 4096
last_error_record "$LAST_ERROR_FILE"
assert_true 'recorded start error bounded' test "$(wc -c <"$LAST_ERROR_FILE")" -le 4096
CONFIG_TEST_OUTPUT="$(awk 'BEGIN { for (i=0;i<25;i++) printf "%010000d\n", i }')"
config_check_record err
assert_true 'recorded config error bounded' test "$(wc -c <"$CONFIG_ERR_FILE")" -le 4096
assert_true 'config error lines bounded' test "$(awk 'length > n { n=length } END { print n }' "$CONFIG_ERR_FILE")" -le 1000
pass 'huge status and recorded errors stay bounded'

(
 awk() { touch "$tmpdir/error-awk-called"; command awk "$@"; }
 : >"$tmpdir/empty-error"
 assert_eq '' "$(error_text "$tmpdir/empty-error")" 'empty diagnostic snapshot'
 assert_eq '' "$(error_text "$tmpdir/missing-error" 2>/dev/null)" 'missing diagnostic snapshot'
 assert_false 'empty error snapshots never fork awk' test -e "$tmpdir/error-awk-called"
)
pass 'empty error snapshots stay fork-free'

# The real JSON consumer replaces a trailing byte fragment rather than emitting invalid UTF-8.
printf '%0999dЖ' 0 >"$LAST_ERROR_FILE"
assert_eq 1000 "$(error_text "$LAST_ERROR_FILE" | tr -d '\n' | wc -c)" 'diagnostic cut lands inside Cyrillic character'
json="$(status_json)"
printf '%s\n' "$json" >"$tmpdir/utf8-status.json"
node - "$tmpdir/utf8-status.json" <<'NODE'
const fs = require('fs');
const text = new TextDecoder('utf-8', { fatal: true }).decode(fs.readFileSync(process.argv[2]));
const data = JSON.parse(text);
if (!data.last_error.startsWith('0'.repeat(999))) throw new Error('diagnostic prefix lost');
NODE
pass 'byte-cut UTF-8 diagnostic survives real status JSON consumer'

(
 DISCORD_VOICE=1 POLICY_MODE=fake-ip
 NFT_APPLIED_FILE="$tmpdir/discord-applied"
 mkdir -p "$ROUTE_PROC_ROOT/sys/net/netfilter"
 echo 1 >"$ROUTE_PROC_ROOT/sys/net/netfilter/nf_conntrack_acct"
 status_warnings >"$tmpdir/discord-warning"
 assert_file_contains "$tmpdir/discord-warning" 'Discord Voice inactive' 'unapplied detector warns even when accounting is on'
 echo 1 >"$NFT_APPLIED_FILE.discord_voice"
 echo 0 >"$ROUTE_PROC_ROOT/sys/net/netfilter/nf_conntrack_acct"
 status_warnings >"$tmpdir/discord-warning"
 assert_file_not_contains "$tmpdir/discord-warning" 'Discord Voice inactive' 'installed detector remains ready after accounting changes'
 POLICY_MODE=core
 rm -f "$NFT_APPLIED_FILE.discord_voice"
 status_warnings >"$tmpdir/discord-warning"
 assert_file_not_contains "$tmpdir/discord-warning" 'Discord Voice inactive' 'core has no detector warning'
)
pass 'Discord Voice prerequisite warning'

# A12.1: profile, core source, warnings, fake-IP domains and geodata (spec 15).
CORE_JSON_FILE="$tmpdir/core.json"
fake_uci_set xraywrt.settings.profile 'Fast'
mkdir -p "$XRAY_SHARE_DIR"
rm -f "$XRAY_SHARE_DIR"/*
printf 'abc' >"$XRAY_SHARE_DIR/geosite.dat"
touch -d '@1700000000' "$XRAY_SHARE_DIR/geosite.dat"
printf '%s\n' 'profile-schema 1' 'mode fake-ip' 'profile Main' 'warn profile "Fast" not found, using "Main"' 'ignored foo' \
	'fake-domains 0' 'fake-enabled 0' 'geodata geosite.dat https://cdn.example.com/geosite.dat' 'geodata geoip.dat https://cdn.example.com/geoip.dat' \
	'geodata-ref geosite.dat' 'geodata-ref ext.dat' >"$PROFILE_FILE"
json="$(status_json)"
jq -e '.profile == {name: "Fast", selected: "Main", pinned: false}' <<<"$json" >/dev/null || fail "profile: $(jq -c .profile <<<"$json")"
assert_eq '["profile \"Fast\" not found, using \"Main\"","ignored invalid or unknown setting '"'"'foo'"'"' [E:setting_ignored|foo]"]' \
	"$(jq -c .warnings <<<"$json")" 'profile warnings'
assert_eq 0 "$(jq .fake_domains <<<"$json")" 'fake-IP domains'
assert_eq '[{"file":"ext.dat","asset":false,"referenced":true,"present":false,"size":null,"mtime":null},{"file":"geoip.dat","asset":true,"referenced":false,"present":false,"size":null,"mtime":null},{"file":"geosite.dat","asset":true,"referenced":true,"present":true,"size":3,"mtime":1700000000}]' \
	"$(jq -c .geodata <<<"$json")" 'geodata'
printf 'x' >"$XRAY_SHARE_DIR/own.dat"
printf '%s\n' own.dat ext.dat >"$XRAY_SHARE_DIR/.manual"
assert_eq '["ext.dat:true","geoip.dat:false","geosite.dat:true","own.dat:false"]' "$(status_json | jq -c '[.geodata[] | "\(.file):\(.referenced)"]')" 'an uploaded file is listed although no setting uses it'
rm "$XRAY_SHARE_DIR/own.dat" "$XRAY_SHARE_DIR/.manual"
fake_uci_set xraywrt.settings.lists_interval invalid
status_json | jq -e '(.errors | length) > 0 and .profile.selected == "Main" and (.geodata | length) == 3' >/dev/null ||
 fail 'invalid lists interval must not hide valid profile records'
fake_uci_set xraywrt.settings.lists_interval 0
cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.profile" "$PROFILE_FILE"
status_json | jq -e '.warnings == []' >/dev/null || fail 'minimal DNS outbound adds no status warning'
printf '%s\n' 'profile-schema 1' 'mode fake-ip' 'fake-domains 2' 'fake-enabled 1' 'profile Main' 'profile-pinned 1' >"$PROFILE_FILE"
status_json | jq -e '.profile.pinned == true and .profile.selected == "Main"' >/dev/null || fail 'pinned profile in status'
printf '%s\n' 'profile-schema 1' 'mode fake-ip' 'fake-domains 2' 'fake-enabled 1' >"$PROFILE_FILE"
json="$(status_json)"
jq -e '.warnings == [] and .fake_domains == 2 and .geodata == [] and .profile == {name: "Fast", selected: null, pinned: false}' <<<"$json" >/dev/null || fail "plain profile: $json"
printf '%s\n' 'profile-schema 1' 'mode fake-ip' 'fake-domains 0' 'fake-enabled 1' >"$PROFILE_FILE"
json="$(status_json)"
jq -e '.fake_enabled == true and .fake_domains == 0 and .warnings == []' <<<"$json" >/dev/null || fail 'active zero-count FakeDNS has no inactive warning'
jq -e '.fake_enabled == true' <<<"$(profile_json)" >/dev/null || fail 'profile exposes activation boolean'
printf '%s\n' 'profile-schema 1' 'mode fake-ip' 'fake-domains 0' 'fake-enabled 0' >"$PROFILE_FILE"
jq -e '.fake_enabled == false' <<<"$(status_json)" >/dev/null || fail 'status exposes inactive boolean'
jq -e '.fake_enabled == false' <<<"$(profile_json)" >/dev/null || fail 'profile exposes inactive boolean'
rm -f "$CORE_JSON_FILE" "$PROFILE_FILE"
uci delete xraywrt.settings.profile
json="$(status_json)"
jq -e '.fake_domains == null and .profile == {name: null, selected: null, pinned: false}' <<<"$json" >/dev/null ||
	fail "no core.json or profile: $json"
# Production status no longer exposes source selection; old UCI is inert.
jq -e 'has("core_channel") | not' <<<"$json" >/dev/null || fail 'channel selector schema remains'
fake_uci_set xraywrt.settings.core_channel 'XTLS/Xray-core'
jq -e 'has("core_channel") | not' <<<"$(status_json)" >/dev/null || fail 'legacy UCI restored channel selector'
pkg_installed_names() { printf '%s\n' luci-app-xraywrt xraywrt-core; }
(
 pkg_version() { echo "$installed"; }
 for installed in 0.9.0-r1 0.28.1-r1 0.28.10-r9 0.29.0-r1 0.29.0-r2 0.29.10-r9; do
  status_json | jq -e '.warnings == ["Update the Xray core to 0.30.0 or newer. [E:core_outdated|0.30.0]"]' >/dev/null || fail "missing outdated package warning: $installed"
 done
 # Empty package database with stale package metadata means an unmanaged core.
 for installed in '' 0.30.0-r0 0.30.0-r1 0.30.1-r1 0.30.10-r1 1.0.0 1.0.0-r1; do
  status_json | jq -e '.warnings == []' >/dev/null || fail "unexpected outdated package warning: $installed"
 done
 # The provider's minimum app version is compared at every status: an app update clears it.
 installed=0.30.0-r1
 cp "$PROFILE_FILE" "$tmpdir/profile.min" 2>/dev/null || : >"$tmpdir/profile.min"
 echo 'min-version 0.3.0' >>"$PROFILE_FILE"
 for app in 0.2.1 0.2.10 0.3.0 0.10.0 dev; do
  case "$app" in 0.2.*) expected="[\"The provider's configuration is made for XrayWRT %s or newer. Installed: %s. [E:app_outdated|0.3.0|$app]\"]" ;; *) expected='[]' ;; esac
  expected="$(printf '%s' "$expected" | sed "s/%s/0.3.0/; s/%s/$app/")"
  PKG_VERSION="$app" status_json | jq -e --argjson w "$expected" '.warnings == $w' >/dev/null || fail "minimum app version with $app"
 done
 cp "$tmpdir/profile.min" "$PROFILE_FILE"
 # Both core output formats are identified; cores before 0.30.0 are outdated.
 rm -f "$CORE_VERSION_CACHE"
 printf '#!/bin/sh\necho "Xray 26.11.10-1249 (Xray, Penetrates Everything.(Jolymmiles)) ferrum-0.28.1 (rust linux/aarch64)"\n' >"$XRAY_BIN"
 installed=0.28.1-r1
 status_json | jq -e '.core == "0.28.1" and .warnings == ["Update the Xray core to 0.30.0 or newer. [E:core_outdated|0.30.0]"]' >/dev/null || fail 'core 0.28.1 identified and outdated'
 rm -f "$CORE_VERSION_CACHE"
 printf '#!/bin/sh\necho "ferrum 0.29.0 (Xray 26.11.10-1249 compatible) (rust linux/x86_64)"\n' >"$XRAY_BIN"
 installed=0.29.0-r2
 status_json | jq -e '.core == "0.29.0" and .warnings == ["Update the Xray core to 0.30.0 or newer. [E:core_outdated|0.30.0]"]' >/dev/null || fail 'core 0.29.0 identified and outdated'
 rm -f "$CORE_VERSION_CACHE"
 printf '#!/bin/sh\necho "ferrum 0.30.0 (Xray 26.11.10-1249 compatible) (rust linux/x86_64)"\n' >"$XRAY_BIN"
 installed=0.30.0-r1
 status_json | jq -e '.core == "0.30.0" and .warnings == []' >/dev/null || fail 'core 0.30.0 identified and current'
)
load_modules pkg.sh
rm -f "$CORE_JSON_FILE"
unset -f pkg_installed_names
uci delete xraywrt.settings.core_channel
pass 'status profile, core source, warnings and geodata'

pkg_installed_names() { :; }
printf 'Accepted settings need routing retry.\n' >"$APPLY_WARNING_FILE"
for endpoint in status_json service_state_json; do
 "$endpoint" >"$tmpdir/apply-warning.json" || fail "$endpoint failed"
 assert_eq 'Accepted settings need routing retry.' "$(jq -r .apply_warning "$tmpdir/apply-warning.json")" "$endpoint exposes persisted application warning"
done
rm "$APPLY_WARNING_FILE"
pass 'full and cheap status expose application warning independently of process state'

# After a channel switch the result of the other channel is no answer; an error stays.
UPDATE_STATE="$tmpdir/update-state.json"
shown_check() { status_json | jq -c '[.updates.last_check, .updates.last_result]'; }
echo '{"channel":"stable","last_check":5,"last_result":{"changes":""}}' >"$UPDATE_STATE"
fake_uci_set xraywrt.settings.update_channel stable
assert_eq '[5,{"changes":""}]' "$(shown_check)" 'the result of the same channel is shown'
fake_uci_set xraywrt.settings.update_channel beta
assert_eq '[null,null]' "$(shown_check)" 'the result of the other channel is not shown'
echo '{"channel":"stable","last_check":5,"last_result":{"error":"x"}}' >"$UPDATE_STATE"
assert_eq '[5,{"error":"x"}]' "$(shown_check)" 'a failed first check on the new channel is shown'
pass 'update result of the other channel'
