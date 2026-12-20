#!/usr/bin/env bash
# A rule database whose link changed in the provider's template is downloaded
# again when the candidate replaces the installed config, and only then.

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh fetch.sh subscription.sh lists.sh dns.sh nft.sh route.sh config.sh service.sh
setup_runtime_paths "$tmpdir"
FX="$ROOT_DIR/tests/fixtures/xray"
XRAY_CONFIG_BACKUP="$XRAY_CONFIG.bak"
RUNTIME_CONFIG="$tmpdir/runtime.json"
PROFILE_FILE="$RUNTIME_CONFIG.profile"
SUBSCRIPTION_META_FILE="$tmpdir/subscription.json"
CRON_FILE="$tmpdir/crontab"
setup_list_paths "$tmpdir"
DNS_AUTO_RESOLVFILE="$tmpdir/resolv.auto"
printf 'nameserver 192.0.2.53\n' >"$DNS_AUTO_RESOLVFILE"
NFT_APPLIED_FILE="$tmpdir/nft.applied"
XRAY_BIN="$tmpdir/core"
MEMINFO_FILE=/proc/meminfo
bodies="$tmpdir/bodies" fetches="$tmpdir/fetches"
mkdir -p "$bodies" "$LIST_DIR"
: >"$fetches"
rm -f "$XRAY_SHARE_DIR"/*.dat
lists_ensure_files
# A downloaded file holds the link it came from. The core rejects a config whose
# geosite.dat came from another link (its categories differ), or every config with core.fail.
cat >"$XRAY_BIN" <<EOF
#!/bin/sh
[ "\$1" = run ] || exit 0
[ ! -e "$tmpdir/core.fail" ] || { echo rejected; exit 23; }
want="\$(jq -r '.geodata.assets[] | select(.file == "geosite.dat") | .url' "\$4")"
got="\$(cat "\$XRAY_LOCATION_ASSET/geosite.dat")"
case "\$got" in https://*) [ "\$got" = "\$want" ] || { echo 'code "CATEGORY-AI-!CN" not found in loaded geodata'; exit 23; } ;; esac
EOF
chmod +x "$XRAY_BIN"
random_hex() { printf '%08x' "$(($(wc -l <"$tmpdir/ids") + 1))"; echo >>"$tmpdir/ids"; }
: >"$tmpdir/ids"
service_running() { return 1; }
service_ready() { return 1; }
nft_active() { return 1; }
cron_update() { :; }
dns_apply() { :; }
lists_update_remote() { echo unchanged; }

# mkbody <tag> <geodata path> [log level]: the provider's template with its geodata links under that path.
mkbody() {
	jq --arg p "$2" --arg l "${3:-warning}" '.log.loglevel = $l | .geodata.assets |= map(.url |= sub("geo.example.com/"; "geo.example.com/" + $p + "/"))' \
		"$FX/src/fakedns.json" >"$bodies/$1"
}
http_fetch() {
	echo "$1" >>"$fetches"
	case "$1" in
	https://geo.example.com/*)
		[ -z "${GEO_FAIL:-}" ] || { FETCH_ERROR=network; return 1; }
		printf '%s' "$1" >"$2"
		;;
	https://p.example/*)
		[ -f "$bodies/${1##*/}" ] || { FETCH_ERROR=http_404; return 1; }
		cp "$bodies/${1##*/}" "$2"
		printf 'HTTP/1.1 200 OK\r\n' >"$6"
		;;
	*)
		FETCH_ERROR=network
		return 1
		;;
	esac
}
geo_fetches() { grep -c '^https://geo.example.com/' "$fetches" || true; }
share_is() { assert_eq "https://geo.example.com/$2/$1" "$(cat "$XRAY_SHARE_DIR/$1")" "share/$1 is from $2"; }
update() { : >"$fetches"; subscription_update "$@" >/dev/null 2>"$tmpdir/err"; }

# --- the active subscription, its files from the old links
mkbody a old
update https://p.example/a || fail "first update: $(cat "$tmpdir/err")"
a="$(subscription_id_of_url https://p.example/a)"
share_is geosite.dat old
share_is geoip.dat old

# --- links unchanged: nothing is downloaded
mkbody a old debug
update || fail "unchanged links: $(cat "$tmpdir/err")"
cmp -s "$XRAY_CONFIG" "$bodies/a" || fail 'new config installed'
assert_eq 0 "$(geo_fetches)" 'an update with the same links downloads no rule database'
pass 'unchanged links download nothing'

