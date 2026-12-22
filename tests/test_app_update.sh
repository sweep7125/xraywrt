#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
source "$(dirname "$0")/core_fixture.sh"
load_modules service.sh app.sh

# shellcheck disable=SC2154 # core_fixture.sh
state="$tmpdir/installed"
installed=0.1.9-r1
with_ru=0 broken=0 fail_add=0 ready=1 fault=none active=1
pkg_version() {
	if [[ $1 == luci-i18n-xraywrt-ru && -f $tmpdir/ru-mismatch ]]; then
		echo 0.2.3-r1
	elif [[ $1 == luci-app-xraywrt || $with_ru == 1 ]]; then
		cat "$state"
	fi
}
app_clear_cache() { :; }
service_running() { [[ $active == 1 && ! -f $tmpdir/gone ]]; }
supervisor_alive() { [[ ! -f $tmpdir/orphan ]]; }
core_service_start() {
	[ ! -f "$USER_STOP_FILE" ] || return 0
	echo start >>"$tmpdir/starts"
	[[ $fault != gone-failure ]]
}
core_wait_ready() { [[ $ready == 1 ]]; }
manifest() {
	local name sha
	for name in luci-app-xraywrt luci-i18n-xraywrt-ru; do
		sha="$(echo "$name.apk" | sha256sum)"
		jq -nc --arg n "$name" --arg v "$1" --arg s "${sha%% *}" '{($n):{urls:["https://github.com/x/v"+($v|split("-")[0])+"/"+$n+".apk"],sha256:$s}}'
	done | jq -s --arg v "$1" '{app:{version:$v,assets:add}}'
}
UPDATE_MANIFEST="$tmpdir/new.json"
manifest 0.2.3-r1 >"$UPDATE_MANIFEST"
manifest "$installed" >"$tmpdir/state"
upgrade() { app_upgrade "$tmpdir" 0.2.3-r1 "$installed" "${no_rollback:-false}"; }
http_fetch() {
	local file=${1##*/} tag=${1%/*}
	tag=${tag##*/}
	echo "$1" >>"$tmpdir/urls"
	case "$file" in
	*.apk)
		case "$tag:$fault:$file" in
		v0.1.9:network:*) FETCH_ERROR=network; return 1 ;;
		v0.1.9:ru:luci-i18n-*|v0.1.9:asset:luci-app-*) FETCH_ERROR=http_404; return 1 ;;
		esac
		echo "$file" >"$2"
		if [[ $broken == 1 || $tag:$fault == v0.1.9:checksum ]]; then echo damaged >>"$2"; fi ;;
	*) fail "unexpected fetch $1" ;;
	esac
}
apk() {
	local version=0.2.3-r1 name
	[[ $* != */old/* ]] || version=$installed
	case "$1" in
	version) command apk "$@" ;;
	adbdump)
		if [[ $version == "$installed" && $fault == metadata ]]; then version=0.1.9-r2; fi
		name=${2##*/}; printf 'name: %s\nversion: %s\n' "${name%.apk}" "$version" ;;
	add)
		# pkg_install_file's dependency check.
		[[ $2 != --simulate ]] || return 0
		echo "$*" >>"$tmpdir/adds"
		[[ $fault != busy ]] || { echo 'ERROR: Unable to lock database: Interrupted system call' >&2; return 1; }
		[[ $fault != read-only ]] || { echo 'ERROR: Unable to lock database: Read-only file system' >&2; return 1; }
		[[ $fail_add != 1 ]] || return 1
		if [[ $version == "$installed" ]]; then
			if [[ $fault == gone-* ]]; then touch "$tmpdir/gone"; fi
			if [[ $fault == orphan ]]; then touch "$tmpdir/orphan"; fi
			if [[ $fault == gone-stop ]]; then touch "$USER_STOP_FILE"; fi
			[[ $fault != restore-failure ]] || return 1
			[[ $fault != restore-mismatch ]] || return 0
			if [[ $fault == restore-ru-mismatch ]]; then touch "$tmpdir/ru-mismatch"; fi
		fi
		if [[ $fault == revision && $version != "$installed" ]]; then version=0.2.3-r2; fi
		echo "$version" >"$state"
		if [[ $fault == space && $version != "$installed" ]]; then echo 'No space left on device' >&2; return 1; fi
		[[ $fail_add != 2 || $version == "$installed" ]] ;;
	*) fail "unexpected apk $*" ;;
	esac
}
echo "$installed" >"$state"
broken=1
assert_false 'checksum mismatch' upgrade 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" sha256 'checksum failure reported'
assert_false 'no install' test -f "$tmpdir/adds"
broken=0 with_ru=1
for fault in network asset checksum metadata ru; do
	assert_false "rollback $fault" upgrade 2>"$tmpdir/error"
	assert_false "no install after rollback $fault" test -f "$tmpdir/adds"
	pass "app aborts before install on rollback $fault"
