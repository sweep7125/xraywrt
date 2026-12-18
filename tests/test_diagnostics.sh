#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/bin" "$tmpdir/proc/123"
export DIAG_FIXTURE="$tmpdir"
cat >"$tmpdir/bin/apk" <<'APK'
#!/bin/ash
echo "$*" >>"$DIAG_FIXTURE/apk.calls"
case "$*" in
info) cat "$DIAG_FIXTURE/installed" ;;
'info -e '*) grep -qxF "$3" "$DIAG_FIXTURE/installed" ;;
*) exit 99 ;;
esac
APK
cat >"$tmpdir/bin/df" <<'DF'
#!/bin/ash
case "$1 $2" in
'-kP /opt/xraywrt') cat "$DIAG_FIXTURE/df" ;;
'-kP /tmp') printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\ntmpfs 64000 4000 60000 7%% /tmp\n' ;;
*) exit 99 ;;
esac
DF
chmod +x "$tmpdir/bin/"*
export PATH="$tmpdir/bin:$PATH"
: >"$tmpdir/installed"
printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/root 100000 48800 51200 49%% /\n' >"$tmpdir/df"
printf 'MemTotal: 100000 kB\nMemAvailable: 30000 kB\n' >"$tmpdir/proc/meminfo"
printf 'Name: xray\nVmRSS: 45000 kB\n' >"$tmpdir/proc/123/status"
# comm with spaces and parentheses must not shift the starttime field (22).
printf '123 (xray (a) b) S 1 123 123 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 7 0 360000 50000000 11250\n' >"$tmpdir/proc/123/stat"
printf '93784.52 180000.10\n' >"$tmpdir/proc/uptime"
mkdir -p "$tmpdir/proc/sys/net/netfilter"
echo 1234 >"$tmpdir/proc/sys/net/netfilter/nf_conntrack_count"
echo 16384 >"$tmpdir/proc/sys/net/netfilter/nf_conntrack_max"
printf "DISTRIB_ID='OpenWrt'\nDISTRIB_RELEASE='24.10.0'\nDISTRIB_ARCH='aarch64_cortex-a53'\nDISTRIB_TARGET='mediatek/filogic'\nDISTRIB_DESCRIPTION='OpenWrt 24.10.0 r28427-6df0e3d02a'\n" >"$tmpdir/openwrt_release"
echo 'MSK-3' >"$tmpdir/TZ"
printf 'nameserver 192.0.2.53\nnameserver 127.0.0.1\nnameserver 2001:db8::53\n' >"$tmpdir/resolv.conf.auto"
echo 123 >"$tmpdir/pid"
cp "$ROOT_DIR/tests/fixtures/xray/out/single.core.json" "$tmpdir/runtime.json"
# Relocate the per-process status; run the real implementation under BusyBox ash/awk.
sed -e "s|/proc/\$pid/st|$tmpdir/proc/\$pid/st|g" -e "s|/proc/uptime|$tmpdir/proc/uptime|; s|/proc/sys/|$tmpdir/proc/sys/|g; s|/etc/openwrt_release|$tmpdir/openwrt_release|" \
	"$XRAYWRT_LIB_DIR/status.sh" >"$tmpdir/status.sh"
