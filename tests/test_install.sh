#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

# A failed /dev/tty open must not terminate non-interactive BusyBox ash.
sed '/^main "\$@"$/d' "$ROOT_DIR/install.sh" >"$tmpdir/install-lib.sh"
cat >>"$tmpdir/install-lib.sh" <<'S'
can_prompt || echo no-terminal
echo after-prompt
S
out="$(setsid ash "$tmpdir/install-lib.sh" </dev/null 2>&1)" || fail "can_prompt aborted ash: $out"
assert_eq $'no-terminal\nafter-prompt' "$out" "ash survives absent controlling tty"
pass "can_prompt without tty"

set +u
source_install_lib
set -u
pkg_installed_orig="$(declare -f pkg_installed)"
can_prompt() { return 1; }

installed=""
pkg_installed() { [[ " $installed " == *" $1 "* ]]; }

assert_eq install "$(XRAYWRT_ACTION=update resolve_action)" "update is install"
assert_eq remove "$(XRAYWRT_ACTION=uninstall resolve_action)" "uninstall is remove"
if (XRAYWRT_ACTION=bogus resolve_action) >/dev/null 2>&1; then fail "invalid action must fail"; fi
if (resolve_action) >/dev/null 2>&1; then fail "no tty and no action must fail"; fi
pass "action selection"

# EOF at the menu cancels; it must not pick "remove".
can_prompt() { return 0; }
ask() { return 1; }
if (resolve_action) >/dev/null 2>&1; then fail "EOF at the menu must cancel"; fi
ask() { echo 2; }
assert_eq remove "$(resolve_action)" "menu choice 2 is remove"
ask() { echo 1; }
assert_eq install "$(resolve_action)" "menu choice 1 is install"
can_prompt() { return 1; }
pass "menu cancel on EOF"

assert_eq en "$(resolve_language)" "fresh non-interactive install is English"
installed="luci-app-xraywrt luci-i18n-xraywrt-ru"
assert_eq ru "$(resolve_language)" "update keeps Russian"
installed="luci-app-xraywrt"
assert_eq en "$(resolve_language)" "update keeps English"
assert_eq ru "$(XRAYWRT_LANGUAGE=RU resolve_language)" "explicit language wins"
if (XRAYWRT_LANGUAGE=de resolve_language) >/dev/null 2>&1; then fail "unsupported language must fail"; fi
pass "language preserved"

# Update channel: XRAYWRT_CHANNEL, else the router's option; only "beta" is beta.
setup_fake_uci "$tmpdir"
assert_eq stable "$(resolve_channel)" "fresh router is stable"
assert_eq beta "$(XRAYWRT_CHANNEL=beta resolve_channel)" "explicit beta"
uci set xraywrt.settings.update_channel=beta
assert_eq beta "$(resolve_channel)" "unset keeps beta"
assert_eq stable "$(XRAYWRT_CHANNEL=stable resolve_channel)" "explicit stable wins"
uci set xraywrt.settings.update_channel=Beta
assert_eq stable "$(resolve_channel)" "anything but beta is stable"
for bad in Beta rc ' beta'; do
	if (XRAYWRT_CHANNEL="$bad" resolve_channel) >/dev/null 2>&1; then fail "invalid channel '$bad' must fail"; fi
done
assert_eq "Error: invalid XRAYWRT_CHANNEL: rc" "$( (XRAYWRT_CHANNEL=rc resolve_channel) 2>&1)" "invalid channel reported"
CHANNEL=beta save_channel
assert_eq beta "$(uci get xraywrt.settings.update_channel)" "beta saves the option"
CHANNEL=stable save_channel
CHANNEL=stable save_channel
assert_eq "" "$(cat "$FAKE_UCI_DB")" "stable deletes the option, also when absent"
# beta_since (update.sh) is the beta term: an explicit choice starts a new one, a plain command keeps it.
uci set xraywrt.settings.beta_since=5
CHANNEL=beta save_channel
assert_eq 5 "$(uci get xraywrt.settings.beta_since)" "plain command keeps the beta term"
XRAYWRT_CHANNEL=beta CHANNEL=beta save_channel
assert_eq "xraywrt.settings.update_channel=beta" "$(cat "$FAKE_UCI_DB")" "explicit beta starts a new term"
uci set xraywrt.settings.beta_since=5
CHANNEL=stable save_channel
assert_eq "" "$(cat "$FAKE_UCI_DB")" "stable deletes the channel and the term"
pass "update channel resolved and saved"

CORE="$tmpdir/xray"
free_kb() { echo 3072; }
# polish: no core space reserve
(
 set -e
 (check_space) >/dev/null 2>&1 || fail 'no core space reserve: 3 MiB must suffice without a core'
)
# Keep the removal no-regression fixture executable.
touch "$CORE"
chmod +x "$CORE"
pass 'no core space reserve'

calls="$tmpdir/calls"
mkdir -p "$tmpdir/bin"
printf '#!/bin/sh\necho "apk $*" >>"%s"\n' "$calls" >"$tmpdir/bin/apk"
chmod +x "$tmpdir/bin/apk"
PATH="$tmpdir/bin:$PATH"
FW4_BIN="$tmpdir/fw4"
touch "$FW4_BIN"
chmod +x "$FW4_BIN"
installed="luci-app-xraywrt luci-i18n-xraywrt-ru"
(XRAYWRT_ACTION=remove main) >/dev/null
assert_eq $'apk del --wait 60 luci-i18n-xraywrt-ru\napk del --wait 60 luci-app-xraywrt' "$(cat "$calls")" "translation removed before the app"
[[ -e "$CORE" ]] || fail "installer must leave core cleanup to prerm"
# Spec 4.5: the core package goes after the app (its prerm stops the service).
installed="luci-app-xraywrt luci-i18n-xraywrt-ru xraywrt-core"
: >"$calls"
(XRAYWRT_ACTION=remove main) >/dev/null
assert_eq $'apk del --wait 60 luci-i18n-xraywrt-ru\napk del --wait 60 luci-app-xraywrt\napk del --wait 60 xraywrt-core' "$(cat "$calls")" "core package removed last"
pass "remove"

installed=""
: >"$calls"
out="$(do_remove)"
[[ "$out" == *"XrayWRT is not installed."* ]] || fail "absent removal must report not installed: $out"
[[ ! -s "$calls" ]] || fail "absent removal must not delete packages"
pass "remove absent package"

