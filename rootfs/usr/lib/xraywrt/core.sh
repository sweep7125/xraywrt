#!/bin/ash

# XrayWRT core install/update from its release package.
# The candidate is checked in a RAM stage (on flash when RAM is short) before
# the installed core is touched.

# OpenWrt package architecture (DISTRIB_ARCH, e.g. aarch64_cortex-a53).
openwrt_arch() {
	sed -n "s/^DISTRIB_ARCH='\([^']*\)'/\1/p" "$OPENWRT_RELEASE_FILE" 2>/dev/null | head -n 1
}

# Version from the first line of `xray version` on stdin: "<name> x.y.z (Xray ..."
# (core 0.29+) or "Xray <version> ... <name>-x.y.z" (older cores); with
# plain=1 an upstream "Xray <version> ..." line gives <version>.
core_version_parse() {
	awk -v plain="${1:-}" 'NR == 1 {
		if ($1 ~ /^[a-z]+$/ && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ && $3 == "(Xray") { print $2; exit }
		if ($1 != "Xray") exit
		for (i = 3; i <= NF; i++) if ($i ~ /^[a-z]+-[0-9]+\.[0-9]+\.[0-9]+$/) { sub(/^[a-z]+-/, "", $i); print $i; exit }
		if (plain) print $2
		exit
	}'
}

# Xray version of a binary: `<bin> version` exits 0 and its first line is
# parsed by core_version_parse. Only the installed core's answer is cached: line 1
# the version, line 2 the file's inode, size and ctime (apk keeps the packaged
# mtime, so a replaced core can be older than the cache).
core_version() {
	local binary="${1:-$XRAY_BIN}" out="" version="" stamp=""

	[ -x "$binary" ] || return 1
	if [ "$binary" = "$XRAY_BIN" ]; then
		stamp="$(ls -lic --full-time "$binary" 2>/dev/null)"
		if [ -n "$stamp" ] && [ -f "$CORE_VERSION_CACHE" ] &&
			{ IFS= read -r version && IFS= read -r out; } 2>/dev/null <"$CORE_VERSION_CACHE" && [ "$out" = "$stamp" ]; then
			printf '%s\n' "$version"
			return 0
		fi
	fi
	out="$("$binary" version 2>/dev/null)" || return 1
	version="$(printf '%s\n' "$out" | core_version_parse 1)"
	is_valid_core_tag "$version" || return 1
	if [ "$binary" = "$XRAY_BIN" ]; then
		ensure_dir "$PKG_STATE_DIR" && atomic_write "$CORE_VERSION_CACHE" "$version
$stamp"
	fi
	printf '%s\n' "$version"
}

# The marker (<name> x.y.z, or <name>-x.y.z in field 3+ of the first line) identifies the core's compatibility, not the publisher of a local file.
core_pkg_version() {
	local out="" version=""

	out="$("$1" version 2>/dev/null)" || return 1
	version="$(printf '%s\n' "$out" | core_version_parse)"
	[ -n "$version" ] || return 1
	printf '%s\n' "$version"
}

core_version_json() {
	local version=""

	core_package_installed && version="$(core_version)"
	xraywrt-json build version --arg v "$version"
}

# core_fetch_verified <url> <out> <limit> <sha256> [size] [label]: <url> over
# github_routes (spec 4.1); every body must match sha256 (and size), a
# rejected one is removed. CORE_FETCH_ERROR: the first route's error, a
# FETCH_ERROR, size or sha256.
core_fetch_verified() {
	local url="" error="" name=""
	name="$(printf '%s\n' "$1" | head -1)"
	name="${name##*/}"

	CORE_FETCH_ERROR=""
	while read -r url; do
		if ! http_fetch "$url" "$2" "$3" core 0 </dev/null; then
			error="$FETCH_ERROR"
		elif [ -n "${5:-}" ] && [ "$(wc -c <"$2" | tr -d ' ')" != "$5" ]; then
			error=size
		elif [ "$(sha256sum "$2" | cut -d' ' -f1)" != "$4" ]; then
			error=sha256
		else
			log "${6:-Core} update: $name from $(url_host "$url")"
			return 0
		fi
		rm -f "$2"
		warn "${6:-Core} update: $name from $(url_host "$url"): $error"
		[ -n "$CORE_FETCH_ERROR" ] || CORE_FETCH_ERROR="$error"
	done <<EOF
$(github_routes "$1")
EOF
	return 1
}

