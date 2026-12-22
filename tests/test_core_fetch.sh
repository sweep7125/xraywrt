#!/usr/bin/env bash

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
load_modules constants.sh helpers.sh validate.sh fetch.sh core.sh
openwrt_arch() { echo aarch64_generic; }
assert_eq /tmp/xraywrt/core-update "$CORE_TMP_DIR" 'core stage lives in RAM (spec 4.3)'
assert_eq 67108864 "$CORE_ASSET_MAX_BYTES" 'asset size limit'
assert_eq /proc/meminfo "$MEMINFO_FILE" 'RAM is read from /proc/meminfo'
setup_runtime_paths "$tmpdir"
CORE_TMP_DIR="$PKG_TMP_DIR/core-update"
MEMINFO_FILE="$tmpdir/meminfo"
meminfo() { printf 'MemTotal:         245000 kB\nMemFree:           90000 kB\nMemAvailable:   %8s kB\n' "$1" >"$MEMINFO_FILE"; }
warn() { printf '%s\n' "$*" >>"$tmpdir/warnings"; }
log() { printf '%s\n' "$*" >>"$tmpdir/log"; }

{ printf '#!/bin/sh\necho "Xray 26.11.1 (Xray, Penetrates Everything.)"\n'; printf '#%.0s' $(seq 2000); echo; } >"$tmpdir/asset"
asset_sha="$(sha256sum "$tmpdir/asset" | cut -d' ' -f1)"
CORE_ASSET=xraywrt-core_0.25.1-r1_aarch64_generic.apk
CORE_URL=https://github.com/sweep7125/xraywrt-core/releases/download/v0.2.0/$CORE_ASSET
CORE_SHA256=$asset_sha
serve="$tmpdir/asset"

# curl stub behind the real http_fetch.
curl() {
	local out='' headers='' url='' max=''
	printf '%s\n' "$*" >>"$tmpdir/curl.log"
	while [ "$#" -gt 0 ]; do
		case "$1" in -o) out="$2"; shift ;; -D) headers="$2"; shift ;; --max-filesize) max="$2"; shift ;; esac
		url="$1"
		shift
	done
	printf 'HTTP/1.1 200 OK\r\n' >"$headers"
	case "$url" in
	*)
		# route_mode "<host>:ok|down|bad ...": github = the URL without a proxy.
		case " ${route_mode:-} " in
		*" $(url_host "$url" | sed 's/^github.com$/github/'):down "*) return 7 ;;
		*" $(url_host "$url" | sed 's/^github.com$/github/'):bad "*) cp "$tmpdir/bad" "$out"; return 0 ;;
		esac
		[ "$(wc -c <"$serve" | tr -d ' ')" -le "$max" ] || return 63
		cp "$serve" "$out"
		;;
	esac
}
nft_active() { return 1; }
fetch_asset() {
	: >"$tmpdir/curl.log"
	rm -rf "$CORE_TMP_DIR"
	core_asset_fetch
}

# Verified download into the RAM stage; curl timeouts for metadata and asset.
meminfo 200000
fetch_asset || fail "asset fetch: $CORE_ERROR"
assert_true "asset in CORE_TMP_DIR" cmp -s "$tmpdir/asset" "$CORE_TMP_DIR/xray"
asset_args="$(grep -E 'xraywrt-core_0.25.1-r1_aarch64_generic.apk$' "$tmpdir/curl.log")"
[[ "$asset_args" == *'--speed-limit 2048 --speed-time 60 --max-time 1800'* ]] || fail "core asset uses stall timeout and a 30-minute cap: $asset_args"
pass "verified asset download"

# sha256 mismatch: refuse and drop the download.
printf '#!/bin/sh\necho "Xray 6.6.6 (evil)"\n' >"$tmpdir/evil"
serve="$tmpdir/evil"
if fetch_asset; then fail 'sha256 mismatch must fail'; fi
assert_eq 'sha256 mismatch [E:core_damaged]' "$CORE_ERROR" 'sha256 mismatch error'
assert_false 'mismatching download removed' test -e "$CORE_TMP_DIR/xray"
serve="$tmpdir/asset"
pass 'sha256 is checked'

