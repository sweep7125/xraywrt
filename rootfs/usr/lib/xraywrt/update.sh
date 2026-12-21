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
	local url="" file="$dir/candidate" ru="" arch="" core="$installed_core" published="" best=0 schema_rejected="" n=0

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
		if xraywrt-json update-plan "$file" "$dir/state" "$arch" "$installed_app" "$core" "$ru" "$UPDATE_CHANNEL" >"$file.plan" 2>"$dir/rejected"; then
			published="$(xraywrt-json get published "$file.plan")" || return 1
			[ "$published" -gt "$best" ] || continue
			best="$published"
			mv "$file" "$dir/manifest.json" && mv "$file.plan" "$dir/plan" || return 1
			continue
		fi
		# A source can serve a newer schema's signed bytes at this URL: skip it, report it only if no source has schema 1.
		if grep -qF '[E:update_schema]' "$dir/rejected"; then schema_rejected="$(cat "$dir/rejected")"; fi
	done <<SOURCES
$(update_sources)
SOURCES
	if [ "$best" -gt 0 ]; then
		UPDATE_MANIFEST="$dir/manifest.json"
		return 0
	fi
	if [ -n "$schema_rejected" ]; then printf '%s\n' "$schema_rejected" >&2
	elif [ -s "$dir/rejected" ]; then cat "$dir/rejected" >&2; else err_code update_manifest 'Cannot download a verified update manifest'; fi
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
		if ! { uci_set beta_since "$stable" && uci_commit; }; then
			err 'Cannot save the update channel'
			return 1
		fi
		return 0
	fi
	[ "$stable" -gt "$since" ] || return 0
	uci -q delete "$PKG_CONFIG.settings.update_channel"
	uci -q delete "$PKG_CONFIG.settings.beta_since"
	uci_commit || { err 'Cannot save the update channel'; return 1; }
	log 'Beta updates ended with a stable release; update channel is Stable'
	# The beta manifest must not become the stable floor if no stable manifest is accepted.
	UPDATE_CHANNEL=stable UPDATE_MANIFEST=""
	update_fetch
}

update_save() {
	printf '%s\n' "$1" | atomic_output "$UPDATE_STATE" xraywrt-json update-state "$dir/state" "$UPDATE_MANIFEST" "$(pkg_version luci-app-xraywrt)" "$UPDATE_FAILED" "$op"
}

update_decide() {
	local name="$1" installed="$2" target="$3" revoked="" cmp=""

	[ -n "$installed" ] || return 0
	revoked="$(xraywrt-json get "${name}_revoked" "$dir/plan")" || return 1
	[ "$revoked" != true ] || revoked_any=true
	# Only unattended installs skip a version that failed here; a manual run retries it.
	if [ "$op" = nightly ] && [ "$(xraywrt-json get "${name}_failed" "$dir/plan")" = true ]; then
		skipped="$name $target"
		return 0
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
	# Read by app_upgrade/core_pkg_update: a failed rollback download only warns.
	local rollback_optional=false
	# Set by core_pkg_update when the core goes in without a rollback copy.
	local core_warning="" warnings=""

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
		if [ "$installed_core" = "$UPDATE_CORE" ] && [ -x "$XRAY_BIN" ] && [ ! -f "$CORE_JSON_FILE" ]; then
			core_update || return 1
		fi
	fi
	if [ "$op" = core-update ] && [ -z "$skipped" ] && { [ -z "$installed_core" ] || { [ ! -x "$XRAY_BIN" ] && [ "$installed_core" = "$UPDATE_CORE" ]; }; }; then changes=core; fi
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
				app_upgrade "$dir" "$app" "$installed_app" "$no_rollback" >"$dir/app" || return 1
			else
				core_update "$@" || return 1
			fi
		done
		updated=true
	fi
	if [ "$op" = core-update ] && [ ! -x "$XRAY_BIN" ]; then
		err_code core_missing 'core missing, run core-update'
		return 1
	fi
	warnings="$(xraywrt-json get warnings "$dir/app" 2>/dev/null || echo '[]')"
	if [ -n "$core_warning" ]; then
		core_warning="$(printf '%s\n' "$core_warning" | xraywrt-json lines)" || return 1
		# Both are compact xraywrt-json string arrays: join their items.
		if [ "$warnings" = '[]' ]; then warnings="$core_warning"; else warnings="${warnings%]},${core_warning#[}"; fi
	fi
	xraywrt-json build object --argjson no_rollback "$no_rollback" --arg installed_app "$installed_app" --arg installed_core "$installed_core" \
		--arg app "$app" --arg core "$UPDATE_CORE" --arg changes "$changes" --arg skipped "$skipped" \
		--argjson revoked "$revoked_any" --argjson updated "$updated" --argjson warnings "$warnings"
}

# The job lock serializes LuCI/cron; core.flock also covers installer/CLI runs.
package_update() (
	local op="$1" dir="" result="" error="" unlogged="" rc=0 UPDATE_MANIFEST="" UPDATE_FAILED="" UPDATE_CORE=""
	shift
	core_lock || return 1
	# A power loss can leave the flash stage; the core lock means no update is using it.
	rm -rf "$CORE_FLASH_STAGE_DIR"
	settings_load || return 1
	ensure_dir "${UPDATE_STATE%/*}" || return 1
	dir="$(mktemp -d /tmp/xraywrt-update.XXXXXX)" || return 1
	trap 'rm -rf "$dir"' EXIT
	if [ -f "$UPDATE_STATE" ]; then cp "$UPDATE_STATE" "$dir/state" || return 1; else echo '{}' >"$dir/state"; fi
	if update_run "$@" >"$dir/result" 2>"$dir/error"; then
		result="$(cat "$dir/result")"
	else
		rc=1
		error="$(error_text "$dir/error")"
		# "Error: " lines come from err, already in syslog; the rest (rejected manifests, helper errors) are not.
		unlogged="$(grep -v '^Error: ' "$dir/error" | error_text)"
		[ -n "$error" ] || unlogged='Update failed'
		[ -z "$unlogged" ] || logger -p daemon.err -t xraywrt "$unlogged"
		printf 'Error: %s\n' "${error:-Update failed}" >&2
		result="$(xraywrt-json build object --arg error "${error:-Update failed}")" || return 1
	fi
	update_save "$result" || { err 'Cannot save update state'; return 1; }
	printf '%s\n' "$result"
	return "$rc"
)
