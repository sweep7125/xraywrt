#!/usr/bin/env bash
# Verified package staging, tight flash, rollback and readiness.
# shellcheck disable=SC2030,SC2031,SC2154 # subshell stubs; tmpdir comes from core_fixture.sh
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
source "$(dirname "$0")/core_fixture.sh"


# Fake .apk: "version=<v>", "size=<installed-size>", then the core binary.
make_apk() {
	{
		echo "version=$2"
		echo "size=$(wc -c <"$3" | tr -d ' ')"
		cat "$3"
	} >"$1"
}
# apk stub: one package (xraywrt-core) whose only file is $XRAY_BIN. Like
# apk, `add` refuses to overwrite a file no package owns.
export APK_TEST_DIR="$tmpdir" APK_TEST_BIN="$XRAY_BIN"
mkdir -p "$tmpdir/apk-bin"
cat >"$tmpdir/apk-bin/apk" <<'APK'
#!/bin/sh
d="$APK_TEST_DIR"
# pkg_install_file's dependency check (tests/test_pkg.sh): a refusal leaves the plain call.
[ "$2" != --simulate ] || exit 1
echo "apk $*" >>"$d/apk.log"
[ "$2 $3" != '--wait 60' ] || { op="$1"; shift 3; set -- "$op" "$@"; }
# Another apk process holds the database: every change fails at once.
case "${APK_BUSY:-0}:$1" in 1:add | 1:del) echo 'ERROR: Unable to lock database: Resource temporarily unavailable' >&2; exit 1 ;; esac
case "$1" in
version) [ "$3" = "$4" ] && echo '=' || echo '<' ;;
extract)
	[ "$2" = --allow-untrusted ] && [ "$3" = --destination ] || exit 2
	mkdir -p "$4/opt/xraywrt/bin"
	tail -n +3 "$5" >"$4/opt/xraywrt/bin/xray"
	chmod 755 "$4/opt/xraywrt/bin/xray"
	;;
adbdump) printf 'info:\n  name: xraywrt-core\n  version: %s\n  installed-size: %s\n' "$(sed -n '1s/^version=//p' "$2")" "${APK_TEST_ISIZE:-$(sed -n '2s/^size=//p' "$2")}" ;;
add)
	[ "$2" = --allow-untrusted ] || exit 2
	v="$(sed -n '1s/^version=//p' "$3")"
	[ "${APK_ADD_FAIL:-}" != "$v" ] || { echo "ERROR: $3: No space left on device" >&2; exit 1; }
	[ "$(cat "$d/apk.installed" 2>/dev/null)" != "$v" ] || exit 0
	[ ! -e "$APK_TEST_BIN" ] || [ -f "$d/apk.installed" ] || { echo "ERROR: xraywrt-core-$v: trying to overwrite opt/xraywrt/bin/xray" >&2; exit 1; }
	tail -n +3 "$3" >"$APK_TEST_BIN" && chmod 755 "$APK_TEST_BIN"
	[ "${APK_ADD_MISMATCH:-}" != "$v" ] || sed -i "s/version)/version) echo Xray xcore-0.0.1; exit 0;; #/" "$APK_TEST_BIN"
	[ "${APK_REV_MISMATCH:-}" != "$v" ] || v="${v%-r*}-r9"
	echo "$v" >"$d/apk.installed"
	[ "${APK_POST_FAIL:-}" != "$v" ] || exit 1
	;;
del)
	# 1: nothing changed. partial: the first removal deletes the binary, then fails.
	case "${APK_DEL_FAIL:-0}" in
	1) exit 1 ;;
	partial)
		if [ -e "$APK_TEST_BIN" ]; then
			rm -f "$APK_TEST_BIN"
			exit 1
		fi
		;;
	esac
	[ "$2" = xraywrt-core ] && rm -f "$APK_TEST_BIN" "$d/apk.installed"
	;;
*) exit 2 ;;
esac
APK
chmod 755 "$tmpdir/apk-bin/apk"
# Spec 4.5: the pkgcore asset follows the package architecture DISTRIB_ARCH.
OPENWRT_RELEASE_FILE="$tmpdir/openwrt_release"
arch_is() { printf "DISTRIB_ARCH='%s'\n" "$1" >"$OPENWRT_RELEASE_FILE"; }
# Package architecture is kept exactly, never mapped to a Go release suffix.
for arch in aarch64_cortex-a53 aarch64_generic aarch64_cortex-a72 aarch64_cortex-a76 x86_64 mipsel_24kc; do
	arch_is "$arch"
	assert_eq "$arch" "$(openwrt_arch)" "exact package architecture $arch"
done
rm -f "$OPENWRT_RELEASE_FILE"
assert_eq '' "$(openwrt_arch)" 'missing architecture does not invent a fallback'
pass 'exact package architecture without alternate-core fallback'
arch_is aarch64_cortex-a53
PATH="$tmpdir/apk-bin:$PATH"
pkg_installed_names() { [ ! -f "$tmpdir/apk.installed" ] || echo xraywrt-core; }
# The apk database (pkg.sh): the stub's one package and its version.
pkg_version() { if [ "$1" = luci-app-xraywrt ]; then echo 1.0.0-r1; fi; [ "$1" != xraywrt-core ] || [ ! -f "$tmpdir/apk.installed" ] || cat "$tmpdir/apk.installed"; }