# Installer: version, URLs and sha256 from the usign-signed update manifest.
BASE="https://github.com/sweep7125/xraywrt/releases/download/v0.10.0"
RAW="https://raw.githubusercontent.com/sweep7125/xraywrt/updates/stable-v1.json"
check_space() { :; }
UPDATE_STATE="$tmpdir/update.json"
apk_log="$tmpdir/apk.log"
printf '#!/bin/sh\necho "apk $*" >>"%s"\n' "$apk_log" >"$tmpdir/bin/apk"
installed=""
# Real signatures: test keys from signify, which usign verifies the same way.
fingerprint() { tail -1 "$1" | openssl base64 -d -A | od -An -v -tx1 | tr -d ' \n' | cut -c5-20; }
signify -G -n -s "$tmpdir/main.sec" -p "$tmpdir/main.pub"
signify -G -n -s "$tmpdir/other.sec" -p "$tmpdir/other.pub"
mkdir "$tmpdir/keys"
cp "$tmpdir/main.pub" "$tmpdir/keys/$(fingerprint "$tmpdir/main.pub")"
XRAYWRT_UPDATE_KEYS="$tmpdir/keys"
# usign -V -q -m <file> -x <sig> -P <dir>: the key named by the signature's fingerprint.
cat >"$tmpdir/bin/usign" <<'S'
#!/bin/sh
v=0
while [ $# -gt 0 ]; do case "$1" in -V) v=1 ;; -m) m="$2"; shift ;; -x) x="$2"; shift ;; -P) p="$2"; shift ;; esac; shift; done
[ "$v" = 1 ] || exit 2
echo "-P $p: $(ls "$p" | tr '\n' ' ')" >>"${0%/*}/../usign.log"
fp="$(tail -1 "$x" | openssl base64 -d -A | od -An -v -tx1 | tr -d ' \n' | cut -c5-20)"
[ -f "$p/$fp" ] && signify -V -q -m "$m" -x "$x" -p "$p/$fp"
S
chmod +x "$tmpdir/bin/usign"
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
# manifest <published> [version] [schema] [revoked JSON] [ru: 1|0] [channel]: signed $tmpdir/m.json(.sig), KEY signs.
manifest() {
	jq -n --argjson t "$1" --arg v "${2:-0.10.0-r1}" --argjson schema "${3:-1}" --argjson revoked "${4:-[]}" \
		--argjson with_ru "${5:-1}" --arg channel "${6:-stable}" --arg base "$BASE" --arg app "$(sha app-bytes)" --arg ru "$(sha ru-bytes)" '
	{schema:$schema,published:$t,channel:$channel,
	 app:{version:$v,revoked:$revoked,assets:({"luci-app-xraywrt":{urls:["\($base)/luci-app-xraywrt-\($v).apk"],sha256:$app}} +
		if $with_ru == 1 then {"luci-i18n-xraywrt-ru":{urls:["\($base)/luci-i18n-xraywrt-ru-\($v).apk"],sha256:$ru}} else {} end)},
	 core:{version:"0.29.0-r1",revoked:[],assets:{}}}' >"$tmpdir/m.json"
	signify -S -s "${KEY:-$tmpdir/main.sec}" -m "$tmpdir/m.json" -x "$tmpdir/m.json.sig"
}
# serve <host> <name> [body file]: <name> served by <host>; the manifest pair without a body file.
serve() {
	mkdir -p "$tmpdir/srv/$1"
	if [ -n "${3:-}" ]; then cp "$3" "$tmpdir/srv/$1/$2"; else cp "$tmpdir/m.json" "$tmpdir/srv/$1/$2"; cp "$tmpdir/m.json.sig" "$tmpdir/srv/$1/$2.sig"; fi
}
printf 'app-bytes' >"$tmpdir/app.body"
printf 'ru-bytes' >"$tmpdir/ru.body"
printf 'evil' >"$tmpdir/evil.body"
# fake_release [version]: a fresh WORK; raw.githubusercontent.com serves a signed manifest and github.com both APKs.
fake_release() {
	local v="${1:-0.10.0-r1}"
	rm -rf "$tmpdir/srv" "$tmpdir/downloads" "$apk_log"
	WORK="$tmpdir/work.$RANDOM"
	mkdir -p "$WORK"
	manifest 10 "$v"
	serve raw.githubusercontent.com stable-v1.json
	serve github.com "luci-app-xraywrt-$v.apk" "$tmpdir/app.body"
	serve github.com "luci-i18n-xraywrt-ru-$v.apk" "$tmpdir/ru.body"
}
# Each host serves its files by name; proxies by the name at the end of the proxied URL.
curl() {
	local out="" prev="" a url="" host=""
	for a in "$@"; do
		[ "$prev" = "-o" ] && out="$a"
		prev="$a"
		url="$a"
	done
	echo "$url" >>"$tmpdir/downloads"
	host="${url#*://}"
	host="${host%%/*}"
	[ -f "$tmpdir/srv/$host/${url##*/}" ] || return 22
	cp "$tmpdir/srv/$host/${url##*/}" "$out"
}
nothing_installed() { if grep -q 'allow-untrusted' "$apk_log" 2>/dev/null; then fail "$1: nothing may be installed"; fi; }

fake_release
out="$(install_packages ru 2>&1)" || fail "install_packages must succeed: $out"
assert_eq "$RAW
$RAW.sig
$BASE/luci-app-xraywrt-0.10.0-r1.apk
$BASE/luci-i18n-xraywrt-ru-0.10.0-r1.apk" "$(cat "$tmpdir/downloads")" "the origin's manifest ends the search, then the manifest's URLs"
[[ "$out" == *"Installing 0.10.0-r1..."* ]] || fail "version from the manifest: $out"
assert_eq "apk add --wait 60 --no-network --allow-untrusted $WORK/luci-app-xraywrt.apk
apk add --wait 60 --no-network --allow-untrusted $WORK/luci-i18n-xraywrt-ru.apk" "$(grep 'wait 60.*allow-untrusted' "$apk_log")" "verified app and translation installed"
assert_eq app-bytes "$(cat "$WORK/luci-app-xraywrt.apk")" "the app body named in the manifest"
pass "signed manifest selects the installed version"

# The installer asks the sources update.sh asks, in its order (no provider mirrors before install).
assert_eq "$(
	# shellcheck disable=SC1091
	source "$ROOT_DIR/rootfs/usr/lib/xraywrt/constants.sh"
	# shellcheck disable=SC1091
	source "$ROOT_DIR/rootfs/usr/lib/xraywrt/fetch.sh"
	# shellcheck disable=SC1091
	source "$ROOT_DIR/rootfs/usr/lib/xraywrt/update.sh"
	UPDATE_MIRRORS=''
	for UPDATE_CHANNEL in stable beta; do update_sources; done
)" "$(for CHANNEL in stable beta; do manifest_sources; done)" 'installer manifest sources = update.sh'
# A key rotation must reach the installer: it runs as curl | sh, without the package's key files.
write_keys "$tmpdir/embedded-keys"
diff -r "$ROOT_DIR/rootfs/usr/share/xraywrt/keys" "$tmpdir/embedded-keys" >/dev/null ||
	fail 'install.sh write_keys must equal rootfs/usr/share/xraywrt/keys'
pass "installer sources and keys match the updater"

# Without XRAYWRT_UPDATE_KEYS: the embedded keys, written to $WORK/keys, are the ones usign checks.
fake_release
rm -f "$tmpdir/usign.log"
out="$( (unset XRAYWRT_UPDATE_KEYS; install_packages en) 2>&1)" && fail "the test key is not an embedded key: $out"
assert_eq "-P $WORK/keys: 682ba4f6799882c2 b6b2ab7d51401fe5 " "$(head -1 "$tmpdir/usign.log")" "usign -P gets the embedded keys"
nothing_installed "embedded keys, test signature"
pass "embedded keys by default"

# Wrong key or altered bytes: the manifest is skipped, nothing is installed.
fake_release
KEY="$tmpdir/other.sec" manifest 10
serve raw.githubusercontent.com stable-v1.json
out="$( (install_packages en) 2>&1)" && fail "a manifest signed by an unknown key must abort"
[[ "$out" == *"cannot download a verified release manifest; XrayWRT was not installed or updated"* ]] || fail "unknown key message: $out"
nothing_installed "unknown key"
if grep -q '\.apk$' "$tmpdir/downloads"; then fail "no package download without a verified manifest"; fi
fake_release
manifest 10 0.10.0-r1
sed -i 's/"published":10/"published":11/; s/"published": 10/"published": 11/' "$tmpdir/m.json"
cp "$tmpdir/m.json" "$tmpdir/srv/raw.githubusercontent.com/stable-v1.json"
out="$( (install_packages en) 2>&1)" && fail "an altered manifest must abort"
nothing_installed "altered manifest"
pass "bad signature: nothing installed"

