#!/bin/ash

# Geodata (spec 10): the router only fetches files that the provider's
# geodata.assets list and share/ lacks, or that a new config of the same
# subscription names with another link; the core refreshes them by its cron.
# State of the last geodata_ensure:
#   GEODATA_FETCHED   candidate files staged in tmpfs
#   GEODATA_ERROR     reason of a failure
#   GEODATA_TRANSIENT 1 when only a download failed, RAM was short or the config check was killed (a retry may help)
#   GEODATA_WANTED    "<file> <url>" lines to download
#   GEODATA_LINKS     the profile's geodata records when geodata_update began its download
GEODATA_FETCHED=""
GEODATA_WANTED=""

GEODATA_HASH_LINE='^[0-9a-f]\{64\} '

# <snapshot> describes the present files: no need to read them. Sets the caller's stamps, an ls line
# per file; its change time (-c) moves with every write, also when the mtime is kept.
geodata_stamped() {
	stamps="$(ls -licL --full-time "$XRAY_SHARE_DIR"/*.dat 2>/dev/null)"
	[ -n "$stamps" ] && [ "$stamps" = "$(grep -v "$GEODATA_HASH_LINE" "$1" 2>/dev/null)" ]
}

# sha256sum lines, then the stamps, which are taken first: a change while hashing shows later.
geodata_hashes() {
	local file="" stamps=""

	if geodata_stamped "$RUNTIME_CONFIG.geodata"; then cat "$RUNTIME_CONFIG.geodata"; return; fi
	for file in "$XRAY_SHARE_DIR"/*.dat; do
		[ ! -f "$file" ] || sha256sum "$file" || return 1
	done
	[ -z "$stamps" ] || printf '%s\n' "$stamps"
}

# AddRule caches files already read by the core; newly referenced files are safe.
# A missing snapshot is unknown state and must use a restart.
geodata_snapshot() {
	atomic_output "${1:-$RUNTIME_CONFIG.geodata}" geodata_hashes
}

geodata_unchanged() {
	local snapshot="${1:-$RUNTIME_CONFIG.geodata}" stamps=""

	[ -f "$snapshot" ] || return 1
	[ -s "$snapshot" ] && ! geodata_stamped "$snapshot" || return 0
	grep "$GEODATA_HASH_LINE" "$snapshot" | sha256sum -c >/dev/null 2>&1
}

geodata_name_valid() {
	case "$1" in
	'' | .* | -* | *[!A-Za-z0-9._-]*) return 1 ;;
	*.dat) return 0 ;;
	esac
	return 1
}

# A regular file or absent, never a symlink.
geodata_plain() {
	[ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; }
}

# geodata_error <code> <format> [args]: the reason for the caller's failure.
geodata_error() {
	GEODATA_ERROR="$(code_message "$@")"
	return 1
}

geodata_error_report() {
	: "${GEODATA_ERROR:=$(code_message geodata_write 'The geodata update could not be saved. The previous files were kept.')}"
	err "$GEODATA_ERROR"
}

# geodata_ram_free <bytes>: they fit beside the reserve.
geodata_ram_free() {
	! mem_avail || [ "$MEM_AVAIL" -ge $(($1 + RAM_RESERVE_BYTES)) ] || {
		GEODATA_TRANSIENT=1
		geodata_error geodata_ram 'Not enough router memory to check the geodata files. No files were replaced.'
	}
}

# geodata_first_missing <refs-file>: first ref that the candidate set lacks.
geodata_first_missing() {
	local name=""

	while read -r name; do
		[ -n "$name" ] || continue
		[ -f "$GEODATA_TMP_DIR/assets/$name" ] && continue
		printf '%s\n' "$name"
		break
	done <"$1"
}

# geodata_routes <url>: <url>; for a GitHub repo file its jsDelivr twin (or
# the raw twin of a jsDelivr url), for a release asset none; then each
# GITHUB_PROXIES host before the github/raw url (spec 10). Other hosts: <url>.
geodata_routes() {
	local rest="" owner="" repo="" ref="" gh="$1" proxy=""

	printf '%s\n' "$1"
	case "$1" in
	https://raw.githubusercontent.com/*/*/*/?* | https://github.com/*/*/raw/*/?*)
		rest="${1#https://*/}"
		owner="${rest%%/*}" rest="${rest#*/}"
		repo="${rest%%/*}" rest="${rest#*/}"
		case "$1:$rest" in
		https://github.com/*:raw/*) rest="${rest#raw/}" ;;
		https://github.com/*) return 0 ;;
		esac
		case "$rest" in refs/heads/*/?*) rest="${rest#refs/heads/}" ;; esac
		ref="${rest%%/*}"
		printf 'https://cdn.jsdelivr.net/gh/%s/%s@%s/%s\n' "$owner" "$repo" "$ref" "${rest#*/}"
		;;
	https://github.com/*/*/releases/download/*/?* | https://github.com/*/*/releases/latest/download/?*) ;;
	https://cdn.jsdelivr.net/gh/*/*/?*)
		rest="${1#https://cdn.jsdelivr.net/gh/}"
		owner="${rest%%/*}" rest="${rest#*/}"
		repo="${rest%%/*}" ref=HEAD
		case "$repo" in *@?*) ref="${repo#*@}" repo="${repo%%@*}" ;; esac
		gh="https://raw.githubusercontent.com/$owner/$repo/$ref/${rest#*/}"
		printf '%s\n' "$gh"
		;;
	*) return 0 ;;
	esac
	for proxy in $GITHUB_PROXIES; do
		printf 'https://%s/%s\n' "$proxy" "$gh"
	done
}