repo_url=https://github.com/sweep7125/xraywrt-core/releases/download
legacy_url=https://github.com/sweep7125/xraywrt/releases/download
new_version=0.25.1-r1 old_version=0.23.0-r1 release_tag=v0.25.1
new_asset="xraywrt-core_${new_version}_aarch64_cortex-a53.apk"
old_asset="xraywrt-core_${old_version}_aarch64_cortex-a53.apk"
make_core "$tmpdir/pkgcore-core" pkgcore
make_core "$tmpdir/pkgcore-old-core" pkgcoreold
sed -i 's/^version) /version) VERSION_LINE="xcore 0.23.0 (Xray 26.11.1 compatible) (rust linux\/aarch64)"; /' "$tmpdir/pkgcore-old-core"
# 8 KiB larger old package: RAM for the new .apk is no RAM for the old one.
{
	head -n -1 "$tmpdir/pkgcore-old-core"
	head -c 8192 /dev/zero | tr '\0' '#'
	echo
	tail -n 1 "$tmpdir/pkgcore-old-core"
} >"$tmpdir/padded" && mv "$tmpdir/padded" "$tmpdir/pkgcore-old-core"
make_apk "$tmpdir/new.apk" "$new_version" "$tmpdir/pkgcore-core"
make_apk "$tmpdir/old.apk" "$old_version" "$tmpdir/pkgcore-old-core"
new_sha="$(sha256sum "$tmpdir/new.apk" | cut -d' ' -f1)"
new_size="$(wc -c <"$tmpdir/new.apk" | tr -d ' ')"
old_sha="$(sha256sum "$tmpdir/old.apk" | cut -d' ' -f1)"
old_size="$(wc -c <"$tmpdir/old.apk" | tr -d ' ')"
old_available=1
load_modules update.sh
settings_load() { :; }
UPDATE_CHANNEL=stable
UPDATE_MANIFEST="$tmpdir/manifest"
UPDATE_STATE="$tmpdir/update.json"
UPDATE_CORE=$new_version
signed_pair() {
	jq -n --arg v "$1" --arg url "$repo_url/$release_tag/$new_asset" --arg sha "$new_sha" '
	{urls:[$url],sha256:$sha} as $a | {schema:1,published:1,channel:"stable",
	app:{version:"1.0.0-r1",revoked:[],assets:{"luci-app-xraywrt":$a}},
	core:{version:$v,revoked:[],assets:{"aarch64_cortex-a53":$a}}}' >"$tmpdir/manifest"
}
signed_pair "$new_version"
usign() { :; }
# Body routes: NEW_DOWN=1 fails github.com for the new .apk; gh-proxy.com
# serves a bad body, ghproxy.net the real one.
http_fetch() {
	echo "$1" >>"$tmpdir/fetch.log"
	case "$1" in
	*stable-v1.json*) cp "$tmpdir/manifest" "$2" ;;
	"https://assets.test/core.apk") cp "$tmpdir/old.apk" "$2" ;;
	"https://gh-proxy.com/$repo_url/"*) echo bad >"$2" ;;
	"https://ghproxy.net/$repo_url/$release_tag/$new_asset") cat "$tmpdir/new.apk" >"$2" ;;
	"$repo_url/$release_tag/$new_asset") [ "${NEW_DOWN:-0}" = 0 ] || { FETCH_ERROR=network; return 1; }; cat "$tmpdir/new.apk" >"$2" ;;
	"$legacy_url/v0.1.0/$old_asset"|"$repo_url/v0.1.0/$old_asset") [ "$old_available" = 1 ] || { FETCH_ERROR=http_404; return 1; }; cat "$tmpdir/old.apk" >"$2" ;;
	*) FETCH_ERROR=http_404; return 1 ;;
	esac
}
# Service stubs (as the low-flash tests): start succeeds when the core on
# flash carries $ready_with.
running=0 ready_with=pkgcore
# apk runs in a command substitution: a file carries a Start out of it.
service_running() { [ "$running" = 1 ] || [ -e "$tmpdir/started" ]; }
core_service_stop() {
	rm -f "$tmpdir/started"
	echo stop >>"$tmpdir/svc.log"
	running=0
}
core_service_start() {
	[ ! -f "$USER_STOP_FILE" ] || return 0
	local tag
	tag="$(tail -n 2 "$XRAY_BIN" 2>/dev/null | grep -o '^#[a-z]*$' | head -1)"
	printf 'start %s\n' "${tag#\#}" >>"$tmpdir/svc.log"
	[ "${tag#\#}" = "$ready_with" ] || return 1
	running=1
}
reset_logs() { rm -f "$tmpdir/apk.log" "$tmpdir/svc.log" "$tmpdir/fetch.log"; }
install_old_pkg() {
	printf 'MemAvailable:   200000 kB\n' >"$MEMINFO_FILE"
	rm -f "$XRAY_BIN" "$tmpdir/apk.installed" "$CORE_VERSION_CACHE"
	mkdir -p "${XRAY_BIN%/*}" "${CORE_JSON_FILE%/*}"
	apk add --allow-untrusted "$tmpdir/old.apk"
	jq -nc --arg a "$old_asset" --arg s "$old_sha" --argjson z "$old_size" --arg v "$old_version" \
		'{channel: "core", tag: "v0.1.0", asset: $a, sha256: $s, size: $z, version: $v, source: "package", installed_at: 1}' >"$CORE_JSON_FILE"
	cp "$CORE_JSON_FILE" "$tmpdir/old.json"
	running=1 ready_with=pkgcore free_kb=1000000 old_available=1
	reset_logs
}
assert_old_pkg_kept() {
	assert_eq "$old_version" "$(cat "$tmpdir/apk.installed" 2>/dev/null)" "$1: old package installed"
	assert_true "$1: old core on flash" cmp -s "$tmpdir/pkgcore-old-core" "$XRAY_BIN"
	assert_true "$1: core.json unchanged" cmp -s "$tmpdir/old.json" "$CORE_JSON_FILE"
	assert_false "$1: RAM stage removed" test -e "$CORE_TMP_DIR"
}

# Rollback origins are fixed: old records default to the legacy repository.
install_old_pkg
mkdir -p "$CORE_TMP_DIR"
core_pkg_old_fetch || fail "legacy rollback: $CORE_OLD_ERROR"
assert_file_contains "$tmpdir/fetch.log" "$legacy_url/v0.1.0/$old_asset" 'legacy rollback origin'
jq '.repo = "sweep7125/xraywrt-core"' "$CORE_JSON_FILE" >"$tmpdir/r" && mv "$tmpdir/r" "$CORE_JSON_FILE"
reset_logs
core_pkg_old_fetch || fail "current rollback: $CORE_OLD_ERROR"
assert_file_contains "$tmpdir/fetch.log" "$repo_url/v0.1.0/$old_asset" 'current rollback origin'
for invalid in '"evil/repo"' '""' 'null'; do
 jq --argjson repo "$invalid" '.repo = $repo' "$CORE_JSON_FILE" >"$tmpdir/r" && mv "$tmpdir/r" "$CORE_JSON_FILE"
 reset_logs
 if core_pkg_old_fetch; then fail "invalid rollback origin accepted: $invalid"; fi
 assert_false 'invalid origin never fetched' test -e "$tmpdir/fetch.log"
done
pass 'rollback origin allowlist and legacy default'
install_old_pkg
jq '.asset="core.apk" | .urls="https://assets.test/core.apk"' "$tmpdir/old.json" >"$CORE_JSON_FILE"
core_pkg_old_fetch || fail "manifest filename: $CORE_OLD_ERROR"
jq '.urls="http://assets.test/core.apk"' "$CORE_JSON_FILE" >"$tmpdir/r" && mv "$tmpdir/r" "$CORE_JSON_FILE"
reset_logs
assert_false 'invalid saved URL' core_pkg_old_fetch
assert_false 'invalid saved URL never fetched' test -e "$tmpdir/fetch.log"
pass 'manifest rollback accepts arbitrary apk names but only verified URL syntax'

# A manual APK upgrade can leave the rollback record pointing at an older core.
install_old_pkg
mkdir -p "$CORE_TMP_DIR"
printf '%s\n' "$new_version" >"$tmpdir/apk.installed"
if core_pkg_old_fetch; then fail 'stale rollback APK accepted'; fi
assert_false 'stale rollback APK never fetched' test -e "$tmpdir/fetch.log"
pass 'stale rollback record refused before downloading'

# Candidate rejection must precede package mutation, even with a stopped service.
export VERSION_LINE='xcore 0.25.1 (Xray 26.11.1 compatible) (rust linux/aarch64)'
for state in 0 1; do
	install_old_pkg
	running="$state"
	printf '{"preserved":true}\n' >"$XRAY_CONFIG"
	cp "$XRAY_CONFIG" "$tmpdir/source-before.json"
	settings_require() { return 0; }
	xray_config_generate() { cp "$1" "$2"; }
	if REJECT=1 core_update 2>/dev/null; then fail 'package config rejection accepted'; fi
	assert_old_pkg_kept 'candidate rejection'
	assert_eq "$state" "$running" 'rejected conversion retains running state'
	assert_true 'source config unchanged' cmp -s "$XRAY_CONFIG" "$tmpdir/source-before.json"
	assert_false 'rejected candidate never installed/removed' grep -qE '^apk (add|del)' "$tmpdir/apk.log"
done
# A rule database the saved settings need is missing: the running service keeps its core.
install_old_pkg
xray_config_generate() { cp "$1" "$2"; echo 'geodata-ref nosuch.dat' >"$2.profile"; }
if core_update 2>/dev/null; then fail 'running service: core replaced without the rule database'; fi
assert_old_pkg_kept 'running service, missing rule database'
assert_eq 1 "$running" 'missing rule database: the service still runs'
assert_false 'missing rule database: no stop' test -e "$tmpdir/svc.log"
rm -f "$XRAY_CONFIG"
pass 'package candidate config validation before replacement'
install_old_pkg
old_available=0
if core_update 2>/dev/null; then fail 'normal update without prefetched rollback accepted'; fi
assert_old_pkg_kept 'normal unavailable rollback'
assert_false 'rollback refusal never changes service' test -e "$tmpdir/svc.log"
assert_false 'rollback refusal never mutates package' grep -qE '^apk (add|del)' "$tmpdir/apk.log"
pass 'normal update requires rollback before replacement'
for run in nightly update revoked; do
	install_old_pkg
	old_available=0
	signed_pair "$new_version"
	if [[ $run == nightly ]]; then
		assert_false 'nightly needs the rollback copy' package_update nightly >/dev/null 2>&1
		assert_old_pkg_kept 'nightly unavailable rollback'
		continue
	fi
	op=update
	if [[ $run == revoked ]]; then
		op=nightly
		jq --arg v "$old_version" '.core.revoked=[$v]' "$tmpdir/manifest" >"$tmpdir/r" && mv "$tmpdir/r" "$tmpdir/manifest"
	fi
	(
		warn() { echo "$*" >>"$tmpdir/warn.log"; }
		package_update "$op" | jq -e '.updated and .warnings==["The core was updated without a backup copy of the previous one. [E:core_no_backup]"]' >/dev/null
	)
	assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" "$run installs without the rollback copy"
	assert_file_contains "$tmpdir/warn.log" 'installing without a rollback copy' "$run warns"
	rm "$tmpdir/warn.log" "$UPDATE_STATE"
