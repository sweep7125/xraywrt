#!/usr/bin/env bash
# The geodata job downloads without the runtime lock and publishes nothing if the links changed.
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh fetch.sh xray-config.sh service.sh job.sh
setup_runtime_paths "$tmpdir"
RUNTIME_CONFIG="$tmpdir/runtime.json"
XRAY_BIN="$tmpdir/no-core"
MEMINFO_FILE="$tmpdir/meminfo"
printf 'MemAvailable: 262144 kB\n' >"$MEMINFO_FILE"
mkdir -p "$PKG_STATE_DIR"
settings_load() { :; }
xray_config_generate() { cp "$1" "$2"; cp "$PROFILE_FILE" "$2.profile"; }
service_running() { [ -f "$tmpdir/core-alive" ]; }
core_restart() { echo restart >>"$tmpdir/restarts"; [ ! -f "$tmpdir/restart-fails" ]; }
http_fetch() {
	(exec 7>>"$RUNTIME_LOCK_FILE"; flock -n 7) || touch "$tmpdir/locked-download"
	during "$1"
	printf 'new %s' "$1" >"$2"
}
# geosite.dat is in use by the saved and the running config.
reset() {
	rm -rf "$XRAY_SHARE_DIR" "$tmpdir/restarts" "$tmpdir/locked-download" "$tmpdir/restart-fails" "$USER_STOP_FILE"
	mkdir -p "$XRAY_SHARE_DIR"
	printf old >"$XRAY_SHARE_DIR/geosite.dat"
	printf old >"$XRAY_SHARE_DIR/a.dat"
	printf '{"routing":{"rules":[{"type":"field","domain":["geosite:cn"],"outboundTag":"d"}]}}' >"$XRAY_CONFIG"
	cp "$XRAY_CONFIG" "$RUNTIME_CONFIG"
	printf 'geodata geosite.dat https://x/site\ngeodata a.dat https://x/a\ngeodata-ref geosite.dat\n' >"$PROFILE_FILE"
	cp "$PROFILE_FILE" "$RUNTIME_CONFIG.profile"
	touch "$tmpdir/core-alive" "$RUNNING_MARKER"
	geodata_snapshot
	during() { :; }
}
update() { rc=0; job_execute geodata-update --force >"$tmpdir/out" 2>"$tmpdir/err" || rc=$?; }
site() { cat "$XRAY_SHARE_DIR/geosite.dat"; }
clean() {
	assert_eq '' "$(find "$PKG_TMP_DIR" -name '*geodata*' ! -path "$GEODATA_TMP_DIR")" "$1: no download left in RAM"
	assert_eq '' "$(find "$XRAY_SHARE_DIR" -name '*.new' -o -name '*.old' -o -name '.geodata-transaction*')" "$1: no copies left on flash"
}

reset
update
assert_eq 0 "$rc" "plain update: $(cat "$tmpdir/err")"
assert_false 'the download does not hold the runtime lock' test -e "$tmpdir/locked-download"
assert_eq 'new https://x/site' "$(site)" 'download published'
assert_eq restart "$(cat "$tmpdir/restarts")" 'a ready core restarts once'
clean 'plain update'
pass 'the download runs without the runtime lock'

# The core dies during the download; the respawned one is alive but its supervisor waits for the lock.
reset
during() { rm -f "$RUNNING_MARKER"; }
touch "$tmpdir/restart-fails"
update
assert_eq 0 "$rc" "core crash during the download is no error: $(cat "$tmpdir/err")"
assert_eq 'new https://x/site' "$(site)" 'core crash keeps the valid download'
assert_false 'a core that is not ready is not asked to restart' test -e "$tmpdir/restarts"
assert_false 'the respawned core reloads: its snapshot is gone' geodata_unchanged
clean 'core crash'
# The reload that the supervisor starts after "ready" puts the core on the new files.
rm "$tmpdir/restart-fails"
touch "$RUNNING_MARKER"
echo "$$" >"$SUPERVISOR_PID_FILE"
(
	xray_config_prepare() { :; }
	xray_config_test() { :; }
	runtime_refresh
)
rm "$SUPERVISOR_PID_FILE"
assert_eq restart "$(cat "$tmpdir/restarts" 2>/dev/null)" 'the reload after ready restarts the core once'
pass 'a core crash during the download keeps the download'