geodata_fetch() {
	local file="$1" url="$2" tmp="$GEODATA_TMP_DIR/$1" avail="" limit="$GEODATA_MAX_BYTES"
	local route="" error="" fetched=0 rc=0

	case "$url" in
	https://*) ;;
	*)
		GEODATA_ERROR="geodata $file: url is not https"
		return 1
		;;
	esac
	geodata_ram_free 1 || return 1
	if mem_avail; then
		avail=$((MEM_AVAIL - RAM_RESERVE_BYTES))
		[ "$avail" -ge "$limit" ] || limit="$avail"
	fi
	ensure_dir "$GEODATA_TMP_DIR" || return 1
	while read -r route; do
		[ "${GEODATA_NO_FETCH:-0}" = 0 ] || { error=postponed; break; }
		[ "$route" = "$url" ] || warn "geodata $file: $(url_host "$url") unavailable, using $(url_host "$route")"
		if http_fetch "$route" "$tmp" "$limit" geodata 0 </dev/null; then
			fetched=1
			break
		fi
		[ -n "$error" ] || error="$FETCH_ERROR"
	done <<EOF
$(geodata_routes "$url")
EOF
	[ "$fetched" = 1 ] || {
		[ "$error" = too_large ] || GEODATA_TRANSIENT=1
		rm -f "$tmp"
		geodata_error geodata_download "geodata %s: download failed (%s)" "$file" "$error"
		return 1
	}
	geodata_stage_file "$tmp" "$file" || rc=1
	rm -f "$tmp"
	return "$rc"
}

# Staging is tmpfs only. Existing assets are linked, never copied to RAM.
geodata_stage_begin() {
	geodata_recover
	GEODATA_FETCHED=""
	GEODATA_ERROR=""
	GEODATA_TRANSIENT=0
	[ ! -L "$XRAY_SHARE_DIR" ] && ensure_dir "$XRAY_SHARE_DIR" && ensure_dir "$GEODATA_TMP_DIR" || return 1
	rm -rf "$GEODATA_TMP_DIR/assets"
	mkdir "$GEODATA_TMP_DIR/assets" && geodata_stage_links
}