# Revoked or unsupported: rejected after the signature check, with the reason.
fake_release
manifest 10 0.10.0-r1 1 '["0.10.0-r1"]'
serve raw.githubusercontent.com stable-v1.json
out="$( (install_packages en) 2>&1)" && fail "a revoked version must abort"
[[ "$out" == *"invalid app release in the manifest; XrayWRT was not installed or updated"* ]] || fail "revoked message: $out"
nothing_installed "revoked"
fake_release
manifest 10 0.10.0-r1 2
serve raw.githubusercontent.com stable-v1.json
out="$( (install_packages en) 2>&1)" && fail "schema 2 must abort"
[[ "$out" == *"unsupported release manifest schema"* ]] || fail "schema message: $out"
nothing_installed "schema 2"
# A NUL ends the regex match early; it must not shift the line-based plan file.
for field in version sha256; do
	fake_release
	manifest 10
	jq -c "if \"$field\" == \"version\" then .app.version += \"\\u0000\\n1\" else .app.assets[\"luci-app-xraywrt\"].sha256 += \"\\u0000\" end" \
		"$tmpdir/m.json" >"$tmpdir/m.ctl"
	mv "$tmpdir/m.ctl" "$tmpdir/m.json"
	signify -S -s "$tmpdir/main.sec" -m "$tmpdir/m.json" -x "$tmpdir/m.json.sig"
	serve raw.githubusercontent.com stable-v1.json
	out="$( (install_packages en) 2>&1)" && fail "a control character in the $field must abort"
	[[ "$out" == *"invalid app release in the manifest"* ]] || fail "$field control message: $out"
	nothing_installed "control character in the $field"
done
fake_release
printf '{"schema":1,' >"$tmpdir/m.json"
signify -S -s "$tmpdir/main.sec" -m "$tmpdir/m.json" -x "$tmpdir/m.json.sig"
serve raw.githubusercontent.com stable-v1.json
out="$( (install_packages en) 2>&1)" && fail "a signed manifest that is not JSON must abort"
[[ "$out" == *$'\n'"Error: release manifest is not valid JSON; XrayWRT was not installed or updated" ]] || fail "not JSON message: $out"
nothing_installed "not JSON"
pass "revoked or unsupported schema: nothing installed"

# Replay floor: a validly signed manifest older than the updater's last one is refused.
assert_eq "$(bash -c 'source "$1"; echo "$UPDATE_STATE"' _ "$ROOT_DIR/rootfs/usr/lib/xraywrt/constants.sh")" "$(sed -n 's/^UPDATE_STATE="\(.*\)"$/\1/p' "$ROOT_DIR/install.sh")" 'installer update state = constants.sh'
fake_release
echo '{"published":20,"channel":"stable"}' >"$UPDATE_STATE"
out="$( (install_packages en) 2>&1)" && fail "a manifest older than the saved one must abort"
[[ "$out" == *"release manifest is older than the last one this router saw; XrayWRT was not installed or updated"* ]] || fail "replay message: $out"
nothing_installed "replayed manifest"
if grep -q '\.apk$' "$tmpdir/downloads"; then fail "no package download for a replayed manifest"; fi
# Same published, no channel (an older updater) or another channel: no floor.
for state in '{"published":10,"channel":"stable"}' '{"published":20}' '{"published":20,"channel":"beta"}' 'garbage' '[1]' 'null' '"x"'; do
	fake_release
	echo "$state" >"$UPDATE_STATE"
	out="$(install_packages en 2>&1)" || fail "state $state is no higher floor: $out"
done
rm -f "$UPDATE_STATE"
pass "replayed manifest: nothing installed"

# Nothing is newer than the origin: its accepted manifest ends the search. Without one every
# source is asked: a stale source cannot hide a newer signed manifest.
fake_release
manifest 20 0.10.0-r2
serve cdn.jsdelivr.net stable-v1.json
out="$(install_packages en 2>&1)" || fail "origin: install must succeed: $out"
[[ "$out" == *"Installing 0.10.0-r1..."* ]] || fail "origin's manifest used: $out"
assert_file_not_contains "$tmpdir/downloads" cdn.jsdelivr.net 'origin valid: no other source asked'
for origin in missing unsigned replayed; do
	fake_release 0.10.0-r2
	manifest 7 0.9.0-r1
	serve ghproxy.net stable-v1.json
	manifest 20 0.10.0-r2
	serve cdn.jsdelivr.net stable-v1.json
	case $origin in
	missing) rm "$tmpdir/srv/raw.githubusercontent.com/stable-v1.json" ;;
	unsigned) KEY="$tmpdir/other.sec" manifest 30 0.10.0-r2; serve raw.githubusercontent.com stable-v1.json ;;
	replayed) manifest 5 0.9.0-r1; serve raw.githubusercontent.com stable-v1.json; echo '{"published":6,"channel":"stable"}' >"$UPDATE_STATE" ;;
	esac
	out="$(install_packages en 2>&1)" || fail "origin $origin: install must succeed: $out"
	[[ "$out" == *"Installing 0.10.0-r2..."* ]] || fail "origin $origin: newest published wins: $out"
	assert_file_contains "$tmpdir/downloads" "https://ghproxy.net/$RAW.sig" "origin $origin: every source asked"
	rm -f "$UPDATE_STATE"
done
pass "origin manifest ends the search; otherwise the newest of all sources is used"

# Dependency probes use the manager; update/add only when a dependency is absent.
(
 eval "$pkg_installed_orig"
 apk() {
  echo "apk $*" >>"$apk_log"
  if [ "$1" = info ]; then [[ " $present_deps " == *" $3 "* ]]; fi
 }
 present_deps="$DEPS"
 fake_release
 install_packages en >/dev/null
 if grep -qE '^apk (update|add --wait 60 [^-])' "$apk_log"; then fail "present dependencies must not be updated or added"; fi
 for dep in $DEPS; do
  assert_file_contains "$apk_log" "apk info -e $dep" "dependency checked: $dep"
 done
 present_deps="luci-base nftables kmod-nft-tproxy"
 fake_release
 install_packages en >/dev/null
 assert_eq 1 "$(grep -c '^apk update --wait 60$' "$apk_log")" "update once for missing deps"
 assert_file_contains "$apk_log" "apk add --wait 60 cgi-io ucode ucode-mod-fs curl" "only missing deps installed"
)
pass "missing dependencies only"