sed "s|/lib/apk/db/installed|$tmpdir/apk-installed|g" "$XRAYWRT_LIB_DIR/pkg.sh" >"$tmpdir/pkg.sh"
cat >"$tmpdir/diagnostics" <<'RUN'
#!/bin/ash
. "$XRAYWRT_LIB_DIR/constants.sh"
. "$XRAYWRT_LIB_DIR/helpers.sh"
. "$DIAG_FIXTURE/status.sh"
. "$XRAYWRT_LIB_DIR/dns.sh"
netstat() { printf '%s\n' "${DIAG_LISTENERS:-}"; }
uci() { [ "$*" != '-q get firewall.@defaults[0].flow_offloading' ] || printf '%s\n' "${DIAG_OFFLOAD:-}"; }
. "$DIAG_FIXTURE/pkg.sh"
SYSTEM_TZ_FILE="$DIAG_FIXTURE/TZ"
DNS_AUTO_RESOLVFILE="$DIAG_FIXTURE/resolv.conf.auto"
RUNTIME_CONFIG="$DIAG_FIXTURE/runtime.json"
MEMINFO_FILE="$DIAG_FIXTURE/proc/meminfo"
PKG_TMP_DIR="$DIAG_FIXTURE/pkgtmp"
XRAY_CONFIG="$DIAG_FIXTURE/config.json"
CONFIG_OK_FILE="$DIAG_FIXTURE/config.ok"
CONFIG_ERR_FILE="$DIAG_FIXTURE/config.err"
service_pid() { cat "$DIAG_FIXTURE/pid" 2>/dev/null; }
awk() {
 case "$*" in *"$DIAG_FIXTURE/apk-installed"*) echo read >>"$DIAG_FIXTURE/db.reads" ;; esac
 busybox awk "$@"
}
diagnostics_json
RUN
chmod +x "$tmpdir/diagnostics"
diag() { ash "$tmpdir/diagnostics"; }

assert_eq null "$(diag | jq .dns_guard_error)" 'diagnostics reports healthy DNS'
export DIAG_LISTENERS='udp 0 0 127.0.0.1:53 0.0.0.0:* 123/AdGuardHome'
assert_true 'diagnostics includes DNS guard error' bash -c '[[ "$1" == *"port 53 is used by AdGuardHome"* ]]' _ "$(diag | jq -r .dns_guard_error)"
unset DIAG_LISTENERS

case "${1:-all}" in
all|conflicts)
 printf 'P:podkop\nV:1\n\nP:foo\n\nP:https-dns-proxy\n' >"$tmpdir/apk-installed"
 assert_eq '["podkop","https-dns-proxy"]' "$(diag | jq -c .conflicts)" 'installed conflicts in authoritative order'
 assert_eq 1 "$(wc -l <"$tmpdir/db.reads" | tr -d ' ')" 'one awk reads package database'
 assert_false 'diagnostics does not invoke package manager' test -e "$tmpdir/apk.calls"
 rm "$tmpdir/apk-installed"
 assert_eq '[]' "$(diag | jq -c .conflicts)" 'no installed conflicts'
 pass 'diagnostics conflicts'
 ;;&
