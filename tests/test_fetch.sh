#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh lists.sh fetch.sh subscription.sh
setup_runtime_paths "$tmpdir"

PKG_TMP_DIR="$tmpdir/tmp"
PKG_PERSIST_DIR="$tmpdir/etc"
PKG_STATE_DIR="$tmpdir/run"
SUBSCRIPTION_META_FILE="$tmpdir/etc/subscription.json"
mkdir -p "$PKG_STATE_DIR"

subscription_set_fixture() {
 fake_uci_reset
 set_active_subscription https://same.example/sub
 fake_uci_set xraywrt.settings.subscription_interval provider
 : >"$tmpdir/set.calls"
 uci() {
  case " $* " in *' commit '*) echo commit >>"$tmpdir/set.calls" ;; *' set '*) echo set >>"$tmpdir/set.calls" ;; esac
  command uci "$@"
 }
 cron_update() { echo cron >>"$tmpdir/set.calls"; }
 dns_apply() { echo dns >>"$tmpdir/set.calls"; }
}

# polish: set unchanged skips commit
(
 set -e
 subscription_set_fixture
 subscription_set https://same.example/sub 1 || fail 'unchanged setter must succeed'
 assert_eq '' "$(cat "$tmpdir/set.calls")" 'set unchanged skips commit, writes, cron and DNS'
)
pass 'set unchanged skips commit'

# A changed flag commits once; another link is refused (use add/delete-subscription).
(
 set -e
 subscription_set_fixture
 subscription_set https://same.example/sub 0 || fail 'changed setter must succeed'
 assert_eq 1 "$(grep -c '^commit$' "$tmpdir/set.calls")" 'changed flag commits once'
 assert_false 'another link refused' subscription_set https://changed.example/sub 0 2>/dev/null
)
fake_uci_reset
pass 'changed flag commits once'

# curl stub: logs args, writes $CURL_BODY to -o and $CURL_HEADERS to -D.
cat >"$tmpdir/bin/curl" <<'C'
#!/usr/bin/env bash
if [ "$1" = -V ]; then
	printf 'curl 8.0.0\nFeatures: %s\n' "${CURL_FEATURES:-}"
	exit 0
fi
printf '%s\n' "$*" >>"$CURL_LOG"
out="" hdr="" connect="${CURL_CONNECT:-}" code="${CURL_EXIT:-0}"
while [ $# -gt 0 ]; do
	case "$1" in
	--suppress-connect-headers) connect="" ;;
	--local-port) code="${CURL_DIRECT_EXIT:-0}" ;;
	-o) out="$2"; shift ;;
	-D) hdr="$2"; shift ;;
	esac
	shift
done
printf '%b' "$connect" "${CURL_HEADERS:-HTTP/1.1 200 OK\r\n}" >"$hdr"
printf '%s' "${CURL_BODY:-}" >"$out"
printf '%s' "${CURL_STDERR:-}" >&2
exit "$code"
C
chmod +x "$tmpdir/bin/curl"
export CURL_LOG="$tmpdir/curl.log"
service_ready() { true; }
# No nft table: no direct fallback unless a test says otherwise.
nft_active() { false; }
mkdir -p "$PKG_PERSIST_DIR"
echo 0123456789abcdef >"$PKG_PERSIST_DIR/hwid"

: >"$CURL_LOG"
CURL_BODY=data http_fetch http://example.com/s "$tmpdir/o" 100 10 1 && fail "http fetch refused"
assert_eq invalid_url "$FETCH_ERROR" "plain http is an invalid link"
assert_eq '' "$(cat "$CURL_LOG")" "no request over plain http"
pass "downloads only over https"

: >"$CURL_LOG"
CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 1 || fail "https fetch"
assert_file_contains "$CURL_LOG" "x-hwid: 0123456789abcdef" "stored hwid sent over https"
assert_file_contains "$CURL_LOG" "--proto =https --proto-redir =https" "requests and redirects limited to https"
assert_file_contains "$CURL_LOG" "--max-filesize 100" "size limit passed to curl"
assert_file_contains "$CURL_LOG" "Accept: application/json" "subscription asks for Xray JSON"
pass "hwid on https"

# Remnawave accepts an x-hwid of 10..64 characters from [a-zA-Z0-9=-].
(
 PKG_PERSIST_DIR="$tmpdir/hwid-new"
 mkdir -p "$PKG_PERSIST_DIR"
 hwid="$(device_hwid)"
 [[ "$hwid" =~ ^[a-zA-Z0-9=-]{10,64}$ ]] || fail "generated hwid fits the panel format: $hwid"
 printf '%064d\n' 0 >"$PKG_PERSIST_DIR/hwid"
 [[ "$(device_hwid)" =~ ^[a-zA-Z0-9=-]{10,64}$ ]] || fail 'stored 64-digit hwid fits the panel format'
)
pass 'hwid fits the panel format'

# User-Agent: the app version, then the installed core package version when known.
(
 PKG_VERSION=0.2.1
 : >"$CURL_LOG"
 pkg_version() { [ "$1" = xraywrt-core ] && echo 0.29.0-r2; }
 CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 1 || fail 'fetch with core'
 assert_file_contains "$CURL_LOG" '-A xraywrt/0.2.1 core/0.29.0-r2 ' 'core version in the User-Agent'
 : >"$CURL_LOG"
 pkg_version() { :; }
 CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 1 || fail 'fetch without core'
 assert_file_contains "$CURL_LOG" '-A xraywrt/0.2.1 --' 'no core: the short User-Agent'
)
pass 'User-Agent names the core version'

