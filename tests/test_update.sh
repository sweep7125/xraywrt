#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
source "$(dirname "$0")/core_fixture.sh"
load_modules lists.sh service.sh update.sh
# shellcheck disable=SC2154 # core_fixture.sh
UPDATE_STATE="$tmpdir/update.json"
UPDATE_MIRRORS=https://mirror.test/files
UPDATE_CHANNEL=stable
settings_load() { :; }
openwrt_arch() { echo test; }
app_version=1.0.0-r1 core_version=1.0.0-r1
pkg_version() {
	case $1 in
	luci-app-xraywrt) echo "$app_version" ;;
	xraywrt-core) echo "$core_version" ;;
	esac
}
http_fetch() {
	echo "$1" >>"$tmpdir/routes"
	cp "$tmpdir/manifest" "$2"
}
usign() { [[ $(tail -1 "$tmpdir/routes") == https://mirror.test/files/stable-v1.json.sig ]]; }
app_upgrade() { echo app >>"$tmpdir/order"; }
core_update() { echo core >>"$tmpdir/order"; }
manifest() {
	jq -n --argjson t "$1" --argjson schema "${2:-1}" --argjson revoked "${3:-[]}" --arg channel "${4:-stable}" '
	{urls:["https://assets.example.org/releases/test.apk"],sha256:("a"*64)} as $a |
	{schema:$schema,published:$t,channel:$channel,app:{version:"1.0.0-r2",revoked:$revoked,assets:{"luci-app-xraywrt":$a}},core:{version:"1.0.0-r2",revoked:$revoked,assets:{test:$a}}}' >"$tmpdir/manifest"
}
manifest 10
package_update update-check | jq -e '.changes=="app core" and (.updated|not)' >/dev/null
assert_eq "$(update_sources | awk '{print;print $0".sig"}')" "$(cat "$tmpdir/routes")" 'signature rejection advances to next origin'
assert_eq 'https://github.com/r/file.apk
https://other.test/b.apk
https://gh-proxy.com/https://github.com/r/file.apk
https://ghproxy.net/https://github.com/r/file.apk
https://mirror.test/files/file.apk' "$(github_routes $'https://github.com/r/file.apk\nhttps://other.test/b.apk')" 'asset routes'
package_update update >/dev/null
assert_eq $'app\ncore' "$(cat "$tmpdir/order")" upgrade
app_version=1.0.0-r2 core_version=2.0.0-r1
mkdir -p "$CORE_FLASH_STAGE_DIR"
echo x >"$CORE_FLASH_STAGE_DIR/old.apk"
package_update update-check | jq -e '.changes==""' >/dev/null
assert_false 'leftover flash stage removed by a check with nothing to update' test -e "$CORE_FLASH_STAGE_DIR"
app_version=1.0.0-r1
manifest 11 1 '["2.0.0-r1"]'
: >"$tmpdir/order"
package_update update | jq -e '.revoked' >/dev/null
assert_eq $'core\napp' "$(cat "$tmpdir/order")" downgrade
# The core step ignores signals; the app step after it can be cancelled again.
(
	core_update() { trap '' HUP INT TERM; }
	app_upgrade() { kill -TERM "$BASHPID"; echo survived >"$tmpdir/survived"; }
	package_update update >/dev/null 2>&1 || true
	assert_false 'app step after the core step can be cancelled' test -e "$tmpdir/survived"
)
manifest 10
assert_false replay package_update update >/dev/null
manifest 12 2
assert_false schema package_update update >/dev/null
jq -e '.published==11 and (.last_result.error|contains("update_schema"))' "$UPDATE_STATE" >/dev/null
# A failed check reaches syslog; stderr stays one Error line.
(
	logger() { printf '%s\n' "${*: -1}" >>"$tmpdir/syslog"; }
	assert_false 'schema check' package_update update-check >/dev/null 2>"$tmpdir/stderr"
	assert_file_contains "$tmpdir/syslog" update_schema 'rejected manifest logged'
	assert_eq 1 "$(grep -c '^Error: .*update_schema' "$tmpdir/stderr")" 'rejected manifest on stderr'
	update_run() { return 1; }
	: >"$tmpdir/syslog"
	assert_false 'silent failure' package_update update-check >/dev/null 2>"$tmpdir/stderr"
	assert_eq 'Update failed' "$(cat "$tmpdir/syslog")" 'silent failure logged'
)
pass 'failed update check is logged'
# A state file cut by a power loss counts as empty: the check goes on and repairs it (B2).
manifest 12
for state in '' '{"published":11,"chan' 'null' '[]' '"x"' '5' '{"published":99}\0\0' '\0\0\0\0'; do
	printf '%b' "$state" >"$UPDATE_STATE"
	assert_true "status page with state '$state'" xraywrt-json build status --arg update_state "$UPDATE_STATE" >/dev/null
	package_update update-check >/dev/null || fail "check with state '$state'"
	assert_eq 12:stable "$(jq -r '"\(.published):\(.channel)"' "$UPDATE_STATE")" "state '$state' repaired"
done
(
	cp() { case $1 in "$UPDATE_STATE") return 1 ;; esac; command cp "$@"; }
	echo cut >"$UPDATE_STATE"
	assert_false 'a failed state copy is an error' package_update update-check >/dev/null 2>&1
	assert_eq cut "$(cat "$UPDATE_STATE")" 'a state that was not read is kept'
)
assert_false 'an unreadable file is not damaged' xraywrt-json damaged "$tmpdir/absent" 2>/dev/null
# The new state reaches flash before it replaces the old one.
(
	sync() { jq -c .published "$UPDATE_STATE".tmp.* "$UPDATE_STATE" | tr '\n' ' ' >>"$tmpdir/synced"; }
	manifest 13
	echo '{"published":12,"channel":"stable"}' >"$UPDATE_STATE"
	package_update update-check >/dev/null
	assert_eq '13 12 ' "$(cat "$tmpdir/synced")" 'update.json synced before the rename'
)
echo '{}' >"$UPDATE_STATE"
assert_eq kept "$(echo kept | { xraywrt-json build status >/dev/null; cat; })" 'a status without a state file leaves stdin alone'
pass 'damaged update.json counts as empty'
manifest 12
core_version=''
app_upgrade() { UPDATE_FAILED=app; return 1; }
assert_false rollback package_update update >/dev/null
package_update nightly | jq -e '.changes=="" and .skipped=="app 1.0.0-r2"' >/dev/null
package_update update-check | jq -e '.changes=="app" and .skipped==""' >/dev/null
assert_false 'manual update retries the failed version' package_update update >/dev/null
core_version=1.0.0-r1
package_update update-check | jq -e '.changes=="app core"' >/dev/null
echo '{}' >"$UPDATE_STATE"
hour=04
date() { if [ "$1" = +%H ]; then echo "$hour"; else echo 1000000; fi; }
PACKAGE_UPDATE_INTERVAL=never
assert_true 'nightly check even when disabled' package_update_due
assert_false disabled package_install_due
PACKAGE_UPDATE_INTERVAL=daily
assert_true nightly package_install_due
( echo '{"last_install_check":920801}' >"$UPDATE_STATE"; assert_false 'wait full day' package_install_due )
( echo '{"last_install_check":920800}' >"$UPDATE_STATE"; assert_true 'day elapsed' package_install_due )
PACKAGE_UPDATE_INTERVAL=weekly
assert_false 'wait full week' package_install_due
PACKAGE_UPDATE_INTERVAL=daily
hour=05
assert_false daytime package_update_due
# Off at night: catch up in any hour once twice the cadence has passed, one attempt a day; never checked is checked at once.
mkdir -p "${XRAY_BIN%/*}" && make_core "$XRAY_BIN" present && chmod 755 "$XRAY_BIN"
(
	package_update() { echo "$1" >>"$tmpdir/ops"; }
	subscription_due() { return 1; }
	LISTS_INTERVAL=0
	catch_up() { rm -f "$tmpdir/ops" "$PKG_STATE_DIR"/tried-*; echo "$1" >"$UPDATE_STATE"; auto_update; cat "$tmpdir/ops" 2>/dev/null; }
	assert_eq update-check "$(catch_up '{}')" 'never checked: a check at the next tick, no install'
	assert_eq '' "$(packages_due)" 'an attempt without a result is not repeated every hour'
	assert_eq update-check "$(hour=04; packages_due)" 'the 04 hour tries again, no install before a check'
	assert_eq update-check "$(catch_up '{"last_ch')" 'a damaged state is never checked'
	assert_eq '' "$(catch_up '{"last_success":834401,"last_install_check":834401}')" 'just under the two-day limit is not overdue'
	assert_eq nightly "$(catch_up '{"last_success":913599,"last_install_check":827199}')" 'install overdue by twice the interval'
	echo 913599 >"$PKG_STATE_DIR/tried-nightly"
	assert_eq nightly "$(packages_due)" 'a failed catch-up is tried again after a day'
	assert_eq update-check "$(catch_up '{"last_success":827199,"last_install_check":999999}')" 'check overdue by two days'
	assert_eq update-check "$(catch_up '{"last_success":2000000,"last_install_check":999999}')" 'last check in the future'
	assert_eq nightly "$(hour=04; catch_up '{"last_success":999999,"last_install_check":2000000}')" 'last install in the future'
	assert_eq update-check "$(PACKAGE_UPDATE_INTERVAL=never; hour=04; packages_due)" 'the 04 hour checks even without automatic installs'
)
rm "$XRAY_BIN"
pass 'signed manifest, pair order, replay, failed version, custom core and schedule'

rm -f "$UPDATE_STATE" "$tmpdir/order" "$PKG_STATE_DIR"/tried-*
manifest 20
app_version=1.0.0-r1 core_version=''
app_upgrade() { echo app >>"$tmpdir/order"; }
hour=05 LISTS_INTERVAL=0
subscription_due() { return 1; }
auto_update 2>/dev/null || :
assert_eq core "$(cat "$tmpdir/order")" 'missing core repaired outside the night'
repair() { rm -f "$tmpdir/order"; auto_update 2>/dev/null || :; head -1 "$tmpdir/order" 2>/dev/null || :; }
assert_eq '' "$(repair)" 'a repair is tried once a day'
assert_eq core "$(hour=04; repair)" 'a repair is tried again in the 04 hour'
rm "$PKG_STATE_DIR"/tried-*
assert_eq core "$(repair)" 'a repair is tried again after a boot'
rm "$PKG_STATE_DIR"/tried-*
echo cut >"$XRAY_BIN" && chmod 755 "$XRAY_BIN"
assert_eq core "$(repair)" 'damaged core repaired'
rm "$XRAY_BIN"
hour=05
rm -f "$tmpdir/order"
mkdir -p "${XRAY_BIN%/*}" && make_core "$XRAY_BIN" present && chmod 755 "$XRAY_BIN"
echo '{"last_success":999999,"last_install_check":999999}' >"$UPDATE_STATE"
auto_update
assert_false 'present core waits for the night' test -e "$tmpdir/order"
hour=04
echo '{"last_success":900000,"last_install_check":900000}' >"$UPDATE_STATE"
assert_false 'nightly requires rollback' auto_update
jq -e '.last_result.error|contains("update_manual")' "$UPDATE_STATE" >/dev/null
assert_eq 900000,900000 "$(jq -r '[.last_install_check,.last_success]|map(tostring)|join(",")' "$UPDATE_STATE")" 'a failed nightly install retries the next night'
assert_false 'no unattended replacement' test -e "$tmpdir/order"
package_update update-check | jq -e '.no_rollback and .changes=="app"' >/dev/null
package_update update >/dev/null
assert_eq app "$(cat "$tmpdir/order")" 'manual update allowed'
app_version=1.0.0-r2
package_update nightly >/dev/null
jq -e '.app.version=="1.0.0-r2" and .last_result.changes=="" and .last_install_check and .last_success==.last_check' "$UPDATE_STATE" >/dev/null
rm "$XRAY_BIN"
pass 'nightly requires and seeds app rollback; manual preview warns; hourly core repair'

core_version=2.0.0-r1
assert_false 'cannot repair newer core' package_update core-update >/dev/null
jq -e '.last_result.error|contains("core_missing")' "$UPDATE_STATE" >/dev/null
pass 'explicit repair never silently skips missing executable'

(
	app_version=1.0.0-r1 core_version=1.0.0-r1
	app_upgrade() { err_code pkg_busy busy; return 1; }
	assert_false 'busy package database fails the update' package_update update >/dev/null 2>&1
	assert_eq '["app core","1.0.0-r1","1.0.0-r2",true]' "$(jq -c '.last_result|[.changes,.installed_app,.app,(.error|contains("pkg_busy"))]' "$UPDATE_STATE")" 'the update is still offered after a busy package database'
	app_upgrade() { app_version=1.0.0-r2; err 'installed, but not started'; return 1; }
	assert_false 'an installed app that does not start fails' package_update update >/dev/null 2>&1
	assert_eq '"core"' "$(jq -c .last_result.changes "$UPDATE_STATE")" 'an installed version is not offered'
	app_upgrade() { UPDATE_FAILED=app; err broken; return 1; }
	assert_false 'broken update fails' package_update update >/dev/null 2>&1
	assert_eq '"core"' "$(jq -c .last_result.changes "$UPDATE_STATE")" 'a version that failed here is not offered again'
)
pass 'an update that changed nothing stays on offer'

(
	left() { jq -r '.last_result.changes' "$UPDATE_STATE"; }
	core_update() { echo core >>"$tmpdir/order"; err 'core download (http_500)'; return 1; }
	core_version=1.0.0-r1
	pkg_version() {
		case $1 in
		luci-app-xraywrt) cat "$tmpdir/app-version" ;;
		xraywrt-core) echo "$core_version" ;;
		esac
	}
	app_upgrade() { echo app >>"$tmpdir/order"; echo 1.0.0-r2 >"$tmpdir/app-version"; }
	echo 1.0.0-r1 >"$tmpdir/app-version"
	assert_false 'core download fails after the app' package_update update >/dev/null 2>&1
	assert_eq core "$(left)" 'app installed, core not: core stays on offer'
	# update-state records the real time.
	(
		date() { if [ "$1" = +%H ]; then echo 05; else command date "$@"; fi; }
		core_version() { echo 1.0.0; }
		assert_eq '' "$(PACKAGE_UPDATE_INTERVAL=daily; packages_due)" 'the offer is not retried every hour'
	)
	(
		update_fetch() { err 'no connection'; return 1; }
		assert_false 'no manifest' package_update update >/dev/null 2>&1
	)
	assert_eq core "$(left)" 'a run without a connection keeps the offer'
	core_update() { echo core >>"$tmpdir/order"; }
	: >"$tmpdir/order"
	package_update update >/dev/null
	assert_eq core "$(cat "$tmpdir/order")" 'the offered update installs the core only'

	# The app failed as a version: the button installs the core, a new check offers the app again.
	echo 1.0.0-r1 >"$tmpdir/app-version"
	app_upgrade() { echo app >>"$tmpdir/order"; UPDATE_FAILED=app; err broken; return 1; }
	assert_false 'broken app fails' package_update update >/dev/null 2>&1
	assert_eq core "$(left)" 'app failed, core not tried: core offered'
	: >"$tmpdir/order"
	package_update update | jq -e '.changes=="core" and .updated and .skipped=="app 1.0.0-r2"' >/dev/null || fail 'offered core: result'
	assert_eq core "$(cat "$tmpdir/order")" 'the offered core does not run into the failed app'
	package_update update-check | jq -e '.changes=="app core"' >/dev/null || fail 'a check offers the failed version again'
	: >"$tmpdir/order"
	assert_false 'broken app is tried again after a check' package_update update >/dev/null 2>&1
	assert_eq app "$(cat "$tmpdir/order")" 'manual retry after a check'

	# A downgrade replaces the core first.
	echo '{}' >"$UPDATE_STATE"
	manifest 20 1 '["2.0.0-r1"]'
	core_version=2.0.0-r1
	core_update() { UPDATE_FAILED=core; err broken; return 1; }
	assert_false 'broken core fails' package_update update >/dev/null 2>&1
	assert_eq app "$(left)" 'core failed, app not tried: app offered'
	core_update() { err 'removed'; return 1; }
	core_version=""
	assert_false 'missing core' package_update core-update >/dev/null 2>&1
	assert_eq app "$(left)" 'a missing core is offered on Home only'
)
pass 'what a failed update left out stays on offer'