all|resources)
 assert_eq '{"conflicts":[],"flash_free_kb":51200,"ram_available_kb":30000,"xray_rss_kb":45000}' "$(diag | jq -c 'del(.tmp_xraywrt_kb, .tmp_free_kb, .config_test, .dns_guard_error, .router_model, .openwrt, .uptime_s, .xray_uptime_s, .local_time, .conntrack, .flow_offloading, .wan_dns)')" 'baseline diagnostics JSON unchanged except temporary storage and system facts'
 assert_eq '[51200,30000,45000]' "$(diag | jq -c '[.flash_free_kb,.ram_available_kb,.xray_rss_kb]')" 'resource snapshot'
 assert_eq '"OpenWrt 24.10.0 r28427-6df0e3d02a mediatek/filogic aarch64_cortex-a53"' "$(diag | jq -c .openwrt)" 'OpenWrt release, target and architecture'
 # Uptime 93784 s; Xray started at 360000 ticks = 3600 s after boot.
 assert_eq '[93784,90184]' "$(diag | jq -c '[.uptime_s,.xray_uptime_s]')" 'router and Xray uptime in seconds'
 assert_eq '{"count":1234,"max":16384}' "$(diag | jq -c .conntrack)" 'conntrack count and maximum'
 assert_true 'local time carries the router zone' bash -c '[[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}\ MSK\ \(\+0300\)$ ]]' _ "$(diag | jq -r .local_time)"
 assert_eq '["192.0.2.53","2001:db8::53"]' "$(diag | jq -c .wan_dns)" 'WAN DNS servers'
 assert_eq '"off"' "$(diag | jq -c .flow_offloading)" 'flow offloading off by default'
 assert_eq '"software"' "$(DIAG_OFFLOAD=1 diag | jq -c .flow_offloading)" 'software flow offloading'
 rm "$tmpdir/pid"
 assert_eq null "$(diag | jq .xray_rss_kb)" 'stopped Xray has no RSS'
 echo 123 >"$tmpdir/pid"
 rm "$tmpdir/proc/123/status" "$tmpdir/proc/meminfo"
 : >"$tmpdir/df"
 assert_eq '[null,null,null]' "$(diag | jq -c '[.flash_free_kb,.ram_available_kb,.xray_rss_kb]')" 'missing resources are null'
 mkdir -p "$tmpdir/pkgtmp"
 printf cache >"$tmpdir/pkgtmp/fixture"
 expected="$(du -sk "$tmpdir/pkgtmp" | awk '{print $1}')"
 assert_eq "$expected" "$(diag | jq -r .tmp_xraywrt_kb)" 'temporary storage snapshot'
 assert_eq false "$(diag | jq 'has("tmp_free_kb")')" 'unused free temporary storage omitted'
 rm -rf "$tmpdir/pkgtmp"
 assert_eq null "$(diag | jq .tmp_xraywrt_kb)" 'absent temporary files unknown'
 pass 'diagnostics resources'
 ;;&
all|ports)
 # The obsolete ports snapshot is not part of diagnostics.
 assert_eq 'false' "$(diag | jq 'has("open_proxy_ports") or has("ports")')" 'no open proxy ports with a runtime config'
 rm "$tmpdir/runtime.json"
 assert_eq 'false' "$(diag | jq 'has("open_proxy_ports") or has("ports")')" 'missing runtime config'
 pass 'diagnostics omit unused ports'
 ;;&
all|configtest)
 # Spec 15: the last `run -test` result.
 assert_eq '{"valid":null,"output":[]}' "$(diag | jq -c .config_test)" 'no recorded test'
 echo '{}' >"$tmpdir/config.json"
 touch -d '2000-01-01' "$tmpdir/config.json"
 printf 'Failed to start: main: failed to load config files\n> infra/conf: unknown protocol\n' >"$tmpdir/config.err"
 assert_eq '{"valid":false,"output":["Failed to start: main: failed to load config files","> infra/conf: unknown protocol"]}' "$(diag | jq -c .config_test)" 'recorded rejection'
 rm "$tmpdir/config.err"
 touch "$tmpdir/config.ok"
 assert_eq '{"valid":true,"output":[]}' "$(diag | jq -c .config_test)" 'recorded success'
 pass 'diagnostics last config test'
 ;;&
all|wrapper)
 assert_eq diagnostics-json "$(XRAYWRT_BACKEND=/bin/echo ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" diagnostics-json)" 'read wrapper allows diagnostics'
 assert_false 'read wrapper rejects extra argument' env XRAYWRT_BACKEND=/bin/echo ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" diagnostics-json extra
 assert_false 'read wrapper rejects empty argument' env XRAYWRT_BACKEND=/bin/echo ash "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" diagnostics-json ''
 xraywrt_cli_copy >"$tmpdir/cli"
 sed -i '/^case "$cmd" in/i diagnostics_json() { echo diagnostics-dispatched; }' "$tmpdir/cli"
 assert_eq diagnostics-dispatched "$(ash "$tmpdir/cli" diagnostics-json)" 'CLI dispatches diagnostics'
 assert_false 'CLI rejects arguments' ash "$tmpdir/cli" diagnostics-json extra >/dev/null 2>&1
 pass 'diagnostics read boundary'
 ;;
esac