(
 SUBSCRIPTION_URL=https://example.com/s
 CURL_CONNECT='HTTP/1.1 200 OK\r\n\r\n' CURL_HEADERS='HTTP/2 103\r\n\r\nHTTP/2 301\r\nLocation: /new\r\n\r\nHTTP/2 200\r\n' \
  http_fetch "$SUBSCRIPTION_URL" "$tmpdir/o" 100 10 1 "$tmpdir/headers"
 assert_eq https://example.com/new "$(subscription_redirect_url "$FETCH_HDR" '')" 'CONNECT and informational responses precede permanent redirect'
)

# gzip: --compressed only when curl reports libz (else curl itself exits 4).
: >"$CURL_LOG"
FETCH_CURL_ENCODING='' CURL_FEATURES='HTTPS-proxy IPv6 libz threadsafe' CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0 || fail 'fetch with libz'
assert_file_contains "$CURL_LOG" '--compressed' 'compressed responses accepted with libz'
: >"$CURL_LOG"
FETCH_CURL_ENCODING='' CURL_FEATURES='IPv6 SSL' CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0 || fail 'fetch without libz'
assert_file_not_contains "$CURL_LOG" '--compressed' 'no --compressed without libz'
# curl's own --max-filesize misses a gzip bomb; the decoded file is capped by ulimit -f.
FETCH_CURL_ENCODING='' CURL_FEATURES='libz' CURL_BODY="$(head -c 20000 /dev/zero | tr '\0' a)" http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'decoded size over the limit'
assert_eq too_large "$FETCH_ERROR" 'oversized decoded body'
assert_false 'oversized body removed' test -e "$tmpdir/o"
# A write error with a small file is not a size problem.
FETCH_CURL_ENCODING='' CURL_FEATURES='libz' CURL_EXIT=23 CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'write error must fail'
assert_eq network "$FETCH_ERROR" 'write error is not too_large'
FETCH_CURL_ENCODING=''
pass 'gzip is requested only when curl supports it'

# Geodata files (up to 64 MB) get a stall limit and a total limit of 30 minutes with no curl retry (the caller tries every route); core packages get the same total limit per attempt.
: >"$CURL_LOG"
CURL_BODY=data http_fetch https://example.com/g.dat "$tmpdir/o" 100 geodata 0 || fail "geodata fetch"
assert_file_contains "$CURL_LOG" '--speed-limit 2048 --speed-time 60 --max-time 1800' 'geodata fetch is bounded in total time'
: >"$CURL_LOG"
CURL_BODY=data http_fetch https://example.com/c.apk "$tmpdir/o" 100 core 0 || fail "core fetch"
assert_file_contains "$CURL_LOG" '--retry 2 --max-time 1800' 'core package fetch is bounded in total time'
pass 'geodata and core fetches have a total time limit'

# Device identity is opt-in.
: >"$CURL_LOG"
CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0 || fail "https without device headers"
assert_file_not_contains "$CURL_LOG" "x-hwid" "no device headers when disabled"
assert_file_not_contains "$CURL_LOG" "Accept:" "Accept header only for subscriptions"
assert_eq 1 "$(wc -l <"$CURL_LOG" | tr -d ' ')" "one curl per fetch"
pass 'device headers opt-in'

# Omitted headers are owned by http_fetch on both success and failure.
for curl_exit in 0 7 22 63; do
 rm -f "$PKG_TMP_DIR"/fetch.headers.*
 if CURL_EXIT="$curl_exit" CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0; then
  assert_eq 0 "$curl_exit" 'only successful curl succeeds'
 else
  assert_false 'curl failure reported' test "$curl_exit" = 0
 fi
 assert_eq '' "$FETCH_HDR" 'no retained header path without file'
 assert_eq '' "$(find "$PKG_TMP_DIR" -name 'fetch.headers.*')" 'temporary headers removed'
done
pass 'headers removed without file'

for curl_exit in 0 7; do
 headers_file="$PKG_TMP_DIR/kept headers"
 if CURL_EXIT="$curl_exit" CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0 "$headers_file"; then
  assert_eq 0 "$curl_exit" 'explicit headers success'
 else
  assert_eq 7 "$curl_exit" 'explicit headers failure'
 fi
 assert_eq "$headers_file" "$FETCH_HDR" 'explicit header path retained'
 assert_file_contains "$headers_file" 'HTTP/1.1 200 OK' 'explicit headers kept'
 rm -f "$headers_file"
done
pass 'headers kept with file'

if CURL_BODY="$(printf 'x%.0s' {1..101})" http_fetch https://example.com/s "$tmpdir/o" 100 10 0; then
	fail "oversize body must fail"
fi
assert_eq too_large "$FETCH_ERROR" "oversize error kind"
[[ ! -e "$tmpdir/o" ]] || fail "partial output removed"
if CURL_EXIT=63 http_fetch https://example.com/s "$tmpdir/o" 100 10 0; then fail "curl 63 must fail"; fi
assert_eq too_large "$FETCH_ERROR" "curl max-filesize exit"
if CURL_EXIT=22 CURL_HEADERS='HTTP/1.1 403 Forbidden\r\n' http_fetch https://example.com/s "$tmpdir/o" 100 10 0; then fail "403 must fail"; fi
assert_eq http_403 "$FETCH_ERROR" "http error kind"
if CURL_STDERR='curl: private diagnostic' CURL_EXIT=7 http_fetch https://example.com/s "$tmpdir/o" 100 10 0 2>"$tmpdir/curl.err"; then fail "network failure must fail"; fi
assert_eq '' "$(cat "$tmpdir/curl.err")" 'curl stderr suppressed'
pass "fetch errors"