reset
during() { printf 'geodata geosite.dat https://x/site\ngeodata a.dat https://y/other\ngeodata-ref geosite.dat\n' >"$PROFILE_FILE"; }
update
assert_eq '1 old old' "$rc $(site) $(cat "$XRAY_SHARE_DIR/a.dat")" 'a changed link: no file is published'
assert_file_contains "$tmpdir/err" geodata_changed 'the changed settings are reported'
clean 'changed link'
reset
during() { printf 'geodata-ref d.dat\n' >>"$PROFILE_FILE"; }
update
assert_eq '1 old' "$rc $(site)" 'a file that nothing supplies stops the update'
assert_file_contains "$tmpdir/err" 'geodata_missing|d.dat' 'a file that the settings do not supply is named as missing'
clean 'file not supplied'
pass 'settings changed during the download'

# A Save during the download takes the lock and downloads its own file at once.
reset
during() {
	[ "$1" = https://x/site ] || return 0
	(
		GEODATA_TMP_DIR="${GEODATA_TMP_DIR%.update}" GEODATA_FETCHED=""
		during() { :; }
		printf 'geodata geosite.dat https://x/site\ngeodata a.dat https://x/a\ngeodata c.dat https://x/c\ngeodata-ref c.dat\n' >"$PROFILE_FILE"
		save() { geodata_ensure "$PROFILE_FILE" && geodata_publish && geodata_settle ok; }
		RUNTIME_LOCK_TIMEOUT=0 with_lock save
	) || touch "$tmpdir/save-failed"
}
update
assert_false 'a Save does not wait for the download' test -e "$tmpdir/save-failed"
assert_file_contains "$tmpdir/err" geodata_changed 'the Save changed the links'
assert_eq 'new https://x/c' "$(cat "$XRAY_SHARE_DIR/c.dat")" 'the file of the Save stays'
assert_eq '1 old' "$rc $(site)" 'the update publishes nothing after the Save'
clean 'Save'
pass 'Save during the download'

reset
during() { rm -f "$tmpdir/core-alive" "$RUNNING_MARKER"; touch "$USER_STOP_FILE"; }
update
assert_eq '0 new https://x/site' "$rc $(site)" 'Stop during the download keeps the download'
assert_false 'Stop is not undone' test -e "$tmpdir/restarts"
clean 'Stop'
pass 'Stop during the download'

reset
http_fetch_ok="$(declare -f http_fetch)"
http_fetch() { [ "$1" != https://x/a ] || { FETCH_ERROR=network; return 1; }; printf new >"$2"; }
update
assert_eq '1 old' "$rc $(site)" 'a failed download publishes nothing'
assert_file_contains "$tmpdir/err" geodata_download 'the download error is reported'
clean 'failed download'
eval "$http_fetch_ok"
pass 'failed download'

# Leftovers of a power loss; the journal is one of an older version.
reset
printf copy >"$XRAY_SHARE_DIR/a.dat.new"
ln "$XRAY_SHARE_DIR/a.dat" "$XRAY_SHARE_DIR/a.dat.old"
printf copy >"$GEODATA_MANUAL_FILE.new"
printf copy >"$GEODATA_MANUAL_FILE.old"
printf core >"$XRAY_SHARE_DIR/.a.dat.123.tmp"
printf 'prepare\na.dat 1\n' >"$XRAY_SHARE_DIR/.geodata-transaction"
geodata_recover
clean 'power loss'
assert_eq old "$(cat "$XRAY_SHARE_DIR/a.dat")" 'the active file stays'
assert_true 'a download of the core itself stays' test -e "$XRAY_SHARE_DIR/.a.dat.123.tmp"
pass 'leftovers of a power loss are removed'

reset
geodata_stage_begin
printf new >"$tmpdir/upload"
geodata_stage_file "$tmpdir/upload" geosite.dat
geodata_publish
geodata_settle hold
geodata_snapshot # the core started on the new file
rm -f "$RUNNING_MARKER"
geodata_install_rollback
assert_eq old "$(site)" 'rollback restores the file'
assert_false 'rollback does not ask a core that is not ready' test -e "$tmpdir/restarts"
pass 'install rollback with a core that is not ready'

# An upload that cannot get the lock must not stay in RAM.
upload="$(mktemp /tmp/xraywrt-geodata.XXXXXX)"
printf new >"$upload"
start_runtime_lock_holder "$RUNTIME_LOCK_FILE" "$tmpdir/held"
rc=0
RUNTIME_LOCK_TIMEOUT=0 job_execute geodata-update --file "$upload" --name a.dat >/dev/null 2>"$tmpdir/err" || rc=$?
kill "$LOCK_HOLDER_PID"; wait "$LOCK_HOLDER_PID" 2>/dev/null || :
assert_eq 1 "$rc" 'a busy lock fails the upload'
assert_file_contains "$tmpdir/err" runtime_busy 'the upload reports the busy lock'
assert_false 'a refused upload is removed' test -e "$upload"
pass 'upload with a busy lock'