done
signed_pair "$new_version"
# Installed by hand, older than the published core: no record names it. Nothing is downloaded at night.
install_old_pkg
jq '.version="0.0.1-r1"' "$tmpdir/old.json" >"$CORE_JSON_FILE"
assert_false 'nightly without a record of the installed core' package_update nightly >/dev/null 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" update_manual 'the page asks for an update by hand'
assert_file_not_contains "$tmpdir/fetch.log" "$new_asset" 'the core is not downloaded'
package_update update 2>/dev/null | jq -e '.updated' >/dev/null || fail 'update by hand without a record'
assert_eq "$new_version" "$(jq -r .version "$CORE_JSON_FILE")" 'the update by hand records the core'
rm "$UPDATE_STATE"
signed_pair "$new_version"
pass 'rollback download failure blocks only a nightly update of a non-revoked core'

install_old_pkg
if VERSION_LINE='xcore 0.23.0 (Xray 26.11.1 compatible) (rust linux/aarch64)' core_update 2>/dev/null; then fail 'mislabeled package binary accepted'; fi
assert_old_pkg_kept 'mismatched XrayWRT core version'
pass 'package marker must match release package version'

install_old_pkg
if UPDATE_CORE=0.25.1-r2 core_update 2>/dev/null; then fail 'wrong apk revision accepted'; fi
assert_false 'wrong revision rejected before extraction' grep -q '^apk extract' "$tmpdir/apk.log"
assert_old_pkg_kept 'wrong revision'
pass 'full apk revision checked before staging'

for fault in APK_ADD_MISMATCH APK_REV_MISMATCH APK_ADD_FAIL; do
	install_old_pkg
	running=0
	rm -f "$UPDATE_STATE"
	export "$fault=$new_version"
	assert_false "$fault" package_update nightly >/dev/null
	unset "$fault"
	assert_old_pkg_kept "$fault"
	if [[ $fault == APK_ADD_FAIL ]]; then
		package_update nightly | jq -e '.updated' >/dev/null
	else
		package_update nightly | jq -e '.skipped=="core 0.25.1-r1"' >/dev/null
	fi
done
pass 'core rollback suppresses deterministic faults but retries space errors'

# First install: no core, the package goes in, core.json describes it.
running=0
rm -f "$XRAY_BIN" "$CORE_JSON_FILE" "$tmpdir/apk.installed"
reset_logs
for file in "$LAST_ERROR_FILE" "$CONFIG_ERR_FILE" "$CONFIG_REJECTED_FILE"; do echo 'Segmentation fault' >"$file"; done
core_update || fail "first install: $CORE_ERROR"
assert_eq '' "$(cat "$LAST_ERROR_FILE" "$CONFIG_ERR_FILE" "$CONFIG_REJECTED_FILE" 2>/dev/null)" 'the errors of the replaced core are gone'
assert_true 'package core installed' cmp -s "$tmpdir/pkgcore-core" "$XRAY_BIN"
assert_file_contains "$tmpdir/apk.log" "apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk" 'apk add --allow-untrusted'
jq -e --arg a "$new_asset" --arg s "$new_sha" --argjson z "$new_size" --arg v "$new_version" \
	'(keys | sort) == ["asset","installed_at","repo","sha256","size","source","tag","urls","version"] and .tag == "v0.25.1" and .asset == $a and .sha256 == $s and .size == $z and .version == $v and .source == "package" and .repo == "sweep7125/xraywrt-core"' \
	"$CORE_JSON_FILE" >/dev/null || fail "package core.json: $(cat "$CORE_JSON_FILE")"
assert_false 'stopped service: no service calls' test -e "$tmpdir/svc.log"
assert_false 'RAM stage removed' test -e "$CORE_TMP_DIR"
reset_logs
core_update || fail "up to date: $CORE_ERROR"
assert_false 'up to date: no download' grep -q "$new_asset" "$tmpdir/fetch.log"
pass 'pkgcore first install and up to date'

# A package added by hand at the current version has no core.json: write it, so the next update has a rollback source.
rm -f "$CORE_JSON_FILE"
reset_logs
(
	synced() { return 1; }
	assert_false 'adoption without a rollback record' package_update update-check >/dev/null 2>"$tmpdir/adopt.err"
	assert_file_contains "$tmpdir/adopt.err" "cannot write $CORE_JSON_FILE" 'the failed record fails the adoption'
	assert_false 'failed adoption cleans staging' test -e "$CORE_TMP_DIR"
)
assert_false 'failed adoption has no record' test -f "$CORE_JSON_FILE"
reset_logs
package_update update-check >/dev/null || fail "adoption check"
assert_false 'adoption downloads no package' grep -q "$new_asset" "$tmpdir/fetch.log"
assert_false 'up to date without core.json: apk untouched' grep -qE '^apk (add|del)' "$tmpdir/apk.log"
jq -e --arg a "$new_asset" --arg s "$new_sha" --arg v "$new_version" \
	'(keys | sort) == ["asset","installed_at","repo","sha256","size","source","tag","urls","version"] and .tag == "v0.25.1" and .asset == $a and .sha256 == $s and .size == null and .version == $v and .source == "package" and .repo == "sweep7125/xraywrt-core"' \
	"$CORE_JSON_FILE" >/dev/null || fail "core.json written for the installed package: $(cat "$CORE_JSON_FILE" 2>&1)"
pass 'adoption records the installed package without downloading it'
# A core.json cut by a power loss counts as missing: the installed package is recorded again (B2).
for record in '' '{"source":"pack' 'null' '[]' '"x"' '\0\0\0\0'; do
	printf '%b' "$record" >"$CORE_JSON_FILE"
	package_update update-check >/dev/null || fail "check with core.json '$record'"
	assert_eq "$new_version" "$(jq -r .version "$CORE_JSON_FILE")" "core.json '$record' written again"