# Link the installed files that the candidate set does not replace.
geodata_stage_links() {
	local path=""

	for path in "$GEODATA_TMP_DIR"/assets/*.dat; do
		[ ! -L "$path" ] || rm -f "$path" || return 1
	done
	for path in "$XRAY_SHARE_DIR"/*.dat; do
		[ ! -f "$path" ] || [ -f "$GEODATA_TMP_DIR/assets/${path##*/}" ] ||
			ln -s "$path" "$GEODATA_TMP_DIR/assets/${path##*/}" || return 1
	done
}

geodata_stage_file() {
	local source="$1" name="$2" size=""

	geodata_name_valid "$name" && [ -f "$source" ] && [ ! -L "$source" ] && geodata_plain "$XRAY_SHARE_DIR/$name" ||
		geodata_error geodata_path 'The geodata file name or path is unsafe. No files were replaced.' || return 1
	size="$(wc -c <"$source" | tr -d ' ')"
	[ "$size" -gt 0 ] && [ "$size" -le "$GEODATA_MAX_BYTES" ] ||
		geodata_error geodata_size 'The geodata file is empty or too large. No files were replaced.' || return 1
	geodata_ram_free "$size" || return 1
	rm -f "$GEODATA_TMP_DIR/assets/$name"
	# Same tmpfs: a hardlink costs no RAM, a copy only across filesystems.
	ln -f "$source" "$GEODATA_TMP_DIR/assets/$name" 2>/dev/null || cp "$source" "$GEODATA_TMP_DIR/assets/$name" || return 1
	case " $GEODATA_FETCHED " in *" $name "*) ;; *) GEODATA_FETCHED="$GEODATA_FETCHED $name" ;; esac
}

# geodata_relinked <previous-profile> <file> <url>: the installed config took the
# provider's <file> from another link, so it may lack what the candidate refers to.
# A file listed twice is relinked only if no record of it has the candidate's link.
# ENVIRON, not -v: awk would read backslashes in the link as escapes.
geodata_relinked() {
	[ -n "$1" ] && [ -f "$1" ] && ! subscription_own_geodata "$2" &&
		f="$2" u="$3" awk '$1 == "geodata" && $2 == ENVIRON["f"] { seen = 1; if ($3 == ENVIRON["u"]) same = 1 } END { exit !(seen && !same) }' "$1"
}

# Fetch the whole candidate set; no active file changes before run -test.
# <previous>: the profile of the installed config that the candidate replaces.
geodata_ensure() {
	[ -z "$GEODATA_FETCHED" ] || return 0
	GEODATA_ERROR=""
	GEODATA_TRANSIENT=0
	geodata_recover
	geodata_want "$1" "${2:-0}" "${3:-}" || return 1
	[ -z "$GEODATA_WANTED" ] || { geodata_stage_begin && geodata_download; } || return 1
	geodata_refs_present "$1"
}

# geodata_want <profile> <force> <previous>: set GEODATA_WANTED.
geodata_want() {
	local file="" url=""

	GEODATA_WANTED=""
	while read -r file url; do
		[ -n "$file" ] || continue
		geodata_name_valid "$file" && [ ! -L "$XRAY_SHARE_DIR/$file" ] ||
			geodata_error geodata_path 'The geodata file name or path is unsafe. No files were replaced.' || return 1
		[ "$2" = 1 ] || [ ! -f "$XRAY_SHARE_DIR/$file" ] || geodata_relinked "$3" "$file" "$url" || continue
		GEODATA_WANTED="${GEODATA_WANTED}$file $url
"
	done <<EOF
$(sed -n 's/^geodata //p' "$1" 2>/dev/null)
EOF
}

# Download GEODATA_WANTED into the stage. Touches only $GEODATA_TMP_DIR: needs no lock.
geodata_download() {
	local file="" url=""

	while read -r file url; do
		[ -z "$file" ] || geodata_fetch "$file" "$url" || return 1
	done <<EOF
$GEODATA_WANTED
EOF
}

