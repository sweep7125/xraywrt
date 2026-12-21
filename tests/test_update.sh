#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
source "$(dirname "$0")/core_fixture.sh"
load_modules service.sh update.sh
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
manifest 10
assert_false replay package_update update >/dev/null
manifest 12 2
assert_false schema package_update update >/dev/null
jq -e '.published==11 and (.last_result.error|contains("update_schema"))' "$UPDATE_STATE" >/dev/null
# A failed check reaches syslog once, whether err logged it already or not; stderr stays one Error line.
(
	logger() { printf '%s\n' "${*: -1}" >>"$tmpdir/syslog"; }
	assert_false 'schema check' package_update update-check >/dev/null 2>"$tmpdir/stderr"
	assert_eq 1 "$(grep -c update_schema "$tmpdir/syslog")" 'rejected manifest logged once'
	assert_eq 1 "$(grep -c '^Error: .*update_schema' "$tmpdir/stderr")" 'rejected manifest on stderr'
	http_fetch() { return 1; }
	: >"$tmpdir/syslog"
	assert_false 'no manifest' package_update update-check >/dev/null 2>"$tmpdir/stderr"
	expected="$(code_message update_manifest 'Cannot download a verified update manifest')"
	assert_eq "$expected" "$(cat "$tmpdir/syslog")" 'download failure logged once'
	assert_eq "Error: $expected" "$(cat "$tmpdir/stderr")" 'download failure on stderr once'
	update_run() { return 1; }
	: >"$tmpdir/syslog"
	assert_false 'silent failure' package_update update-check >/dev/null 2>"$tmpdir/stderr"
	assert_eq 'Update failed' "$(cat "$tmpdir/syslog")" 'silent failure logged'
)
pass 'failed update check logs once'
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
( echo '{"last_install_check":913601}' >"$UPDATE_STATE"; assert_false 'wait full day' package_install_due )
( echo '{"last_install_check":913600}' >"$UPDATE_STATE"; assert_true 'day elapsed' package_install_due )
PACKAGE_UPDATE_INTERVAL=weekly
assert_false 'wait full week' package_install_due
PACKAGE_UPDATE_INTERVAL=daily
hour=05
assert_false daytime package_update_due
# Off at night: catch up in any hour once twice the cadence has passed; never checked waits for 04.
mkdir -p "${XRAY_BIN%/*}" && make_core "$XRAY_BIN" present && chmod 755 "$XRAY_BIN"
(
	package_update() { echo "$1" >>"$tmpdir/ops"; }
	subscription_due() { return 1; }
	LISTS_INTERVAL=0
	catch_up() { rm -f "$tmpdir/ops"; echo "$1" >"$UPDATE_STATE"; auto_update; cat "$tmpdir/ops" 2>/dev/null; }
	rm -f "$UPDATE_STATE"
	assert_eq '' "$(catch_up '{}')" 'fresh install waits for the night'
	assert_eq '' "$(catch_up '{"last_success":0,"last_install_check":0}')" 'zero timestamp waits for the night'
	assert_eq '' "$(catch_up '{"last_success":827200,"last_install_check":827200}')" 'two days is not overdue'
	assert_eq nightly "$(catch_up '{"last_check":913599,"last_success":913599,"last_install_check":827199}')" 'install overdue by twice the interval'
	assert_eq update-check "$(catch_up '{"last_check":913599,"last_success":827199,"last_install_check":999999}')" 'check overdue by two days'
	# A failing catch-up is retried at most once a day outside the 04 hour.
	assert_eq '' "$(catch_up '{"last_check":913601,"last_success":827199,"last_install_check":827199}')" 'failed catch-up waits a day'
	hour=04
	assert_eq nightly "$(catch_up '{"last_check":999999,"last_success":827199,"last_install_check":827199}')" 'the 04 hour ignores the last attempt'
	hour=05
	PACKAGE_UPDATE_INTERVAL=weekly
	assert_eq update-check "$(catch_up '{"last_check":827199,"last_success":827199,"last_install_check":827199}')" 'weekly install not yet overdue'
	assert_eq '' "$(catch_up '{"last_check":913601,"last_success":827199,"last_install_check":827199}')" 'failed check waits a day'
)
rm "$XRAY_BIN"
pass 'signed manifest, pair order, replay, failed version, custom core and schedule'

rm -f "$UPDATE_STATE" "$tmpdir/order"
manifest 20
app_version=1.0.0-r1 core_version=''
app_upgrade() { echo app >>"$tmpdir/order"; }
hour=05 LISTS_INTERVAL=0
subscription_due() { return 1; }
auto_update 2>/dev/null || :
assert_eq core "$(cat "$tmpdir/order")" 'missing core repaired outside the night'
(
	# Every attempt rewrites last_check, as the real package_update does.
	package_update() { echo "$1" >>"$tmpdir/ops"; echo '{"last_check":1000000,"last_success":913599,"last_install_check":827199}' >"$UPDATE_STATE"; return 1; }
	rm -f "$tmpdir/ops"
	echo '{"last_check":913599,"last_success":913599,"last_install_check":827199}' >"$UPDATE_STATE"
	auto_update 2>/dev/null || :
	assert_eq 'core-update nightly' "$(tr '\n' ' ' <"$tmpdir/ops" | sed 's/ $//')" 'failed repair does not block the catch-up in the same run'
)
repair() { rm -f "$tmpdir/order"; echo "$1" >"$UPDATE_STATE"; auto_update 2>/dev/null || :; head -1 "$tmpdir/order" 2>/dev/null || :; }
assert_eq core "$(repair '{"last_check":0}')" 'missing core with a zero timestamp repaired at once'
assert_eq '' "$(repair '{"last_check":996400}')" 'failed repair waits a day'
assert_eq core "$(repair '{"last_check":913599}')" 'failed repair retried after a day'
hour=04
assert_eq core "$(repair '{"last_check":996400}')" 'failed repair retried in the 04 hour'
hour=05
rm -f "$tmpdir/order"
mkdir -p "${XRAY_BIN%/*}" && make_core "$XRAY_BIN" present && chmod 755 "$XRAY_BIN"
auto_update
assert_false 'present core waits for the night' test -e "$tmpdir/order"
hour=04
assert_false 'nightly requires rollback' auto_update
jq -e '.last_result.error|contains("update_manual")' "$UPDATE_STATE" >/dev/null
assert_eq null,null "$(jq -r '[.last_install_check,.last_success]|map(tostring)|join(",")' "$UPDATE_STATE")" 'a failed nightly install retries the next night'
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
app_upgrade() { echo '{"warnings":["a [E:app_no_rollback]"]}'; }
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
		assert_file_contains "$tmpdir/stderr" 'Cannot save the update channel' "commit failure reported (beta_since '$since')"
	done
)
# A stable router never reads or writes the term.
UPDATE_CHANNEL=stable
term_manifest stable 70 1.1.0-r1
fake_uci_reset
package_update update-check >/dev/null
assert_eq '' "$(uci_settings)" 'stable channel records nothing'
pass 'beta lasts until the next stable publication'