# A network failure through the core (down or a broken route) gets one direct
# retry, resolved against the WAN DNS and sent from the bypass source ports.
(
 load_modules dns.sh
 DNS_AUTO_RESOLVFILE="$tmpdir/resolv.auto"
 printf 'nameserver 192.0.2.53\nnameserver 127.0.0.1\n' >"$DNS_AUTO_RESOLVFILE"
 nslookup() {
  echo "nslookup $*" >>"$tmpdir/nslookup.log"
  printf 'Server:\t\t192.0.2.53\nAddress:\t192.0.2.53:53\n\nName:\t%s\nAddress: 2001:db8::7\n\nName:\t%s\nAddress: 203.0.113.7\n' "$1" "$1"
 }
 log() { echo "$*" >>"$tmpdir/fetch.log"; }
 : >"$tmpdir/fetch.log"

 # Stopped by the user or never started: nothing intercepts, a retry cannot help.
 nft_active() { false; }
 : >"$CURL_LOG"
 CURL_EXIT=7 http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'no interception: network failure stays'
 assert_eq 1 "$(wc -l <"$CURL_LOG" | tr -d ' ')" 'no fallback without the nft table'

 nft_active() { true; }
 : >"$CURL_LOG"
 : >"$tmpdir/nslookup.log"
 # The core's own rules may break a host even while the core is ready.
 CURL_EXIT=7 CURL_BODY=data http_fetch https://example.com:8443/s "$tmpdir/o" 100 10 0 || fail 'direct fallback succeeds while the core is ready'
 assert_eq 2 "$(wc -l <"$CURL_LOG" | tr -d ' ')" 'one direct retry'
 assert_false 'first attempt unchanged' grep -q -- '--local-port\|--resolve' <(head -n 1 "$CURL_LOG")
 assert_eq "--local-port $ROUTER_DIRECT_PORTS --resolve example.com:8443:203.0.113.7" \
  "$(tail -n 1 "$CURL_LOG" | grep -o -- '--local-port [^ ]* --resolve [^ ]*')" 'retry pinned to the WAN answer and bypass ports'
 assert_eq 'nslookup example.com 192.0.2.53' "$(cat "$tmpdir/nslookup.log")" 'resolved against WAN DNS only'
 assert_eq 1 "$(grep -c 'retrying directly' "$tmpdir/fetch.log")" 'fallback logged once'
 assert_eq '' "$FETCH_ERROR" 'fallback success clears the error'

 nslookup() { printf 'Name:\t%s\nAddress: 2001:db8::7\n' "$1"; }
 : >"$CURL_LOG"
 CURL_EXIT=7 CURL_BODY=data http_fetch https://example.com/s "$tmpdir/o" 100 10 0 || fail 'IPv6-only fallback'
 assert_file_contains "$CURL_LOG" '--resolve example.com:443:[2001:db8::7]' 'IPv6 answer bracketed, default port'

 # curl exit 1: a redirect to http (--proto-redir) is not a network failure, no retry.
 : >"$CURL_LOG"
 CURL_EXIT=1 http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'redirect to http fails'
 assert_eq invalid_url "$FETCH_ERROR" 'redirect to http is an invalid link'
 assert_eq 1 "$(wc -l <"$CURL_LOG" | tr -d ' ')" 'no direct retry after a redirect to http'

 : >"$CURL_LOG"
 CURL_EXIT=7 CURL_DIRECT_EXIT=7 http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'failed fallback fails'
 assert_eq network "$FETCH_ERROR" 'failed fallback is a network error'
 assert_false 'failed fallback leaves no output' test -e "$tmpdir/o"

 : >"$CURL_LOG"
 CURL_EXIT=7 CURL_BODY=data http_fetch https://203.0.113.9/s "$tmpdir/o" 100 10 0 || fail 'literal address fallback'
 assert_file_contains "$CURL_LOG" "--local-port $ROUTER_DIRECT_PORTS" 'literal address still uses the bypass ports'
 assert_file_not_contains "$CURL_LOG" '--resolve' 'literal address needs no resolve'

 : >"$CURL_LOG"
 CURL_EXIT=22 CURL_HEADERS='HTTP/1.1 404 Not Found\r\n' http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail '404 fails'
 assert_eq 1 "$(wc -l <"$CURL_LOG" | tr -d ' ')" 'HTTP errors are not retried directly'
 : >"$CURL_LOG"
 CURL_EXIT=63 http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'too large fails'
 assert_eq 1 "$(wc -l <"$CURL_LOG" | tr -d ' ')" 'too large is not retried directly'

 : >"$DNS_AUTO_RESOLVFILE"
 : >"$CURL_LOG"
 CURL_EXIT=7 http_fetch https://example.com/s "$tmpdir/o" 100 10 0 && fail 'no WAN DNS'
 assert_eq 1 "$(wc -l <"$CURL_LOG" | tr -d ' ')" 'no fallback without WAN DNS'
)
pass 'direct fallback after a network failure through the core'

assert_eq "Личная 🚀" "$(subscription_decode_metadata_value 'base64:0JvQuNGH0L3QsNGPIPCfmoA=')" "UTF-8 decoded"
assert_eq "abc" "$(subscription_decode_metadata_value 'base64:YWJj')" "unpadded quartet"
assert_eq "plain text" "$(subscription_decode_metadata_value 'plain text')" "plain text kept"
assert_eq "" "$(subscription_decode_metadata_value 'base64:YWJj====')" "malformed padding dropped"
assert_eq "" "$(subscription_decode_metadata_value 'base64:YQBi')" "NUL byte dropped"
assert_eq "" "$(subscription_decode_metadata_value 'base64://4=')" "non-UTF-8 dropped"
assert_eq "" "$(subscription_decode_metadata_value 'base64:???')" "invalid chars dropped"
pass "base64 metadata"

