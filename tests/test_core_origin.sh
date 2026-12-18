#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
load_modules constants.sh helpers.sh validate.sh fetch.sh core.sh
setup_runtime_paths "$tmpdir"
CORE_TMP_DIR="$PKG_TMP_DIR/core-update"
CORE_JSON_FILE="$tmpdir/core.json"
MEMINFO_FILE="$tmpdir/meminfo"
printf 'MemAvailable: 200000 kB\n' >"$MEMINFO_FILE"
openwrt_arch() { echo aarch64_cortex-a53; }
sha="$(printf 'a%.0s' {1..64})"
asset=xraywrt-core_0.26.2-r1_aarch64_cortex-a53.apk
http_fetch() { echo "$1" >>"$tmpdir/requests"; return 1; }
 pkg_version() { echo 0.26.2-r1; }
 printf '{}\n' >"$CORE_JSON_FILE"
 assert_eq sweep7125/xraywrt "$(xraywrt-json core-repo "$CORE_JSON_FILE")" 'missing repo defaults to legacy'
 for repo in sweep7125/xraywrt sweep7125/xraywrt-core; do
  jq -nc --arg repo "$repo" '{repo:$repo}' >"$CORE_JSON_FILE"
  assert_eq "$repo" "$(xraywrt-json core-repo "$CORE_JSON_FILE")" 'explicit known repo retained'
 done
 failures=0
 for invalid in '"sweep7125/xraywrt-core\n"' '"sweep7125/xraywrt-core\u0000"' '"sweep7125/xraywrt\r"' '"sweep7125/xraywrt-core\t"' 'null' 'false' '123' '[]' '{}' '""' '"other/repo"'; do
  jq -nc --arg a "$asset" --arg s "$sha" --argjson r "$invalid" '{source:"package",tag:"v0.26.2",version:"0.26.2-r1",asset:$a,sha256:$s,size:123,repo:$r}' >"$CORE_JSON_FILE"
  rm -f "$tmpdir/requests"
  if core_pkg_old_fetch || [ -e "$tmpdir/requests" ]; then
   printf 'FAIL: invalid rollback repo reached fetch or succeeded: %s\n' "$invalid" >&2
   failures=$((failures + 1))
  fi
 done
 [ "$failures" = 0 ] || exit 1
pass 'core rollback origins'