geodata_refs_present() {
	local file=""

	while read -r file; do
		[ -n "$file" ] || continue
		geodata_name_valid "$file" && { [ -f "$XRAY_SHARE_DIR/$file" ] || [ -f "$GEODATA_TMP_DIR/assets/$file" ]; } ||
			geodata_error geodata_missing 'config needs %s, but geodata.assets does not provide it' "$file" || return 1
	done <<EOF
$(sed -n 's/^geodata-ref //p' "$1" 2>/dev/null)
EOF
}

# Every file is complete on the flash before its rename, and a rule refers to one
# file only: whatever a power loss leaves, a mix of two working sets works too.
# NAME.old is the replaced file until geodata_settle ok.
geodata_publish() {
	local name="" size=0 free=""

	[ -n "$GEODATA_FETCHED" ] || return 0
	for name in $GEODATA_FETCHED; do
		geodata_plain "$XRAY_SHARE_DIR/$name" || return 1
		size=$((size + $(wc -c <"$GEODATA_TMP_DIR/assets/$name")))
	done
	free="$(df -k "$XRAY_SHARE_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }')"
	is_uint "$free" && [ $(($(uint_norm "$free") * 1024)) -ge $((size + 1048576)) ] ||
		geodata_error geodata_space 'Not enough router storage for the geodata update and backup. No files were replaced.' || return 1
	for name in $GEODATA_FETCHED; do
		rm -f "$XRAY_SHARE_DIR/$name.old" "$XRAY_SHARE_DIR/$name.new"
		[ ! -f "$XRAY_SHARE_DIR/$name" ] || ln "$XRAY_SHARE_DIR/$name" "$XRAY_SHARE_DIR/$name.old" || return 1
		cp "$GEODATA_TMP_DIR/assets/$name" "$XRAY_SHARE_DIR/$name.new" || return 1
	done
	sync
	for name in $GEODATA_FETCHED; do
		mv -f "$XRAY_SHARE_DIR/$name.new" "$XRAY_SHARE_DIR/$name" || return 1
	done
	sync
}

# Remove the copies of an interrupted publication, which would fill the flash.
# Caller holds the runtime lock. The core's own updates use other names (.NAME.dat.*.tmp, .bak).
geodata_recover() {
	# .geodata-transaction: the journal of older versions.
	rm -f "$XRAY_SHARE_DIR"/*.dat.new "$XRAY_SHARE_DIR"/*.dat.old \
		"$GEODATA_MANUAL_FILE.new" "$GEODATA_MANUAL_FILE.old" "$XRAY_SHARE_DIR"/.geodata-transaction*
}

# A file that replaced nothing stays: the next start prunes it.
geodata_restore() {
	local path=""

	for path in "$XRAY_SHARE_DIR"/*.dat.old "$GEODATA_MANUAL_FILE.old"; do
		[ ! -f "$path" ] || mv -f "$path" "${path%.old}" || :
	done
}

# geodata_settle ok|err|hold. hold: the replaced files stay until
# geodata_settle ok or geodata_install_rollback.
geodata_settle() {
	[ "$1" != err ] || geodata_restore
	[ "$1" = hold ] || geodata_recover
	GEODATA_FETCHED=""
	rm -rf "$GEODATA_TMP_DIR/assets"
}

# config_install failed after geodata_settle hold: the previous config gets its
# files back. A core that restarted on the new files reads the old ones again.
geodata_install_rollback() {
	set -- "$XRAY_SHARE_DIR"/*.dat.old
	[ -f "$1" ] || return 0
	geodata_settle err
	# A core that is not ready yet reloads by itself: its supervisor waits for this lock.
	! service_live || geodata_unchanged || core_restart || :
}

# geodata_prune <profile>...: remove files that no profile and no upload names.
# A missing or unreadable profile cannot prove a file is unused.
geodata_prune() {
	local path="" name="" profile="" used=""

	for profile in "$@"; do
		[ -s "$profile" ] || return 0
	done
	used="$(sed -En 's/^geodata(-ref)? ([^ ]*).*/\2/p' "$@" && { [ ! -e "$GEODATA_MANUAL_FILE" ] || cat "$GEODATA_MANUAL_FILE"; })" || return 0
	for path in "$XRAY_SHARE_DIR"/*.dat; do
		name="${path##*/}"
		{ [ -f "$path" ] && [ ! -L "$path" ] && geodata_name_valid "$name"; } || continue
		case "
