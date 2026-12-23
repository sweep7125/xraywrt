#!/bin/ash

# The schema is in the name: a schema-2 manifest gets a new file, this one stays for schema-1 routers.
update_sources() {
	local name="$UPDATE_CHANNEL-v1.json" repo="$XRAYWRT_RELEASE_REPO" proxy="" raw=""

	raw="https://raw.githubusercontent.com/$repo/$UPDATE_BRANCH/$name"
	echo "$raw"
	echo "https://cdn.jsdelivr.net/gh/$repo@$UPDATE_BRANCH/$name"
	for proxy in $GITHUB_PROXIES; do echo "https://$proxy/$raw"; done
	update_mirror_routes "$name"
}

# The origin (first source) is asked first: nothing can be newer, so its accepted manifest ends the search.
# Otherwise every source is asked: a stale mirror or proxy must not hide a newer signed manifest.
update_fetch() {
	local url="" file="$dir/candidate" ru="" arch="" core="$installed_core" published="" best=0 n=0

	arch="$(openwrt_arch)"
	# A second fetch in one check (update_beta_term) must not report the first one's rejections.
	rm -f "$dir/rejected"
	ru="$(pkg_version luci-i18n-xraywrt-ru)" || return 1
	[ "$op" != core-update ] || core="${core:-missing}"
	while IFS= read -r url; do
		n=$((n + 1))
		[ "$n" != 2 ] || [ "$best" = 0 ] || break
		http_fetch "$url" "$file" 65536 10 0 </dev/null || continue
		http_fetch "$url.sig" "$file.sig" 4096 10 0 </dev/null || continue
		usign -V -q -m "$file" -x "$file.sig" -P "$UPDATE_KEYS" </dev/null || continue
		xraywrt-json update-plan "$file" "$dir/state" "$arch" "$installed_app" "$core" "$ru" "$UPDATE_CHANNEL" >"$file.plan" 2>"$dir/rejected" || continue
		published="$(xraywrt-json get published "$file.plan")" || return 1
		[ "$published" -gt "$best" ] || continue
		best="$published"
		mv "$file" "$dir/manifest.json" && mv "$file.plan" "$dir/plan" || return 1
	done <<SOURCES
$(update_sources)
SOURCES
	if [ "$best" -gt 0 ]; then
		UPDATE_MANIFEST="$dir/manifest.json"
		return 0
	fi
	if [ -s "$dir/rejected" ]; then cat "$dir/rejected" >&2; else err_code update_manifest 'Cannot download a verified update manifest'; fi
	return 1
}

# Beta consent lasts until the next stable publication: the first beta check records the manifest's "stable",
# a greater one returns the router to stable and this check goes on with the stable manifest.
update_beta_term() {
	local stable="" since=""

	[ "$UPDATE_CHANNEL" = beta ] || return 0
	stable="$(xraywrt-json get stable "$dir/plan")" || return 1
	since="$(uci_get beta_since)"
	if ! is_uint "$since"; then
		uci_set beta_since "$stable" || { err 'Cannot save the update channel'; return 1; }
		uci_commit
		return
	fi
	[ "$stable" -gt "$since" ] || return 0
	uci -q delete "$PKG_CONFIG.settings.update_channel"
	uci -q delete "$PKG_CONFIG.settings.beta_since"
	uci_commit || return 1
	log 'Beta updates ended with a stable release; update channel is Stable'
	# The beta manifest must not become the stable floor if no stable manifest is accepted.
	UPDATE_CHANNEL=stable UPDATE_MANIFEST=""
	update_fetch
}

update_save() {
	printf '%s\n' "$1" | atomic_output "$UPDATE_STATE" synced xraywrt-json update-state "$dir/state" "$UPDATE_MANIFEST" "$(pkg_version luci-app-xraywrt)" "$UPDATE_FAILED" "$op"
}

update_decide() {
	local name="$1" installed="$2" target="$3" revoked="" cmp=""

	[ -n "$installed" ] || return 0
	revoked="$(xraywrt-json get "${name}_revoked" "$dir/plan")" || return 1
	[ "$revoked" != true ] || revoked_any=true
	# Unattended installs skip a version that failed here; a manual run retries it, unless the offer on the page leaves it out.
	if [ "$(xraywrt-json get "${name}_failed" "$dir/plan")" = true ]; then
		case "$op: $(xraywrt-json get offer "$dir/plan") " in
		"update:  " | "update:"*" $name "*) ;;
		nightly:* | update:*) skipped="$name $target"; return 0 ;;
		esac
	fi
	cmp="$(apk version -t "$installed" "$target")" || return 1
	case "$cmp" in
	'<') ;;
	'>') [ "$revoked" = true ] || return 0; order='core app' ;;
	'=') return 0 ;;
	*) err 'Cannot compare package versions'; return 1 ;;
	esac
	changes="${changes:+$changes }$name"
}

