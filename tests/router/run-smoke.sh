#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BUILD_DIR="${PROJECT_ROOT}/.build/router"
DIST_DIR="${PROJECT_ROOT}/dist"
LOG_DIR="${BUILD_DIR}/logs"
mkdir -p "${LOG_DIR}"

MODE="${1:-baseline}"
WATCHDOG="${2:-}"

echo "=========================================================="
echo " XrayWRT Real OpenWrt 25.12.6 VM Smoke Test"
echo " Target: x86/64 QEMU TCG | Mode: ${MODE}"
echo "=========================================================="

# 1. Connectivity check
echo -n "[smoke] Testing SSH connectivity..."
if ! "${SCRIPT_DIR}/ssh.sh" true 2>/dev/null; then
  echo " FAILED"
  echo "Error: Cannot connect to OpenWrt VM via ${SCRIPT_DIR}/ssh.sh" >&2
  exit 1
fi
echo " OK"

# 2. Baseline proof
echo "[smoke] Gathering baseline proof..."
"${SCRIPT_DIR}/ssh.sh" "uname -a" | tee "${LOG_DIR}/baseline-uname.txt"
"${SCRIPT_DIR}/ssh.sh" "ubus call system board" | tee "${LOG_DIR}/baseline-board.json"
"${SCRIPT_DIR}/ssh.sh" "apk --version" | tee "${LOG_DIR}/baseline-apk.txt"
"${SCRIPT_DIR}/ssh.sh" "ip -o addr show" | tee "${LOG_DIR}/baseline-ip.txt"
"${SCRIPT_DIR}/ssh.sh" "ps | grep -E 'procd|dropbear' | grep -v grep" | tee "${LOG_DIR}/baseline-procs.txt" || true
"${SCRIPT_DIR}/ssh.sh" "nft list tables" | tee "${LOG_DIR}/baseline-nft.txt"

if [ "${MODE}" != "integration" ] && [ "${MODE}" != "--integration" ]; then
  echo "=========================================================="
  echo " Baseline Proof Complete (OK)"
  echo " Details saved in ${LOG_DIR}/"
  echo " Use './tests/router/run-smoke.sh --integration' for APK & service lifecycle"
  echo "=========================================================="
  exit 0
fi


# 3. Integration verification on XrayWRT core
echo "=========================================================="
echo " Running Integration Smoke Mode"
echo "=========================================================="

VM() { "${SCRIPT_DIR}/ssh.sh" "$@"; }
fail() { echo " FAILED: $*"; exit 10; }

VERSION="$(sed -n 's/^PKG_VERSION:=//p' "${PROJECT_ROOT}/Makefile")"
RELEASE="$(sed -n 's/^PKG_RELEASE:=//p' "${PROJECT_ROOT}/Makefile")"
APP_APK="${DIST_DIR}/luci-app-xraywrt-${VERSION}-r${RELEASE}.apk"
RU_APK="${DIST_DIR}/luci-i18n-xraywrt-ru-${VERSION}-r${RELEASE}.apk"
[ -f "${APP_APK}" ] && [ -f "${RU_APK}" ] || { echo "Error: ${VERSION} APKs not found in ${DIST_DIR}" >&2; exit 2; }

echo "[smoke] Installing ${VERSION} packages..."
# jq is a test tool only (status checks below), not a package dependency.
VM "command -v jq >/dev/null || { apk update >/dev/null && apk add jq >/dev/null; }" || fail "cannot install jq in the guest"
VM "cat > /tmp/mw-app.apk" <"${APP_APK}"
VM "cat > /tmp/mw-ru.apk" <"${RU_APK}"
VM "apk add --allow-untrusted /tmp/mw-app.apk /tmp/mw-ru.apk" | tee "${LOG_DIR}/apk-install.log"
VM "test -s /usr/lib/lua/luci/i18n/xraywrt.ru.lmo" || fail "Russian catalog missing"

echo -n "[smoke] LuCI sessions: root reads the xraywrt UCI, the read-only group does not..."
VM "sh -s" <<'EOF' || fail "rpcd ACL"
uci_get() { ubus call uci get "{\"ubus_rpc_session\":\"$1\",\"config\":\"xraywrt\"}" >/dev/null; }
# The login LuCI does: root gets the read and write sections of every ACL group.
sid="$(ubus call session login '{"username":"root","password":""}' | jq -r .ubus_rpc_session)"
uci_get "$sid" || { echo " root session cannot uci get xraywrt"; exit 1; }
ubus call session destroy "{\"ubus_rpc_session\":\"$sid\"}"
# Only the group's read section, granted as rpcd parses it (an array: objects with the "read" function).
sid="$(ubus call session create '{"timeout":60}' | jq -r .ubus_rpc_session)"
jq -c --arg sid "$sid" '."luci-app-xraywrt".read | to_entries[] | {ubus_rpc_session: $sid, scope: .key, objects:
	(if (.value | type) == "array" then [.value[] | [., "read"]] else [.value | to_entries[] | .key as $o | .value[] | [$o, .]] end)}' \
	/usr/share/rpcd/acl.d/luci-app-xraywrt.json | while read -r grant; do ubus call session grant "$grant" || exit 1; done || exit 1