$used
" in *"
$name
"*) ;; *) rm -f "$path" ;; esac
	done
}

# CLI/job boundary: [--force] | --file F --name N.
geodata_args_valid() {
	case "$#:${1:-}:${3:-}" in
	0:: | 1:--force:) return 0 ;;
	4:--file:--name) upload_path_allowed /tmp/ "$2" && geodata_name_valid "$4" ;;
	*) return 1 ;;
	esac
}

# The config that the saved settings give now, and its profile.
geodata_candidate() {
	local candidate="$PKG_TMP_DIR/geodata-check.json"

	if [ -f "$XRAY_CONFIG" ]; then
		xray_config_generate "$XRAY_CONFIG" "$candidate" || return 2
	else
		: >"$candidate.profile"
	fi
}

geodata_rejected() {
	geodata_error geodata_check 'The router core rejected the geodata files with your settings. No files were replaced.'
}

geodata_refs() {
	[ ! -f "$1" ] || xraywrt-json geodata-refs "$1" || geodata_rejected
}

# geodata_test <config> <missing file>: let the core read the candidate set, once it is complete.
geodata_test() {
	[ -x "$XRAY_BIN" ] && [ -f "$1" ] && [ -z "$2" ] || return 0
	xray_config_test_run "$1" "$XRAY_BIN" "$GEODATA_TMP_DIR/assets" && return 0
	[ "$?" != 137 ] || geodata_error config_test_oom "Not enough memory to check the configuration" || return 1
	geodata_rejected
}

geodata_result() {
	xraywrt-json build object --argjson warnings "$(printf '%s\n' "$1" | sed '/^$/d' | xraywrt-json lines)"
}

# geodata_apply [manual-name]: publish the staged set. Caller holds the runtime lock.
# Test both pending settings and the accepted runtime against the candidate set.
# An installed core always tests the candidate, so a reference the walker
# (geo_walk) does not list is still checked. Prune, the restart and the
# "unverified" warning depend on the walker.
geodata_apply() {
	local manual="${1:-}" candidate="$PKG_TMP_DIR/geodata-check.json" live="" name="" used=0 live_used=0 warning="" missing="" live_missing=""

	! service_running || live="$RUNTIME_CONFIG"
	geodata_candidate || return
	if [ -z "$manual" ]; then
		[ "$(sed -n '/^geodata /p' "$candidate.profile")" = "$GEODATA_LINKS" ] ||
			geodata_error geodata_changed 'The settings changed during the download. No rule database was changed. Press "Update rule databases" again.' || return 1
		geodata_refs_present "$candidate.profile" || return 1
		[ -n "$GEODATA_FETCHED" ] || { geodata_result ""; return; }
		geodata_stage_links || return 1
	fi
	sed -n 's/^geodata-ref //p' "$candidate.profile" >"$candidate.pending-refs" && geodata_refs "$live" >"$candidate.live-refs" || return 1
	for name in $GEODATA_FETCHED; do
		if grep -qxF -e "$name" "$candidate.live-refs"; then
			used=1 live_used=1
		elif grep -qxF -e "$name" "$candidate.pending-refs"; then
			used=1
		else
			warning="$(code_message geodata_unverified 'These files are not used by the current settings, so they cannot be checked now. They will be checked when settings start using them.')"
		fi
	done
	missing="$(geodata_first_missing "$candidate.pending-refs")"
	live_missing="$(geodata_first_missing "$candidate.live-refs")"
	if [ -n "$manual" ] && [ "$used" = 1 ] && [ -n "$missing$live_missing" ]; then
		warning="$(code_message geodata_incomplete '%s saved. %s is still missing; upload it to finish.' "$manual" "${missing:-$live_missing}")"
	fi
	geodata_test "$candidate" "$missing" || return 1
	# The same bytes need no second run when the pending config is the live one.
	cmp -s "$candidate" "$live" || geodata_test "$live" "$live_missing" || return 1
	if [ -n "$manual" ]; then
		{ [ ! -f "$GEODATA_MANUAL_FILE" ] || cat "$GEODATA_MANUAL_FILE"; printf '%s\n' "$manual"; } |
			awk '!seen[$0]++' >"$GEODATA_TMP_DIR/assets/.manual" || return 1
		GEODATA_FETCHED="$GEODATA_FETCHED .manual"
	fi
	geodata_publish || return 1
	# Invalidate both caches before attempting a restart, including rollback.
	rm -f "$CONFIG_TESTED_FILE" "$RUNTIME_CONFIG.geodata"
	# A core that is not ready yet (crashed and respawned) must not be asked: its
	# supervisor waits for this lock, then reloads because the snapshot is gone.
	if [ "$live_used" = 1 ] && [ -z "$live_missing" ] && service_live && ! core_restart; then
		geodata_settle err
		core_restart || :
		geodata_error geodata_restart 'The new geodata could not be applied. The previous files were restored.'
		return 1
	fi
	geodata_settle ok && geodata_result "$warning"
}

