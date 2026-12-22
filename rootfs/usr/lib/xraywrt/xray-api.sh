#!/bin/ash

# xray_api <command> <timeout> [args]: one call of the core's API CLI.
xray_api() {
	local cmd="$1" timeout="$2"

	shift 2
	XRAY_LOCATION_ASSET="$XRAY_SHARE_DIR" "$XRAY_BIN" api "$cmd" --server="unix:$XRAY_API_SOCKET" --timeout="$timeout" "$@"
}

# bi needs an explicit tag and -json; multiple tags produce separate JSON objects.
xray_api_bi_raw() {
	xray_api bi "$XRAY_API_TIMEOUT" -json -- "$1"
}

xray_api_bo() {
	if [ -n "$2" ]; then
		xray_api bo "$XRAY_API_TIMEOUT" -b "$1" -- "$2"
	else
		xray_api bo "$XRAY_API_TIMEOUT" -b "$1" -r
	fi
}

# xray_api_plan <old> <candidate> <geodata snapshot>: can the core take the change without a
# restart? Then <candidate>.rmo and .ado hold the outbound changes for xray_api_apply.
xray_api_plan() {
	[ "$(xraywrt-json diff "$1" "$2" "$2.rmo" "$2.ado" 2>/dev/null)" = hot ] && geodata_snapshot "$3" && return
	rm -f "$2.rmo" "$2.ado"
	return 1
}

# Caller holds the runtime lock; on any partial failure restart the candidate.
# rmo loads any argument it can open (file, stdin:, URL) as a config, so the
# removed tags go in a file of tag-only outbounds, never on argv.
xray_api_apply() {
	local candidate="$1" cmd="" rc=0

	for cmd in rmo ado; do
		# A missing or empty file is a failed write (full tmpfs), not "no change".
		[ -s "$candidate.$cmd" ] || { rc=1; break; }
		grep -qxF '{"outbounds":[]}' "$candidate.$cmd" && continue
		xray_api "$cmd" "$XRAY_API_APPLY_TIMEOUT" "$candidate.$cmd" >/dev/null || { rc=1; break; }
	done
	rm -f "$candidate.rmo" "$candidate.ado"
	# No -append: the CLI defaults to shouldAppend=false (rules + balancers).
	[ "$rc" -eq 0 ] && xray_api adrules "$XRAY_API_APPLY_TIMEOUT" "$candidate" >/dev/null
}

# Spec 16: one bi per balancer; a failing one is marked, the rest stay
# listed, and after XRAY_API_LIST_TIMEOUT seconds the rest are skipped.
balancer_responses() {
	local tag="" info="" deadline=""

	deadline=$(($(date +%s) + XRAY_API_LIST_TIMEOUT))
	while IFS= read -r tag; do
		[ -n "$tag" ] || continue
		if [ "$(date +%s)" -ge "$deadline" ]; then
			printf '%s\0timeout\0' "$tag"
		else
			info="$(xray_api_bi_raw "$tag")" || info=""
			# A reply may span lines, but shell strings cannot contain NUL.
			printf '%s\0json%s\0' "$tag" "$info"
		fi
	done <<EOF_TAGS
$1
EOF_TAGS
}

balancers_json() {
	local tags="" entries="" ifs="$IFS"

	service_running || { printf '%s\n' '{"running":false,"balancers":[],"stale":[]}'; return 0; }
	tags="$(xraywrt-json balancers tags "$RUNTIME_CONFIG")" || return 1
	entries="$(settings_balancer_overrides)" || return 1
	# One saved override per line; names may contain spaces.
	set -f
	IFS='
'
	# shellcheck disable=SC2086
	set -- $entries
	IFS="$ifs"
	set +f
	{
		balancer_responses "$tags"
		if config_hidden; then printf hidden; else printf visible; fi
	} | xraywrt-json balancers list "$RUNTIME_CONFIG" "$@"
}