# --- the link changed, the download fails: old file, old config, the download error
cp "$XRAY_CONFIG" "$tmpdir/installed"
mkbody a new
GEO_FAIL=1 update && fail 'update with an unreachable new link must fail'
assert_file_contains "$tmpdir/err" 'geodata_download' 'the download error is reported'
cmp -s "$XRAY_CONFIG" "$tmpdir/installed" || fail 'old config kept after a failed download'
share_is geosite.dat old
pass 'a failed download of a changed link keeps the old file and config'

# --- the link changed, the core rejects the new set: nothing is published
touch "$tmpdir/core.fail"
update && fail 'a rejected update must fail'
rm -f "$tmpdir/core.fail"
assert_eq 2 "$(geo_fetches)" 'the new set was downloaded for the test'
assert_file_contains "$tmpdir/err" 'config_rejected' 'the rejection is reported'
cmp -s "$XRAY_CONFIG" "$tmpdir/installed" || fail 'old config kept after a rejection'
share_is geosite.dat old
share_is geoip.dat old
assert_false 'no backup or journal left' test -e "$XRAY_SHARE_DIR/geosite.dat.old" -o -e "$XRAY_SHARE_DIR/.geodata-transaction"
pass 'a rejected new set publishes nothing'

# --- a router stuck on 0.2.2 (old file, profile from before the upgrade) heals on the next update
rm -f "$PROFILE_FILE"
: >"$fetches"
runtime_config_build "$tmpdir/start.json" 2>/dev/null || fail 'start with the installed config'
runtime_config_build "$tmpdir/start.json" 2>/dev/null || fail 'second start'
assert_eq 0 "$(geo_fetches)" 'a start downloads no rule database'
update || fail "changed link: $(cat "$tmpdir/err")"
cmp -s "$XRAY_CONFIG" "$bodies/a" || fail 'new config installed'
share_is geosite.dat new
share_is geoip.dat new
assert_eq 2 "$(geo_fetches)" 'each file of a changed link is downloaded once'
update || fail "repeated update: $(cat "$tmpdir/err")"
assert_eq 0 "$(geo_fetches)" 'the next update downloads nothing'
pass 'a changed link is downloaded, tested and published on update'

# --- a config saved by hand with a changed link
jq '.geodata.assets[0].url = "https://geo.example.com/hand/geosite.dat"' "$XRAY_CONFIG" >"$tmpdir/hand.json"
: >"$fetches"
config_install "$tmpdir/hand.json" >/dev/null 2>"$tmpdir/err" || fail "save by hand: $(cat "$tmpdir/err")"
share_is geosite.dat hand
share_is geoip.dat new
assert_eq 1 "$(geo_fetches)" 'only the relinked file is downloaded'
pass 'a config saved by hand with a changed link'

# --- the user's own files are never replaced because the provider names them
printf 'OWN' >"$XRAY_SHARE_DIR/geosite.dat"
printf 'geosite.dat\n' >"$GEODATA_MANUAL_FILE"
fake_uci_set xraywrt.settings.geodata_asset 'link.dat=https://own.example/link.dat'
printf 'LINK' >"$XRAY_SHARE_DIR/link.dat"
# Saved settings rebuild the profile: the installed one names the own link.
rm -f "$PROFILE_FILE"
mkbody a mine
jq '.geodata.assets += [{"file": "link.dat", "url": "https://geo.example.com/mine/link.dat"}]' "$bodies/a" >"$tmpdir/body" && mv "$tmpdir/body" "$bodies/a"
update || fail "own files: $(cat "$tmpdir/err")"
assert_eq 'OWN:LINK' "$(cat "$XRAY_SHARE_DIR/geosite.dat"):$(cat "$XRAY_SHARE_DIR/link.dat")" 'uploaded and own-link files kept'
share_is geoip.dat mine
assert_eq 1 "$(geo_fetches)" 'only the provider file is downloaded'
rm -f "$GEODATA_MANUAL_FILE" "$XRAY_SHARE_DIR/link.dat"
command uci -q delete xraywrt.settings.geodata_asset
mkbody a new
update || fail "back to the provider's geosite: $(cat "$tmpdir/err")"
pass "the user's own files keep priority over the provider's links"