# HTTPS downloads cannot redirect to an insecure protocol; file mirrors still work.
(
 curl() { printf '%s\n' "$@" >"$tmpdir/curl.args"; }
 download_file "$RAW" "$tmpdir/m" --max-filesize 65536
 assert_file_contains "$tmpdir/curl.args" '--proto' "HTTPS protocol restricted"
 assert_file_contains "$tmpdir/curl.args" '--proto-redir' "HTTPS redirects restricted"
 assert_eq 2 "$(grep -c '^=https$' "$tmpdir/curl.args")" "HTTPS only for request and redirects"
 assert_file_contains "$tmpdir/curl.args" '--max-filesize' "manifest size bounded"
 assert_eq -fsSLg "$(head -1 "$tmpdir/curl.args")" "no curl URL globbing"
 # curl uses the last value of an option.
 last_opt() { awk -v o="$1" 'p { v = $0; p = 0 } $0 == o { p = 1 } END { print v }' "$tmpdir/curl.args"; }
 assert_eq ' 300' "$(last_opt --retry) $(last_opt --max-time)" "no curl retry: fetch_asset asks every route twice"
 download_file file:///mirror/stable-v1.json "$tmpdir/m" 2>"$tmpdir/file.err"
 assert_eq '' "$(cat "$tmpdir/file.err")" 'local mirror needs no warning'
 assert_file_not_contains "$tmpdir/curl.args" '--proto' "file mirror allowed"
 # Manifest sources as update.sh: one 10 s try each, so blocked or slow ones cost little.
 curl() { printf '%s\n' "$@" >"$tmpdir/curl.args"; return 22; }
 # An endless body from a proxy must not fill /tmp: the updater's limit (app.sh).
 sleep() { :; }
 fetch_asset "$tmpdir/m" 0 https://example.com/a.apk && fail 'failed download accepted'
 assert_eq 4194304 "$(last_opt --max-filesize)" 'app package size bounded'
 mkdir -p "$tmpdir/work.timing"
 (WORK="$tmpdir/work.timing" manifest_fetch en) >/dev/null 2>&1 || true
 assert_eq ' 10 15' "$(last_opt --retry) $(last_opt --max-time) $(last_opt --connect-timeout)" "manifest fetch timing"
)
assert_file_contains "$ROOT_DIR/README.md" 'xraywrt@v0.1.0/install.sh' "mirror pinned to release tag"
assert_file_contains "$ROOT_DIR/README.md" 'third-party' "mirror trust risk documented"
# A signed URL reaches curl as signed, even when a local path matches it as a glob.
fake_release
BASE='https://github.com/sweep7125/*' manifest 10
serve raw.githubusercontent.com stable-v1.json
mkdir -p "$tmpdir/glob/https:/github.com/sweep7125/x/luci-app-xraywrt-0.10.0-r1.apk"
out="$(cd "$tmpdir/glob" && install_packages en 2>&1)" || fail "glob URL install failed: $out"
assert_eq 'https://github.com/sweep7125/*/luci-app-xraywrt-0.10.0-r1.apk' "$(grep '\.apk$' "$tmpdir/downloads")" "no pathname expansion of signed URLs"
pass "release transport restrictions"

# XRAYWRT_RELEASE_URL serves the signed manifest and the APKs by name, without proxies.
fake_release
serve mirror stable-v1.json
serve mirror luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/app.body"
serve mirror luci-i18n-xraywrt-ru-0.10.0-r1.apk "$tmpdir/ru.body"
out="$(XRAYWRT_RELEASE_URL=file://mirror source_install_lib; install_packages ru 2>&1)" || fail "mirror install failed: $out"
assert_eq $'file://mirror/stable-v1.json\nfile://mirror/stable-v1.json.sig\nfile://mirror/luci-app-xraywrt-0.10.0-r1.apk\nfile://mirror/luci-i18n-xraywrt-ru-0.10.0-r1.apk' "$(cat "$tmpdir/downloads")" "release URL override covers the manifest and both APKs"
[[ "$out" != *"Downloaded"* ]] || fail "the only route needs no route log line: $out"
fake_release
KEY="$tmpdir/other.sec" manifest 10
serve mirror stable-v1.json
serve mirror luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/app.body"
out="$(XRAYWRT_RELEASE_URL=file://mirror source_install_lib; install_packages en 2>&1)" && fail "a mirror cannot bypass the signature"
nothing_installed "mirror signed by an unknown key"
pass "release URL override"

# Beta: every source (and XRAYWRT_RELEASE_URL) asks for beta-v1.json; a manifest signed for
# another channel is skipped like a stale one; the newest of the right channel wins.
fake_release
manifest 10 0.10.0-r1 1 '[]' 1 beta
serve cdn.jsdelivr.net beta-v1.json
out="$(CHANNEL=beta; install_packages en 2>&1)" || fail "beta install failed: $out"
assert_eq "${RAW%stable-v1.json}beta-v1.json
https://cdn.jsdelivr.net/gh/sweep7125/xraywrt@updates/beta-v1.json
https://cdn.jsdelivr.net/gh/sweep7125/xraywrt@updates/beta-v1.json.sig
https://gh-proxy.com/${RAW%stable-v1.json}beta-v1.json
https://ghproxy.net/${RAW%stable-v1.json}beta-v1.json
$BASE/luci-app-xraywrt-0.10.0-r1.apk" "$(cat "$tmpdir/downloads")" "beta asks every source for beta-v1.json"
fake_release
serve raw.githubusercontent.com beta-v1.json
out="$( (CHANNEL=beta; install_packages en) 2>&1)" && fail "a stable manifest under the beta name must abort"
[[ "$out" == *"release manifest of another update channel"* ]] || fail "wrong channel message: $out"
nothing_installed "manifest of another channel"
fake_release
serve mirror beta-v1.json
serve mirror luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/app.body"
manifest 10 0.10.0-r1 1 '[]' 1 beta
serve mirror stable-v1.json
out="$( (XRAYWRT_RELEASE_URL=file://mirror source_install_lib; CHANNEL=beta; install_packages en) 2>&1)" && fail "mirror: wrong channel must abort"
assert_eq $'file://mirror/beta-v1.json\nfile://mirror/beta-v1.json.sig' "$(cat "$tmpdir/downloads")" "mirror file name follows the channel"
out="$( (XRAYWRT_RELEASE_URL=file://mirror source_install_lib; install_packages en) 2>&1)" && fail "mirror: beta manifest under the stable name must abort"
nothing_installed "mirror manifest of another channel"
pass "beta channel: file name, signed channel"

# No downgrade: a newer installed app is kept, unless the manifest revokes it.
(
 pkg_version() { echo 0.11.0-r1; }
 apk() { if [ "$1" = version ]; then [ "$3" = 0.11.0-r1 ] && echo '>' || echo '<'; else command apk "$@"; fi; }
 fake_release
 OLD_CHANNEL=beta
 install_packages en >/dev/null 2>&1
 assert_eq "" "$OLD_CHANNEL" 'a kept app keeps the new channel'
 out="$(install_packages en 2>&1)" || fail "keeping a newer app is no failure: $out"
 [[ "$out" == *"Keeping XrayWRT 0.11.0-r1: newer than the stable release 0.10.0-r1"* ]] || fail "keep message: $out"
 [[ "$out" != *Warning* ]] || fail "no language warning without XRAYWRT_LANGUAGE: $out"
 XRAYWRT_LANGUAGE=ru install_packages ru >"$tmpdir/keep.out" 2>&1 || fail "keeping with a language: $(cat "$tmpdir/keep.out")"
 grep -qx 'Warning: XRAYWRT_LANGUAGE is not applied: the installed XrayWRT is kept' "$tmpdir/keep.out" || fail "language warning: $(cat "$tmpdir/keep.out")"
 assert_eq 1 "$APP_KEPT" 'a kept app is flagged for the final message'
 nothing_installed "newer installed app"
 if grep -q '\.apk$' "$tmpdir/downloads"; then fail "no package download for a kept app"; fi
 fake_release
 manifest 10 0.10.0-r1 1 '["0.9.0-r1","0.11.0-r1"]'
 serve raw.githubusercontent.com stable-v1.json
 out="$(install_packages en 2>&1)" || fail "revoked newer app is replaced: $out"
 [[ "$out" == *"Installing 0.10.0-r1..."* ]] || fail "revoked installed version is replaced: $out"
)
pass "newer installed app kept unless revoked"