CURL_HEADERS='HTTP/1.1 302 Found\r\nprofile-title: old\r\n\r\nHTTP/1.1 200 OK\r\nProfile-Title: base64:0JvQuNGH0L3QsNGPIPCfmoA=\r\nsubscription-userinfo: upload=1; download=2; expire=1700000000\r\nprofile-update-interval: 12\r\n' \
	CURL_BODY=x http_fetch https://example.com/s "$tmpdir/o" 100 10 0 "$PKG_TMP_DIR/metadata.headers"
meta="$(subscription_metadata_from_headers)"
assert_eq "Личная 🚀" "$(jq -r .profile_title <<<"$meta")" "title from last redirect block"
assert_eq "null" "$(jq -r .total <<<"$meta")" "missing total stays null (unlimited)"
assert_eq "3|1700000000|12" "$(jq -r '"\(.upload + .download)|\(.expire)|\(.header_interval)"' <<<"$meta")" "userinfo fields"
rm -f "$FETCH_HDR"
pass "subscription metadata"

# E7: freeze subscription metadata fixtures (redirect chain, CRLF, base64 title, empty fields, missing userinfo, spaces/odd order)
fixture_header_test() {
	local hdr="$1" expected="$2" name="$3"
	local f="$tmpdir/fixture.headers"
	printf '%b' "$hdr" >"$f"
	FETCH_HDR="$f"
	assert_eq "$expected" "$(subscription_metadata_from_headers)" "$name"
	# Production shell: BusyBox ash with BusyBox awk.
	assert_eq "$expected" "$(FETCH_HDR="$f" PATH="$tmpdir/bb:$PATH" L="$ROOT_DIR/rootfs/usr/lib/xraywrt" \
		ash -c '. "$L/constants.sh"; . "$L/helpers.sh"; . "$L/subscription.sh"; subscription_metadata_from_headers')" "$name (ash, BusyBox awk)"
	rm -f "$f"
}
mkdir -p "$tmpdir/bb"
ln -sf "$(command -v busybox)" "$tmpdir/bb/awk"

fixture_header_test \
	'HTTP/1.1 302 Found\r\nLocation: /next\r\nProfile-Title: Old Title\r\nsubscription-userinfo: upload=999\r\n\r\nHTTP/1.1 200 OK\r\nProfile-Title: New Title\r\nsubscription-userinfo: upload=100; download=200\r\n' \
	'{"profile_title":"New Title","announce":"","support_url":"","web_page_url":"","header_interval":null,"upload":100,"download":200,"total":null,"expire":null,"refill_date":null}' \
	"E7 fixture: redirect chain (two header blocks)"

fixture_header_test \
	'HTTP/1.1 200 OK\r\nprofile-title: CRLF Title\r\nsupport-url: https://help.example\r\nprofile-web-page-url: https://web.example\r\nprofile-update-interval: 24\r\nsubscription-userinfo: upload=10; download=20; total=30; expire=40\r\nsubscription-refill-date: 1800000000\r\n' \
	'{"profile_title":"CRLF Title","announce":"","support_url":"https://help.example","web_page_url":"https://web.example","header_interval":24,"upload":10,"download":20,"total":30,"expire":40,"refill_date":1800000000}' \
	"E7 fixture: CRLF"

fixture_header_test \
	'HTTP/1.1 200 OK\r\nProfile-Title: base64:0JvQuNGH0L3QsNGPIPCfmoA=\r\nannounce: base64:SGVsbG8gV29ybGQ=\r\n' \
	'{"profile_title":"Личная 🚀","announce":"Hello World","support_url":"","web_page_url":"","header_interval":null,"upload":null,"download":null,"total":null,"expire":null,"refill_date":null}' \
	"E7 fixture: base64 title and announce"

fixture_header_test \
	'HTTP/1.1 200 OK\r\nProfile-Title: \r\nprofile-update-interval: \r\nsubscription-userinfo: upload=; download=; total=; expire=\r\n' \
	'{"profile_title":"","announce":"","support_url":"","web_page_url":"","header_interval":null,"upload":null,"download":null,"total":null,"expire":null,"refill_date":null}' \
	"E7 fixture: empty fields"

fixture_header_test \
	'HTTP/1.1 200 OK\r\nProfile-Title: Just Title\r\n' \
	'{"profile_title":"Just Title","announce":"","support_url":"","web_page_url":"","header_interval":null,"upload":null,"download":null,"total":null,"expire":null,"refill_date":null}' \
	"E7 fixture: missing userinfo"

fixture_header_test \
	'HTTP/1.1 200 OK\r\nsubscription-userinfo:   expire=99999 ;  total=50000 ;  download=3000 ; upload=1000  \r\nsubscription-refill-date: -5\r\n' \
	'{"profile_title":"","announce":"","support_url":"","web_page_url":"","header_interval":null,"upload":1000,"download":3000,"total":50000,"expire":99999,"refill_date":null}' \
	"E7 fixture: userinfo with spaces and odd order"

# E7: one awk pass in subscription.sh, no fetch_header
assert_eq 1 "$(sed -n '/subscription_metadata_from_headers() {/,/^}/p' "$ROOT_DIR/rootfs/usr/lib/xraywrt/subscription.sh" | grep -c 'awk ')" "single awk pass in subscription_metadata_from_headers"
assert_false "no fetch_header calls in subscription.sh" grep -q 'fetch_header' "$ROOT_DIR/rootfs/usr/lib/xraywrt/subscription.sh"
pass "frozen subscription header fixtures and one awk pass"