eval "real_$(declare -f atomic_output)"
atomic_output() { real_atomic_output "$@" && jq -c '[.published,.last_check,.last_result]' "$UPDATE_STATE" >>"$tmpdir/writes"; }
app_version=1.0.0-r1
package_update update >/dev/null
assert_eq 1 "$(wc -l <"$tmpdir/writes")" 'same floor saves once'
manifest 21
package_update update >/dev/null
assert_eq 3 "$(wc -l <"$tmpdir/writes")" 'new floor saves twice'
assert_eq "$(head -1 "$tmpdir/writes" | jq -c '.[0]=21')" "$(sed -n '2p' "$tmpdir/writes")" 'advance preserves last result'
pass 'only advancing floor written before install'

manifest 22
app_version=1.0.0-r1 core_version=1.0.0-r1
openwrt_arch() { echo other; }
: >"$tmpdir/order"
package_update update | jq -e '.changes=="app"' >/dev/null
assert_eq app "$(cat "$tmpdir/order")" 'app updates without a core for this architecture'
assert_false 'core-update needs a core for this architecture' package_update core-update
jq -e '.last_result.error|contains("core_arch")' "$UPDATE_STATE" >/dev/null
pass 'missing core architecture fails only core-update'

# Freshness: nothing is newer than the origin, so its accepted manifest ends the search;
# without one every source is asked and the newest signed manifest wins.
manifest 24
mv "$tmpdir/manifest" "$tmpdir/fresh"
manifest 23
usign() { :; }
http_fetch() {
	echo "$1 $4" >>"$tmpdir/routes"
	case $1 in
	*cdn.jsdelivr.net*) cp "$tmpdir/fresh" "$2" ;;
	*ghproxy.net*) return 1 ;;
	*) cp "$tmpdir/manifest" "$2" ;;
	esac
}
: >"$tmpdir/routes"
package_update update-check >/dev/null
raw="$(update_sources | head -1)"
assert_eq "$raw 10
$raw.sig 10" "$(cat "$tmpdir/routes")" 'origin valid: no other source asked, 10 s each'
assert_eq 23 "$(jq .published "$UPDATE_STATE")" "origin's manifest used"
for origin in failing unsigned replayed; do
	echo '{}' >"$UPDATE_STATE"
	case $origin in
	failing) http_fetch() {
		echo "$1" >>"$tmpdir/routes"
		case $1 in
		*raw.githubusercontent.com*) return 1 ;;
		*cdn.jsdelivr.net*) cp "$tmpdir/fresh" "$2" ;;
		*) cp "$tmpdir/manifest" "$2" ;;
		esac
	} ;;
	unsigned) usign() { [[ $(tail -1 "$tmpdir/routes") != *raw.githubusercontent.com* ]]; }
		http_fetch() {
			echo "$1" >>"$tmpdir/routes"
			case $1 in
			*cdn.jsdelivr.net*) cp "$tmpdir/fresh" "$2" ;;
			*) cp "$tmpdir/manifest" "$2" ;;
			esac
		} ;;
	replayed) usign() { :; }
		manifest 22
		echo '{"published":23,"channel":"stable"}' >"$UPDATE_STATE"
		http_fetch() {
			echo "$1" >>"$tmpdir/routes"
			case $1 in
			*cdn.jsdelivr.net*) cp "$tmpdir/fresh" "$2" ;;
			*raw.githubusercontent.com*) cp "$tmpdir/manifest" "$2" ;;
			*) manifest 23; cp "$tmpdir/manifest" "$2" ;;
			esac
		} ;;
	esac
	: >"$tmpdir/routes"
	package_update update-check >/dev/null
	assert_file_contains "$tmpdir/routes" 'https://mirror.test/files/stable-v1.json.sig' "origin $origin: every source asked"
	assert_eq 24 "$(jq .published "$UPDATE_STATE")" "origin $origin: newest signed manifest wins"