done
(
	sync() { cat "$CORE_JSON_FILE".tmp.* >"$tmpdir/synced"; [ ! -e "$CORE_JSON_FILE" ] || echo renamed >>"$tmpdir/synced"; }
	rm -f "$CORE_JSON_FILE"
	core_json_record null
	assert_eq "$(cat "$CORE_JSON_FILE")" "$(cat "$tmpdir/synced")" 'core.json synced before the rename'
)
pass 'damaged core.json counts as missing'
# The record of another version (a package installed by hand) would refuse every later nightly core update.
printf '{"source":"package","version":"0.0.1-r1"}\n' >"$CORE_JSON_FILE"
package_update update-check >/dev/null || fail 'check with the record of another version'
assert_eq "$new_version" "$(jq -r .version "$CORE_JSON_FILE")" 'the installed package is recorded again'
pass 'a stale core.json is replaced'
# Power lost between apk del and apk add: the next hourly tick puts a core in, although the last check was just now.
(
	for name in auto_update packages_due package_overdue package_install_due service_pid; do eval "$(module_function "$name")"; done
	package_update_due() { return 1; }
	subscription_due() { return 1; }
	lists_due_urls() { :; }
	install_old_pkg
	free_kb="$(($(wc -c <"$tmpdir/pkgcore-core") / 1024 + 4096 - 1))"
	package_update update-check >/dev/null
	eval "real_$(declare -f core_put)"
	core_put() { pkg_remove "$CORE_PACKAGE"; kill -9 "$BASHPID"; }
	assert_false 'power loss' package_update update >/dev/null 2>&1
	eval "$(declare -f real_core_put | sed '1s/real_//')"
	assert_false 'no core package after the power loss' test -e "$tmpdir/apk.installed"
	assert_false 'no core after the power loss' test -e "$XRAY_BIN"
	# The deleted core freed its flash.
	running=0 free_kb=1000000
	auto_update || fail 'repair after a power loss'
	assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" 'the tick installs the core'
	assert_eq '' "$(packages_due)" 'nothing is due after the repair'
)
pass 'hourly tick repairs a core lost between apk del and apk add'
# The adopted record has no size: the rollback copy is verified by SHA-256 and capped by free RAM.
install_old_pkg
jq '.size=null' "$tmpdir/old.json" >"$CORE_JSON_FILE"
mkdir -p "$CORE_TMP_DIR"
core_pkg_old_fetch || fail "rollback without size: $CORE_OLD_ERROR"
assert_true 'rollback copy without size' cmp -s "$tmpdir/old.apk" "$CORE_TMP_DIR/old.apk"
(
	core_fetch_verified() { echo "$3:$5" >"$tmpdir/limit"; }
	core_pkg_old_fetch
	assert_eq "$CORE_ASSET_MAX_BYTES:" "$(cat "$tmpdir/limit")" 'rollback copy capped at the asset maximum'
	printf 'MemAvailable:   16388 kB\n' >"$MEMINFO_FILE"
	core_pkg_old_fetch
	assert_eq 4096: "$(cat "$tmpdir/limit")" 'rollback copy capped by free RAM'
	printf 'MemAvailable:   16384 kB\n' >"$MEMINFO_FILE"
	assert_false 'no RAM for the rollback copy' core_pkg_old_fetch
)
printf 'MemAvailable:   200000 kB\n' >"$MEMINFO_FILE"
rm -rf "$CORE_TMP_DIR"
apk add --allow-untrusted "$tmpdir/new.apk"
# An existing record is left alone.
printf '{"source":"package","tag":"keep"}\n' >"$CORE_JSON_FILE"
core_update || fail "up to date with core.json: $CORE_ERROR"
assert_eq '{"source":"package","tag":"keep"}' "$(cat "$CORE_JSON_FILE")" 'an existing core.json is not rewritten'
release_tag=v0.3.0
reset_logs
core_update || fail "same version after tag move: $CORE_ERROR"
assert_eq '{"source":"package","tag":"keep"}' "$(cat "$CORE_JSON_FILE")" 'tag move does not rewrite legacy record'
assert_false 'tag move does not reinstall' grep -qE '^apk (add|del)' "$tmpdir/apk.log"
assert_false 'tag move does not download package' grep -q "$new_asset" "$tmpdir/fetch.log"
release_tag=v0.25.1
pass 'same-version package without core.json gets its record'

# Real apk add at the same version is a no-op, even with a missing binary.
rm -f "$XRAY_BIN" "$CORE_JSON_FILE"
running=1
reset_logs
core_update || fail "same-version repair: $CORE_ERROR"
assert_true 'same-version repair restores binary' cmp -s "$tmpdir/pkgcore-core" "$XRAY_BIN"
assert_eq "1:$new_version" "$running:$(cat "$tmpdir/apk.installed")" 'repair reports success only with installed core'
assert_eq "apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'repair forces remove then add'
pass 'same-version package repair restores missing binary'

# A failed repair add is tried once more.
rm -f "$XRAY_BIN"
reset_logs
if APK_ADD_FAIL="$new_version" core_update 2>/dev/null; then fail 'failed repair accepted'; fi
assert_eq 2 "$(grep -c '^apk add.*/new.apk' "$tmpdir/apk.log")" 'the new package is added twice'
[[ "$CORE_ERROR" == *'[E:core_restore_failed|'* ]] || fail "failed repair: $CORE_ERROR"
pass 'failed same-version repair tries the new package again'

# The database is busy for the first apk add only: the staged copy is the offered version.
for was in 0 1; do
	apk add --allow-untrusted "$tmpdir/new.apk"
	: >"$XRAY_BIN"
	running=$was
	rm -f "$UPDATE_STATE" "$CORE_VERSION_CACHE" "$tmpdir/busy-once" "$tmpdir/svc.log"
	reset_logs
	(
		eval "real_$(declare -f pkg_install_file)"
		pkg_install_file() {
			[ -e "$tmpdir/busy-once" ] || { touch "$tmpdir/busy-once"; echo 'ERROR: Unable to lock database: Interrupted system call' >&2; return 1; }
			real_pkg_install_file "$@"
		}
		package_update core-update >"$tmpdir/repair.json" 2>"$tmpdir/repair.err" || fail "repair at the second try ($was): $(cat "$tmpdir/repair.err")"
	)
	jq -e '.updated and .warnings==[]' "$tmpdir/repair.json" >/dev/null || fail "repair warning: $(cat "$tmpdir/repair.json")"
	assert_true "repaired at the second try ($was)" cmp -s "$tmpdir/pkgcore-core" "$XRAY_BIN"
	assert_true "record of the repaired core ($was)" test -s "$CORE_JSON_FILE"
	[ "$was" = 0 ] || assert_eq 1 "$(grep -c start "$tmpdir/svc.log")" 'one start after the repair'
done
running=0
rm -f "$UPDATE_STATE"
pass 'a repair that succeeds at the second try is a success'

# A damaged but executable core with the current package version is not installed.
for damage in empty cut; do
	apk add --allow-untrusted "$tmpdir/new.apk"
	if [[ $damage == empty ]]; then : >"$XRAY_BIN"; else printf '#!/bin/sh\nkill -SEGV $$\n' >"$XRAY_BIN"; fi
	running=0
	rm -f "$UPDATE_STATE" "$CORE_VERSION_CACHE"
	reset_logs
	package_update core-update | jq -e '.updated and .changes=="core"' >/dev/null || fail "damaged core, $damage: not repaired"
	assert_true "damaged core, $damage: repaired" cmp -s "$tmpdir/pkgcore-core" "$XRAY_BIN"
	# A check reports; it never installs.
	: >"$XRAY_BIN"
	rm -f "$CORE_JSON_FILE"
	reset_logs
	package_update update-check >/dev/null || fail "damaged core, $damage: check"
	assert_false "damaged core, $damage: check leaves apk alone" grep -qE '^apk (add|del)' "$tmpdir/apk.log"
done
rm -f "$UPDATE_STATE"
pass 'damaged core is repaired by core-update'

install_old_pkg
running=0
if APK_ADD_MISMATCH="$new_version" core_update 2>/dev/null; then fail 'post-install version mismatch accepted'; fi
assert_old_pkg_kept 'post-install version mismatch'
assert_eq 0 "$running" 'post-install mismatch preserves stopped state'
pass 'post-install version mismatch rolls back'


# Normal path: apk add over the old package, restart, readiness.
install_old_pkg
core_update || fail "normal update: $CORE_ERROR"
assert_eq $'stop\nstart pkgcore' "$(cat "$tmpdir/svc.log")" 'restart waits for the new core'
assert_eq "apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'normal path: apk add over the old package'
assert_file_contains "$tmpdir/apk.log" "apk adbdump $CORE_TMP_DIR/new.apk" 'installed-size from the package metadata'
assert_true 'normal path: old .apk prefetched' grep -q "$old_asset" "$tmpdir/fetch.log"
assert_eq "$new_version" "$(jq -r .version "$CORE_JSON_FILE")" 'core.json updated'
pass 'pkgcore normal path'

# Init distinguishes updater control from a user Stop; an updater start cannot clear Stop.
(
 source_init_xraywrt_lib
 setup_runtime_paths "$tmpdir/init"
 SKIP_START_FILE="$tmpdir/init/skip-start"
 rm -f "$USER_STOP_FILE" "$SKIP_START_FILE"
 XRAYWRT_UPDATE_CONTROL=1 stop_service
 assert_false 'internal stop does not set user intent' test -e "$USER_STOP_FILE"
 stop_service
 assert_true 'user Stop sets intent' test -f "$USER_STOP_FILE"
 XRAYWRT_UPDATE_CONTROL=1 start_service
 assert_true 'internal start preserves user Stop' test -f "$USER_STOP_FILE"
 rm -f "$USER_STOP_FILE"
)
pass 'init distinguishes updater control from user Stop'

# Stop pressed while the package is installed: the update must not start the service again.
install_old_pkg
(
	eval "real_$(declare -f pkg_install_file)"
	pkg_install_file() { real_pkg_install_file "$@" && : >"$USER_STOP_FILE"; }
	core_update || fail "update with Stop during the install: $CORE_ERROR"
	assert_false 'Stop during the install: the service is not started' grep -q '^start' "$tmpdir/svc.log"
)
rm -f "$USER_STOP_FILE"
pass 'pkgcore update keeps the service stopped after Stop'

