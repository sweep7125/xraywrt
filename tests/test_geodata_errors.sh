#!/usr/bin/env bash
# Failed staging/metadata always reports an actionable error.
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
upload="/tmp/xraywrt-geodata-errors.$$"
uploaded="/tmp/xraywrt-geodata.errors$$"
trap 'rm -rf "$tmpdir"; rm -f "$upload" "$uploaded"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh xray-config.sh
setup_runtime_paths "$tmpdir"
RUNTIME_CONFIG="$tmpdir/runtime.json"
MEMINFO_FILE=/proc/meminfo
settings_load() { :; }
service_running() { return 1; }
printf new >"$upload"
ln -s "$tmpdir/outside" "$GEODATA_MANUAL_FILE"
assert_false 'unsafe manual metadata fails' geodata_install_file "$upload" unused.dat >"$tmpdir/result" 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" '[E:geodata_write]' 'manual metadata error is not silent'
assert_false 'manual metadata failure releases candidate RAM' test -e "$GEODATA_TMP_DIR/assets"
assert_false 'manual metadata failure preserves active state' test -e "$XRAY_SHARE_DIR/unused.dat"
rm "$GEODATA_MANUAL_FILE"
pass 'manual metadata failure reports error and frees staging'

rm -f "$PKG_TMP_DIR/geodata-check.json.live-refs"
mkdir "$PKG_TMP_DIR/geodata-check.json.live-refs"
assert_false 'unwritable reference scratch fails' geodata_install_file "$upload" unused.dat >"$tmpdir/result" 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" '[E:geodata_write]' 'scratch failure is not silent'
assert_false 'scratch failure releases candidate RAM' test -e "$GEODATA_TMP_DIR/assets"
rmdir "$PKG_TMP_DIR/geodata-check.json.live-refs"
pass 'scratch failure reports error and frees staging'

# The /tmp upload (RAM) is removed after success and after failure.
printf good >"$uploaded"
geodata_install_file "$uploaded" removed.dat >"$tmpdir/result"
assert_false 'successful install removes the upload' test -e "$uploaded"
printf bad >"$uploaded"
assert_false 'unsafe name fails' geodata_install_file "$uploaded" ../bad.dat
assert_false 'failed install removes the upload' test -e "$uploaded"
printf keep >"$upload"
assert_false 'unsafe name fails for a foreign path' geodata_install_file "$upload" ../bad.dat
assert_true 'files outside /tmp/xraywrt-geodata.* are kept' test -e "$upload"
pass 'geodata upload is removed on every exit path'
