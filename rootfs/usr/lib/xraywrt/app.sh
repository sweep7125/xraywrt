#!/bin/ash

# Rollback uses the signed assets saved when the installed version was current.
app_fetch() {
	local dir="$1" manifest="$2" package="$3" version="$4" meta="" sha="" urls=""

	mkdir -p "$dir" || return 1
	meta="$(xraywrt-json update-asset "$manifest" app "$package")" || return 1
	sha="$(printf '%s\n' "$meta" | head -1)"
	urls="$(printf '%s\n' "$meta" | tail -n +2)"
	core_fetch_verified "$urls" "$dir/$package.apk" 4194304 "$sha" '' App || {
		err "Cannot download $package ($CORE_FETCH_ERROR)"; return 1
	}
	pkg_file_matches "$dir/$package.apk" "$package" "$version" || { err "Package does not match $package $version"; return 1; }
}

app_clear_cache() {
	rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || true
	rm -rf /tmp/luci-modulecache 2>/dev/null || true
}

app_install() {
	local dir="$1" output=""

	if ! output="$(pkg_install_file "$dir"/*.apk 7>&- 2>&1)"; then
		app_install_error="$output"
		# preinst armed the marker for a postinst that did not run.
		rm -f "$SKIP_START_FILE"
		if pkg_busy_error "$output"; then err_code pkg_busy 'another installation is running, nothing was installed'
		else err "Cannot install app: $(core_apk_text "$output")"; fi
		return 1
	fi
	app_clear_cache
}

app_versions_match() {
	local actual=""

	actual="$(pkg_version luci-app-xraywrt)" && [ "$actual" = "$1" ] &&
		actual="$(pkg_version luci-i18n-xraywrt-ru)" && [ "$actual" = "$2" ]
}

app_upgrade() {
	local dir="$1" version="$2" old="$3" ru="" running=0 no_rollback="$4"
	local app_install_error="" app=luci-app-xraywrt lang=luci-i18n-xraywrt-ru

	ru="$(pkg_version "$lang")" || return 1
	app_fetch "$dir/new" "$UPDATE_MANIFEST" "$app" "$version" || return 1
	[ -z "$ru" ] || app_fetch "$dir/new" "$UPDATE_MANIFEST" "$lang" "$version" || return 1
	if [ "$no_rollback" = false ] && ! { app_fetch "$dir/old" "$dir/state" "$app" "$old" &&
		{ [ -z "$ru" ] || app_fetch "$dir/old" "$dir/state" "$lang" "$ru"; }; }; then
		[ "${rollback_optional:-false}" = true ] || return 1
		no_rollback=true
	fi
	if [ "$no_rollback" = true ]; then
		app_warning="$(code_message app_no_rollback 'No verified rollback package was available.')"
		warn "$app_warning"
	fi
	service_running && running=1
	# postinst restarts only a running service. An apk script failure can
	# occur after replacement, so check the installed version on failure.
	if ! app_install "$dir/new"; then
		app_versions_match "$old" "$ru" && return 1
	elif ! app_versions_match "$version" "${ru:+$version}"; then
		err 'Installed app version does not match the release'
	elif [ "$running" = 0 ] || [ -f "$USER_STOP_FILE" ] || core_wait_ready; then
		return 0
	else
		err 'New XrayWRT failed to start'
	fi
	pkg_space_error "$app_install_error" || UPDATE_FAILED=app
	if [ "$no_rollback" = true ]; then
		err_code app_failed_no_rollback 'The app update failed and no rollback package was available.'
	elif ! app_install "$dir/old" || ! app_versions_match "$old" "$ru"; then
		err_code app_restore_failed 'The app update failed and the previous app could not be restored.'
	else
		# The old package's postinst restarts only a running service.
		[ "$running" = 0 ] || { service_running && supervisor_alive; } || core_service_start || :
		err_code app_restored 'The app update failed. The previous app was restored.'
	fi
	return 1
}