update_run() {
	local installed_app="" installed_core="" app="" order='app core' changes="" revoked_any=false skipped="" no_rollback=false name="" updated=false
	# Read by app_upgrade/core_update: a failed rollback download only warns.
	local rollback_optional=false
	# Set by them when the package goes in without a rollback copy.
	local app_warning="" core_warning="" warnings=""

	installed_app="$(pkg_version luci-app-xraywrt)" || return 1
	is_valid_core_tag "$installed_app" || { err 'Cannot read installed app version'; return 1; }
	installed_core="$(pkg_version "$CORE_PACKAGE")" || return 1
	update_fetch || return 1
	update_beta_term || return 1
	app="$(xraywrt-json get app "$dir/plan")" || return 1
	UPDATE_CORE="$(xraywrt-json get core "$dir/plan")" || return 1
	if [ "$op" != core-update ]; then update_decide app "$installed_app" "$app" || return 1; fi
	# No core for this architecture: only an explicit core-update fails, the app still updates.
	if [ "$(xraywrt-json get core_unavailable "$dir/plan")" = true ]; then
		[ "$op" != core-update ] || { err_code core_arch 'Core unavailable: %s' "$(openwrt_arch)"; return 1; }
	else
		update_decide core "$installed_core" "$UPDATE_CORE" || return 1
		if [ "$installed_core" = "$UPDATE_CORE" ] && [ ! -f "$CORE_JSON_FILE" ] && core_version >/dev/null; then
			core_update || return 1
		fi
	fi
	if [ "$op" = core-update ] && { [ -z "$installed_core" ] || { [ "$installed_core" = "$UPDATE_CORE" ] && ! core_version >/dev/null; }; }; then changes=core; fi
	case " $changes " in
	*' app '*)
		if [ "$(xraywrt-json get app_rollback "$dir/plan")" != true ]; then
			no_rollback=true
			if [ "$op" = nightly ]; then
				err_code update_manual 'Update manually: no verified app rollback point.'
				return 1
			fi
		fi ;;
	esac
	# A failed install stays on offer (package_update).
	xraywrt-json build object --argjson no_rollback "$no_rollback" --arg installed_app "$installed_app" --arg installed_core "$installed_core" \
		--arg app "$app" --arg core "$UPDATE_CORE" --arg changes "$changes" --arg skipped "$skipped" --argjson revoked "$revoked_any" >"$dir/offer" || return 1
	if [ "$op" != update-check ] && [ -n "$changes" ]; then
		# Commit the replay floor before apk can replace us or interrupt the job.
		if [ "$(xraywrt-json get published:channel empty "$dir/state")" != "$(xraywrt-json get published "$dir/plan"):$UPDATE_CHANNEL" ]; then
			update_save null || return 1
		fi
		for name in $order; do
			case " $changes " in *" $name "*) ;; *) continue ;; esac
			rollback_optional=true
			if [ "$op" = nightly ] && [ "$(xraywrt-json get "${name}_revoked" "$dir/plan")" != true ]; then rollback_optional=false; fi
			if [ "$name" = app ]; then
				# The new app restarts the service, which would build the refused settings.
				if settings_refused; then
					err "$(code_message app_waits 'The XrayWRT update waits until the saved settings work.'; printf '\n'; cat "$APPLY_WARNING_FILE")"
					return 1
				fi
				app_upgrade "$dir" "$app" "$installed_app" "$no_rollback" || return 1
			else
				# No record of the installed package, so no copy to go back to: refuse before the download.
				if [ "$rollback_optional" = false ] && [ -n "$installed_core" ] && [ ! -f "$CORE_JSON_FILE" ]; then
					err_code update_manual 'Update manually: no verified core rollback point.'
					return 1
				fi
				core_update "$@" || return 1
				# The replacement ignored them; an app download can be cancelled.
				trap - HUP INT TERM
			fi
		done
		updated=true
	fi
	if [ "$op" = core-update ] && ! core_version >/dev/null; then
		err_code core_missing 'core missing, run core-update'
		return 1
	fi
	warnings="$(printf '%s\n' "$app_warning" "$core_warning" | xraywrt-json lines)" || return 1
	xraywrt-json merge object --argjson updated "$updated" --argjson warnings "$warnings" <"$dir/offer"
}

package_update_due() {
	[ "$(date +%H)" = 04 ]
}

# package_overdue <time> <days>: that old, never recorded, or in the future (the clock was wrong then or is now).
# Two hours of slack: the time is saved at the end of a run, and the night of a clock change has 23 hours.
package_overdue() {
	local age=""
	is_uint "$1" || return 0
	age="$(($(date +%s) - $(uint_norm "$1")))"
	[ "$age" -ge "$(($2 * 86400 - 7200))" ] || [ "$age" -lt 0 ]
}

