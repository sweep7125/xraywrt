#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
load_modules constants.sh helpers.sh validate.sh xray-config.sh core.sh subscription.sh service.sh
setup_runtime_paths "$tmpdir"
CONFIG_TESTED_FILE="$PKG_STATE_DIR/config.tested"
CONFIG_REJECTED_FILE="$PKG_STATE_DIR/config.rejected"
RUNTIME_CONFIG="$PKG_TMP_DIR/config.json"
XRAY_SHARE_DIR="$tmpdir/share"
mkdir -p "$XRAY_SHARE_DIR"
XRAY_BIN="$tmpdir/core"
export TEST_CORE_DIR="$tmpdir"
cat >"$XRAY_BIN" <<'CORE'
#!/bin/sh
if [ "$1" = version ]; then cat "$TEST_CORE_DIR/version"; exit 0; fi
echo test >>"$TEST_CORE_DIR/calls"
[ ! -f "$TEST_CORE_DIR/reject" ] || { echo 'invalid config' >&2; exit 1; }
CORE
chmod +x "$XRAY_BIN"
printf 'Xray 1.2.3 (Xray, Penetrates Everything.)\n' >"$tmpdir/version"
printf '{"remarks":"A"}\n' >"$XRAY_CONFIG"
xray_config_generate() { cp "$1" "$2"; printf 'profile\n' >"$2.profile"; }
xray_config_key() { return 1; }
xray_config_prepare() { :; }
settings_load() { :; }
cron_update() { :; }
service_ready() { return 0; }
policy_apply() { :; }
assert_stamp() {
 local hash share
 hash="$(sha256sum "$1" | cut -d' ' -f1)"
 share=""
 if [ -f "$XRAY_SHARE_DIR/geosite.dat" ]; then share="$(sha256sum "$XRAY_SHARE_DIR/geosite.dat")"; fi
 share="$(printf '%s' "$share" | sha256sum | cut -d' ' -f1)"
 assert_true 'successful config test writes stamp' test -f "$CONFIG_TESTED_FILE"
 assert_eq "$hash $2 $share" "$(cat "$CONFIG_TESTED_FILE")" 'stamp identifies config bytes, tested core and geodata'
}
run_case() (
 case "$1" in
 miss)
  # File arguments only: the geodata listing is hashed from stdin.
  sha256sum() { [ $# -eq 0 ] || echo hash >>"$tmpdir/hashes"; command sha256sum "$@"; }
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq 1 "$(wc -l <"$tmpdir/hashes" | tr -d ' ')" 'start stamp miss hashes runtime config only once'
  assert_eq 1 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'start stamp miss tests core'
  assert_stamp "$RUNTIME_CONFIG" 1.2.3
  ;;
 hit)
  runtime_config_build "$RUNTIME_CONFIG"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq 1 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'start stamp hit skips duplicate core test'
  assert_stamp "$RUNTIME_CONFIG" 1.2.3
  ;;
 config)
  runtime_config_build "$RUNTIME_CONFIG"
  printf '{"remarks":"B"}\n' >"$XRAY_CONFIG"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq 2 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'config change retests core'
  assert_stamp "$RUNTIME_CONFIG" 1.2.3
  ;;
 core)
  runtime_config_build "$RUNTIME_CONFIG"
  printf 'Xray 1.2.4 (Xray, Penetrates Everything.)\n' >"$tmpdir/version"
  rm -f "$CORE_VERSION_CACHE"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq 2 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'core version change retests config'
  assert_stamp "$RUNTIME_CONFIG" 1.2.4
  ;;
 geodata)
  xray_config_generate() { cp "$1" "$2"; printf 'geodata-ref geosite.dat\n' >"$2.profile"; }
  printf 'v1\n' >"$XRAY_SHARE_DIR/geosite.dat"
  printf 'x\n' >"$XRAY_SHARE_DIR/unused.dat"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_false 'start prunes unused geodata before the stamp' test -e "$XRAY_SHARE_DIR/unused.dat"
  printf 'v2\n' >"$XRAY_SHARE_DIR/geosite.dat"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq 2 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'geodata change retests config'
  assert_stamp "$RUNTIME_CONFIG" 1.2.3
  ;;
 candidate)
  xray_config_test "$XRAY_CONFIG" "$XRAY_BIN"
  assert_stamp "$XRAY_CONFIG" 1.2.3
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq 1 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'successful explicit-binary test seeds start stamp'
  ;;
 failed)
  touch "$tmpdir/reject"
  assert_false 'rejected config fails' xray_config_test "$XRAY_CONFIG" 2>/dev/null
  assert_false 'failed first test does not stamp' test -e "$CONFIG_TESTED_FILE"
  rm "$tmpdir/reject"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_stamp "$RUNTIME_CONFIG" 1.2.3
  cp "$CONFIG_TESTED_FILE" "$tmpdir/stamp.before"
  touch "$tmpdir/reject"
  printf '{"remarks":"B"}\n' >"$XRAY_CONFIG"
  assert_false 'changed rejected config fails start' runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_true 'failed test preserves previous stamp' cmp -s "$tmpdir/stamp.before" "$CONFIG_TESTED_FILE"
  # The respawned supervisor rebuilds a missing file instead of running a rejected or stale one.
  assert_false 'rejected config leaves no runtime config' test -e "$RUNTIME_CONFIG"
  ;;
 rejected)
  # The supervisor retries about every 5 s: a rejection must not re-download geodata each time.
  MEMINFO_FILE="$tmpdir/meminfo"
  printf 'MemAvailable: 262144 kB\n' >"$MEMINFO_FILE"
  http_fetch() { echo "$1" >>"$tmpdir/fetches"; FETCH_ERROR=""; [ ! -f "$tmpdir/offline" ] || { FETCH_ERROR=network; return 1; }; printf 'site\n' >"$2"; }
  xray_config_generate() { cp "$1" "$2"; printf 'geodata geosite.dat https://cdn.example.com/geosite.dat\ngeodata-ref geosite.dat\n' >"$2.profile"; warn 'config: provider warning'; }
  touch "$tmpdir/offline"
  assert_false 'offline start fails' runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_false 'offline start fails again' runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_eq 2 "$(wc -l <"$tmpdir/fetches" | tr -d ' ')" 'a failed download is retried'
  assert_false 'a failed download is not stored as a rejection' test -e "$CONFIG_REJECTED_FILE"
  rm -f "$tmpdir/offline" "$tmpdir/fetches"
  # Over the limit now may fit the RAM-reduced limit later: not stored either.
  http_fetch() { echo "$1" >>"$tmpdir/fetches"; FETCH_ERROR=too_large; return 1; }
  assert_false 'too large download fails start' runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_false 'a too large download is not stored as a rejection' test -e "$CONFIG_REJECTED_FILE"
  http_fetch() { echo "$1" >>"$tmpdir/fetches"; FETCH_ERROR=""; printf 'site\n' >"$2"; }
  rm -f "$tmpdir/fetches"
  # Xray never judged a config it could not get the geodata memory for.
  printf 'MemAvailable: 1 kB\n' >"$MEMINFO_FILE"
  assert_false 'low-memory start fails' runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_false 'a geodata RAM failure is not stored as a rejection' test -e "$CONFIG_REJECTED_FILE"
  printf 'MemAvailable: 262144 kB\n' >"$MEMINFO_FILE"
  touch "$tmpdir/reject"
  # procd sends stderr to syslog: count it with logger calls.
  logger() { echo "$*" >>"$tmpdir/syslog"; }
  assert_false 'rejected config fails start' start_error_run runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_file_contains "$tmpdir/syslog" 'config: provider warning' 'the first rejection logs the warnings'
  : >"$tmpdir/syslog"
  assert_eq '1 1' "$(wc -l <"$tmpdir/fetches" | tr -d ' ') $(wc -l <"$tmpdir/calls" | tr -d ' ')" 'first rejection downloads and tests'
  assert_file_contains "$LAST_ERROR_FILE" 'invalid config' 'first rejection records the Xray error'
  cp "$LAST_ERROR_FILE" "$tmpdir/first.last"
  assert_false 'unchanged rejected config fails again' start_error_run runtime_config_build "$RUNTIME_CONFIG" 2>>"$tmpdir/syslog"
  assert_eq '1 1' "$(wc -l <"$tmpdir/fetches" | tr -d ' ') $(wc -l <"$tmpdir/calls" | tr -d ' ')" 'retry of a rejected config neither downloads nor tests'
  # Home shows the start error: a retry must keep Xray's reason, not replace it.
  assert_eq "$(cat "$tmpdir/first.last")" "$(cat "$LAST_ERROR_FILE")" 'retry of a rejected config keeps the Xray error'
  assert_true 'retry of a rejected config logs nothing' test ! -s "$tmpdir/syslog"
  unset -f logger
  assert_true 'fast failure keeps the config invalid' test -f "$CONFIG_INVALID_FILE"
  assert_false 'rejected config leaves no runtime config' test -e "$RUNTIME_CONFIG"
  touch -d "@$(($(date +%s) - 31 * 60))" "$CONFIG_REJECTED_FILE"
  assert_false 'old rejection fails start' runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_eq '2 2' "$(wc -l <"$tmpdir/fetches" | tr -d ' ') $(wc -l <"$tmpdir/calls" | tr -d ' ')" 'a rejection older than 30 minutes is tested again'
  rm -f "$tmpdir/reject"
  printf '{"remarks":"B"}\n' >"$XRAY_CONFIG"
  runtime_config_build "$RUNTIME_CONFIG"
  assert_eq '3 3' "$(wc -l <"$tmpdir/fetches" | tr -d ' ') $(wc -l <"$tmpdir/calls" | tr -d ' ')" 'changed config is tested again'
  ;;
 missing)
  # No asset provides geoip.dat: every retry would download geosite.dat and fail the same way.
  MEMINFO_FILE="$tmpdir/meminfo"
  printf 'MemAvailable: 262144 kB\n' >"$MEMINFO_FILE"
  http_fetch() { echo "$1" >>"$tmpdir/fetches"; FETCH_ERROR=""; printf 'site\n' >"$2"; }
  xray_config_generate() { cp "$1" "$2"; printf 'geodata geosite.dat https://cdn.example.com/geosite.dat\ngeodata-ref geosite.dat\ngeodata-ref geoip.dat\n' >"$2.profile"; }
  assert_false 'missing geodata fails start' start_error_run runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_file_contains "$LAST_ERROR_FILE" '[E:geodata_missing|geoip.dat]' 'missing geodata is the start error'
  assert_true 'missing geodata is stored as a rejection' test -s "$CONFIG_REJECTED_FILE"
  cp "$LAST_ERROR_FILE" "$tmpdir/first.last"
  assert_false 'missing geodata fails again' start_error_run runtime_config_build "$RUNTIME_CONFIG" 2>/dev/null
  assert_eq '1 0' "$(wc -l <"$tmpdir/fetches" | tr -d ' ') $(cat "$tmpdir/calls" 2>/dev/null | wc -l | tr -d ' ')" 'retry of missing geodata neither downloads nor tests'
  assert_eq "$(cat "$tmpdir/first.last")" "$(cat "$LAST_ERROR_FILE")" 'retry of missing geodata keeps its error'
  ;;
 reload)
  runtime_config_build "$RUNTIME_CONFIG"
  printf '{"remarks":"B"}\n' >"$XRAY_CONFIG"
  xray_config_test "$XRAY_CONFIG"
  assert_stamp "$XRAY_CONFIG" 1.2.3
  service_reload
  assert_eq 3 "$(wc -l <"$tmpdir/calls" | tr -d ' ')" 'changed reload tests even with matching stamp'
  ;;
 esac
)
cases=(miss hit config core geodata candidate failed rejected missing reload)
[ $# -eq 0 ] || cases=("$@")
for scenario in "${cases[@]}"; do
 rm -f "$tmpdir/calls" "$tmpdir/hashes" "$tmpdir/reject" "$tmpdir/fetches" "$CONFIG_TESTED_FILE" "$CONFIG_REJECTED_FILE" "$CORE_VERSION_CACHE" "$XRAY_SHARE_DIR"/*
 printf 'Xray 1.2.3 (Xray, Penetrates Everything.)\n' >"$tmpdir/version"
 printf '{"remarks":"A"}\n' >"$XRAY_CONFIG"
 run_case "$scenario"
 pass "config test stamp: $scenario"
done