# The manifest has no size: cap the download to available RAM minus the reserve.
core_asset_fetch() {
	local out="$CORE_TMP_DIR/${1:-xray}" avail="" limit="$CORE_ASSET_MAX_BYTES"

	CORE_ERROR=""
	mem_avail || {
		CORE_ERROR="cannot check free RAM"
		return 1
	}
	avail=$((MEM_AVAIL - RAM_RESERVE_BYTES))
	if [ "$avail" -le 0 ]; then
		CORE_ERROR="$(code_message core_ram "not enough RAM: need %s MiB, available %s MiB" "$(((RAM_RESERVE_BYTES + 1048575) / 1048576))" "$(((avail + RAM_RESERVE_BYTES) / 1048576))")"
		return 1
	fi
	[ "$avail" -ge "$limit" ] || limit="$avail"
	ensure_dir "$CORE_TMP_DIR" || return 1
	core_fetch_verified "$CORE_URL" "$out" "$limit" "$CORE_SHA256" && return 0
	case "$CORE_FETCH_ERROR" in
	sha256) CORE_ERROR="$(code_message core_damaged "sha256 mismatch")" ;;
	too_large)
		if [ "$limit" -lt "$CORE_ASSET_MAX_BYTES" ]; then
			CORE_ERROR="not enough RAM for $CORE_ASSET"
		else
			CORE_ERROR="asset $CORE_ASSET is too large (limit $CORE_ASSET_MAX_BYTES)"
		fi
		;;
	*) CORE_ERROR="$(code_message core_download "%s" "download failed ($CORE_FETCH_ERROR)")" ;;
	esac
	return 1
}

