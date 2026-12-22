#!/bin/ash

# Policy routing: packets with the intercept mark are delivered locally so the
# TPROXY socket can take them. Table id and rule priority are picked from free
# ranges and remembered in $ROUTE_STATE_FILE for cleanup.

route_families() {
	echo 4
	route_ipv6_enabled && echo 6
	return 0
}

route_state_read() {
	local line=""

	ROUTE_TABLE=""
	ROUTE_PRIORITY=""
	[ -r "$ROUTE_STATE_FILE" ] || return 1
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in
		TABLE=*)
			[ -z "$ROUTE_TABLE" ] && is_uint "${line#TABLE=}" || return 1
			ROUTE_TABLE="${line#TABLE=}" ;;
		PRIORITY=*)
			[ -z "$ROUTE_PRIORITY" ] && is_uint "${line#PRIORITY=}" || return 1
			ROUTE_PRIORITY="${line#PRIORITY=}" ;;
		esac
	done <"$ROUTE_STATE_FILE"
	[ -n "$ROUTE_TABLE" ] && [ -n "$ROUTE_PRIORITY" ]
}

route_allocate() {
	local fam="" free=""

	# ip-full prints table names, so reserve every configured id as well.
	free="$({
		cat /etc/iproute2/rt_tables /etc/iproute2/rt_tables.d/*.conf
		for fam in $(route_families); do
			ip -"$fam" route show table all
			ip -"$fam" rule show
		done
	} 2>/dev/null | awk -v table="$ROUTE_TABLE_ID_AUTO_MIN" -v table_max="$ROUTE_TABLE_ID_AUTO_MAX" \
		-v priority="$ROUTE_RULE_PRIORITY_AUTO_MIN" -v priority_max="$ROUTE_RULE_PRIORITY_AUTO_MAX" '
		$1 ~ /^[0-9]+$/ { tables[$1] = 1 }
		$1 ~ /^[0-9]+:$/ { priorities[$1] = 1 }
		{ for (i = 2; i < NF; i++) if ($i == "table" || $i == "lookup") tables[$(i + 1)] = 1 }
		END {
			while (table in tables) table++
			while ((priority ":") in priorities) priority++
			if (table <= table_max && priority <= priority_max) print table, priority
		}')"
	ROUTE_TABLE="${free% *}" ROUTE_PRIORITY="${free#* }"
	[ -n "$free" ] || {
		err "No free routing table id in $ROUTE_TABLE_ID_AUTO_MIN-$ROUTE_TABLE_ID_AUTO_MAX or ip rule priority in $ROUTE_RULE_PRIORITY_AUTO_MIN-$ROUTE_RULE_PRIORITY_AUTO_MAX"
		return 1
	}
}

route_setup() {
	settings_require || return 1
	# Stop may have given up on the lock and cleaned up unlocked: a late job
	# must not bring the policy routing back.
	[ ! -f "$USER_STOP_FILE" ] || return 1

	local fam="" mark="$NFT_INTERCEPT_MARK" added=0

	route_state_read || route_allocate || return 1
	ensure_dir "${ROUTE_STATE_FILE%/*}" || return 1
	printf 'TABLE=%s\nPRIORITY=%s\n' "$ROUTE_TABLE" "$ROUTE_PRIORITY" >"$ROUTE_STATE_FILE" || return 1
	for fam in $(route_families); do
		ip -"$fam" route replace local default dev lo table "$ROUTE_TABLE" || {
			err "Failed to add IPv$fam local route to table $ROUTE_TABLE"
			return 1
		}
		route_rule_present "$fam" && continue
		added=1
		ip -"$fam" rule del fwmark "$mark/$mark" lookup "$ROUTE_TABLE" priority "$ROUTE_PRIORITY" 2>/dev/null || true
		ip -"$fam" rule add fwmark "$mark/$mark" lookup "$ROUTE_TABLE" priority "$ROUTE_PRIORITY" || {
			err "Failed to add IPv$fam policy rule"
			return 1
		}
	done
	# net_refresh re-runs this on every network change; log only real changes.
	[ "$added" = 0 ] || log "Policy routing: mark $mark -> table $ROUTE_TABLE (priority $ROUTE_PRIORITY)"
}

route_cleanup() {
	local fam=""

	route_state_read || return 0
	for fam in 4 6; do
		while ip -"$fam" rule del fwmark "$NFT_INTERCEPT_MARK/$NFT_INTERCEPT_MARK" lookup "$ROUTE_TABLE" priority "$ROUTE_PRIORITY" 2>/dev/null; do :; done
		# Some BusyBox ip builds flush IPv6 tables without removing anything (defensive).
		ip -"$fam" route del local default dev lo table "$ROUTE_TABLE" 2>/dev/null
		ip -"$fam" route flush table "$ROUTE_TABLE" 2>/dev/null
	done
	rm -f "$ROUTE_STATE_FILE"
	log "Policy routing removed (table $ROUTE_TABLE)"
}

# BusyBox/ip-tiny lack "ip rule show priority N", so match the listing.
route_rule_present() {
	local mark="${NFT_INTERCEPT_MARK#0x}"

	# ip prints the mark without leading zeros; no fork, this runs on every network event.
	mark="${mark#"${mark%%[!0]*}"}"
	ip -"$1" rule show 2>/dev/null | grep -qE "^$ROUTE_PRIORITY:[[:space:]].*fwmark 0x0*$mark(/0x0*$mark)?([[:space:]]|$)"
}

# The kernel drops the local route with lo, the rule stays: both count, in every family.
route_active() {
	local fam=""

	route_state_read || return 1
	for fam in $(route_families); do
		route_rule_present "$fam" || return 1
		case "$(ip -"$fam" route show table "$ROUTE_TABLE" 2>/dev/null)" in
		*'local default dev lo'*) ;;
		*) return 1 ;;
		esac
	done
}