uci_get "$sid" 2>/dev/null && { echo " the read-only group can uci get xraywrt"; exit 1; }
ubus call session destroy "{\"ubus_rpc_session\":\"$sid\"}"
EOF
echo " OK"

# XRAY_TEST_CORE=installed: keep the core already in the guest (e.g. the
# xraywrt-core package, which core-update --file must not replace).
if [ "${XRAY_TEST_CORE:-}" = installed ]; then
  echo "[smoke] Using the installed core (XRAY_TEST_CORE=installed)..."
  VM "/usr/bin/xraywrt core-version-json" | tee "${LOG_DIR}/core-version.json" | grep -q '"installed":true' || fail "no installed core"
else
  CORE_APK="${DIST_DIR}/xraywrt-core_0.30.0-r1_x86_64.apk"
  [ -f "$CORE_APK" ] || fail "build the XrayWRT core 0.30.0-r1 x86_64 VM package first"
  echo "[smoke] Installing XrayWRT core 0.30.0-r1 VM package..."
  VM "cat > /tmp/core.apk" <"$CORE_APK"
  VM "apk add --allow-untrusted /tmp/core.apk" | tee "${LOG_DIR}/core-install.log"
  VM "apk info -e 'xraywrt-core=0.30.0-r1' >/dev/null" || fail "core package version is not 0.30.0-r1"
fi

# The minimal provider config: direct only, WAN DNS.
deploy_config() {
  VM "cat > /opt/xraywrt/config.json" <<'EOF'
{
  "log": {"loglevel": "info"},
  "dns": {"servers": ["localhost"]},
  "outbounds": [{"tag": "xwrt-direct", "protocol": "freedom"}]
}
EOF
}
echo "[smoke] Deploying minimal provider config (direct only, WAN DNS)..."
# A service left running by an earlier run would keep its old runtime config.
VM "/etc/init.d/xraywrt stop" >/dev/null 2>&1 || :
deploy_config

wait_ready() {
  local i
  for i in $(seq 1 45); do
    VM "/usr/bin/xraywrt status-json | jq -e '.running and .policy_active and .dns_ok' >/dev/null" && return 0
    sleep 2
  done
  return 1
}

echo -n "[smoke] start..."
VM "/etc/init.d/xraywrt enable; /etc/init.d/xraywrt start"
wait_ready || fail "service not ready"
echo " OK"

echo -n "[smoke] dnsmasq conf-dir redirect..."
VM "grep -qx 'server=127.0.0.1#7874' /tmp/dnsmasq.*.d/xraywrt.conf" || fail "conf file missing"
VM "uci show dhcp | grep -q 7874" && fail "UCI must not be modified"
echo " OK"

echo -n "[smoke] DNS answers through dnsmasq..."
VM "nslookup openwrt.org 127.0.0.1 | grep -q Address" || fail "no DNS answer"
echo " OK"

echo -n "[smoke] nft and policy routing (IPv4 + IPv6)..."
VM "nft list table inet xraywrt" >"${LOG_DIR}/nft-xraywrt.txt"
grep -q 'tproxy ip6 to \[::1\]:7894' "${LOG_DIR}/nft-xraywrt.txt" || fail "no IPv6 TPROXY"
VM "ip -4 rule | grep -q 0x8000000" || fail "no IPv4 rule"
VM "[ ! -e /proc/net/if_inet6 ] || ip -6 rule | grep -q 0x8000000" || fail "no IPv6 rule"
echo " OK"

echo "[smoke] reload without provider DNS..."
VM "sed -i '/\"dns\":/d' /opt/xraywrt/config.json"
VM "/etc/init.d/xraywrt reload"
wait_ready || fail "not ready after reload"
VM "ls /tmp/dnsmasq.*.d/xraywrt.conf >/dev/null 2>&1" && fail "redirect left in passthrough"
VM "nslookup -type=a example.org 127.0.0.1 | grep -q '^Name:'" || fail "no passthrough DNS answer"