done
for fault in network ru; do
	echo "$installed" >"$state"
	app_warning=""
	rollback_optional=true upgrade 2>/dev/null
	assert_true "optional rollback $fault warns" test -n "$app_warning"
	assert_eq 0.2.3-r1 "$(cat "$state")" "optional rollback $fault installs"
	rm "$tmpdir/adds"
	pass "app installs without rollback copy when optional: $fault"
done
echo "$installed" >"$state"
fault=none with_ru=0 fail_add=1
: >"$tmpdir/urls"
SKIP_START_FILE="$tmpdir/skip-start"
: >"$SKIP_START_FILE"
assert_false 'apk failure' upgrade 2>/dev/null
assert_eq "$installed" "$(cat "$state")" 'old app retained'
assert_false 'failed install disarms the skip-start marker' test -e "$SKIP_START_FILE"
assert_eq 1 "$(wc -l <"$tmpdir/adds")" 'no unnecessary rollback'
assert_file_not_contains "$tmpdir/urls" luci-i18n 'no translation downloaded when absent'
fault=busy
assert_false 'busy package database' upgrade 2>"$tmpdir/error"
assert_eq 'Error: another installation is running, nothing was installed [E:pkg_busy]' "$(cat "$tmpdir/error")" 'busy package database: plain reason only'
fault=read-only
assert_false 'read-only package database' upgrade 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" 'Read-only file system' 'read-only flash: the real reason'
assert_file_not_contains "$tmpdir/error" pkg_busy 'read-only flash is not another installation'
fault=none
pass 'app checksum and install failures keep old version'
with_ru=0 fail_add=2
assert_false 'postinst failure' upgrade 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" '[E:app_restored]' 'partial installation rolled back'
assert_eq "$installed" "$(cat "$state")" 'postinst failure restores previous app'
pass 'app restores a package changed before apk reported failure'
with_ru=1 fail_add=0 ready=0
assert_false 'health failure' upgrade 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" '[E:app_restored]' 'health failure reported'
assert_eq "$installed" "$(cat "$state")" 'rollback installed'
assert_file_contains "$tmpdir/adds" '/new/luci-i18n-xraywrt-ru.apk' 'upgrade installed translation'
assert_file_contains "$tmpdir/adds" '/old/luci-i18n-xraywrt-ru.apk' 'restore installed translation'
pass 'app health failure rolls back both packages'
for fault in restore-failure restore-mismatch restore-ru-mismatch; do
	echo "$installed" >"$state"
	assert_false "$fault" upgrade 2>"$tmpdir/error"
	assert_file_contains "$tmpdir/error" '[E:app_restore_failed]' "$fault reported"
	rm -f "$tmpdir/ru-mismatch"
	pass "app reports $fault"
done
for fault in gone-start gone-failure gone-stop orphan; do
	: >"$tmpdir/starts"
	assert_false "$fault" upgrade 2>"$tmpdir/error"
	starts=1
	if [[ $fault == gone-stop ]]; then starts=0; fi
	assert_file_contains "$tmpdir/error" "[E:app_restored]" "$fault reported"
	assert_eq "$starts" "$(wc -l <"$tmpdir/starts")" "$fault service starts"
	rm -f "$tmpdir/gone" "$tmpdir/orphan" "$USER_STOP_FILE"
	pass "app rollback without a complete service: $fault"