printf '%s\n' "$meta" >"$SUBSCRIPTION_META_FILE"
assert_eq 12 "$(settings_subscription_interval)" "auto interval from provider header"
fake_uci_set xraywrt.settings.subscription_interval never
assert_eq 0 "$(settings_subscription_interval)" "explicit 0 disables"
pass "auto interval"

# E: concurrent downloads use their own temp files.
grep -q 'fetch.headers.\$\$' "$XRAYWRT_LIB_DIR/fetch.sh" || fail "header dump must be per process"
pass "per-process temp files"

load_modules lists.sh nft.sh route.sh
set_active_subscription https://sub.example.com/s
with_lock() { "$@"; }
config_install() { echo '{"action":"saved"}'; }
cron_update() { :; }
lists_urls() { :; }
# A broken metadata file must not break the subscription page.
: >"$SUBSCRIPTION_META_FILE"
subscription_json | jq -e '.url != null' >/dev/null || fail "empty metadata file must be ignored"
echo '{oops' >"$SUBSCRIPTION_META_FILE"
subscription_json | jq -e '.url != null' >/dev/null || fail "invalid metadata file must be ignored"
pass "subscription json tolerates broken metadata"

payload="$(printf 'x%.0s' {1..12000} | busybox base64 | tr -d '\n')"
assert_eq 12000 "$(subscription_decode_metadata_value "base64:$payload" | wc -c | tr -d ' ')" "large valid metadata decoded"
assert_eq '' "$(subscription_decode_metadata_value "base64:${payload}AAAAA$(printf 'A%.0s' {1..400})")" "over limit metadata dropped"
assert_eq '' "$(subscription_decode_metadata_value base64:@@@)" "malformed metadata dropped"
assert_eq Hello "$(subscription_decode_metadata_value Hello)" "plain metadata"
# Set-subscription now accepts only the auto-update boolean.
set_active_subscription https://sub.example/x
for auto in 1 0; do
 subscription_set https://sub.example/x "$auto"
 assert_eq "$([ "$auto" = 1 ] && echo provider || echo never)" "$(uci_get subscription_interval)" "auto-update stored"
done
assert_false "numeric interval rejected" subscription_set https://sub.example/x 5 2>"$tmpdir/set.err"
assert_file_contains "$tmpdir/set.err" 'Auto-update must be 0 or 1' "auto-update validation message"
pass "metadata limits and on/off setter"

