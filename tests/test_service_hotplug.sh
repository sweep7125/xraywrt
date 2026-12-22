#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/bin" "$tmpdir/run" "$tmpdir/xray"
export HOTPLUG_TEST_DIR="$tmpdir" PATH="$tmpdir/bin:$PATH"
sed -e "s|/var/run/xraywrt|$tmpdir/run|g" -e "s|/opt/xraywrt|$tmpdir/xray|g" \
 "$XRAYWRT_LIB_DIR/constants.sh" >"$tmpdir/constants.sh"
sed -e "s|/usr/lib/xraywrt/constants.sh|$tmpdir/constants.sh|g" \
 -e "s|/etc/config/xraywrt|$tmpdir/uci-config|g" -e "s|/usr/bin/xraywrt|$tmpdir/cli|g" -e "s|/etc/init.d/xraywrt|$tmpdir/init|g" \
 "$ROOT_DIR/rootfs/etc/hotplug.d/iface/90-xraywrt" >"$tmpdir/hotplug.sh"
cat >"$tmpdir/bin/pgrep" <<'PGREP'
#!/bin/sh
[ -f "$HOTPLUG_TEST_DIR/supervisor" ]
PGREP
cat >"$tmpdir/cli" <<'CLI'
#!/bin/sh
[ ! -e /proc/$$/fd/6 ] && [ ! -e /proc/$$/fd/9 ] || echo leaked >"$HOTPLUG_TEST_DIR/leaked"
echo "$*" >"$HOTPLUG_TEST_DIR/command"
CLI
cat >"$tmpdir/init" <<'INIT'
#!/bin/sh
[ ! -e /proc/$$/fd/6 ] && [ ! -e /proc/$$/fd/9 ] || echo leaked >"$HOTPLUG_TEST_DIR/leaked"
case "$1" in
enabled) [ ! -f "$HOTPLUG_TEST_DIR/disabled" ] ;;
start) [ "$XRAYWRT_UPDATE_CONTROL" = 1 ] || exit 1; echo start >"$HOTPLUG_TEST_DIR/command" ;;
esac
INIT
chmod +x "$tmpdir/bin/pgrep" "$tmpdir/cli" "$tmpdir/init"
cases=(supervisor_ifup supervisor_ifupdate broken fixed uci_fixed not_ready core_exited stopped enabled disabled marker loopback)
[ $# -eq 0 ] || cases=("$@")
for scenario in "${cases[@]}"; do
 rm -f "$tmpdir/command" "$tmpdir/supervisor" "$tmpdir/disabled" "$tmpdir/run/"*
 touch -d '2020-01-01' "$tmpdir/xray/config.json" "$tmpdir/uci-config"
 expected=net-refresh
 action=ifup
 interface=wan
 case "$scenario" in
 supervisor_ifup) touch "$tmpdir/supervisor" ;;
 supervisor_ifupdate) touch "$tmpdir/supervisor"; action=ifupdate ;;
 broken) touch -d '2021-01-01' "$tmpdir/run/config.invalid"; expected=none ;;
 fixed)
  touch -d '2021-01-01' "$tmpdir/run/config.invalid" "$tmpdir/run/last_error"
  touch -d '2022-01-01' "$tmpdir/xray/config.json"
  expected=start
  ;;
 uci_fixed)
  touch -d '2021-01-01' "$tmpdir/run/config.invalid"
  touch -d '2022-01-01' "$tmpdir/uci-config"
  expected=start
  ;;
 not_ready | core_exited)
  case "$scenario" in
  not_ready) error='Xray started but did not become ready. XrayWRT keeps trying by itself; the VPN does not work until then. If this keeps happening, update the subscription or see the log on the Help page. [E:core_not_ready]' ;;
  core_exited) error='Xray stopped unexpectedly. XrayWRT is starting it again by itself; the VPN does not work until then. If this keeps happening, update the subscription or see the log on the Help page. [E:core_exited]' ;;
  esac
  printf '%s\n' "$error" >"$tmpdir/run/last_error"
  touch -d '2021-01-01' "$tmpdir/run/last_error"
  expected=start
  ;;
 stopped) touch "$tmpdir/run/stopped"; expected=none ;;
 enabled) expected=start ;;
 disabled) touch "$tmpdir/disabled"; expected=none ;;
 marker) touch "$tmpdir/run/running" ;;
 loopback) touch "$tmpdir/run/running"; action=ifupdate; interface=loopback; expected=none ;;
 esac
 exec 6>>"$tmpdir/net.flock"
 exec 9>>"$tmpdir/runtime.flock"
 ACTION="$action" INTERFACE="$interface" ash "$tmpdir/hotplug.sh"
 exec 6>&-
 exec 9>&-
 if [ "$expected" = none ]; then
  sleep 0.1
  assert_false "$scenario hotplug starts no operation" test -e "$tmpdir/command"
 else
  wait_until 50 test -e "$tmpdir/command" || :
  assert_true "$scenario hotplug queues operation" test -f "$tmpdir/command"
  assert_eq "$expected" "$(cat "$tmpdir/command")" "$scenario hotplug operation"
 fi
 assert_false 'hotplug children close fd 6 and fd 9' test -e "$tmpdir/leaked"
 pass "service hotplug: $scenario"
done