done
usign() { :; }
manifest 26 2
mv "$tmpdir/manifest" "$tmpdir/fresh"
manifest 25
http_fetch() {
	case $1 in
	*mirror.test*) cp "$tmpdir/fresh" "$2" ;;
	*) cp "$tmpdir/manifest" "$2" ;;
	esac
}
package_update update-check >/dev/null
assert_eq 25 "$(jq .published "$UPDATE_STATE")" 'a mirror serving an unsupported schema does not block the schema-1 manifest'
pass 'manifest freshness across all sources'

openwrt_arch() { echo test; }
app_upgrade() { app_warning='a [E:app_no_rollback]'; }
core_update() { core_warning='c [E:core_no_backup]'; }
package_update update | jq -e '.changes=="app core" and .warnings==["a [E:app_no_rollback]","c [E:core_no_backup]"]' >/dev/null
pass 'app and core rollback warnings are both returned'

# Channels: the file name and the signed name inside follow UPDATE_CHANNEL; the floor belongs to its channel.
app_upgrade() { :; }
core_update() { :; }
UPDATE_CHANNEL=beta
assert_eq 'https://raw.githubusercontent.com/sweep7125/xraywrt/updates/beta-v1.json
https://cdn.jsdelivr.net/gh/sweep7125/xraywrt@updates/beta-v1.json
https://gh-proxy.com/https://raw.githubusercontent.com/sweep7125/xraywrt/updates/beta-v1.json
https://ghproxy.net/https://raw.githubusercontent.com/sweep7125/xraywrt/updates/beta-v1.json
https://mirror.test/files/beta-v1.json' "$(update_sources)" 'beta router asks for beta-v1.json, provider mirror included'
# raw.githubusercontent.com serves the newer stable bytes under the beta name: skipped, the next source wins.
manifest 40 1 '[]' stable
mv "$tmpdir/manifest" "$tmpdir/fresh"
manifest 30 1 '[]' beta
http_fetch() {
	case $1 in
	*raw.githubusercontent.com*) cp "$tmpdir/fresh" "$2" ;;
	*) cp "$tmpdir/manifest" "$2" ;;
	esac
}
echo '{}' >"$UPDATE_STATE"
package_update update-check >/dev/null
assert_eq 30:beta "$(jq -r '"\(.published):\(.channel)"' "$UPDATE_STATE")" 'manifest of the other channel rejected, next source used'
http_fetch() { cp "$tmpdir/fresh" "$2"; }
assert_false 'only the other channel' package_update update-check >/dev/null 2>"$tmpdir/stderr"
assert_file_contains "$tmpdir/stderr" 'Manifest of another update channel' 'wrong channel reported'
http_fetch() { cp "$tmpdir/manifest" "$2"; }
for state in '{"published":50,"channel":"stable"}' '{"published":50}'; do
	echo "$state" >"$UPDATE_STATE"
	package_update update-check >/dev/null || fail "floor of $state must not block beta"