core_free_kb() {
	df -k "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

core_fail() {
	CORE_ERROR="$*"
	err "Core update: $*"
	rm -rf "$CORE_TMP_DIR" "$CORE_FLASH_STAGE_DIR" "$XRAY_BIN.new" "$XRAY_BIN.old"
	return 1
}

# Service control of the low-flash path. Runs under core.flock only: the
# init script takes the runtime lock itself.
core_service_stop() {
	XRAYWRT_UPDATE_CONTROL=1 /etc/init.d/xraywrt stop 9>&- >/dev/null 2>&1
}

core_service_start() {
	[ ! -f "$USER_STOP_FILE" ] || return 0
	# A stale start error must not end the wait early.
	rm -f "$LAST_ERROR_FILE"
	XRAYWRT_UPDATE_CONTROL=1 /etc/init.d/xraywrt start 9>&- >/dev/null 2>&1 || return 1
	core_wait_ready
}

# Ready = run_service applied the policy to a live core (spec 9.1 waits
# 30 s for the ports); a recorded start error ends the wait at once.
core_wait_ready() {
	local i=0

	while ! service_ready; do
		[ ! -f "$USER_STOP_FILE" ] || return 0
		[ ! -s "$LAST_ERROR_FILE" ] && [ "$i" -lt "$CORE_READY_WAIT" ] || return 1
		sleep 1
		i=$((i + 1))
	done
}

# Field list ($1, e.g. source:channel:tag) of core.json, ':'-joined; empty
# fields without the file.
core_json_get() {
	if [ -f "$CORE_JSON_FILE" ]; then
		xraywrt-json get "$1" empty "$CORE_JSON_FILE" 2>/dev/null
	else
		printf '%s\n' "$1" | tr -cd :
		echo
	fi
}

# Router-only base config for `run -test` while there is no config.json.
# shortcut: fixed API, tunnel and freedom JSON, not the generator's router sections
# (the generator needs provider outbounds); upgrade if the spec names a source.
core_base_config_write() {
	printf '{"api":{"tag":"api","listen":"%s,0600","services":["StatsService"]},"inbounds":[{"listen":"127.0.0.1","port":%s,"protocol":"tunnel","settings":{"network":"tcp,udp"}}],"outbounds":[{"protocol":"freedom"}]}\n' "$XRAY_API_SOCKET" "$XRAY_DNS_PORT" >"$1"
}

# A package candidate must accept the current runtime before publication.
core_candidate_test() {
	local test_config="$CORE_TMP_DIR/test.json" out="" ref="" rc=2

	# A config the generator rejects (exit 2) says nothing about the candidate and
	# runs with neither core: it falls to the base config below.
	if [ -f "$XRAY_CONFIG" ] && settings_require && { xray_config_generate "$XRAY_CONFIG" "$test_config" 2>"$test_config.err" || { rc=$?; false; }; }; then
		# Geodata missing from share/ (reinstall after uninstall) is fetched at
		# service start; it must not block the core: test the base config then.
		while read -r ref; do
			[ -z "$ref" ] || [ -f "$XRAY_SHARE_DIR/$ref" ] && continue
			core_base_config_write "$test_config" || { CORE_ERROR="cannot write test config"; return 1; }
			break
		done <<EOF
$(sed -n 's/^geodata-ref //p' "$test_config.profile")
EOF
	elif [ "$rc" != 2 ]; then
		# Any other failure (killed, /tmp full, no WAN DNS yet) is temporary: refuse.
		CORE_ERROR="cannot generate the runtime config: $(awk 'NF { l = $0 } END { sub(/^Error: /, "", l); print l }' "$test_config.err")"
		return 1
	else
		core_base_config_write "$test_config" || { CORE_ERROR="cannot write test config"; return 1; }
	fi
	out="$(XRAY_LOCATION_ASSET="$XRAY_SHARE_DIR" "$1" run -test -c "$test_config" 2>&1)" || {
		CORE_ERROR="$(code_message core_config "new core rejects the current config: %s" "$(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')")"
		return 1
	}
}

# core_update [--no-rollback]: validate the package before replacing the core.
core_update() {
	local rollback=1

	CORE_ERROR=""
	while [ $# -ge 1 ]; do
		case "$1" in
		--no-rollback) rollback=0 ;;
		*) break ;;
		esac
		shift
	done
	[ $# -eq 0 ] ||
		core_fail "usage: core-update [--no-rollback]" || return 1
	rm -rf "$CORE_TMP_DIR" "$CORE_FLASH_STAGE_DIR" "$XRAY_BIN.new" "$XRAY_BIN.old"
	ensure_dir "$CORE_TMP_DIR" || core_fail "cannot create $CORE_TMP_DIR" || return 1
	core_pkg_update "$rollback"
}

core_pkg_resolve() {
	local meta=""
	meta="$(xraywrt-json update-asset "$UPDATE_MANIFEST" core "$(openwrt_arch)")" || return 1
	CORE_SHA256="$(printf '%s\n' "$meta" | head -1)"
	CORE_URL="$(printf '%s\n' "$meta" | tail -n +2)"
	CORE_ASSET="$(printf '%s\n' "$CORE_URL" | head -1)"
	CORE_ASSET="${CORE_ASSET##*/}"
	CORE_PKG_VERSION="$UPDATE_CORE"
	CORE_TAG="v${UPDATE_CORE%-r*}"
}

# core_pkg_old_fetch [flash-spare] [estimate]: the installed package's .apk by
# tag/asset from core.json into CORE_OLD_APK, verified by its sha256 (spec 4.5
# rollback). RAM first (MemAvailable > size + 16 MiB), else $CORE_FLASH_STAGE_DIR
# when <flash-spare> bytes exceed the size. Sets CORE_OLD_ERROR on failure.
core_pkg_old_fetch() {
	local fields="" urls="" source="" tag="" asset="" sha="" size="" repo="" recorded="" installed="" limit="" spare="${1:-0}" need="${2:-0}" room=0

	CORE_OLD_ERROR="" CORE_OLD_APK="$CORE_TMP_DIR/old.apk"
	fields="$(core_json_get source:tag:asset:sha256:size:version)"
	source="${fields%%:*}" fields="${fields#*:}"
	tag="${fields%%:*}" fields="${fields#*:}"
	asset="${fields%%:*}" fields="${fields#*:}"
	sha="${fields%%:*}" fields="${fields#*:}"
	size="${fields%%:*}" recorded="${fields#*:}"
	if [ -f "$CORE_JSON_FILE" ]; then
		urls="$(xraywrt-json get urls empty "$CORE_JSON_FILE")" || return 1
	fi
	if [ -z "$urls" ]; then
		case "$asset" in "${CORE_PACKAGE}_"*.apk) ;; *) asset="" ;; esac
	fi
	case "$asset" in *[!A-Za-z0-9._+-]*) asset="" ;; esac
	if ! { [ "$source" = package ] && is_valid_core_tag "$tag" && [ -n "$asset" ] && is_sha256_hex "$sha" && { [ -z "$size" ] || is_uint "$size"; }; }; then
		CORE_OLD_ERROR="core.json does not name the installed package for a rollback"
		return 1
	fi
	if ! installed="$(pkg_version "$CORE_PACKAGE")" || [ -z "$installed" ] || [ "$installed" != "$recorded" ]; then
		CORE_OLD_ERROR="core.json does not match the installed package for a rollback"
		return 1
	fi
	repo="$(xraywrt-json core-repo "$CORE_JSON_FILE" 2>/dev/null)" || repo=""
	case "$repo" in "$XRAYWRT_RELEASE_REPO" | "$XRAYWRT_CORE_RELEASE_REPO") ;; *)
		CORE_OLD_ERROR="core.json has an invalid rollback repository"
		return 1 ;; esac
	# An adopted package has no recorded size: <estimate> (the new package's size) chooses RAM or flash.
	[ -z "$size" ] || size="$(uint_norm "$size")" need="$size"
	mem_avail && room=$((MEM_AVAIL - RAM_RESERVE_BYTES))
	if [ "$room" -le "$need" ]; then
		[ "$spare" -gt "$need" ] || {
			CORE_OLD_ERROR="not enough RAM or flash for the rollback copy $asset ($(((need + 1048575) / 1048576)) MiB)"
			return 1
		}
		room="$spare" CORE_OLD_APK="$CORE_FLASH_STAGE_DIR/old.apk"
		ensure_dir "$CORE_FLASH_STAGE_DIR" || {
			CORE_OLD_ERROR="cannot create $CORE_FLASH_STAGE_DIR"
			return 1
		}
	fi
	# Without a recorded size the copy is capped like core_asset_fetch.
	[ "$room" -le "$CORE_ASSET_MAX_BYTES" ] || room="$CORE_ASSET_MAX_BYTES"
	limit="$room"
	[ -z "$size" ] || limit="$size"
	core_fetch_verified "${urls:-https://github.com/$repo/releases/download/$tag/$asset}" "$CORE_OLD_APK" "$limit" "$sha" "$size" || {
		case "$CORE_FETCH_ERROR" in
		sha256 | size) CORE_OLD_ERROR="the downloaded rollback package $asset does not match core.json" ;;
		*) CORE_OLD_ERROR="cannot download the installed package $asset for a rollback ($CORE_FETCH_ERROR)" ;;
		esac
		return 1
	}
}