# Normal path, the new core does not start: apk del, old .apk by core.json, start.
install_old_pkg
ready_with=pkgcoreold
if core_update 2>/dev/null; then fail 'core that does not start accepted'; fi
assert_eq 'new core failed to start [E:core_start/; the current core is kept [E:core_kept|new core failed to start [E:core_start/]' "$CORE_ERROR" 'normal rollback text'
assert_eq $'stop\nstart pkgcore\nstop\nstart pkgcoreold' "$(cat "$tmpdir/svc.log")" 'old core started again'
assert_file_contains "$tmpdir/fetch.log" "$legacy_url/v0.1.0/$old_asset" 'old .apk downloaded for the rollback'
assert_old_pkg_kept 'normal rollback'
install_old_pkg
ready_with=pkgcoreold
export APK_ADD_FAIL="$new_version"
if core_update 2>/dev/null; then fail 'failed apk add accepted'; fi
unset APK_ADD_FAIL
out="cannot install $new_asset: ERROR: $CORE_TMP_DIR/new.apk: No space left on device"
assert_eq "$out; the current core is kept [E:core_kept|$out]" "$CORE_ERROR" 'apk add error text'
assert_eq 1 "$running" 'failed apk add keeps running state'
assert_false 'failed apk add: untouched core never stops' test -e "$tmpdir/svc.log"
assert_false 'failed apk add: untouched core never removed' grep -q '^apk del' "$tmpdir/apk.log"
assert_old_pkg_kept 'failed apk add'
# The database names the old package, but its core no longer runs: put it back.
install_old_pkg
ready_with=pkgcoreold
(
	eval "real_$(declare -f pkg_install_file)"
	pkg_install_file() {
		if [[ "$1" == */new.apk ]]; then echo cut >"$XRAY_BIN"; return 1; fi
		real_pkg_install_file "$@"
	}
	if core_update 2>/dev/null; then fail 'half-replaced core accepted'; fi
	assert_eq 1 "$running" 'half-replaced core: service runs again'
	[[ "$CORE_ERROR" == *'[E:core_kept|'* ]] || fail "half-replaced core: $CORE_ERROR"
)
assert_old_pkg_kept 'half-replaced core'
pass 'pkgcore normal path rollback'

# Tight flash: installed-size + 4 MiB only fits once the old package is gone.
bin_size="$(wc -c <"$tmpdir/pkgcore-core" | tr -d ' ')"
old_bin="$(wc -c <"$tmpdir/pkgcore-old-core" | tr -d ' ')"
tight_kb=$(((bin_size + 4194304 - old_bin + 1023) / 1024))
[ $((tight_kb * 1024)) -lt $((bin_size + 4194304)) ] || fail 'fixture: tight flash must be below the normal path'
install_old_pkg
free_kb="$tight_kb"
(
 eval "real_$(declare -f pkg_install_file)"
 pkg_install_file() { real_pkg_install_file "$@" && : >"$USER_STOP_FILE"; }
 core_update || fail "tight update with Stop: $CORE_ERROR"
 assert_false 'tight Stop during install: no start' grep -q '^start' "$tmpdir/svc.log"
)
rm -f "$USER_STOP_FILE"
pass 'tight update honors Stop during install'

install_old_pkg
free_kb="$tight_kb"
(
 eval "real_$(declare -f pkg_install_file)"
 pkg_install_file() {
  if [[ "$1" == */new.apk ]]; then : >"$USER_STOP_FILE"; return 1; fi
  real_pkg_install_file "$@"
 }
 if core_update 2>/dev/null; then fail 'tight failed install accepted'; fi
 assert_false 'tight rollback after Stop: no start' grep -q '^start' "$tmpdir/svc.log"
 assert_eq "$old_version" "$(cat "$tmpdir/apk.installed")" 'tight rollback restores old package after Stop'
)
rm -f "$USER_STOP_FILE"
pass 'tight rollback honors Stop during failed install'

install_old_pkg
free_kb="$tight_kb"
core_update || fail "tight update: $CORE_ERROR"
assert_eq "apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'del old, then add new'
assert_eq $'stop\nstart pkgcore' "$(cat "$tmpdir/svc.log")" 'tight path stops and starts once'
assert_file_contains "$tmpdir/fetch.log" "$legacy_url/v0.1.0/$old_asset" 'old .apk fetched before removing the package'
assert_true 'tight path installed the new core' cmp -s "$tmpdir/pkgcore-core" "$XRAY_BIN"
assert_false 'RAM stage removed' test -e "$CORE_TMP_DIR"
install_old_pkg
free_kb="$tight_kb" ready_with=pkgcoreold
if core_update 2>/dev/null; then fail 'tight: core that does not start accepted'; fi
assert_eq 'new core failed to start [E:core_start/; the current core is kept [E:core_kept|new core failed to start [E:core_start/]' "$CORE_ERROR" 'tight rollback text'
assert_eq "apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk
apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/old.apk" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'tight rollback: del new, add old'
assert_old_pkg_kept 'tight rollback'
install_old_pkg
free_kb="$tight_kb" ready_with=nothing
if core_update 2>/dev/null; then fail 'tight: neither core starts accepted'; fi
assert_eq 'new core failed to start [E:core_start/; the current core is kept [E:core_kept|new core failed to start [E:core_start/]' "$CORE_ERROR" 'neither starts'
pass 'pkgcore tight flash path'

install_old_pkg
free_kb="$tight_kb" ready_with=pkgcoreold
if APK_DEL_FAIL=1 core_update 2>/dev/null; then fail 'failed old-package removal accepted'; fi
assert_old_pkg_kept 'failed package removal'
[[ "$CORE_ERROR" == *'[E:core_kept|'* ]] || fail "failed package removal: $CORE_ERROR"
assert_eq 1 "$running" 'failed package removal keeps running state'
assert_false 'failed package removal: service never stops' test -e "$tmpdir/svc.log"
# Start pressed while apk waited for its database: that service must not keep the old binary.
install_old_pkg
free_kb="$tight_kb" running=0
(
	eval "real_$(declare -f pkg_remove)"
	pkg_remove() { : >"$tmpdir/started"; real_pkg_remove "$@"; }
	core_update || fail "start during the removal: $CORE_ERROR"
	assert_eq $'stop\nstart pkgcore' "$(cat "$tmpdir/svc.log")" 'start during the removal: restarted on the new core'
)
pass 'the service runs on until the old package is removed'

# A removal that fails after deleting the binary: the copy of the old package goes back.
install_old_pkg
free_kb="$tight_kb" ready_with=pkgcoreold
if APK_DEL_FAIL=partial core_update 2>/dev/null; then fail 'partly failed removal accepted'; fi
assert_old_pkg_kept 'partly failed removal'
assert_eq 1 "$running" 'partly failed removal: service runs'
pass 'a partly failed removal never costs the core'

# apk reports an error although the new core is in and runs: that is a success.
for flash in normal tight; do
	install_old_pkg
	[[ $flash == normal ]] || free_kb="$tight_kb"
	UPDATE_FAILED=""
	APK_POST_FAIL="$new_version" core_update --no-rollback 2>/dev/null || fail "apk error after the install, $flash: $CORE_ERROR"
	assert_eq $'stop\nstart pkgcore' "$(cat "$tmpdir/svc.log" 2>/dev/null)" "apk error after the install, $flash: restarted on the new core"
	assert_eq "$new_version" "$(jq -r .version "$CORE_JSON_FILE")" "apk error after the install, $flash: recorded"
	assert_eq '' "$UPDATE_FAILED" "apk error after the install, $flash: not a failed version"
done
install_old_pkg
(
	pkg_install_file() { rm -f "$XRAY_BIN"; return 1; }
	if core_update --no-rollback 2>/dev/null; then fail 'install deletes the core: accepted'; fi
	[[ "$CORE_ERROR" == *'[E:core_restore_failed|'* ]] || fail "install deletes the core: $CORE_ERROR"
)
install_old_pkg
if APK_ADD_MISMATCH="$new_version" core_update --no-rollback 2>/dev/null; then fail 'new core does not run: accepted'; fi
[[ "$CORE_ERROR" == *'[E:core_restore_failed|'* ]] || fail "new core does not run: $CORE_ERROR"
pass 'a failed install without a rollback copy'