done
assert_eq 30:beta "$(jq -r '"\(.published):\(.channel)"' "$UPDATE_STATE")" 'floor moves to the channel'
echo '{"published":50,"channel":"beta"}' >"$UPDATE_STATE"
assert_false 'same channel floor rejects a replay' package_update update-check >/dev/null 2>"$tmpdir/stderr"
assert_file_contains "$tmpdir/stderr" 'replayed manifest' 'replay reported'
# Back to stable after beta: the same published under the other channel commits the floor before installing.
UPDATE_CHANNEL=stable
manifest 30
app_version=1.0.0-r1
: >"$tmpdir/writes"
echo '{"published":30,"channel":"beta"}' >"$UPDATE_STATE"
package_update update >/dev/null
assert_eq 2 "$(wc -l <"$tmpdir/writes")" 'channel change saves the floor before install'
assert_eq 30:stable "$(jq -r '"\(.published):\(.channel)"' "$UPDATE_STATE")" 'stable floor after return'
pass 'update channels: file name, signed channel, per-channel floor'

# Beta term: consent lasts until the next stable publication, named by the beta manifest's "stable".
# term_manifest <channel> <published> <app version> [stable]: $tmpdir/<channel>.json
term_manifest() {
	jq -n --arg channel "$1" --argjson t "$2" --arg v "$3" --argjson stable "${4:-null}" '
	{urls:["https://assets.example.org/releases/test.apk"],sha256:("a"*64)} as $a |
	{schema:1,published:$t,channel:$channel,app:{version:$v,revoked:[],assets:{"luci-app-xraywrt":$a}},core:{version:"1.0.0-r2",revoked:[],assets:{test:$a}}} |
	if $stable == null then . else .stable = $stable end' >"$tmpdir/$1.json"
}
http_fetch() {
	echo "$1" >>"$tmpdir/routes"
	case $1 in
	*/beta-v1.json*) cp "$tmpdir/beta.json" "$2" ;;
	*/stable-v1.json*) [ -s "$tmpdir/stable.json" ] && cp "$tmpdir/stable.json" "$2" ;;
	esac
}
usign() { :; }
logger() { printf '%s\n' "${*: -1}" >>"$tmpdir/syslog"; }
# on_beta [beta_since]: a beta router with an empty update state.
on_beta() {
	fake_uci_reset
	uci set xraywrt.settings.update_channel=beta
	[ -z "${1:-}" ] || uci set "xraywrt.settings.beta_since=$1"
	echo '{}' >"$UPDATE_STATE"
	: >"$tmpdir/syslog"
	: >"$tmpdir/routes"
}
uci_settings() { uci show xraywrt.settings | sort | tr '\n' ' '; }
UPDATE_CHANNEL=beta app_version=1.0.0-r1 core_version=1.0.0-r2
term_manifest beta 60 1.2.0-r1 50
term_manifest stable 50 1.1.0-r1
on_beta
package_update update-check | jq -e '.app=="1.2.0-r1"' >/dev/null
assert_eq 'xraywrt.settings.beta_since=50 xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'first beta check records the stable publication'
package_update update-check | jq -e '.app=="1.2.0-r1"' >/dev/null
assert_eq 'xraywrt.settings.beta_since=50 xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'equal stable keeps beta'
assert_eq '' "$(cat "$tmpdir/syslog")" 'nothing logged while beta lasts'
# Unset and 0 differ: a manifest without the field records 0, a later stable publication ends it.
term_manifest beta 60 1.2.0-r1
on_beta
package_update update-check >/dev/null
assert_eq 'xraywrt.settings.beta_since=0 xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'missing stable field records 0'
package_update update-check >/dev/null
assert_eq 'xraywrt.settings.beta_since=0 xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'missing field equals 0'
term_manifest beta 60 1.2.0-r1 50
package_update update-check | jq -e '.app=="1.1.0-r1"' >/dev/null
assert_eq '' "$(uci_settings)" 'a stable publication after 0 ends beta'
# Every operation that reads the manifest leaves beta and goes on with the stable manifest in the same run.
term_manifest beta 80 1.2.0-r1 70
term_manifest stable 70 1.1.0-r1
app_version=1.1.0-r1
mkdir -p "${XRAY_BIN%/*}" && make_core "$XRAY_BIN" present && chmod 755 "$XRAY_BIN"
for op in update-check update nightly core-update; do
	on_beta 50
	package_update "$op" | jq -e '.app=="1.1.0-r1" and .error==null' >/dev/null || fail "$op: stable plan used"
	assert_eq '' "$(uci_settings)" "$op: channel and term removed"
	assert_eq 'Beta updates ended with a stable release; update channel is Stable' "$(cat "$tmpdir/syslog")" "$op: logged once"
	assert_file_contains "$tmpdir/routes" 'https://raw.githubusercontent.com/sweep7125/xraywrt/updates/stable-v1.json' "$op: stable manifest fetched"
	assert_eq 70:stable "$(jq -r '"\(.published):\(.channel)"' "$UPDATE_STATE")" "$op: stable floor"
