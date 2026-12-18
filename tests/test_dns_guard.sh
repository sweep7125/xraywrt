#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
load_modules constants.sh helpers.sh validate.sh lists.sh xray-config.sh dns.sh subscription.sh service.sh status.sh
setup_runtime_paths "$tmpdir"
netstat() {
 if [ "${no_p:-0}" = 1 ] && [ "$1" = -lnp ]; then return 1; fi
 if [ -f "$tmpdir/first-listeners" ]; then
  cat "$tmpdir/first-listeners"
  rm "$tmpdir/first-listeners"
  return
 fi
 printf '%s\n' "$fixture_listeners"
}
pidof() { [ "${dnsmasq_running:-1}" = 1 ] && echo 2807; }
uci() { printf "%s\n" "dhcp.cfg=dnsmasq" "dhcp.cfg.server='$fixture_servers'"; }
fixture_servers=''
fixture_listeners='tcp 0 0 127.0.0.1:53 0.0.0.0:* LISTEN 2807/dnsmasq
udp 0 0 127.0.0.1:53 0.0.0.0:* 2807/dnsmasq'
assert_true 'dnsmasq owns TCP and UDP 53' dns_guard
unknown='udp 0 0 fd22:10::1:53 :::* -'
printf '%s\n' "$fixture_listeners" "$unknown" >"$tmpdir/first-listeners"
fixture_listeners="$fixture_listeners
udp 0 0 fd22:10::1:53 :::* 2807/dnsmasq"
assert_true 'ifup listener resolves to dnsmasq on a fresh snapshot' dns_guard
printf '%s\n' "$unknown" 'udp 0 0 127.0.0.1:53 0.0.0.0:* 123/AdGuardHome' >"$tmpdir/first-listeners"
assert_false 'unresolved socket does not hide a known foreign owner' dns_guard 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" ' [E:dns_port_busy|AdGuardHome]' 'known conflict reported immediately'
fixture_listeners="$unknown"
assert_false 'persistently unknown owner rejected even with dnsmasq running' dns_guard 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" ' [E:dns_port_busy|unknown program]' 'unknown owner error code'
for proto in tcp udp; do
 fixture_listeners="$proto 0 0 :::53 :::* $([ "$proto" != tcp ] || echo LISTEN) 123/AdGuardHome"
 assert_false 'foreign listener rejected' dns_guard 2>"$tmpdir/error"
 assert_file_contains "$tmpdir/error" 'port 53 is used by AdGuardHome' 'foreign program identified from last field'
 assert_file_contains "$tmpdir/error" ' [E:dns_port_busy|AdGuardHome]' 'foreign listener error code'
done
fixture_listeners='udp 0 0 127.0.0.1:5353 0.0.0.0:* 123/AdGuardHome'
assert_true 'other ports allowed' dns_guard
fixture_listeners='udp 0 0 127.0.0.1:53 0.0.0.0:*'
no_p=1 dnsmasq_running=0
assert_false 'unsupported -p without dnsmasq rejected' dns_guard 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" ' [E:dns_port_busy|unknown program]' 'fallback carries the port code'
dnsmasq_running=1
assert_true 'unsupported -p with dnsmasq allowed' dns_guard
fixture_listeners='udp 0 0 127.0.0.1:53 0.0.0.0:* 123/xray' no_p=0
assert_true 'live guard allows running Xray on port 53' dns_guard live
fixture_servers='8.8.8.8'
assert_false 'live guard rejects global forwarders' dns_guard live 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" ' [E:dns_forwarders|8.8.8.8]' 'live guard reports the forwarder code'
fixture_listeners=''
echo dns-passthrough >"$PROFILE_FILE"
assert_true 'unchanged upstreams need no forwarder guard' dns_guard
rm -f "$PROFILE_FILE"
assert_false 'global forwarder rejected' dns_guard 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" 'dnsmasq forwards DNS to 8.8.8.8' 'forwarder named'
service_recover() { :; }
settings_ensure_generated() { :; }
settings_load() { :; }
runtime_dirs_init() { :; }
cron_update() { :; }
RUNTIME_CONFIG="$PKG_TMP_DIR/config.json"
jq '.dns.servers=["1.1.1.1"]' "$ROOT_DIR/tests/fixtures/xray/src/single.json" >"$XRAY_CONFIG"
echo dns-passthrough >"$PROFILE_FILE"
xray_config_prepare() { params="$(cat "$ROOT_DIR/tests/fixtures/xray/params/default.json")"; }
subscription_recover() { :; }
assert_false 'prepare aborts on DNS guard' service_prepare_cmd 2>"$tmpdir/prepare.error"
assert_file_contains "$LAST_ERROR_FILE" 'dnsmasq forwards DNS to 8.8.8.8' 'prepare records guard error'
assert_file_contains "$LAST_ERROR_FILE" ' [E:dns_forwarders|8.8.8.8]' 'prepare preserves the forwarder code'
assert_false 'guard prevents runtime publication' test -e "$RUNTIME_CONFIG"
rm -f "$PROFILE_FILE"
fixture_servers='/lan/192.168.1.1'
assert_true 'domain forwarder allowed' dns_guard
pass 'DNS guard listeners, forwarders and prepare error'