# The candidate check is killed for lack of memory: nothing changes, and the release is not marked as bad.
install_old_pkg
UPDATE_FAILED=""
if OOM=1 core_update 2>/dev/null; then fail 'killed candidate check accepted'; fi
assert_eq 'Not enough memory to check the configuration [E:config_test_oom]' "$CORE_ERROR" 'killed candidate check: text'
assert_old_pkg_kept 'killed candidate check'
assert_eq "1:" "$running:${UPDATE_FAILED:-}" 'killed candidate check: service runs on'
assert_false 'killed candidate check: service never stops' test -e "$tmpdir/svc.log"
pass 'a candidate check killed for lack of memory keeps the old core'

# A core no package owns: apk refuses to overwrite it, the stopped service gets its start attempt.
install_old_pkg
rm -f "$tmpdir/apk.installed"
free_kb="$tight_kb" ready_with=pkgcoreold
if core_update 2>/dev/null; then fail 'unowned core: accepted'; fi
assert_eq 'start pkgcoreold' "$(tail -n 1 "$tmpdir/svc.log")" 'unowned core: started again'
pass 'a failed install over an unowned core ends with a start attempt'

# new.apk replaces the binary and fails; $1 runs at that moment, the rest is the real apk.
half_install() {
	eval "real_$(declare -f pkg_install_file)"
	eval "at_install() { $1; }"
	pkg_install_file() {
		if [[ "$1" == */new.apk ]]; then echo cut >"$XRAY_BIN"; at_install; return 1; fi
		real_pkg_install_file "$@"
	}
	if core_update 2>/dev/null; then fail "half install ($1): accepted"; fi
}
# Start pressed while apk waits, before the install fails or during the restore's removal.
install_old_pkg
running=0 ready_with=pkgcoreold
(
	half_install ': >"$tmpdir/started"'
	assert_eq $'stop\nstart pkgcoreold' "$(cat "$tmpdir/svc.log")" 'Start during a failing install: restarted'
	install_old_pkg
	running=0
	pkg_install_file() { : >"$tmpdir/started"; real_pkg_install_file "$@"; }
	core_update || fail "Start during the install: $CORE_ERROR"
	assert_eq $'stop\nstart pkgcore' "$(cat "$tmpdir/svc.log")" 'Start during the install: restarted on the new core'
)
install_old_pkg
running=0 ready_with=pkgcoreold
(
	eval "real_$(declare -f pkg_remove)"
	pkg_remove() { : >"$tmpdir/started"; real_pkg_remove "$@"; }
	half_install :
	assert_eq $'stop\nstart pkgcoreold' "$(cat "$tmpdir/svc.log")" 'Start during the restore: restarted'
)
pass 'Start pressed during an update is honored'

# A busy apk database: the old core serves on.
for flash in normal tight; do
	for state in 1 0; do
		install_old_pkg
		ready_with=pkgcoreold running="$state"
		[[ $flash == normal ]] || free_kb="$tight_kb"
		if APK_BUSY=1 core_update 2>/dev/null; then fail "busy apk, $flash flash: accepted"; fi
		assert_old_pkg_kept "busy apk, $flash flash"
		assert_eq 'another installation is running, nothing was installed [E:pkg_busy]' "$CORE_ERROR" "busy apk, $flash flash: plain reason"
		assert_eq "$state" "$running" "busy apk, $flash flash: service state kept"
		assert_false "busy apk, $flash flash, running=$state: service untouched" test -e "$tmpdir/svc.log"
	done
done
pass 'busy apk database keeps the old core and the service state'

# The restore fails too (the database gets busy after the first change): the update still ends with
# a start attempt on whatever is installed, but never against the user.
for case in tight tight-stopped tight-userstop tight-norollback unready unready-userstop; do
	install_old_pkg
	(
		ready_with=nothing args=() starts=1
		[[ $case != tight* ]] || free_kb="$tight_kb"
		case "$case" in
		tight-stopped) running=0 starts=0 ;;
		*-userstop) starts=0 ;;
		tight-norollback) args=(--no-rollback) ;;
		esac
		eval "real_$(declare -f pkg_install_file)"
		pkg_install_file() {
			[[ $case != *-userstop || "$1" != */old.apk ]] || : >"$USER_STOP_FILE"
			[[ $case == unready* && "$1" == */new.apk ]] || export APK_BUSY=1
			real_pkg_install_file "$@"
		}
		if core_update "${args[@]}" 2>/dev/null; then fail "failed restore, $case: accepted"; fi
		[[ "$CORE_ERROR" == *'[E:core_restore_failed|'* ]] || fail "failed restore, $case: $CORE_ERROR"
		last="$(tail -n 1 "$tmpdir/svc.log" 2>/dev/null || :)"
		if [[ $starts == 1 ]]; then
			assert_eq 'start ' "$last" "failed restore, $case: ends with a start attempt"
		else
			[[ "$last" != start* ]] || fail "failed restore, $case: started"
		fi
	)
	rm -f "$USER_STOP_FILE"
done
pass 'a failed restore ends with a start attempt unless the user stopped'

# Ctrl+C or a lost SSH session between the removal and the install must not leave the router without a core.
for signal in INT HUP TERM; do
	install_old_pkg
	free_kb="$tight_kb"
	(
		# Earlier updates in this shell left the signals ignored.
		trap - HUP INT TERM
		eval "real_$(declare -f pkg_remove)"
		pkg_remove() { real_pkg_remove "$@"; kill -"$signal" "$BASHPID"; }
		core_update || fail "SIG$signal during the replacement: $CORE_ERROR"
		assert_eq 1 "$running" "SIG$signal during the replacement: service runs"
	) || fail "SIG$signal ended the update"
	assert_eq "$new_version" "$(cat "$tmpdir/apk.installed" 2>/dev/null)" "SIG$signal during the replacement: core installed"
done
pass 'signals do not interrupt the core replacement'

# Tight flash without the old .apk (or RAM for it): refuse unless --no-rollback.
install_old_pkg
free_kb="$tight_kb" old_available=0
if core_update 2>/dev/null; then fail 'tight without old .apk accepted'; fi
assert_eq "cannot download the installed package $old_asset for a rollback (http_404); --no-rollback installs without it" "$CORE_ERROR" 'old .apk unavailable'
assert_false 'refused: service untouched' test -e "$tmpdir/svc.log"
assert_old_pkg_kept 'old .apk unavailable'
install_old_pkg
free_kb="$tight_kb"
(
	printf 'MemAvailable:   %s kB\n' $(((new_size + 16777216) / 1024 + 2)) >"$MEMINFO_FILE"
	if core_update 2>/dev/null; then fail 'tight without RAM for the old .apk accepted'; fi
	[[ "$CORE_ERROR" == 'not enough RAM or flash for the rollback copy '*'; --no-rollback installs without it' ]] || fail "old .apk RAM: $CORE_ERROR"
	assert_old_pkg_kept 'old .apk RAM'
)
install_old_pkg
rm -f "$CORE_JSON_FILE" "$tmpdir/old.json"
free_kb="$tight_kb"
if core_update 2>/dev/null; then fail 'tight without core.json accepted'; fi
assert_eq "core.json does not name the installed package for a rollback; --no-rollback installs without it" "$CORE_ERROR" 'no core.json'
install_old_pkg
free_kb="$tight_kb" ready_with=pkgcoreold old_available=0
if core_update --no-rollback 2>/dev/null; then fail 'no-rollback start failure must fail'; fi
assert_eq 'new core failed to start [E:core_start/; no previous core to return to, run core-update again [E:core_restore_failed|new core failed to start [E:core_start/]' "$CORE_ERROR" 'no-rollback text'
assert_eq "$new_version" "$(jq -r .version "$CORE_JSON_FILE")" 'no-rollback: new package stays and is recorded'
assert_false 'no-rollback: old .apk never fetched' grep -q "$old_asset" "$tmpdir/fetch.log"
install_old_pkg
free_kb=$((tight_kb - 64))
if core_update 2>/dev/null; then fail 'no flash accepted'; fi
assert_eq "not enough flash: need $(((bin_size + 4194304 + 1048575) / 1048576)) MiB, free $((free_kb / 1024)) MiB [E:core_flash|$(((bin_size + 4194304 + 1048575) / 1048576))|$((free_kb / 1024))]" "$CORE_ERROR" 'flash error uses installed-size'
assert_old_pkg_kept 'no flash'
install_old_pkg
(
	export APK_TEST_ISIZE=$((64 * 1048576))
	free_kb=60000
	if core_update 2>/dev/null; then fail 'installed-size above the flash accepted'; fi
	[[ "$CORE_ERROR" == 'not enough flash: need 68 MiB, '* ]] || fail "installed-size: $CORE_ERROR"
)
pass 'pkgcore tight flash refusals and --no-rollback'