# Replace the saved override of <tag> with <target> ("" = none).
# A failure prints its reason last: the page maps only a code at the end.
balancer_uci_set() {
	local tag="$1" target="$2" entry=""

	while IFS= read -r entry; do
		[ "${entry%%=*}" != "$tag" ] || uci -q del_list "$PKG_CONFIG.settings.balancer_override=$entry" || { err "Cannot save balancer override"; return 1; }
	done <<EOF_OVERRIDES
$3
EOF_OVERRIDES
	[ -z "$target" ] || uci -q add_list "$PKG_CONFIG.settings.balancer_override=$tag=$target" || { err "Cannot save balancer override"; return 1; }
	uci_commit
}

# Caller holds the runtime lock. An API failure never writes persistent state;
# a UCI failure reverts the staged list and the core override.
balancer_set() {
	local tag="$1" target="$2" entries="" previous=""

	service_running || { err_code not_running "Xray is not running"; return 1; }
	entries="$(settings_balancer_overrides)" || return 1
	if [ -z "$target" ] && ! xraywrt-json balancers tags "$RUNTIME_CONFIG" 2>/dev/null | grep -Fxq -- "$tag"; then
		# Spec 16: a balancer gone from the runtime only loses its saved entry.
		balancer_uci_set "$tag" "" "$entries" || {
			uci -q revert "$PKG_CONFIG.settings.balancer_override"
			return 1
		}
	else
		xraywrt-json balancers check "$RUNTIME_CONFIG" "$tag" "$target" || return 1
		previous="$(xray_api_bi_raw "$tag" | xraywrt-json balancers override)" || return 1
		xray_api_bo "$tag" "$target" >/dev/null || return 1
		balancer_uci_set "$tag" "$target" "$entries" || {
			uci -q revert "$PKG_CONFIG.settings.balancer_override"
			xray_api_bo "$tag" "$previous" >/dev/null 2>&1 || warn "Cannot restore the override of balancer $tag"
			return 1
		}
	fi
	xraywrt-json build object --argjson ok true
}

# Stale tags stay in UCI; strict=1 makes a hot-apply API failure restart the core.
balancer_overrides_apply() {
	local entries="" entry="" tag="" target="" reason=""

	entries="$(settings_balancer_overrides)" || { warn "Cannot read balancer overrides"; return 0; }
	while IFS= read -r entry; do
		[ -n "$entry" ] || continue
		tag="${entry%%=*}" target="${entry#*=}"
		if reason="$(xraywrt-json balancers check "$RUNTIME_CONFIG" "$tag" "$target" 2>&1)" && [ "$entry" != "$tag" ]; then
			xray_api_bo "$tag" "$target" >/dev/null 2>&1 || {
				warn "Cannot apply balancer override $entry"
				[ "${1:-0}" != 1 ] || return 1
			}
		else
			warn "Skipping balancer override $entry: $reason"
		fi
	done <<EOF_OVERRIDES
$entries
EOF_OVERRIDES
	return 0
}

# Empty targets at startup are not evidence of failure until a target was alive.
# observatory-target parses the core's answer itself: one ucode start per check.
watchdog_observatory_ok() {
	local tags="" tag="" info="" target="" live=0 unknown=0

	tags="$(profile_entries observe-balancer)"
	[ -n "$tags" ] || { rm -f "$OBSERVATORY_FILE"; return 0; }
	while IFS= read -r tag; do
		if info="$(xray_api_bi_raw "$tag" 2>/dev/null)" && target="$(printf '%s\n' "$info" | xraywrt-json observatory-target 2>/dev/null)"; then
			[ "$target" != live ] || { live=1; break; }
		else
			unknown=1
		fi
	done <<EOF_TAGS
$tags
EOF_TAGS
	if [ "$live" -eq 1 ]; then
		[ -f "$OBSERVATORY_FILE" ] || atomic_write "$OBSERVATORY_FILE" live
		return 0
	fi
	[ "$unknown" -eq 1 ] || [ ! -f "$OBSERVATORY_FILE" ]
}