# A replacement URL is committed only after installation succeeds.
settings_load() { SUBSCRIPTION_URL="$(active_subscription_url)"; }
set_active_subscription https://old.example/sub
http_fetch() { printf '%s\n' "$1" >"$tmpdir/request-url"; printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2"; }
config_install() { assert_eq https://old.example/sub "$(active_subscription_url)" 'old URL until install'; echo '{"action":"saved"}'; }
subscription_update https://new.example/sub >/dev/null
assert_eq https://new.example/sub "$(active_subscription_url)" 'successful URL saved'
assert_eq https://new.example/sub "$(cat "$tmpdir/request-url")" 'new URL downloaded'
config_install() { return 1; }
assert_false 'install failure rejects' subscription_update https://broken.example/sub >/dev/null 2>&1
assert_eq https://new.example/sub "$(active_subscription_url)" 'install failure keeps old URL'
http_fetch() { FETCH_ERROR=network; return 1; }
assert_false 'download failure rejects' subscription_update https://offline.example/sub >/dev/null 2>&1
assert_eq https://new.example/sub "$(active_subscription_url)" 'download failure keeps old URL'
assert_false 'invalid URL rejects' subscription_update javascript:evil >/dev/null 2>&1
assert_eq https://new.example/sub "$(active_subscription_url)" 'invalid URL keeps old URL'
pass 'replacement subscription URL transaction'

# A response without a real server is the provider's refusal: nothing is installed
# and the error carries the stub names (tests/fixtures/expired.* has the shape of a Remnawave answer).
(
 stubs() { # <remarks> <address>...: one profile per pair
  jq -n --args '$ARGS.positional as $a | [range(0; $a | length; 2) | {remarks: $a[.], outbounds: [{protocol: "vless", settings: {vnext: [{address: $a[. + 1]}]}}, {protocol: "freedom"}]}]' "$@"
 }
 refuse() { # <body file> <headers> <expected error tail> <label>
  cp "$1" "$tmpdir/refusal.body"
  REFUSAL_HEADERS="$2"
  : >"$tmpdir/refusal.install"
  assert_false "$4 refused" subscription_update 2>"$tmpdir/refusal.err"
  assert_eq "$3" "$(grep -o '\[E:.*' "$tmpdir/refusal.err")" "$4 reason"
  assert_eq '' "$(cat "$tmpdir/refusal.install")" "$4 installs nothing"
  assert_eq https://old.example/sub "$(active_subscription_url)" "$4 keeps the record"
  assert_eq '{"profile_title":"old"}' "$(cat "$SUBSCRIPTION_META_FILE")" "$4 keeps the metadata"
 }
 http_fetch() { cp "$tmpdir/refusal.body" "$2"; FETCH_HDR="$6"; printf '%b' "$REFUSAL_HEADERS" >"$6"; }
 config_install() { echo install >>"$tmpdir/refusal.install"; echo '{"action":"saved"}'; }
 set_active_subscription https://old.example/sub
 mkdir -p "${SUBSCRIPTION_META_FILE%/*}"
 printf '{"profile_title":"old"}' >"$SUBSCRIPTION_META_FILE"
 refuse "$ROOT_DIR/tests/fixtures/expired.body" "$(cat "$ROOT_DIR/tests/fixtures/expired.headers")" '[E:subscription_refused|⌛ Подписка истекла. Обратитесь в поддержку]' 'expired Remnawave user'
 : >"$tmpdir/empty"
 refuse "$tmpdir/empty" 'HTTP/2 200\r\n' '[E:subscription_empty]' 'empty body'
 refuse "$tmpdir/empty" 'HTTP/2 200\r\nx-hwid-not-supported: true\r\nannounce: news\r\n' '[E:subscription_hwid]' 'unsupported device id'
 refuse "$tmpdir/empty" 'HTTP/2 200\r\nX-Hwid-Max-Devices-Reached: true\r\n' '[E:subscription_device_limit]' 'device limit'
 refuse "$tmpdir/empty" 'HTTP/2 200\r\nx-hwid-max-devices-reached: true\r\nannounce: base64:0JvQuNC80LjRgg==\r\n' '[E:subscription_refused|Лимит]' 'device limit with announce'
 stubs 'Limit!' 0.0.0.0 'Лимит' '::' >"$tmpdir/stubs"
 refuse "$tmpdir/stubs" 'HTTP/2 200\r\nx-hwid-max-devices-reached: true\r\nannounce: Лимит\r\n' '[E:subscription_refused|Limit! Лимит]' 'device limit stubs, announce not repeated'
 stubs '' localhost >"$tmpdir/stubs"
 refuse "$tmpdir/stubs" 'HTTP/2 200\r\nannounce: news\r\n' '[E:subscription_no_servers]' 'stub without remarks'
 stubs 'a' 127.1.2.3 'b' '::1' >"$tmpdir/stubs"
 refuse "$tmpdir/stubs" 'HTTP/2 200\r\n' '[E:subscription_refused|a. b]' 'loopback servers'
 for address in 0.0.0.0 '::' '[::]' 0:0::0 127.0.0.1 '::1' ' [::1] ' '[ ::1 ]' '::ffff:127.0.0.1' '::ffff:0.0.0.0' localhost LOCALHOST. ''; do
  stubs 'Stub' "$address" >"$tmpdir/stubs"
  refuse "$tmpdir/stubs" 'HTTP/2 200\r\n' '[E:subscription_refused|Stub]' "stub address '$address'"
 done

 # One real address anywhere installs; announce alone is the panel's banner, not a refusal.
 for address in vpn.example.net 198.51.100.1 2001:db8::1 '[2001:db8::1]' ' vpn.example.net ' vpn.example.net. VPN.Example.NET впн.пример.рф '::ffff:198.51.100.1'; do
  stubs 'Stub' 0.0.0.0 'Real' "$address" >"$tmpdir/refusal.body"
  REFUSAL_HEADERS='HTTP/2 200\r\nannounce: news\r\n'
  : >"$tmpdir/refusal.install"
  subscription_update >/dev/null || fail "server $address installs"
  assert_eq install "$(cat "$tmpdir/refusal.install")" "server $address installs"
 done
 printf '{"outbounds":[{"protocol":"wireguard","settings":{"peers":[{"endpoint":"[2001:db8::2]:51820"}]}}]}' >"$tmpdir/refusal.body"
 subscription_update >/dev/null || fail 'wireguard peer endpoint installs'
 printf '{"outbounds":[{"protocol":"masque","settings":{"address":"masque.example.net","port":443}},{"protocol":"freedom"}]}' >"$tmpdir/refusal.body"
 subscription_update >/dev/null || fail 'masque server installs'

 # A first Add that is refused leaves no subscription behind.
 fake_uci_reset
 cp "$ROOT_DIR/tests/fixtures/expired.body" "$tmpdir/refusal.body"
 : >"$tmpdir/refusal.install"
 assert_false 'refused first add' subscription_add https://expired.example/sub 2>"$tmpdir/refusal.err"
 assert_file_contains "$tmpdir/refusal.err" '[E:subscription_refused|⌛ Подписка истекла. Обратитесь в поддержку]' 'first add names the stubs'
 assert_eq '' "$(subscription_ids)" 'refused first add saves no subscription'
 assert_eq '' "$(cat "$tmpdir/refusal.install")" 'refused first add installs nothing'
)
pass 'a subscription without servers is refused'

# The reason is untrusted: one line, no control characters, at most 4 parts and 450 bytes.
(
 long="a$(printf 'Ж%.0s' {1..300})"
 jq -n '["a\u0000b\u0007\nc", "x|y]z", "a\u0000b\u0007\nc", "3", "4", "5"] | map({remarks: ., outbounds: [{protocol: "freedom"}]})' >"$tmpdir/remarks"
 assert_eq '-a b c. x|y]z. 3. 4' "$(xraywrt-json refusal "$tmpdir/remarks")" 'remarks cleaned, deduplicated and capped at 4'
 jq -n --arg long "$long" '[{remarks: $long, outbounds: []}]' >"$tmpdir/remarks"
 reason="$(xraywrt-json refusal "$tmpdir/remarks")"
 assert_eq 452 "$(printf '%s' "${reason#-}" | wc -c | tr -d ' ')" 'long remarks cut at a character boundary with an ellipsis'
 printf '%s' "$reason" | iconv -f UTF-8 -t UTF-8 >/dev/null || fail 'cut reason is valid UTF-8'
 assert_eq 'x / y / z [E:subscription_refused|x / y / z]' "$(err_code subscription_refused '%s' 'x | y ] z' 2>&1 | sed 's/^Error: //')" 'reason cannot break the error code'
)
pass 'refusal reason is bounded text'

# A concurrent permanent move keeps the id but invalidates the download.
(
 http_fetch() {
  set_active_subscription https://new.example/sub
  printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2"
  FETCH_HDR="$6"
  printf 'HTTP/2 301\r\nLocation: /stale\r\n\r\nHTTP/2 200\r\n' >"$6"
 }
 config_install() { touch "$tmpdir/stale-install"; echo '{"action":"saved"}'; }
 for url in https://old.example/sub ''; do
  set_active_subscription https://old.example/sub
  assert_false 'same-id move rejects stale download' subscription_update "$url" 2>"$tmpdir/stale.err"
  assert_file_contains "$tmpdir/stale.err" subscription_changed 'URL changed under the same id'
  assert_false 'stale config never installed' test -e "$tmpdir/stale-install"
  assert_eq https://new.example/sub "$(active_subscription_url)" 'concurrent move retained'
 done
)

(
 uci_set subscription_interval never
 http_fetch() {
  printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2"
  FETCH_HDR="$6"
  printf 'HTTP/2 301\r\nLocation: https://new.example/sub\r\n\r\nHTTP/2 200\r\nprofile-update-interval: 12\r\n' >"$6"
 }
 config_install() { echo '{"action":"saved"}'; }
 subscription_update https://old.example/sub >/dev/null
 assert_eq 12 "$(jq .header_interval "$SUBSCRIPTION_META_FILE")" 'provider interval accepted'
 assert_eq never "$(uci_get subscription_interval)" 'redirect back to saved URL preserves disabled auto-update'
)

# The active subscription can move to the requested link while Add downloads it.
(
 http_fetch() {
  set_active_subscription "$1"
  printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2"
  FETCH_HDR="$6"
 }
 xray_config_generate() { :; }
 id="$(uci_get subscription)"
 out="$(subscription_add https://claimed.example/sub)"
 assert_eq "exists:$id" "$(jq -r '.action + ":" + .id' <<<"$out")" 'add returns concurrent owner'
 assert_eq "$id" "$(subscription_ids)" 'no duplicate subscription created'
)

# Each subscription exit owns and removes its response headers.
for outcome in download_failure empty install_failure success; do
 http_fetch() {
  FETCH_HDR="$6"
  assert_eq "$PKG_TMP_DIR/subscription.$$.headers" "$FETCH_HDR" "subscription requests explicit headers"
  printf 'HTTP/1.1 200 OK\r\nProfile-Title: kept\r\n' >"$FETCH_HDR"
  case "$outcome" in
  download_failure) FETCH_ERROR=network; return 1 ;;
  empty) : >"$2" ;;
  install_failure | success) printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2" ;;
  esac
 }
 config_install() { [ "$outcome" != install_failure ] || return 1; echo '{"action":"saved"}'; }
 rm -f "$PKG_TMP_DIR"/subscription.*.headers
 if [ "$outcome" = success ]; then
  subscription_update >/dev/null
  assert_eq kept "$(jq -r .profile_title "$SUBSCRIPTION_META_FILE")" 'headers parsed before cleanup'
 else
  assert_false "$outcome rejected" subscription_update >/dev/null 2>&1
 fi
 assert_eq "" "$(find "$PKG_TMP_DIR" -name 'subscription.*.headers')" "no header files left after subscription $outcome"