# --- two subscriptions name the same files with different links: each runs on its own
share_is geosite.dat new
mkbody b other
subscription_add https://p.example/b >/dev/null 2>"$tmpdir/err" || fail "add B: $(cat "$tmpdir/err")"
b="$(subscription_id_of_url https://p.example/b)"
: >"$fetches"
subscription_use "$b" >/dev/null 2>"$tmpdir/err" || fail "switch to B: $(cat "$tmpdir/err")"
share_is geosite.dat other
assert_eq 2 "$(geo_fetches)" "B's files are downloaded from B's links"
: >"$fetches"
subscription_use "$a" >/dev/null 2>"$tmpdir/err" || fail "switch back to A: $(cat "$tmpdir/err")"
share_is geosite.dat new
assert_eq "https://geo.example.com/other/geosite.dat" "$(cat "$XRAY_SUBS_DIR/$b/share/geosite.dat")" "B's file is parked"
subscription_use "$b" >/dev/null 2>"$tmpdir/err" || fail "switch to B again: $(cat "$tmpdir/err")"
share_is geosite.dat other
assert_eq 0 "$(geo_fetches)" 'switching between parked subscriptions downloads nothing'
mkbody b moved
update || fail "B's link changed: $(cat "$tmpdir/err")"
share_is geosite.dat moved
assert_eq 2 "$(geo_fetches)" "B's update downloads its changed links"
subscription_use "$a" >/dev/null 2>"$tmpdir/err" || fail "switch to A after B's update: $(cat "$tmpdir/err")"
share_is geosite.dat new
pass 'switching keeps each subscription on its own files'

# --- links are compared as the profile stores them
printf 'geodata site.dat https://geo.example.com/a\\tb.dat\n' >"$tmpdir/prev.profile"
assert_false 'a link with a backslash matches itself' geodata_relinked "$tmpdir/prev.profile" site.dat 'https://geo.example.com/a\tb.dat'
geodata_relinked "$tmpdir/prev.profile" site.dat 'https://geo.example.com/c.dat' || fail 'another link is a relink'
pass 'a link with a backslash is not downloaded again'

# --- a file listed twice: relinked only when no record has the candidate's link
printf 'geodata site.dat https://geo.example.com/a/site.dat\ngeodata site.dat https://geo.example.com/b/site.dat\n' >"$tmpdir/prev.profile"
assert_false 'the first link of a file listed twice' geodata_relinked "$tmpdir/prev.profile" site.dat https://geo.example.com/a/site.dat
assert_false 'the second link of a file listed twice' geodata_relinked "$tmpdir/prev.profile" site.dat https://geo.example.com/b/site.dat
geodata_relinked "$tmpdir/prev.profile" site.dat https://geo.example.com/c/site.dat || fail 'a third link is a relink'
assert_false 'a file the previous profile does not name' geodata_relinked "$tmpdir/prev.profile" ip.dat https://geo.example.com/c/ip.dat
pass 'a file listed twice is not downloaded again'

# --- the new config passes the test but does not start: the previous config
# runs again on its own files (a new file may lack the categories it names)
service_running() { return 0; }
service_ready() { return 0; }
policy_apply() { :; }
touch "$SUPERVISOR_PID_FILE"
# The supervisor runs the runtime config on share/ as the fake core checks it; restart.fail fails one start.
core_restart() {
	local rc=0
	geodata_snapshot
	if [ -e "$tmpdir/restart.fail" ]; then
		rm -f "$tmpdir/restart.fail"
		rc=1
	else
		XRAY_LOCATION_ASSET="$XRAY_SHARE_DIR" "$XRAY_BIN" run -test -c "$RUNTIME_CONFIG" >/dev/null || rc=1
	fi
	printf '%s %s\n' "$(cat "$XRAY_SHARE_DIR/geosite.dat")" "$rc" >>"$tmpdir/restarts"
	return "$rc"
}
geodata_snapshot
cp "$XRAY_CONFIG" "$tmpdir/installed"
cp "$RUNTIME_CONFIG" "$tmpdir/runtime.installed"
cp "$PROFILE_FILE" "$tmpdir/profile.installed"
cp "$XRAY_SHARE_DIR/geosite.dat" "$tmpdir/geosite.installed"
installed_link="$(cat "$tmpdir/geosite.installed")"
relink() {
	jq --arg u "https://geo.example.com/$1/geosite.dat" '.geodata.assets |= map(if .file == "geosite.dat" then .url = $u else . end)' \
		"$tmpdir/installed" >"$tmpdir/$1.json"
}
state() {
	local c=new f=new
	cmp -s "$XRAY_CONFIG" "$tmpdir/installed" && c=old
	cmp -s "$XRAY_SHARE_DIR/geosite.dat" "$tmpdir/geosite.installed" && f=old
	echo "$c config, $f file"
}
no_leftovers() {
	assert_eq '' "$(find "$XRAY_SHARE_DIR" -name '*.old' -o -name '*.new' -o -name '.geodata-transaction*')" "$1: no backup or journal left"
}
base() {
	cp "$tmpdir/installed" "$XRAY_CONFIG"
	cp "$tmpdir/runtime.installed" "$RUNTIME_CONFIG"
	cp "$tmpdir/profile.installed" "$PROFILE_FILE"
	cp "$tmpdir/geosite.installed" "$XRAY_SHARE_DIR/geosite.dat"
	geodata_snapshot
	: >"$tmpdir/restarts"
}