# core_pkg_restore <start>: remove the new package, put the previous core
# back from the old .apk and start it when
# <start>=1. Appends the outcome to CORE_ERROR.
core_pkg_restore() {
	local start="$1"

	! core_package_installed || pkg_remove "$CORE_PACKAGE" >/dev/null 2>&1
	pkg_install_file "$CORE_OLD_APK" >/dev/null 2>&1 || {
		CORE_ERROR="$(code_message core_restore_failed "%s; the previous core could not be restored, run core-update again" "${CORE_ERROR% \[E:*}")"
		return 1
	}
	rm -f "$CORE_VERSION_CACHE"
	if [ "$start" = 1 ] && ! core_service_start; then
		CORE_ERROR="$(code_message core_restore_unready "%s; previous core restored, but it did not start either" "${CORE_ERROR% \[E:*}")"
		return 1
	fi
	CORE_ERROR="$(code_message core_restored "%s, previous core restored" "${CORE_ERROR% \[E:*}")"
}

# One line of a package-manager error output.
core_apk_text() {
	printf '%s\n' "$1" | awk 'NF { $1 = $1; s = s (s == "" ? "" : " ") $0 } END { print s }'
}

# core_json_record <package-file-size|null>: remember the release package that is
# installed; the next update takes its rollback copy from this record.
core_json_record() {
	local record=""

	record="$(xraywrt-json build object --arg tag "$CORE_TAG" \
		--arg urls "$CORE_URL" --arg asset "$CORE_ASSET" --arg sha256 "$CORE_SHA256" --argjson size "$1" \
		--arg version "$CORE_PKG_VERSION" --arg repo "$XRAYWRT_CORE_RELEASE_REPO" --arg source package --argjson installed_at "$(date +%s)")" || return 1
	ensure_dir "${CORE_JSON_FILE%/*}" && atomic_write "$CORE_JSON_FILE" "$record"
}

# core_pkg_update <rollback>: install or update the xraywrt-core package
# (spec 4.5). Normal path: apk add over the old package. Tight flash (room
# only without the old package, or with the rollback copy on flash): the old
# .apk is the rollback, apk del first. The service restarts here and must become ready.
core_pkg_update() {
	local rollback="$1" candidate_version="" new="$CORE_TMP_DIR/new.apk" size="" free="" old_size=0 tight=0 had_pkg=0 installed="" same=0 was_running=0 out=""

	core_pkg_resolve || core_fail "$CORE_ERROR" || return 1
	core_package_installed && had_pkg=1
	installed="$(pkg_version "$CORE_PACKAGE")" || core_fail "cannot read installed core version" || return 1
	[ "$installed" = "$CORE_PKG_VERSION" ] && same=1
	if [ "$same" = 1 ] && [ -x "$XRAY_BIN" ]; then
		# Adopting the installed package downloads nothing, so its size stays unknown.
		[ -f "$CORE_JSON_FILE" ] || core_json_record null ||
			core_fail "cannot write $CORE_JSON_FILE" || return 1
		rm -rf "$CORE_TMP_DIR"
		return 0
	fi
	core_asset_fetch new.apk || core_fail "$CORE_ERROR" || return 1
	pkg_file_matches "$new" "$CORE_PACKAGE" "$CORE_PKG_VERSION" || core_fail "core package does not match $CORE_PACKAGE $CORE_PKG_VERSION" || return 1
	size="$(pkg_file_installed_size "$new")"
	is_uint "$size" || core_fail "cannot read installed-size of $CORE_ASSET" || return 1
	size="$(uint_norm "$size")"
	# apk extract is available on supported OpenWrt; never execute package scripts in staging.
	# Short of RAM, the candidate is unpacked on flash; the core's test run still needs the reserve.
	local stage="$CORE_TMP_DIR/candidate"
	if ! { mem_avail && [ "$MEM_AVAIL" -gt $((size + RAM_RESERVE_BYTES)) ]; }; then
		# Flash cannot help when even the reserve is missing.
		{ mem_avail && [ "$MEM_AVAIL" -gt "$RAM_RESERVE_BYTES" ]; } ||
			core_fail "$(code_message core_check_ram "not enough RAM to check the core: need %s MiB" "$(((RAM_RESERVE_BYTES + 1048575) / 1048576))")" || return 1
		free="$(core_free_kb "${CORE_FLASH_STAGE_DIR%/*}")"
		is_uint "$free" && [ $(($(uint_norm "$free") * 1024)) -ge $((size + 4194304)) ] ||
			core_fail "$(code_message core_check_space "not enough RAM or flash to check the core: need %s MiB of RAM or %s MiB of flash" "$(((size + RAM_RESERVE_BYTES + 1048575) / 1048576))" "$(((size + 4194304 + 1048575) / 1048576))")" || return 1
		stage="$CORE_FLASH_STAGE_DIR/candidate"
	fi
	local candidate="$stage/opt/xraywrt/bin/xray"
	mkdir -p "$stage" &&
		pkg_file_extract "$new" "$stage" >/dev/null 2>&1 ||
		core_fail "cannot extract the core candidate package" || return 1
	candidate_version="$(core_pkg_version "$candidate")" || core_fail "$(code_message core_binary "new binary is not a runnable XrayWRT core")" || return 1
	[ "$candidate_version" = "${CORE_PKG_VERSION%-r*}" ] || core_fail "core candidate version does not match the release package version" || return 1
	core_candidate_test "$candidate" || core_fail "$CORE_ERROR" || return 1
	rm -rf "$stage"
	ensure_dir "${XRAY_BIN%/*}" || core_fail "cannot create ${XRAY_BIN%/*}" || return 1
	free="$(core_free_kb "${XRAY_BIN%/*}")"
	is_uint "$free" || core_fail "cannot check free space" || return 1
	free="$(uint_norm "$free")"
	[ -f "$XRAY_BIN" ] && old_size="$(wc -c <"$XRAY_BIN" | tr -d ' ')"
	if [ $((free * 1024)) -lt $((size + 4194304)) ]; then
		[ $((free * 1024 + old_size)) -ge $((size + 4194304)) ] ||
			core_fail "$(code_message core_flash "not enough flash: need %s MiB, free %s MiB" "$(((size + 4194304 + 1048575) / 1048576))" "$((free / 1024))")" || return 1
		tight=1
	fi
	# apk add of an installed version does not repair missing files.
	[ "$same" = 0 ] || tight=1
	if [ "$rollback" = 1 ] && [ "$had_pkg" = 1 ]; then
		if [ "$same" = 1 ]; then
			CORE_OLD_APK="$CORE_TMP_DIR/old.apk"
			ln "$new" "$CORE_OLD_APK" || core_fail "cannot stage the repair rollback package" || return 1
		else
			# Flash for a copy: what a tight install leaves; a copy that leaves less than a normal install needs makes it tight.
			if core_pkg_old_fetch $((free * 1024 + old_size - size - 4194304)) "$(wc -c <"$new" | tr -d ' ')"; then
				[ "$CORE_OLD_APK" = "$CORE_TMP_DIR/old.apk" ] ||
					[ $((free * 1024 - $(wc -c <"$CORE_OLD_APK"))) -ge $((size + 4194304)) ] || tight=1
			else
				[ "${rollback_optional:-false}" = true ] ||
					core_fail "$CORE_OLD_ERROR; --no-rollback installs without it" || return 1
				warn "Core update: $CORE_OLD_ERROR; installing without a rollback copy"
				core_warning="$(code_message core_no_backup 'The core was updated without a backup copy of the previous one.')"
				rollback=0
			fi
		fi
	fi
	service_running && was_running=1
	if [ "$tight" = 1 ]; then
		warn "Core update: the service stops while the package is replaced"
		[ "$was_running" = 0 ] || core_service_stop
		if [ "$had_pkg" = 1 ] && ! pkg_remove "$CORE_PACKAGE" >/dev/null 2>&1; then
			CORE_ERROR="cannot remove the old $CORE_PACKAGE package"
			if [ "$was_running" = 1 ] && ! core_service_start; then
				CORE_ERROR="$(code_message core_restart_failed "%s; could not restart the current core" "$CORE_ERROR")"
			fi
			core_fail "$CORE_ERROR"
			return 1
		fi
	fi
	rm -f "$CORE_VERSION_CACHE"
	local install_failed=0 actual=""
	out="$(pkg_install_file "$new" 2>&1 >/dev/null)" || install_failed=1
	actual="$(pkg_version "$CORE_PACKAGE")" || actual=""
	if [ "$install_failed" = 1 ]; then
		# apk can report a post-install failure after replacing the package.
		[ "$actual" != "$CORE_PKG_VERSION" ] || pkg_space_error "$out" || UPDATE_FAILED=core
	elif [ "$actual" != "$CORE_PKG_VERSION" ] || [ "$(core_pkg_version "$XRAY_BIN")" != "$candidate_version" ]; then
		UPDATE_FAILED=core
		install_failed=1
		out="installed core version does not match the validated candidate"
	fi
	if [ "$install_failed" = 1 ]; then
		CORE_ERROR="cannot install $CORE_ASSET: $(core_apk_text "$out")"
		if [ "$rollback" = 1 ] && [ "$had_pkg" = 1 ]; then
			[ "$was_running" = 0 ] || core_service_stop
			core_pkg_restore "$was_running"
		elif [ "$had_pkg" = 1 ] && [ "$tight" = 1 ]; then
			CORE_ERROR="$(code_message core_removed "%s; the old core was removed (--no-rollback), install a core again" "${CORE_ERROR% \[E:*}")"
		fi
		core_fail "$CORE_ERROR"
		return 1
	fi
	# A service started during installation may still be using the old binary.
	service_running && was_running=1
	# Stop pressed during the install: the user's Stop wins over the restart.
	[ ! -f "$USER_STOP_FILE" ] || was_running=0
	if [ "$was_running" = 1 ]; then
		[ "$tight" = 1 ] || core_service_stop
		if ! core_service_start; then
			UPDATE_FAILED=core
			CORE_ERROR="new core failed to start"
			if [ "$rollback" = 1 ] && [ "$had_pkg" = 1 ]; then
				core_service_stop
				core_pkg_restore 1
				core_fail "$CORE_ERROR"
				return 1
			fi
			CORE_ERROR="$(code_message core_no_rollback "%s; no rollback copy (--no-rollback)" "${CORE_ERROR% \[E:*}")"
		fi
	fi
	core_json_record "$(wc -c <"$new" | tr -d ' ')" || warn "Core update: cannot write $CORE_JSON_FILE"
	rm -rf "$CORE_TMP_DIR" "$CORE_FLASH_STAGE_DIR"
	if [ -n "$CORE_ERROR" ]; then
		err "Core update: $CORE_ERROR"
		return 1
	fi
	log "Core updated: package $CORE_PACKAGE $CORE_PKG_VERSION from $XRAYWRT_CORE_RELEASE_REPO@$CORE_TAG"
}

# The explicit no-rollback option is CLI-only.
core_args_valid() {
	[ $# -eq 0 ] || { [ $# -eq 1 ] && [ "$1" = --no-rollback ]; }
}

# fd 7 on core.flock keeps a second core update or check out; the runtime
# lock is not taken (the download can take minutes).
core_lock() {
	ensure_dir "$PKG_STATE_DIR" || return 1
	command exec 7>>"$PKG_STATE_DIR/core.flock" || return 1
	flock -n 7 && return 0
	exec 7>&-
	err_code core_busy "Another core update is running"
	xraywrt-json build object --argjson updated false --arg version "$(core_version)" \
		--arg error "$(code_message core_busy "Another core update is running")" --argjson restarted false
	return 1
}

# Spec 4.5: read the apk database, no package-manager process (status polls it).
core_package_installed() {
	pkg_installed_names | grep -qxF "$CORE_PACKAGE"
}