# Once apk add of the app has started (a failing postinst leaves the new app
# installed), a failure no longer puts the channel back.
(
 fake_release
 OLD_CHANNEL=beta
 assert_eq "$(sed -n 's/^SKIP_START_FILE=//p' "$XRAYWRT_LIB_DIR/constants.sh")" "$(sed -n 's/^SKIP_START_FILE=//p' "$ROOT_DIR/install.sh")" 'skip-start marker path as in constants.sh'
 SKIP_START_FILE="$tmpdir/skip-start"
 pkg_install_file() { : >"$SKIP_START_FILE"; return 1; }
 save_channel() { echo "channel put back" >"$tmpdir/channel-back"; }
 rm -f "$tmpdir/channel-back"
 out="$( (install_packages en) 2>&1)" && fail "failed app install must abort"
 [[ "$out" == *"package installation failed"* ]] || fail "app install failure: $out"
 [[ ! -f "$tmpdir/channel-back" ]] || fail "channel put back after apk add of the app started"
 [[ ! -e "$SKIP_START_FILE" ]] || fail "failed install must disarm preinst's skip-start marker"
 # Ctrl+C or a lost SSH session during apk add must not skip that either; afterwards signals work again.
 for signal in HUP INT TERM; do
  pkg_install_file() { : >"$SKIP_START_FILE"; sh -c "kill -$signal \$PPID"; return 1; }
  out="$( (install_packages en) 2>&1)" && fail "$signal during the app install: accepted"
  [[ "$out" == *"package installation failed"* && ! -e "$SKIP_START_FILE" ]] || fail "$signal during the app install: $out"
 done
 pkg_install_file() { :; }
 assert_eq "" "$(install_packages en >/dev/null 2>&1; trap)" 'signals restored after the app install'
)
pass "a failed app install keeps the new channel"

# Spec 4.1/12: packages from the manifest URL, then each GitHub proxy, every body
# checked against the manifest sha256.
assert_eq "$(sed -n 's/^GITHUB_PROXIES="\(.*\)"$/\1/p' "$ROOT_DIR/rootfs/usr/lib/xraywrt/constants.sh")" "$GITHUB_PROXIES" 'installer proxies = constants.sh'
fake_release
rm "$tmpdir/srv/github.com/luci-app-xraywrt-0.10.0-r1.apk"
serve gh-proxy.com luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/evil.body"
serve ghproxy.net luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/app.body"
out="$(install_packages en 2>&1)" || fail "proxy fallback install failed: $out"
assert_eq "$BASE/luci-app-xraywrt-0.10.0-r1.apk
https://gh-proxy.com/$BASE/luci-app-xraywrt-0.10.0-r1.apk
https://ghproxy.net/$BASE/luci-app-xraywrt-0.10.0-r1.apk" "$(grep '\.apk$' "$tmpdir/downloads")" "manifest URL, then each proxy"
[[ "$out" == *"sha256 mismatch for luci-app-xraywrt-0.10.0-r1.apk from gh-proxy.com"* ]] || fail "bad proxy body rejected: $out"
[[ "$out" == *"Downloaded luci-app-xraywrt-0.10.0-r1.apk via ghproxy.net"* ]] || fail "working route named: $out"
assert_file_contains "$apk_log" "apk add --wait 60 --no-network --allow-untrusted $WORK/luci-app-xraywrt.apk" "verified proxy body installed"
assert_eq app-bytes "$(cat "$WORK/luci-app-xraywrt.apk")" "the verified body, not the proxy's bad one"
pass "packages: manifest URL, then proxies, each verified"

