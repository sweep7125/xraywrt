#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
source_init_xraywrt_lib
load_modules helpers.sh validate.sh service.sh
setup_runtime_paths "$tmpdir"
SKIP_START_FILE="$tmpdir/skip-start"
XRAYWRT_CLI=cli
cli() { service_recover; return 1; }
pgrep() { return 1; }
service_pid() { return 1; }
nft_cleanup() { rm -f "$tmpdir/nft"; }
route_cleanup() { rm -f "$tmpdir/routes"; }
dns_cleanup() { rm -f "$tmpdir/dns.conf"; }
touch "$RUNNING_MARKER" "$tmpdir/dns.conf" "$tmpdir/nft" "$tmpdir/routes"
action=restart stop_service
service_recover
assert_false 'invalid config aborts restart' start_service 2>/dev/null
action=stop XRAYWRT_UPDATE_CONTROL=1 stop_service
service_recover
for file in dns.conf nft routes; do assert_true 'restart and package stop retain policy' test -f "$tmpdir/$file"; done
action=stop stop_service
service_recover
for file in dns.conf nft routes; do assert_false 'explicit Stop clears policy' test -f "$tmpdir/$file"; done
pass 'only explicit Stop removes interception and DNS'