done
echo "$installed" >"$state"
fault=none active=0
upgrade
pass 'stopped service needs no readiness check or restart'
echo "$installed" >"$state"
active=1
no_rollback=true
echo '{}' >"$tmpdir/state"
assert_false 'no rollback after startup failure' upgrade 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" '[E:app_failed_no_rollback]' 'startup failure not masked by warning'
pass 'app startup failure without rollback is an error'
echo "$installed" >"$state"
ready=1
app_warning=""
upgrade 2>/dev/null
assert_true 'no rollback package: warning' test -n "$app_warning"
pass 'unpublished installed release warns without blocking the app update'

load_modules update.sh
UPDATE_STATE="$tmpdir/update.json"
settings_load() { :; }
UPDATE_CHANNEL=stable
openwrt_arch() { echo test; }
usign() { :; }
eval "asset_$(declare -f http_fetch)"
http_fetch() {
	case $1 in
	*stable-v1.json*) jq --argjson r "${revoked:-[]}" '. + {schema:1,published:1,channel:"stable",core:{version:"1.0.0-r1",revoked:[]}} | .app.revoked=$r' "$tmpdir/new.json" >"$2" ;;
	*) asset_http_fetch "$@" ;;
	esac
}
for fault in postinst revision space; do
	echo "$installed" >"$state"
	manifest "$installed" >"$UPDATE_STATE"
	with_ru=0 fail_add=0
	if [[ $fault == postinst ]]; then fail_add=2; fi
	assert_false "$fault rollback" package_update nightly >/dev/null
	assert_eq "$installed" "$(cat "$state")" "$fault restores previous app"
	if [[ $fault == space ]]; then
		fault=none
		package_update nightly | jq -e '.updated' >/dev/null
		pass 'app retries after partial installation runs out of space'
		continue
	fi
	package_update nightly | jq -e '.skipped=="app 0.2.3-r1"' >/dev/null
	pass "$fault rollback suppresses repeat installation"
done
fault=network with_ru=0 fail_add=0
for run in nightly update revoked; do
	echo "$installed" >"$state"
	manifest "$installed" >"$UPDATE_STATE"
	if [[ $run == nightly ]]; then
		assert_false 'nightly needs the rollback copy' package_update nightly >/dev/null
		assert_eq "$installed" "$(cat "$state")" 'nightly keeps the app'
		continue
	fi
	op=update revoked='[]'
	if [[ $run == revoked ]]; then op=nightly revoked="[\"$installed\"]"; fi
	package_update "$op" | jq -e '.updated and (.warnings | length == 1)' >/dev/null
	assert_eq 0.2.3-r1 "$(cat "$state")" "$run installs without the rollback copy"
done
pass 'rollback download failure blocks only a nightly update of a non-revoked app'

# A restart would build the settings that were refused: the app update waits, and the version is not marked as failed.
fault=none revoked='[]'
for op in update nightly; do
	echo "$installed" >"$state"
	manifest "$installed" >"$UPDATE_STATE"
	: >"$tmpdir/adds"
	: >"$tmpdir/urls"
	printf 'Not in use [E:apply_rejected]\nNOSUCH [E:config_rejected]\n' >"$APPLY_WARNING_FILE"
	if package_update "$op" >/dev/null 2>"$tmpdir/error"; then fail "$op does not wait"; fi
	assert_eq "Error: The XrayWRT update waits until the saved settings work. [E:app_waits]
Not in use [E:apply_rejected]
NOSUCH [E:config_rejected]" "$(cat "$tmpdir/error")" "$op: the stored reason"
	assert_eq "$installed" "$(cat "$state")" "$op: app kept"
	assert_eq '' "$(cat "$tmpdir/adds" "$tmpdir/urls")" "$op: nothing downloaded or installed"
	assert_eq app "$(jq -r .last_result.changes "$UPDATE_STATE")" "$op: still offered"
	rm "$APPLY_WARNING_FILE"
	package_update nightly | jq -e '.updated' >/dev/null || fail "$op: not marked as failed"
done
echo "$installed" >"$state"
manifest "$installed" >"$UPDATE_STATE"
echo 'Not in use [E:apply_rejected]' >"$APPLY_WARNING_FILE"
active=0
package_update nightly | jq -e '.updated' >/dev/null || fail 'a stopped service does not hold the update'
rm "$APPLY_WARNING_FILE"
pass 'the app update waits while a running service cannot use the saved settings'
