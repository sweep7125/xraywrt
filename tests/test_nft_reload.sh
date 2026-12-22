#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
export RELOAD_TEST_DIR="$tmpdir"
module_function nft_render nft_render_real >"$tmpdir/real.sh"

failed=0
for scenario in same list setting profile remote table_missing ipv6 prefix failure cleanup; do
 if ash -s "$scenario" <<'ASH'
set -e
. "$XRAYWRT_LIB_DIR/constants.sh"
. "$XRAYWRT_LIB_DIR/helpers.sh"
xraywrt_load_modules
scenario="$1"
test_root="$RELOAD_TEST_DIR/$scenario"
PKG_TMP_DIR="$test_root/tmp"
PKG_STATE_DIR="$test_root/run"
NFT_APPLIED_FILE="$PKG_TMP_DIR/nft.applied"
FW4_INPUT_INCLUDE="$test_root/fw4/30-xraywrt.nft"
NET_FP_FILE="$PKG_STATE_DIR/net.fp"
RUNTIME_LOCK_FILE="$PKG_STATE_DIR/runtime.flock"
PROFILE_FILE="$test_root/profile"
POLICY_CACHE_DIR="$test_root/cache"
LIST_DIR="$test_root/lists"
RULES_FILE="$LIST_DIR/rules.txt"
SRC_LIST_FILE="$LIST_DIR/src"
DIRECT_SRC_LIST_FILE="$LIST_DIR/direct_src"
RUNTIME_CONFIG="$test_root/runtime.json"
XRAY_SHARE_DIR="$test_root/share"
mkdir -p "$XRAY_SHARE_DIR"
mkdir -p "$PKG_TMP_DIR" "$PKG_STATE_DIR" "$POLICY_CACHE_DIR"
lists_ensure_files
printf 'profile-schema 1\nfake-enabled 0\nmode fake-ip\ndns redir-host\nhas proxy-ips\nproxy-ip 1.1.1.1;443\n' >"$PROFILE_FILE"
printf '{}\n' >"$RUNTIME_CONFIG"
geodata_snapshot
settings_load
service_ready() { return 0; }
cron_update() { :; }
lists_update_remote() { :; }
route_setup() { echo route >>"$test_root/events"; }
dns_apply() { echo dns >>"$test_root/events"; }
xray_config_generate() { cp "$RUNTIME_CONFIG" "$2"; cp "$PROFILE_FILE" "$2.profile"; }
xray_config_key() { return 1; }
ip() { :; }
route_ipv6_enabled() { return 0; }
nft_active() { [ ! -e "$test_root/missing" ]; }
nft() {
 [ "$1" != list ] || return 1
 [ "$1" != delete ] || { touch "$test_root/missing"; return 0; }
 [ "$1" = -f ] || exit 91
 echo apply >>"$test_root/applies"
 [ ! -e "$test_root/failure" ]
}
# Keep the real renderer, recording whether the expensive pass ran.
. "$RELOAD_TEST_DIR/real.sh"
nft_render() { echo render >>"$test_root/renders"; nft_render_real "$@"; }
lists_apply - - - >/dev/null
[ "$(wc -l <"$test_root/renders")" -eq 1 ]
case "$scenario" in
list) printf '8.8.8.8 core\n' >"$RULES_FILE" ;;
setting) settings_load() { DISABLE_QUIC=0; } ;;
profile) printf 'has proxy-ips\nproxy-ip 8.8.8.8;443\n' >>"$PROFILE_FILE" ;;
remote)
 printf 'https://example.org/list;443 core\n' >"$RULES_FILE"
 cache="$(lists_cache_file https://example.org/list)"
 printf '1.1.1.1\n' >"$cache"
 lists_apply - - - >/dev/null
 : >"$test_root/renders"; echo render >"$test_root/renders"
 : >"$test_root/applies"; echo apply >"$test_root/applies"
 printf '8.8.8.8\n' >"$cache"
 ;;
table_missing) touch "$test_root/missing" ;;
ipv6) route_ipv6_enabled() { return 1; } ;;
prefix) ip() { [ "$*" != '-4 route show table main' ] || echo '203.0.113.0/24 dev br-test'; } ;;
failure) touch "$test_root/failure"; printf '8.8.8.8 core\n' >"$RULES_FILE" ;;
cleanup) nft_cleanup; [ ! -e "$NFT_APPLIED_FILE" ] ;;
esac
rc=0
service_reload || rc=$?
if [ "$scenario" = same ]; then
 [ "$(wc -l <"$test_root/renders")" -eq 1 ] || { echo 'unchanged reload rendered the identical policy again' >&2; exit 1; }
 [ "$(wc -l <"$test_root/applies")" -eq 1 ]
else
 [ "$(wc -l <"$test_root/renders")" -eq 2 ] || { echo "$scenario did not re-render" >&2; exit 1; }
 case "$scenario" in
 *) [ "$(wc -l <"$test_root/applies")" -eq 2 ] || { echo "$scenario did not apply" >&2; exit 1; } ;;
 esac
fi
if [ "$scenario" = failure ]; then
 [ "$rc" -eq 1 ]
 rm "$test_root/failure"
 service_reload
 [ "$(wc -l <"$test_root/applies")" -eq 3 ] || { echo 'failed transaction was cached' >&2; exit 1; }
else
 [ "$rc" -eq 0 ]
 [ "$(cat "$test_root/events")" = "$(printf 'route\ndns')" ] || { echo 'reload skipped route/DNS work' >&2; exit 1; }
fi
ASH
 then pass "nft reload input fingerprint: $scenario"; else failed=1; fi
done

# Every setting the renderer reads must be hashed, or a change would be skipped.
# Constants change only with the package version, which is hashed.
hashed="$(module_function nft_input_hash | grep -oE '[A-Z][A-Z0-9_]+' | sort -u)"
not_inputs="NFT_MARK_SET ROUTE_PROC_ROOT $(sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$XRAYWRT_LIB_DIR/constants.sh" | tr '\n' ' ')"
missing=""
# Everything in nft.sh, and nft_* wherever it moved.
names="$({ grep -oE '^[a-z_][a-z0-9_]*\(\)' "$XRAYWRT_LIB_DIR/nft.sh"; grep -ohE '^nft_[a-z0-9_]+\(\)' "$XRAYWRT_LIB_DIR"/*.sh; } |
	tr -d '()' | sort -u | grep -vxE 'nft_(input_hash|apply|cleanup)')"
renderer="$(for name in $names; do module_function "$name" || exit 1; done)" || fail 'nft hash guard: a renderer function was not found'
vars="$(printf '%s\n' "$renderer" |
	grep -oE '\$\{?[A-Z][A-Z0-9_]+' | tr -d '${' | sort -u)" || :
[ -n "$vars" ] || missing=" (no renderer variables found)"
for var in $vars; do
	case " $not_inputs " in *" $var "*) continue ;; esac
	case "
$hashed
" in *"
$var
"*) ;; *) missing="$missing $var" ;; esac
done
if [ -z "$missing" ]; then pass 'nft input hash covers every renderer variable'; else
	echo "FAIL: nft_input_hash misses:$missing" >&2; failed=1; fi
exit "$failed"