# geodata_step <function> [args]: one part of an update under the runtime lock.
# A failure undoes the attempt before it is reported; status 2: already reported.
geodata_step() {
	local rc=0

	"$@" || rc=$?
	rm -f "$PKG_TMP_DIR"/geodata-check.json*
	[ "$rc" != 0 ] || return 0
	geodata_settle err
	[ "$rc" = 2 ] || geodata_error_report
	return 1
}

# geodata-update [--force] | --file F --name N. The job slot allows one at a time.
# The download runs without the runtime lock, in a directory that no Start or Save uses.
geodata_update() {
	local rc=0 GEODATA_TMP_DIR="$GEODATA_TMP_DIR"

	if [ "${1:-}" = --file ]; then
		geodata_install_file "$2" "$4"
		return
	fi
	GEODATA_TMP_DIR="$GEODATA_TMP_DIR.update"
	if ! with_lock geodata_step geodata_update_begin "${1:+1}"; then
		rc=1
	elif ! geodata_download; then
		geodata_error_report
		rc=1
	else
		# A Save may hold the lock for its own download: do not lose this one.
		RUNTIME_LOCK_TIMEOUT=600 with_lock geodata_step geodata_update_finish || rc=1
	fi
	rm -rf "$GEODATA_TMP_DIR"
	GEODATA_FETCHED=""
	return "$rc"
}

geodata_update_begin() {
	local profile="$PKG_TMP_DIR/geodata-check.json.profile"

	settings_load && ensure_dir "$PKG_TMP_DIR" || return 2
	geodata_stage_begin || return 1
	# geodata_update_finish builds the config again and logs its warnings.
	XRAYWRT_QUIET=1 geodata_candidate || return
	GEODATA_LINKS="$(sed -n '/^geodata /p' "$profile")"
	geodata_want "$profile" "$1" ""
}

geodata_update_finish() {
	settings_load || return 2
	geodata_recover
	geodata_apply || return
	set -- "$PKG_TMP_DIR/geodata-check.json.profile"
	! service_running || set -- "$@" "$RUNTIME_CONFIG.profile"
	geodata_prune "$@"
}

# The uploaded file (up to 64 MB of RAM in /tmp) is removed on every exit path.
geodata_install_file() {
	local rc=0

	with_lock geodata_step geodata_install_uploaded "$@" || rc=1
	! upload_path_allowed /tmp/xraywrt-geodata. "$1" || rm -f "$1"
	return "$rc"
}

geodata_install_uploaded() {
	settings_load || return 2
	! provider_locked geodata || geodata_error geodata_locked 'This subscription does not allow personal rule databases.' || return 1
	geodata_stage_begin && geodata_stage_file "$1" "$2" && geodata_apply "$2"
}