done
# The installed beta is newer than stable: nothing is downgraded.
app_version=1.2.0-r1
on_beta 50
: >"$tmpdir/order"
app_upgrade() { echo app >>"$tmpdir/order"; }
package_update update | jq -e '.changes=="" and .app=="1.1.0-r1"' >/dev/null
assert_eq '' "$(cat "$tmpdir/order")" 'no downgrade on the way back to stable'
# A greater stable without a reachable stable manifest: the channel change stays, the check fails as a stable one.
rm "$tmpdir/stable.json"
on_beta 50
assert_false 'no stable manifest' package_update update-check >/dev/null 2>"$tmpdir/stderr"
assert_eq '' "$(uci_settings)" 'channel change stays when the stable manifest is missing'
assert_file_contains "$tmpdir/stderr" 'Cannot download a verified update manifest' 'stable check failure'
assert_eq null "$(jq .channel "$UPDATE_STATE")" 'the beta manifest is not the stable floor'
# A beta manifest that is not accepted changes nothing.
on_beta 50
echo '{"published":90,"channel":"beta"}' >"$UPDATE_STATE"
assert_false 'replayed beta' package_update update-check >/dev/null 2>&1
assert_eq 'xraywrt.settings.beta_since=50 xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'replayed manifest changes nothing'
on_beta
echo '{"published":90,"channel":"beta"}' >"$UPDATE_STATE"
assert_false 'replayed first beta' package_update update-check >/dev/null 2>&1
assert_eq 'xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'replayed manifest records nothing'
usign() { return 1; }
on_beta 50
assert_false 'unsigned beta' package_update update-check >/dev/null 2>&1
assert_eq 'xraywrt.settings.beta_since=50 xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'bad signature changes nothing'
on_beta
assert_false 'unsigned first beta' package_update update-check >/dev/null 2>&1
assert_eq 'xraywrt.settings.update_channel=beta ' "$(uci_settings)" 'bad signature records nothing'
usign() { :; }
term_manifest beta 80 1.2.0-r1 '"70"'
on_beta
assert_false 'invalid stable field' package_update update-check >/dev/null 2>"$tmpdir/stderr"
assert_file_contains "$tmpdir/stderr" 'Invalid stable publication' 'invalid stable field rejected'
# A UCI commit that fails names its reason, both when recording the term and when leaving beta.
(
	uci() { case " $* " in *' commit '*) return 1 ;; esac; command uci "$@"; }
	term_manifest stable 70 1.1.0-r1
	term_manifest beta 80 1.2.0-r1 70
	for since in '' 50; do
		on_beta "$since"
		assert_false "commit fails (beta_since '$since')" package_update update-check >/dev/null 2>"$tmpdir/stderr"
		assert_eq 'Error: Cannot save the settings. Check the free space on the router.' "$(tail -n 1 "$tmpdir/stderr")" "commit failure reported (beta_since '$since')"
	done
	on_beta
	uci() { case "$*" in *'set '*beta_since*) return 1 ;; esac; command uci "$@"; }
	assert_false 'uci set fails' package_update update-check >/dev/null 2>"$tmpdir/stderr"
	assert_file_contains "$tmpdir/stderr" 'Cannot save the update channel' 'a silent UCI failure has a text'
)
# A stable router never reads or writes the term.
UPDATE_CHANNEL=stable
term_manifest stable 70 1.1.0-r1
fake_uci_reset
package_update update-check >/dev/null
assert_eq '' "$(uci_settings)" 'stable channel records nothing'
pass 'beta lasts until the next stable publication'