# Short RAM: the unpacked candidate is checked on flash next to the core and removed
# before the install step looks at free flash. The 1 MiB installed-size does not fit
# into RAM 512 KiB above the reserve; the small .apk and the rollback copy do.
eval "real_$(declare -f core_candidate_test)"
eval "real_$(declare -f core_asset_fetch)"
flash_candidate="$CORE_FLASH_STAGE_DIR/candidate/opt/xraywrt/bin/xray"
low_ram() { printf 'MemAvailable:   %s kB\n' $((16384 + 512)) >"$MEMINFO_FILE"; }
check_space_error='not enough RAM or flash to check the core: need 17 MiB of RAM or 5 MiB of flash [E:core_check_space|17|5]'
check_ram_error='not enough RAM to check the core: need 16 MiB [E:core_check_ram|16]'
assert_no_candidate() {
	assert_false "$1: nothing unpacked" grep -q '^apk extract' "$tmpdir/apk.log"
	assert_false "$1: no flash candidate" test -e "$CORE_FLASH_STAGE_DIR"
}
install_old_pkg
(
	core_candidate_test() {
		echo "$1" >"$tmpdir/candidate"
		[ ! -e "$CORE_FLASH_STAGE_DIR" ] || fail 'enough RAM: flash candidate created'
		real_core_candidate_test "$@"
	}
	core_update || fail "enough RAM: $CORE_ERROR"
)
assert_eq "$CORE_TMP_DIR/candidate/opt/xraywrt/bin/xray" "$(cat "$tmpdir/candidate")" 'enough RAM: candidate checked in RAM'
assert_false 'enough RAM: nothing under the core directory' test -e "$CORE_FLASH_STAGE_DIR"
install_old_pkg
low_ram
rm -f "$tmpdir/candidate"
(
	export APK_TEST_ISIZE=1048576
	core_candidate_test() { echo "$1" >"$tmpdir/candidate"; real_core_candidate_test "$@"; }
	core_free_kb() {
		[ "$1" != "${XRAY_BIN%/*}" ] || [ ! -e "$CORE_FLASH_STAGE_DIR/candidate" ] || fail 'flash candidate left for the install step'
		echo "$free_kb"
	}
	core_update || fail "short RAM: $CORE_ERROR"
)
assert_file_contains "$tmpdir/apk.log" "apk extract --allow-untrusted --destination $CORE_FLASH_STAGE_DIR/candidate $CORE_TMP_DIR/new.apk" 'short RAM: unpacked on flash'
assert_eq "$flash_candidate" "$(cat "$tmpdir/candidate")" 'short RAM: candidate checked on flash'
assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" 'short RAM: new package installed'
assert_true 'short RAM: new core on flash' cmp -s "$tmpdir/pkgcore-core" "$XRAY_BIN"
assert_false 'short RAM: flash candidate removed' test -e "$CORE_FLASH_STAGE_DIR"
assert_false 'short RAM: RAM stage removed' test -e "$CORE_TMP_DIR"
# Tight flash holds the new core only without the old one: no room for a candidate.
for flash in short tight; do
	install_old_pkg
	low_ram
	(
		export APK_TEST_ISIZE=1048576
		free_kb=4096
		[[ $flash == short ]] || free_kb=$(((1048576 + 4194304 - old_bin + 1023) / 1024))
		if core_update 2>/dev/null; then fail "$flash flash and short RAM accepted"; fi
		assert_eq "$check_space_error" "$CORE_ERROR" "$flash flash and short RAM: coded error"
	)
	assert_old_pkg_kept "$flash flash and short RAM"
	assert_no_candidate "$flash flash and short RAM"
done
# RAM at the reserve after the download: the core's test run has no memory even on flash.
install_old_pkg
(
	core_asset_fetch() { real_core_asset_fetch "$@" && printf 'MemAvailable:   16384 kB\n' >"$MEMINFO_FILE"; }
	if core_update 2>/dev/null; then fail 'RAM at the reserve accepted'; fi
	assert_eq "$check_ram_error" "$CORE_ERROR" 'RAM at the reserve: coded error'
)
assert_old_pkg_kept 'RAM at the reserve'
assert_no_candidate 'RAM at the reserve'
for fault in version config; do
	install_old_pkg
	low_ram
	(
		export APK_TEST_ISIZE=1048576
		if [[ $fault == version ]]; then
			export VERSION_LINE='xcore 0.23.0 (Xray 26.11.1 compatible) (rust linux/aarch64)'
			error='core candidate version does not match the release package version'
		else
			export REJECT=1
			error='new core rejects the current config: Failed to start: main: failed to load config files: [x/ > bad [E:core_config|Failed to start: main: failed to load config files: [x/ > bad]'
		fi
		if core_update 2>/dev/null; then fail "flash candidate $fault accepted"; fi
		assert_eq "$error" "$CORE_ERROR" "flash candidate $fault: error"
	)
	assert_file_contains "$tmpdir/apk.log" "apk extract --allow-untrusted --destination $CORE_FLASH_STAGE_DIR/candidate " "flash candidate $fault: unpacked on flash"
	assert_false "flash candidate $fault: removed" test -e "$CORE_FLASH_STAGE_DIR"
	assert_old_pkg_kept "flash candidate $fault"
done
# A power loss during the flash check leaves the candidate: the next run removes it.
install_old_pkg
mkdir -p "${flash_candidate%/*}"
echo stale >"$flash_candidate"
core_update || fail "update after an interrupted flash check: $CORE_ERROR"
assert_false 'leftover flash candidate removed' test -e "$CORE_FLASH_STAGE_DIR"
pass 'core candidate checked on flash when RAM is short'

# Short RAM for the rollback copy: RAM holds the new package and its candidate but not
# the 8 KiB larger old package, so the copy goes to flash when the install still fits.
copy_low_ram() { printf 'MemAvailable:   %s kB\n' $(((new_size + 16777216) / 1024 + 2)) >"$MEMINFO_FILE"; }
flash_copy="$CORE_FLASH_STAGE_DIR/old.apk"
install_old_pkg
copy_low_ram
(
	eval "real_$(declare -f pkg_install_file)"
	pkg_install_file() {
		[ -f "$flash_copy" ] && [ ! -e "$CORE_TMP_DIR/old.apk" ] || fail 'short RAM: rollback copy not on flash during the install'
		real_pkg_install_file "$@"
	}
	core_update || fail "rollback copy on flash: $CORE_ERROR"
)
assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" 'rollback copy on flash: new package installed'
assert_eq "apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'rollback copy on flash: normal path stays normal'
assert_false 'rollback copy on flash: flash emptied' test -e "$CORE_FLASH_STAGE_DIR"
assert_false 'rollback copy on flash: RAM stage removed' test -e "$CORE_TMP_DIR"
# Tight flash counts the removed old core: an old binary 64 KiB larger leaves room for the copy.
for ready in pkgcoreold nothing; do
	install_old_pkg
	copy_low_ram
	head -c 65536 /dev/zero >>"$XRAY_BIN"
	free_kb=$(((bin_size + 4194304 - old_bin - 65536 + old_size + 1023) / 1024 + 1))
	[ $((free_kb * 1024)) -lt $((bin_size + 4194304)) ] || fail 'fixture: flash copy test must be tight'
	ready_with="$ready"
	if core_update 2>/dev/null; then fail "tight flash copy, $ready starts: accepted"; fi
	assert_eq "apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk
apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $flash_copy" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" "tight flash copy, $ready starts: restored from flash"
	assert_old_pkg_kept "tight flash copy, $ready starts"
	assert_false "tight flash copy, $ready starts: flash emptied" test -e "$CORE_FLASH_STAGE_DIR"
done
assert_eq 'new core failed to start [E:core_start/; the current core is kept [E:core_kept|new core failed to start [E:core_start/]' "$CORE_ERROR" 'failed restore from flash'
# A copy that leaves a normal install too little flash makes it tight.
for ready in pkgcore pkgcoreold; do
	install_old_pkg
	copy_low_ram
	free_kb=$(((bin_size + 4194304 + 1023) / 1024))
	[ $((free_kb * 1024 - old_size)) -lt $((bin_size + 4194304)) ] || fail 'fixture: the copy must make the install tight'
	ready_with="$ready"
	if [[ $ready == pkgcore ]]; then
		core_update || fail "copy makes the install tight: $CORE_ERROR"
		assert_eq "apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'copy makes the install tight: del old, then add new'
		assert_eq $'stop\nstart pkgcore' "$(cat "$tmpdir/svc.log")" 'copy makes the install tight: stopped while replaced'
		assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" 'copy makes the install tight: new package installed'
	else
		if core_update 2>/dev/null; then fail 'copy makes the install tight, new core fails: accepted'; fi
		assert_eq "apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $CORE_TMP_DIR/new.apk
apk del --wait 60 xraywrt-core
apk add --wait 60 --allow-untrusted $flash_copy" "$(grep -E '^apk (add|del)' "$tmpdir/apk.log")" 'copy makes the install tight, new core fails: restored from flash'
		assert_old_pkg_kept 'copy makes the install tight, new core fails'
	fi
	assert_false "copy makes the install tight, $ready starts: flash emptied" test -e "$CORE_FLASH_STAGE_DIR"
done
# No copy on flash that would make a tight install not fit.
for optional in false true; do
	install_old_pkg
	copy_low_ram
	free_kb="$tight_kb"
	(
		rollback_optional="$optional" core_warning=""
		if [[ $optional == false ]]; then
			if core_update 2>/dev/null; then fail "tight flash, no room for the copy: accepted"; fi
			assert_eq "not enough RAM or flash for the rollback copy $old_asset (1 MiB); --no-rollback installs without it" "$CORE_ERROR" "tight flash, no room for the copy: error"
		else
			core_update 2>/dev/null || fail "tight flash, optional copy: $CORE_ERROR"
			assert_eq 'The core was updated without a backup copy of the previous one. [E:core_no_backup]' "$core_warning" "tight flash, optional copy: warning"
		fi
	)
	if [[ $optional == false ]]; then
		assert_old_pkg_kept "tight flash, no room for the copy"
		assert_false "tight flash, no room for the copy: service untouched" test -e "$tmpdir/svc.log"
		assert_false "tight flash, no room for the copy: apk untouched" grep -qE '^apk (add|del)' "$tmpdir/apk.log"
	else
		assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" "tight flash, optional copy: installed"
	fi
	assert_false "tight flash, rollback_optional=$optional: nothing on flash" test -e "$CORE_FLASH_STAGE_DIR"
done
# No recorded size: the new package's size decides RAM or flash; the copy is capped by the room chosen.
install_old_pkg
jq '.size=null' "$tmpdir/old.json" >"$CORE_JSON_FILE"
mkdir -p "$CORE_TMP_DIR"
(
	core_fetch_verified() { echo "$2:$3:$5" >"$tmpdir/limit"; }
	printf 'MemAvailable:   %s kB\n' $((16384 + 8)) >"$MEMINFO_FILE"
	core_pkg_old_fetch 100000 4096
	assert_eq "$CORE_TMP_DIR/old.apk:8192:" "$(cat "$tmpdir/limit")" 'no size, RAM enough by the estimate: RAM, capped by RAM'
	core_pkg_old_fetch 100000 8192
	assert_eq "$flash_copy:100000:" "$(cat "$tmpdir/limit")" 'no size, RAM short by the estimate: flash, capped by flash'
	core_pkg_old_fetch $((CORE_ASSET_MAX_BYTES + 1)) 8192
	assert_eq "$flash_copy:$CORE_ASSET_MAX_BYTES:" "$(cat "$tmpdir/limit")" 'no size on flash: capped at the asset maximum'
	assert_false 'no size, neither RAM nor flash' core_pkg_old_fetch 8192 8192
)
printf 'MemAvailable:   200000 kB\n' >"$MEMINFO_FILE"
rm -rf "$CORE_TMP_DIR" "$CORE_FLASH_STAGE_DIR"
# A power loss leaves the copy on flash: the next run removes it.
install_old_pkg
mkdir -p "$CORE_FLASH_STAGE_DIR"
echo stale >"$flash_copy"
core_update || fail "update after an interrupted flash copy: $CORE_ERROR"
assert_false 'leftover flash copy removed' test -e "$CORE_FLASH_STAGE_DIR"
pass 'rollback copy kept on flash when RAM is short'

# Old UCI cannot redirect the package update.
install_old_pkg
running=0
if core_update --file "$tmpdir/local" 2>/dev/null; then fail 'core file install accepted'; fi
assert_old_pkg_kept 'file install refused'
fake_uci_set xraywrt.settings.core_channel XTLS/Xray-core
core_update || fail "legacy UCI package update: $CORE_ERROR"
assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" 'legacy UCI cannot select alternate core'
pass 'no file install; legacy UCI cannot select a core'

# Spec 4.1/4.5: the .apk body over github.com, then each proxy, verified;
# the hash never comes through a proxy.
rm -f "$XRAY_BIN" "$CORE_JSON_FILE" "$tmpdir/apk.installed"
reset_logs
NEW_DOWN=1 core_update || fail "update over a proxy: $CORE_ERROR"
assert_eq "$new_version" "$(cat "$tmpdir/apk.installed")" 'verified proxy body installed'
assert_eq "$repo_url/$release_tag/$new_asset
https://gh-proxy.com/$repo_url/$release_tag/$new_asset
https://ghproxy.net/$repo_url/$release_tag/$new_asset" "$(grep -F "$new_asset" "$tmpdir/fetch.log" | grep -v SHA256SUMS)" 'github.com, bad gh-proxy.com body, then ghproxy.net'
assert_false 'SHA256SUMS-core never via a proxy' grep -qE '(gh-proxy\.com|ghproxy\.net)/.*SHA256SUMS' "$tmpdir/fetch.log"
assert_eq "$new_sha" "$(jq -r .sha256 "$CORE_JSON_FILE")" 'core.json sha256 from manifest'
pass 'pkgcore .apk over GitHub proxies'

# Rollback .apk: github.com, then proxies; the bad proxy body is rejected.
install_old_pkg
printf 'MemAvailable:   200000 kB\n' >"$MEMINFO_FILE"
free_kb="$tight_kb" old_available=0
if core_update 2>/dev/null; then fail 'tight without any old .apk route accepted'; fi
assert_eq "$legacy_url/v0.1.0/$old_asset
https://gh-proxy.com/$legacy_url/v0.1.0/$old_asset
https://ghproxy.net/$legacy_url/v0.1.0/$old_asset" "$(grep -F "$old_asset" "$tmpdir/fetch.log")" 'old .apk: every route tried'
assert_eq "cannot download the installed package $old_asset for a rollback (http_404); --no-rollback installs without it" "$CORE_ERROR" 'error of the github.com route'
assert_old_pkg_kept 'old .apk routes'
pass 'rollback .apk over GitHub proxies'

# A failed redirection of the special builtin `exec` ends a non-interactive ash:
# core_lock must fail instead, so the job still records a coded error.
mkdir -p "$tmpdir/lock-state/core.flock"
out="$(ash -c '. "$XRAYWRT_LIB_DIR/constants.sh"; . "$XRAYWRT_LIB_DIR/helpers.sh"; xraywrt_load_modules
	ensure_dir() { :; }; PKG_STATE_DIR="$1"; core_lock 2>/dev/null; echo "survived rc=$?"' _ "$tmpdir/lock-state")" || true
assert_eq 'survived rc=1' "$out" 'core_lock fails instead of exiting the shell'
pass 'core_lock survives an unopenable lock file'