done
pass 'subscription response headers cleaned on every exit'

# CLI and job processes may download together, but publish config/metadata as a pair.
(
 concurrent="$tmpdir/concurrent"
 mkdir -p "$concurrent/tmp" "$concurrent/run" "$concurrent/etc"
 cat >"$concurrent/update.sh" <<'SH'
#!/bin/ash
set -eu
root="$1"; identity="$2"
for module in constants helpers validate xray-config subscription; do
 . "$XRAYWRT_LIB_DIR/$module.sh"
done
PKG_TMP_DIR="$root/tmp"
PKG_STATE_DIR="$root/run"
SUBSCRIPTION_META_FILE="$root/etc/subscription.json"
RUNTIME_LOCK_FILE="$root/run/runtime.flock"
settings_load() { SUBSCRIPTION_URL=https://same.example/sub; }
uci_get() { echo s1; }
subscription_option() { echo https://same.example/sub; }
http_fetch() {
 printf 'fetch %s\n' "${2##*/}" >>"$root/events"
 printf '{"remarks":"%s","outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' "$identity" >"$2"
}
subscription_metadata_from_headers() { printf '{"profile_title":"%s"}\n' "$identity"; }
config_install() {
 cp "$1" "$root/config.json"
 echo "install $identity" >>"$root/events"
 sleep 0.2
 echo '{"action":"saved"}'
}
atomic_copy() {
 echo "metadata $identity depth=${LOCK_DEPTH:-0} stage=${1##*/}" >>"$root/events"
 cp "$1" "$2"
}
lists_urls() { :; }
cron_update() { :; }
subscription_update >"$root/result.$identity"
SH
 ash "$concurrent/update.sh" "$concurrent" cli &
 cli_pid=$!
 ash "$concurrent/update.sh" "$concurrent" job &
 job_pid=$!
 wait "$cli_pid" || fail 'CLI subscription update succeeds'
 wait "$job_pid" || fail 'job subscription update succeeds'
 assert_eq 2 "$(grep -E '^fetch subscription\.[0-9]+\.json$' "$concurrent/events" | sort -u | wc -l | tr -d ' ')" 'concurrent downloads use distinct per-PID candidates'
 assert_eq 2 "$(grep -c 'depth=1 stage=subscription\.[0-9]*\.json$' "$concurrent/events" || true)" 'both metadata publications use per-PID staging under runtime lock'
 awk '
 /^install / { if (pending) exit 1; pending = $2; next }
 /^metadata / { if ($2 != pending) exit 1; pending = "" }
 END { if (pending) exit 1 }
 ' "$concurrent/events" || fail 'install and metadata publication cannot interleave'
 installed="$(jq -r .remarks "$concurrent/config.json")"
 assert_eq "$installed" "$(jq -r .profile_title "$concurrent/etc/subscription.json")" 'final config and metadata belong to the same update'
 assert_eq '' "$(find "$concurrent/tmp" -name 'subscription.*.json')" 'metadata staging cleaned'
)
pass 'concurrent CLI and job subscription publication serialized'

# Never expose provider credentials while files are being filled or published.
(
 umask 022
 settings_load() { SUBSCRIPTION_URL="$(active_subscription_url)"; }
 subscription_metadata_from_headers() { echo '{"profile_title":"private"}'; }
 http_fetch() {
  assert_eq 600 "$(stat -c %a "$2")" 'subscription candidate private before fetch'
  assert_eq 600 "$(stat -c %a "$6")" 'subscription headers private before fetch'
  printf '{"outbounds":[{"protocol":"vless","settings":{"address":"vpn.example.net"}}]}\n' >"$2"
  FETCH_HDR="$6"
 }
 config_install() { assert_eq 600 "$(stat -c %a "$1")" 'downloaded subscription mode'; echo '{"action":"saved"}'; }
 atomic_copy() {
  assert_eq 600 "$(stat -c %a "$1")" 'staged metadata mode'
  command cp "$1" "$2"
 }
 subscription_update >/dev/null
 assert_eq 0022 "$(umask)" 'subscription update does not change caller umask'
)
pass 'subscription candidates, headers and metadata created mode 600'

# A short metadata write must never replace the previous complete JSON.
(
 printf '{"profile_title":"previous"}\n' >"$SUBSCRIPTION_META_FILE"
 config_install() { echo '{"action":"saved"}'; }
 printf() {
  if [ "${2:-}" = '{"profile_title":"replacement"}' ]; then
   builtin printf '{"profile_title":'
   return 1
  fi
  # Forward printf's format unchanged in this fault stub.
  # shellcheck disable=SC2059
  builtin printf "$@"
 }
 subscription_install "$XRAY_CONFIG" '{"profile_title":"replacement"}' '' >/dev/null 2>"$tmpdir/metadata-write.err" || fail 'metadata write failure must not reject the installed config'
 assert_eq '{"profile_title":"previous"}' "$(cat "$SUBSCRIPTION_META_FILE")" 'failed staged metadata write keeps previous JSON'
 assert_false 'failed metadata staging removed' test -e "$PKG_TMP_DIR/subscription.$$.json"
)
pass 'short subscription metadata writes are not published'

# Only the usage counters differ: flash is not rewritten, the page shows the new counters.
(
 config_install() { echo '{"action":"saved"}'; }
 eval "$(declare -f atomic_copy | sed '1s/atomic_copy/real_atomic_copy/')"
 atomic_copy() { echo write >>"$tmpdir/meta-writes"; real_atomic_copy "$@"; }
 usage_meta() { printf '{"profile_title":"t","announce":"","support_url":"","web_page_url":"","header_interval":12,"upload":%s,"download":%s,"total":50,"expire":9}' "$1" "$2"; }
 rm -f "$SUBSCRIPTION_META_FILE" "$tmpdir/meta-writes"
 subscription_install "$XRAY_CONFIG" "$(usage_meta 1 2)" '' >/dev/null
 subscription_install "$XRAY_CONFIG" "$(usage_meta 5 7)" '' >/dev/null
 assert_eq 1 "$(wc -l <"$tmpdir/meta-writes" | tr -d ' ')" 'counter-only change does not rewrite flash metadata'
 assert_eq 1 "$(jq -r .upload "$SUBSCRIPTION_META_FILE")" 'flash keeps the last written counters as the reboot fallback'
 assert_eq '5:7' "$(subscription_json | jq -r '"\(.upload):\(.download)"')" 'page shows the fresh counters'
 subscription_install "$XRAY_CONFIG" "$(usage_meta 5 7 | sed 's/"total":50/"total":60/')" '' >/dev/null
 assert_eq 2 "$(wc -l <"$tmpdir/meta-writes" | tr -d ' ')" 'other metadata change is written'
 assert_eq 60 "$(jq -r .total "$SUBSCRIPTION_META_FILE")" 'changed metadata reaches flash'
)
pass 'usage counters stay in tmpfs'

# Failure creating the second staging file also cleans the first one.
(
 settings_load() { SUBSCRIPTION_URL="$(active_subscription_url)"; }
 ln -s "$tmpdir/missing-parent/headers" "$PKG_TMP_DIR/subscription.$$.headers"
 http_fetch() { fail 'staging failure must not start a download'; }
 assert_false 'staging failure rejects update' subscription_update >/dev/null 2>"$tmpdir/staging.err"
 assert_false 'candidate removed after header staging fails' test -e "$PKG_TMP_DIR/subscription.$$.json"
 assert_false 'failed header staging path removed' test -L "$PKG_TMP_DIR/subscription.$$.headers"
)
pass 'subscription staging failure cleans partial files'