# A short network failure on every route: the list is asked once more after a pause.
fake_release
rm "$tmpdir/srv/github.com/luci-app-xraywrt-0.10.0-r1.apk"
(
 sleep() { echo "sleep $1" >>"$tmpdir/downloads"; serve github.com luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/app.body"; }
 out="$(install_packages en 2>&1)" || fail "short network failure: $out"
)
assert_eq "$BASE/luci-app-xraywrt-0.10.0-r1.apk
https://gh-proxy.com/$BASE/luci-app-xraywrt-0.10.0-r1.apk
https://ghproxy.net/$BASE/luci-app-xraywrt-0.10.0-r1.apk
sleep 20
$BASE/luci-app-xraywrt-0.10.0-r1.apk" "$(sed -n '3,$p' "$tmpdir/downloads")" "second round of the routes"
pass "packages: a second round after a network failure"
sleep() { :; }

# sha256 mismatch on every route: nothing installed.
fake_release
for host in github.com gh-proxy.com ghproxy.net; do serve "$host" luci-app-xraywrt-0.10.0-r1.apk "$tmpdir/evil.body"; done
out="$( (install_packages en) 2>&1)" && fail "bad bodies on every route must abort"
[[ "$out" == *"sha256 mismatch for luci-app-xraywrt-0.10.0-r1.apk; XrayWRT was not installed or updated"* ]] || fail "all bad message: $out"
assert_eq 6 "$(grep -c 'luci-app-xraywrt-0.10.0-r1.apk$' "$tmpdir/downloads")" "every route tried twice"
nothing_installed "sha256 mismatch"
fake_release
rm "$tmpdir/srv/github.com/luci-app-xraywrt-0.10.0-r1.apk"
out="$( (install_packages en) 2>&1)" && fail "a missing app package must abort"
[[ "$out" == *"cannot download luci-app-xraywrt.apk"* ]] || fail "missing app message: $out"
nothing_installed "missing app"
pass "sha256 mismatch: nothing installed"

# Every chosen APK is verified before anything is installed; a missing translation only warns.
fake_release
serve github.com luci-i18n-xraywrt-ru-0.10.0-r1.apk "$tmpdir/evil.body"
out="$( (install_packages ru) 2>&1)" && fail "a bad translation body must abort"
[[ "$out" == *"luci-i18n-xraywrt-ru-0.10.0-r1.apk"* ]] || fail "ru mismatch message: $out"
nothing_installed "ru mismatch"
for mode in 404 unlisted; do
	fake_release
	if [ "$mode" = 404 ]; then
		rm "$tmpdir/srv/github.com/luci-i18n-xraywrt-ru-0.10.0-r1.apk"
	else
		manifest 10 0.10.0-r1 1 '[]' 0
		serve raw.githubusercontent.com stable-v1.json
	fi
	out="$(install_packages ru 2>&1)" || fail "ru $mode stays a soft failure: $out"
	[[ "$out" == *"Russian translation"* ]] || fail "ru $mode warning: $out"
	assert_file_contains "$apk_log" "luci-app-xraywrt.apk" "ru $mode: app installed without ru"
	if grep -q 'luci-i18n-xraywrt-ru.apk' "$apk_log"; then fail "ru $mode: no ru install"; fi
done
fake_release
install_packages en >/dev/null
if grep -q 'luci-i18n' "$tmpdir/downloads"; then fail "English install downloads no translation"; fi
pass "all apks verified before install"

# A failed core-update shows the backend error.
CORE="$tmpdir/absent-core"
XRAYWRT_BIN="$tmpdir/xraywrt-stub"
cat >"$XRAYWRT_BIN" <<'S'
#!/bin/sh
echo 'Error: Core update: not enough flash: need 62 MiB, free 40 MiB' >&2
echo '{"updated":false,"error":"not enough flash: need 62 MiB, free 40 MiB"}'
exit 1
S
chmod +x "$XRAYWRT_BIN"
install_packages() { :; }
resolve_language() { echo en; }
out="$( (XRAYWRT_ACTION=install do_install) 2>&1 >/dev/null)" && fail "core-update failure must abort"
[[ "$out" == *"not enough flash: need 62 MiB, free 40 MiB"* ]] || fail "core error shown: $out"
[[ "$out" == *"Xray core installation failed"* ]] || fail "failure message: $out"
printf '#!/bin/sh\necho "Error: boom" >&2\nexit 1\n' >"$XRAYWRT_BIN"
out="$( (XRAYWRT_ACTION=install do_install) 2>&1 >/dev/null)" && fail "no-JSON failure must abort"
[[ "$out" == *"Xray core installation failed"* ]] || fail "generic failure message: $out"
pass "core error shown"

# Exercise successful installs with only the init-script path relocated.
(
 sed -e '/^main "\$@"$/d' -e "s|/etc/init.d/xraywrt|$tmpdir/init-xraywrt|g" "$ROOT_DIR/install.sh" >"$tmpdir/install-success.sh"
 source "$tmpdir/install-success.sh"
 XRAYWRT_BIN=/bin/true
 CORE="$tmpdir/existing-core"
 printf '#!/bin/sh\n[ "$*" = "run -test -c stdin:" ] || exit 1\ngrep -q "api.sock,0600.*resolve"\n' >"$CORE"
 apk() { echo "="; }
 chmod +x "$CORE"
 printf '#!/bin/sh\necho "$*" >>"%s"\n' "$tmpdir/init.calls" >"$tmpdir/init-xraywrt"
 chmod +x "$tmpdir/init-xraywrt"
 resolve_language() { echo en; }
 pkg_installed() { [ "$1" = "$PKG" ] && [ "$fresh_case" = 0 ]; }
 pkg_version() { cat "$tmpdir/installed.version"; }
 install_packages() { echo "$next_version" >"$tmpdir/installed.version"; }
 for fresh_case in 1 0; do
  for old_version in 0.9.0-r1 0.10.0-r1; do
   next_version=0.10.0-r1
   echo "$old_version" >"$tmpdir/installed.version"
   : >"$tmpdir/init.calls"
   out="$(do_install)"
   if [ "$fresh_case" = 1 ]; then
    uci set xraywrt.settings.subscription=s1
    [[ "$(do_install)" == *"Services → XrayWRT, and press Start."* ]] || fail 'a kept subscription needs only Start'
    uci delete xraywrt.settings.subscription
    echo enable >"$tmpdir/init.calls"
   fi
   if [ "$fresh_case" = 1 ]; then
    assert_eq enable "$(cat "$tmpdir/init.calls")" "fresh install enables service"
    [[ "$out" == *"XrayWRT is installed. Open your router’s settings page in a browser, then Services → XrayWRT, and connect your subscription."* ]] || fail "fresh install message: $out"
   else
    if grep -qvx enabled "$tmpdir/init.calls"; then fail "existing install must preserve autostart preference"; fi
    if [ "$old_version" = "$next_version" ]; then
     [[ "$out" == *"XrayWRT is reinstalled (version unchanged)."* ]] || fail "same version message: $out"
    else
     [[ "$out" == *"XrayWRT is updated."* ]] || fail "changed version message: $out"
    fi
   fi
  done
 done
 install_packages() { APP_KEPT=1; }
 echo 0.11.0-r1 >"$tmpdir/installed.version"
 out="$(do_install)"
 [[ "$out" == *"XrayWRT 0.11.0-r1 is kept."* && "$out" != *reinstalled* ]] || fail "kept app message: $out"
)
pass "install preserves autostart and reports version changes"

# An update whose enabled service ends failed (0.1.10 fake-ip without FakeDNS) warns
# with its last error after the final message; the exit code stays 0.
(
 sed -e '/^main "\$@"$/d' -e "s|/etc/init.d/xraywrt|$tmpdir/init-warn|g" "$ROOT_DIR/install.sh" >"$tmpdir/install-warn.sh"
 source "$tmpdir/install-warn.sh"
 CORE="$tmpdir/warn-core"
 XRAYWRT_BIN="$tmpdir/warn-cli"
 printf '#!/bin/sh\nexit 0\n' >"$CORE"
 printf '#!/bin/sh\n[ "$1" = enabled ] && exec %s\n' "\$WARN_ENABLED" >"$tmpdir/init-warn"
 # service-state-json: the states of $WARN_STATES, one per call, the last one repeating.
 cat >"$XRAYWRT_BIN" <<'S'
#!/bin/sh
[ "$1" = service-state-json ] || exit 0
n=$(($(cat "$WARN_CALLS" 2>/dev/null || echo 0) + 1)); echo "$n" >"$WARN_CALLS"
set -- $WARN_STATES; [ "$n" -le $# ] && eval s=\${$n} || eval s=\${$#}
printf '{"enabled":true,"state":"%s","last_error":"config: fake-ip requires FakeDNS and a regular DNS server [E:fake_ip_dns]"}\n' "$s"
S
 chmod +x "$CORE" "$XRAYWRT_BIN" "$tmpdir/init-warn"
 export WARN_CALLS="$tmpdir/warn.calls" WARN_ENABLED=true WARN_STATES
 resolve_language() { echo en; }
 pkg_installed() { return 0; }
 pkg_version() { if [ "$1" = "$CORE_PKG" ]; then echo 0.29.0-r2; else echo 0.2.1-r1; fi; }
 apk() { echo '='; }
 install_packages() { :; }
 sleep() { :; }
 warning='Warning: the XrayWRT service is not running: config: fake-ip requires FakeDNS and a regular DNS server [E:fake_ip_dns]'
 rm -f "$WARN_CALLS"
 WARN_STATES='starting starting failed'
 out="$(do_install 2>&1)" || fail "a failed service is no install failure: $out"
 [[ "$out" == *"(version unchanged)."$'\n'"$warning" ]] || fail "warning after the final message: $out"
 assert_eq 3 "$(cat "$WARN_CALLS")" 'waits while starting'
 rm -f "$WARN_CALLS"
 WARN_STATES=starting
 out="$(do_install 2>&1)"
 [[ "$out" != *Warning* ]] || fail "no warning for a service still starting: $out"
 assert_eq 15 "$(cat "$WARN_CALLS")" 'the wait is bounded: at most 15 polls'
 rm -f "$WARN_CALLS"
 WARN_STATES=running
 out="$(do_install 2>&1)"
 [[ "$out" != *Warning* ]] || fail "no warning for a running service: $out"
 rm -f "$WARN_CALLS"
 WARN_STATES=failed WARN_ENABLED=false
 out="$(do_install 2>&1)"
 [[ "$out" != *Warning* ]] || fail "no warning for a disabled service: $out"
 [[ ! -f "$WARN_CALLS" ]] || fail 'a disabled service is not asked'
)
pass "update warns when the enabled service failed"

# Spec 4.3: no release or no asset for this router: the package stays,
# the service stays disabled, the user gets the apk add instruction.
(
 sed -e '/^main "\$@"$/d' -e "s|/etc/init.d/xraywrt|$tmpdir/init-xraywrt|g" "$ROOT_DIR/install.sh" >"$tmpdir/install-noasset.sh"
 source "$tmpdir/install-noasset.sh"
 CORE="$tmpdir/absent-core"
 XRAYWRT_BIN="$tmpdir/xraywrt-noasset"
 printf '#!/bin/sh
echo "$*" >>"%s"
' "$tmpdir/init.calls" >"$tmpdir/init-xraywrt"
 chmod +x "$tmpdir/init-xraywrt"
 resolve_language() { echo en; }
 pkg_installed() { return 1; }
 install_packages() { :; }
 e='The core is not available for this router (mipsel_24kc). [E:core_arch|mipsel_24kc]'
 printf '#!/bin/sh\necho "Error: Core update: %s" >&2\necho %s\nexit 1\n' "$e" "'{\"updated\":false,\"error\":\"$e\"}'" >"$XRAYWRT_BIN"
 chmod +x "$XRAYWRT_BIN"
 : >"$tmpdir/init.calls"
 out="$(do_install 2>&1)" || fail "no asset must not fail the install: $out"
 [[ "$out" == *"$e"* ]] || fail "reason shown: $out"
 [[ "$out" != *"--channel"* ]] || fail "removed channel advertised: $out"
 [[ "$out" == *"No alternate core is supported."* ]] || fail "Core-only refusal: $out"
 [[ "$out" == *"apk add --allow-untrusted xraywrt-core_*.apk"* ]] || fail "manual install hint: $out"
 [[ "$out" != *"--file"* ]] || fail "removed file install advertised: $out"
 [[ ! -s "$tmpdir/init.calls" ]] || fail "service must stay disabled: $(cat "$tmpdir/init.calls")"
)
pass "no core asset: instruction, package kept, service disabled"

# Spec 0.6/12: the core comes as xraywrt-core through core-update (default
# source core: latest release, sha256 from the API digest); an installed
# core package is updated the same way, an unpackaged binary never counts.
(
 sed -e '/^main "\$@"$/d' -e "s|/etc/init.d/xraywrt|$tmpdir/init-xraywrt|g" "$ROOT_DIR/install.sh" >"$tmpdir/install-core.sh"
 source "$tmpdir/install-core.sh"
 XRAYWRT_BIN="$tmpdir/xraywrt-core-stub"
 printf '#!/bin/sh\necho "$*" >>"%s"\necho "{\\"updated\\":true}"\n' "$tmpdir/core.calls" >"$XRAYWRT_BIN"
 chmod +x "$XRAYWRT_BIN"
 printf '#!/bin/sh\n' >"$tmpdir/init-xraywrt"
 chmod +x "$tmpdir/init-xraywrt"
 resolve_language() { echo en; }
 install_packages() { :; }
 pkg_version() { echo 0.30.0-r1; }
 apk() { echo '='; }
 for case in missing core stray; do
  rm -f "$tmpdir/core.calls" "$tmpdir/core-core"
  CORE="$tmpdir/core-core"
  [ "$case" = missing ] || { printf '#!/bin/sh\n[ "$*" = "run -test -c stdin:" ] || exit 1\ngrep -q "api.sock,0600.*resolve"\n' >"$CORE"; chmod +x "$CORE"; }
  pkg_installed() { [ "$1" = xraywrt-core ] && [ "$case" = core ]; }
  do_install >/dev/null 2>&1 || fail "install with $case core"
  assert_eq core-update "$(cat "$tmpdir/core.calls")" "$case core: core-update installs the core package"
 done
)
pass "core package installed and updated through core-update"

(
 sed -e '/^main "\$@"$/d' -e "s|/etc/init.d/xraywrt|$tmpdir/init-xraywrt|g" "$ROOT_DIR/install.sh" >"$tmpdir/install-fresh-old.sh"
 source "$tmpdir/install-fresh-old.sh"
 CORE="$tmpdir/fresh-old-core"
 XRAYWRT_BIN="$tmpdir/fresh-old-cli"
 printf '#!/bin/sh\necho core-update >>"%s"\n' "$tmpdir/fresh-old.calls" >"$XRAYWRT_BIN"
 printf '#!/bin/sh\necho enable >>"%s"\n' "$tmpdir/fresh-old.calls" >"$tmpdir/init-xraywrt"
 touch "$CORE"
 chmod +x "$CORE" "$XRAYWRT_BIN" "$tmpdir/init-xraywrt"
 resolve_language() { echo en; }
 pkg_installed() { [ "$1" = "$CORE_PKG" ]; }
 pkg_version() { echo 0.26.5-r2; }
 apk() { echo '<'; }
 install_packages() { echo app >>"$tmpdir/fresh-old.calls"; }
 : >"$tmpdir/fresh-old.calls"
 out="$(do_install 2>&1)" && fail "fresh install with old managed core must fail"
 assert_eq $'app\ncore-update' "$(cat "$tmpdir/fresh-old.calls")" "old core leaves fresh app installed and service disabled"
 [[ "$out" == *"XrayWRT is installed, but Xray core 0.30.0-r1 or newer is required; the service was not enabled"* ]] || fail "partial install message: $out"
)
pass "fresh install rejects old managed core before enabling service"

(
 resolve_language() { echo en; }
 pkg_installed() { return 0; }
 pkg_version() { if [ "$1" = "$CORE_PKG" ]; then echo "${core_version_case:-0.30.0-r1}"; else echo "${app_version_case:-0.2.1-r1}"; fi; }
 apk() { [ "$3" = "$4" ] && echo '=' || echo '<'; }
 install_packages() { echo app >>"$tmpdir/upgrade-order"; }
 XRAYWRT_BIN="$tmpdir/upgrade-core"
 CORE="$tmpdir/upgrade-xray"
 printf '#!/bin/sh\necho "$1" >>"%s"\n' "$tmpdir/upgrade-order" >"$XRAYWRT_BIN"
 printf '#!/bin/sh\nexit 0\n' >"$CORE"
 chmod +x "$XRAYWRT_BIN" "$CORE"
 do_install >/dev/null
 assert_eq $'core-update\napp' "$(cat "$tmpdir/upgrade-order")" "update compatible managed core before replacing the app"
 : >"$tmpdir/upgrade-order"
 if (core_version_case=0.26.5-r2 do_install >/dev/null 2>&1); then fail "old managed package must abort"; fi
 assert_eq core-update "$(cat "$tmpdir/upgrade-order")" "successful update with old package keeps the old app"
 : >"$tmpdir/upgrade-order"
 if (XRAYWRT_BIN="$tmpdir/missing-cli" core_version_case=0.26.5-r2 do_install >/dev/null 2>&1); then fail "old managed package without CLI must abort"; fi
 [[ ! -s "$tmpdir/upgrade-order" ]] || fail "missing CLI with old core keeps the old app"
 : >"$tmpdir/upgrade-order"
 # The old app's core-update fails; the new app's (after "app") works.
 printf 'grep -qx app "%s"\n' "$tmpdir/upgrade-order" >>"$XRAYWRT_BIN"
 if (core_version_case=0.28.1-r1 do_install >/dev/null 2>&1); then fail "failed core update below MIN_CORE must abort"; fi
 assert_eq core-update "$(cat "$tmpdir/upgrade-order")" "failed core update below MIN_CORE keeps the old app"
 # A core that meets MIN_CORE goes on (a dev 0.2.1 build whose manifest is missing): the new app retries after.
 : >"$tmpdir/upgrade-order"
 (do_install >/dev/null 2>&1) || fail "failed core update with a compatible core must go on"
 assert_eq $'core-update\napp\ncore-update' "$(cat "$tmpdir/upgrade-order")" "failed pre-step: app, then the new app's core-update"
 # An app before the manifest updater (0.1.10) cannot reach the needed core: the new app updates it.
 printf '#!/bin/sh\necho "$1" >>"%s"\n' "$tmpdir/upgrade-order" >"$XRAYWRT_BIN"
 : >"$tmpdir/upgrade-order"
 app_version_case=0.1.10-r1 do_install >/dev/null
 assert_eq $'app\ncore-update' "$(cat "$tmpdir/upgrade-order")" "an app before 0.2.1: app first, then its core-update"
 : >"$tmpdir/upgrade-order"
 if (app_version_case=0.1.10-r1 core_version_case=0.28.1-r1 do_install >/dev/null 2>&1); then fail "core still too old after the new app must fail"; fi
 assert_eq $'app\ncore-update' "$(cat "$tmpdir/upgrade-order")" "old app with old core: the final check stays"
)
pass "upgrade updates managed core before the app"

# The channel is saved where the core updater reads it: before the core step of an
# installed app, after the app install on a fresh router.
(
 resolve_language() { echo en; }
 apk() { [ "$3" = "$4" ] && echo '=' || echo '<'; }
 pkg_version() { if [ "$1" = "$CORE_PKG" ]; then echo 0.30.0-r1; else echo 0.2.1-r1; fi; }
 # Like the real one, an app install (or a kept app) clears OLD_CHANNEL.
 install_packages() { OLD_CHANNEL=""; echo "app:$(uci -q get xraywrt.settings.update_channel)" >>"$tmpdir/channel-order"; }
 XRAYWRT_BIN="$tmpdir/channel-core"
 CORE="$tmpdir/channel-xray"
 printf '#!/bin/sh\necho "$1:$(uci -q get xraywrt.settings.update_channel)" >>"%s"\n' "$tmpdir/channel-order" >"$XRAYWRT_BIN"
 printf '#!/bin/sh\nexit 0\n' >"$CORE"
 chmod +x "$XRAYWRT_BIN" "$CORE"
 pkg_installed() { return 0; }
 fake_uci_reset
 : >"$tmpdir/channel-order"
 XRAYWRT_CHANNEL=beta do_install >/dev/null
 assert_eq $'core-update:beta\napp:beta' "$(cat "$tmpdir/channel-order")" "update: beta saved before the core step"
 : >"$tmpdir/channel-order"
 do_install >/dev/null
 assert_eq $'update-check:beta\ncore-update:beta\napp:beta' "$(cat "$tmpdir/channel-order")" "unset keeps beta after the router's own check"
 # The plain command's check ends an expired beta term (update.sh) before the channel is chosen; its failure is ignored.
 cp "$XRAYWRT_BIN" "$tmpdir/channel-core.saved"
 printf '[ "$1" != update-check ] || { uci -q delete xraywrt.settings.update_channel; echo noise; echo Error: x >&2; exit 1; }\n' >>"$XRAYWRT_BIN"
 : >"$tmpdir/channel-order"
 out="$(do_install 2>&1)"
 assert_eq $'update-check:beta\ncore-update:\napp:' "$(cat "$tmpdir/channel-order")" "a check that left beta: the update goes stable"
 [[ "$out" != *noise* && "$out" != *"Error: x"* ]] || fail "the check's output stays out of the installer's: $out"
 : >"$tmpdir/channel-order"
 do_install >/dev/null
 assert_eq $'core-update:\napp:' "$(cat "$tmpdir/channel-order")" "a stable router runs no check"
 mv "$tmpdir/channel-core.saved" "$XRAYWRT_BIN"
 uci set xraywrt.settings.update_channel=beta
 : >"$tmpdir/channel-order"
 XRAYWRT_CHANNEL=stable do_install >/dev/null
 assert_eq $'core-update:\napp:' "$(cat "$tmpdir/channel-order")" "stable deletes the option before the core step"
 # A pre-step that dies (core below MIN_CORE) puts the channel back.
 printf 'exit 1\n' >>"$XRAYWRT_BIN"
 pkg_version() { if [ "$1" = "$CORE_PKG" ]; then echo 0.28.1-r1; else echo 0.2.1-r1; fi; }
 if (XRAYWRT_CHANNEL=beta do_install >/dev/null 2>&1); then fail "failed pre-step must abort"; fi
 assert_eq "" "$(uci -q get xraywrt.settings.update_channel)" "failed pre-step keeps stable"
 uci set xraywrt.settings.update_channel=beta
 if (XRAYWRT_CHANNEL=stable do_install >/dev/null 2>&1); then fail "failed pre-step must abort"; fi
 assert_eq beta "$(uci -q get xraywrt.settings.update_channel)" "failed pre-step keeps beta"
 # A return to stable before a stable manifest exists: the pre-step fails on a compatible
 # core, then the manifest download dies; the channel stays beta.
 pkg_version() { if [ "$1" = "$CORE_PKG" ]; then echo 0.30.0-r1; else echo 0.2.1-r1; fi; }
 install_packages() { die "cannot download a verified release manifest; XrayWRT was not installed or updated"; }
 if (XRAYWRT_CHANNEL=stable do_install >/dev/null 2>&1); then fail "missing manifest must abort"; fi
 assert_eq beta "$(uci -q get xraywrt.settings.update_channel)" "failed update before the app keeps beta"
 install_packages() { OLD_CHANNEL=""; echo "app:$(uci -q get xraywrt.settings.update_channel)" >>"$tmpdir/channel-order"; }
 # Another core update holds the lock: fatal even with a compatible core, nothing installed.
 printf '#!/bin/sh\necho %s\nexit 1\n' "'{\"updated\":false,\"error\":\"Another core update is running [E:core_busy]\"}'" >"$XRAYWRT_BIN"
 : >"$tmpdir/channel-order"
 out="$( (XRAYWRT_CHANNEL=stable do_install) 2>&1 >/dev/null)" && fail "busy pre-step must abort"
 assert_eq "Error: another XrayWRT update is running; XrayWRT was not updated" "$out" "busy pre-step message"
 assert_eq "" "$(cat "$tmpdir/channel-order")" "busy pre-step installs no app"
 assert_eq beta "$(uci -q get xraywrt.settings.update_channel)" "busy pre-step keeps beta"
 fake_uci_reset
 printf '#!/bin/sh\necho "$1:$(uci -q get xraywrt.settings.update_channel)" >>"%s"\n' "$tmpdir/channel-order" >"$XRAYWRT_BIN"
 pkg_version() { if [ "$1" = "$CORE_PKG" ]; then echo 0.30.0-r1; else echo 0.2.1-r1; fi; }
 pkg_installed() { return 1; }
 rm -f "$CORE"
 : >"$tmpdir/channel-order"
 XRAYWRT_CHANNEL=beta do_install >/dev/null 2>&1 || true
 assert_eq $'app:\ncore-update:beta' "$(cat "$tmpdir/channel-order")" "fresh: beta saved after the app, before the core"
 fake_uci_reset
 if (XRAYWRT_CHANNEL=nightly do_install >/dev/null 2>&1); then fail "invalid channel must abort"; fi
 assert_eq "" "$(cat "$FAKE_UCI_DB")" "invalid channel changes nothing"
)
pass "update channel saved before the core step"


# Only OpenWrt 25.12+ (apk) is supported: opkg-only and manager-less systems are refused.
mkdir -p "$tmpdir/obin" "$tmpdir/nobin" "$tmpdir/abin"
printf '#!/bin/sh\necho "opkg $*" >>"%s"\n' "$tmpdir/opkg.log" >"$tmpdir/obin/opkg"
printf '#!/bin/sh\nexit 0\n' >"$tmpdir/abin/apk"
chmod +x "$tmpdir/obin/opkg" "$tmpdir/abin/apk"
(
 check_platform_with() { # check_platform_with <bin dir>: check_platform with only that dir on PATH
  ( export PATH="$tmpdir/$1"; check_platform ) 2>&1
 }
 FW4_BIN="$tmpdir/fw4"
 for bin in obin nobin; do
  out="$(check_platform_with "$bin")" && fail "$bin: a system without apk must be refused"
  [[ "$out" == *"needs OpenWrt 25.12 or newer (apk)"* ]] || fail "$bin refusal message: $out"
  [[ "$out" == *"24.10 (opkg) is not supported"* ]] || fail "$bin names the unsupported release: $out"
 done
 [[ ! -e "$tmpdir/opkg.log" ]] || fail "opkg must not be called"
 FW4_BIN="$tmpdir/no-such-fw4"
 out="$(check_platform_with abin)" && fail "missing fw4 must abort"
 [[ "$out" == *"firewall4"* ]] || fail "fw4 message: $out"
 FW4_BIN="$tmpdir/fw4"
 check_platform_with abin || fail "apk with fw4 must pass"
)
# The whole installer exits before touching anything on an opkg-only PATH.
for tool in awk grep cat rm mkdir; do
 ln -s "$(command -v "$tool")" "$tmpdir/obin/$tool" 2>/dev/null || true
done
out="$(PATH="$tmpdir/obin" XRAYWRT_ACTION=install /bin/sh "$ROOT_DIR/install.sh" 2>&1)" && fail "installer must refuse an opkg-only system"
[[ "$out" == *"needs OpenWrt 25.12 or newer (apk)"* ]] || fail "installer refusal message: $out"
[[ ! -e "$tmpdir/opkg.log" ]] || fail "installer must not call opkg"
pass "apk-only platform gate"