# package_install_due [factor]: the interval, or that many times the interval, has passed since the last install.
package_install_due() {
	local days="" last=""
	case "${PACKAGE_UPDATE_INTERVAL:-never}" in
	daily) days=1 ;;
	3days) days=3 ;;
	weekly) days=7 ;;
	*) return 1 ;;
	esac
	last="$(xraywrt-json get last_install_check empty "$UPDATE_STATE" 2>/dev/null)" || return 1
	package_overdue "$last" "$((days * ${1:-1}))"
}

# The package_update operations the hourly tick has to run now, asked by the cron gate and by its job.
# The 04 hour always has work; in other hours a router that is off at night catches up.
packages_due() {
	local success="" op="" factor=2 due=""

	! package_update_due || factor=1
	# A failing version call (low memory) does not make a core in use a lost one: that file is not deleted.
	core_version >/dev/null || [ "/proc/$(service_pid)/exe" -ef "$XRAY_BIN" ] || due="core-update"
	success="$(xraywrt-json get last_success empty "$UPDATE_STATE" 2>/dev/null)" || success=""
	# Never checked, or a damaged state: a check before any install.
	if [ -n "$success" ] && package_install_due "$factor"; then due="$due nightly"
	elif [ "$factor" = 1 ] || package_overdue "$success" 2; then due="$due update-check"
	fi
	for op in $due; do
		# Outside the 04 hour each operation gets one attempt a day (auto_update writes its time); a boot allows another.
		[ "$factor" = 1 ] || package_overdue "$(cat "$PKG_STATE_DIR/tried-$op" 2>/dev/null)" 1 || continue
		echo "$op"
	done
}

# The job lock serializes LuCI/cron; core.flock also covers installer/CLI runs.
package_update() (
	local op="$1" dir="" name="" left="" result="" error="" rc=0 UPDATE_MANIFEST="" UPDATE_FAILED="" UPDATE_CORE=""
	local core_now="" core_recorded=""
	shift
	core_lock || return 1
	# A power loss can leave the flash stage; the core lock means no update is using it.
	rm -rf "$CORE_FLASH_STAGE_DIR"
	settings_load || return 1
	# A core.json cut by a power loss counts as missing, so the installed package is recorded again.
	[ ! -f "$CORE_JSON_FILE" ] || ! xraywrt-json damaged "$CORE_JSON_FILE" || rm -f "$CORE_JSON_FILE"
	# So does the record of another version: a package installed by hand, or a power loss before the new record.
	core_now="$(pkg_version "$CORE_PACKAGE")" core_recorded="$(xraywrt-json get version empty "$CORE_JSON_FILE" 2>/dev/null)" || core_recorded=""
	[ -z "$core_now" ] || [ -z "$core_recorded" ] || [ "$core_now" = "$core_recorded" ] || rm -f "$CORE_JSON_FILE"
	ensure_dir "${UPDATE_STATE%/*}" || return 1
	dir="$(mktemp -d /tmp/xraywrt-update.XXXXXX)" || return 1
	trap 'rm -rf "$dir"' EXIT
	if [ -f "$UPDATE_STATE" ]; then cp "$UPDATE_STATE" "$dir/state" || return 1; fi
	if [ ! -f "$dir/state" ] || xraywrt-json damaged "$dir/state"; then echo '{}' >"$dir/state"; fi
	if update_run "$@" >"$dir/result" 2>"$dir/error"; then
		result="$(cat "$dir/result")"
	else
		rc=1
		error="$(error_text "$dir/error")"
		logger -p daemon.err -t xraywrt "${error:-Update failed}"
		printf 'Error: %s\n' "${error:-Update failed}" >&2
		# What is not installed yet stays on offer; a version that failed on this router waits for the next check.
		# A run that ended before it had an offer (no connection) keeps the stored one.
		# A failed core-update keeps it too: a missing core is offered on Home.
		[ "$op" != core-update ] && [ -s "$dir/offer" ] || xraywrt-json get last_result "$dir/state" >"$dir/offer"
		for name in $(xraywrt-json get changes empty "$dir/offer" 2>/dev/null); do
			case "$name" in app) set -- luci-app-xraywrt ;; *) set -- "$CORE_PACKAGE" ;; esac
			[ "$name" = "$UPDATE_FAILED" ] || [ "$(pkg_version "$1")" != "$(xraywrt-json get "installed_$name" "$dir/offer")" ] || left="${left:+$left }$name"
		done
		[ -n "$left" ] || echo '{}' >"$dir/offer"
		set -- --arg error "${error:-Update failed}"
		[ -z "$left" ] || set -- "$@" --arg changes "$left"
		result="$(xraywrt-json merge object "$@" <"$dir/offer")" || return 1
	fi
	update_save "$result" || { err 'Cannot save update state'; return 1; }
	printf '%s\n' "$result"
	return "$rc"
)