echo -n "[smoke] stop is synchronous..."
VM "/etc/init.d/xraywrt stop"
VM "ls /tmp/dnsmasq.*.d/xraywrt.conf >/dev/null 2>&1" && fail "conf file left after stop"
VM "nft list table inet xraywrt >/dev/null 2>&1" && fail "nft table left after stop"
VM "ip rule | grep -q 0x8000000" && fail "ip rule left after stop"
echo " OK"

if [ "${WATCHDOG}" = "--watchdog" ]; then
  echo -n "[smoke] watchdog fail-closed with frozen Xray..."
  # The passthrough row above removed provider DNS; the DNS redirect must stay closed too.
  deploy_config
  VM "/etc/init.d/xraywrt start"
  wait_ready || fail "not ready before watchdog test"
  OLD_PID="$(VM 'cat /var/run/xraywrt/xray.pid' | tr -d '\r\n')"
  VM "kill -STOP ${OLD_PID}"
  for i in $(seq 1 30); do
    sleep 3
    VM "ls /tmp/dnsmasq.*.d/xraywrt.conf >/dev/null && nft list table inet xraywrt >/dev/null" || fail "policy lost"
    NEW_PID="$(VM 'cat /var/run/xraywrt/xray.pid 2>/dev/null || :' | tr -d '\r\n')"
    if [ -n "$NEW_PID" ] && [ "$NEW_PID" != "$OLD_PID" ]; then break; fi
  done
  [ -n "$NEW_PID" ] && [ "$NEW_PID" != "$OLD_PID" ] || fail "hung core not restarted"
  OLD_PID="$NEW_PID"
  wait_ready || fail "not ready after watchdog restart"
  echo " OK"
  echo -n "[smoke] crashed Xray is respawned..."
  VM "kill -KILL ${OLD_PID}"
  sleep 5
  wait_ready || fail "not ready after the core crash"
  NEW_PID="$(VM 'cat /var/run/xraywrt/xray.pid' | tr -d '\r\n')"
  [ "${NEW_PID}" != "${OLD_PID}" ] || fail "Xray was not respawned"
  echo " OK"

  echo -n "[smoke] restart with a rejected config stays closed and retries..."
  VM "sed -i 's/\"freedom\"/\"no-such-protocol\"/' /opt/xraywrt/config.json"
  VM "/etc/init.d/xraywrt restart" >/dev/null 2>&1 || :
  sleep 15
  VM "ls /tmp/dnsmasq.*.d/xraywrt.conf >/dev/null && nft list table inet xraywrt >/dev/null" || fail "policy lost after a failed restart"
  VM "ubus call service list '{\"name\":\"xraywrt\"}' | jq -e '.xraywrt.instances.instance1' >/dev/null" || fail "no supervisor instance after a failed restart"
  VM "/usr/bin/xraywrt status-json | jq -e '.running | not' >/dev/null" || fail "Xray running with a rejected config"
  echo " OK"

  echo -n "[smoke] router download retries directly while Xray is down..."
  FETCH_URL="https://downloads.openwrt.org/"
  VM "curl -fsS --max-time 10 -o /dev/null ${FETCH_URL}" 2>/dev/null && fail "router traffic was not intercepted"
  # Control: with the WAN answer pinned, only the source ports may get the download through.
  FETCH_IP="$(VM "nslookup -type=a downloads.openwrt.org 10.0.2.3" | awk '/^Name:/ { n = 1 } n && /^Address/ && ip == "" { ip = $NF } END { print ip }' | tr -d '\r')"
  [ -n "${FETCH_IP}" ] || fail "no WAN DNS answer for the control download"
  VM "curl -fsS --max-time 10 --resolve downloads.openwrt.org:443:${FETCH_IP} -o /dev/null ${FETCH_URL}" 2>/dev/null && fail "router TCP was not intercepted"
  VM ". /usr/lib/xraywrt/constants.sh && . /usr/lib/xraywrt/helpers.sh && xraywrt_load_modules && http_fetch ${FETCH_URL} /tmp/mw-direct.html 1048576 30 && test -s /tmp/mw-direct.html" || fail "direct fallback download failed"
  VM "logread -e xraywrt | grep -q 'failed; retrying directly'" || fail "fallback not logged"
  VM "nft list chain inet xraywrt mangle_output | grep -q 'tcp sport 61000-61999 counter packets [1-9]'" || fail "direct port rule not used"
  echo " OK"

  echo -n "[smoke] restoring the config recovers without Stop..."
  deploy_config
  wait_ready || fail "not ready after the config was restored"
  VM "/etc/init.d/xraywrt stop"
  echo " OK"
fi

echo "=========================================================="
echo " All Integration Tests PASSED successfully!"
echo "=========================================================="