base
relink late
touch "$tmpdir/restart.fail"
config_install "$tmpdir/late.json" >/dev/null 2>"$tmpdir/err" && fail 'a config that does not start must fail'
assert_eq 'old config, old file' "$(state)" 'the old config and the old file are back'
cmp -s "$RUNTIME_CONFIG" "$tmpdir/runtime.installed" || fail 'the old runtime config is back'
no_leftovers 'failed start'
assert_eq "https://geo.example.com/late/geosite.dat 1
https://geo.example.com/late/geosite.dat 1
$installed_link 0" "$(cat "$tmpdir/restarts")" 'after the file is back the core runs the old config again'
pass 'a new config that does not start brings back the old config and its files'

base
(
	chmod() { [ "$2" != "$XRAY_CONFIG.tmp" ] || return 1; command chmod "$@"; }
	config_install "$tmpdir/late.json" >/dev/null 2>"$tmpdir/err"
) && fail 'a config that cannot be written must fail'
assert_file_contains "$tmpdir/err" 'Cannot write' 'the write error is reported'
assert_eq 'old config, old file' "$(state)" 'the old config and the old file are back'
no_leftovers 'cannot write'
assert_eq '' "$(cat "$tmpdir/restarts")" 'a core that never restarted is not restarted'
pass 'a config that cannot be written keeps the old files'

base
config_install "$tmpdir/late.json" >/dev/null 2>"$tmpdir/err" || fail "the next update: $(cat "$tmpdir/err")"
assert_eq 'new config, new file' "$(state)" 'the new config runs on the new file'
no_leftovers 'success'
assert_eq "https://geo.example.com/late/geosite.dat 0" "$(cat "$tmpdir/restarts")" 'the new config started once'
pass 'a new config that starts commits its files'

# A power cut: <setup> runs before config_install in a subshell that exits at
# the cut; then the boot recovery runs.
cut() {
	base
	( eval "$1"; config_install "$tmpdir/late.json" >/dev/null 2>&1 ) && fail "$2: the install must not finish"
	geodata_recover 2>"$tmpdir/err" || fail "$2: boot recovery: $(cat "$tmpdir/err")"
	no_leftovers "$2"
	assert_eq "$3" "$(state)" "$2"
}
cut 'geodata_settle() { [ "$1" != hold ] || exit 9; }' 'cut before the commit' 'old config, old file'
cut 'config_profile_content() { exit 9; }' 'cut after the commit, before config.json' 'old config, new file'
geodata_relinked "$PROFILE_FILE" geosite.dat https://geo.example.com/late/geosite.dat || fail 'the next update downloads the file again'
cut 'config_check_record() { exit 9; }' 'cut after config.json' 'new config, new file'
cut 'runtime_publish() { return 1; }; geodata_install_rollback() { exit 9; }' \
	'cut in the rollback before the stage flip' 'old config, new file'
cut 'runtime_publish() { return 1; }; geodata_recover() { [ "$(sed -n 1p "$XRAY_SHARE_DIR/.geodata-transaction" 2>/dev/null)" != published ] || exit 9; geodata_recover_files; }' \
	'cut in the rollback after the stage flip' 'old config, old file'
pass 'a power cut never leaves the new config on the old file'