meminfo 16384
if fetch_asset; then fail 'RAM reserve must be kept'; fi
assert_false 'no download without RAM' test -s "$tmpdir/curl.log"
meminfo $((16384 + 1))
if fetch_asset; then fail 'unknown size above RAM budget must fail'; fi
[[ "$CORE_ERROR" == *'does not fit into the free RAM'* ]] || fail "capped download error: $CORE_ERROR"
assert_file_contains "$tmpdir/curl.log" '--max-filesize 1024 ' 'unknown size: limit = MemAvailable - 16 MiB'
meminfo 200000
fetch_asset || fail "fallback with RAM: $CORE_ERROR"
assert_file_contains "$tmpdir/curl.log" "--max-filesize $CORE_ASSET_MAX_BYTES " 'unknown size: limit capped at 64 MiB'
rm -f "$MEMINFO_FILE"
if fetch_asset; then fail 'unreadable meminfo must fail'; fi
assert_eq 'cannot check free RAM' "$CORE_ERROR" 'meminfo error'
pass 'RAM budget without published size'

# Spec 4.1: the body comes from github.com, then each GITHUB_PROXIES route;
# every attempt is checked against the sha256; tag and hash never via a proxy.
meminfo 200000
gh_url=https://github.com/sweep7125/xraywrt-core/releases/download/v0.2.0/xraywrt-core_0.25.1-r1_aarch64_generic.apk
sed 's/Xray 26/Xray 66/' "$tmpdir/asset" >"$tmpdir/bad"
assert_eq "gh-proxy.com ghproxy.net" "$GITHUB_PROXIES" 'GitHub proxies (spec 4.1)'
assert_eq "https://example.com/a" "$(github_routes https://example.com/a)" 'no proxy routes for other hosts'
routes() { grep -oE '(https://(gh-proxy\.com|ghproxy\.net)/)?https://github\.com/[^ ]*xraywrt-core_0.25.1-r1_aarch64_generic.apk$' "$tmpdir/curl.log" | tr '\n' ' '; }
all_routes="$gh_url https://gh-proxy.com/$gh_url https://ghproxy.net/$gh_url "
: >"$tmpdir/log"
: >"$tmpdir/warnings"
route_mode="github:down gh-proxy.com:bad ghproxy.net:ok"
fetch_asset || fail "proxy fallback: $CORE_ERROR"
assert_true "verified body via the last proxy" cmp -s "$tmpdir/asset" "$CORE_TMP_DIR/xray"
assert_eq "$all_routes" "$(routes)" "github.com, then each proxy in order"
assert_file_contains "$tmpdir/log" 'Core update: xraywrt-core_0.25.1-r1_aarch64_generic.apk from ghproxy.net' 'working route logged'
assert_file_contains "$tmpdir/warnings" 'Core update: xraywrt-core_0.25.1-r1_aarch64_generic.apk from gh-proxy.com: sha256' 'bad proxy body rejected'
assert_false "tag and hash never via a proxy" grep -qE '(gh-proxy\.com|ghproxy\.net)/.*(api\.github\.com|SHA256SUMS-core)' "$tmpdir/curl.log"
route_mode="github:ok gh-proxy.com:ok ghproxy.net:ok"
fetch_asset || fail "github route: $CORE_ERROR"
assert_eq "$gh_url " "$(routes)" 'github.com works: no proxy request'
route_mode="github:down gh-proxy.com:down ghproxy.net:down"
if fetch_asset; then fail 'all routes down must fail'; fi
assert_eq "$all_routes" "$(routes)" 'network failures: every route tried once'
assert_eq 'download failed (network) [E:core_download|download failed (network)]' "$CORE_ERROR" 'error of the github.com route'
route_mode="github:bad gh-proxy.com:bad ghproxy.net:bad"
if fetch_asset; then fail 'bad bodies on every route must fail'; fi
assert_eq 'sha256 mismatch [E:core_damaged]' "$CORE_ERROR" 'every bad body rejected'
assert_eq "$all_routes" "$(routes)" 'every route tried'
assert_false 'rejected body removed' test -e "$CORE_TMP_DIR/xray"
pass 'body routes: github.com, then proxies, each verified'
