#!/bin/ash

# Load UCI settings into shell variables and validate them once. Provider
# values from the profile (xraywrt key) replace UCI values unless the user
# overrides that setting (list provider_override).

# During settings_load, use its local snapshot; other callers still read live UCI.
# Return via the caller's local setting to avoid a subshell per option.
settings_uci_read() {
	setting=""
	if [ "${SETTINGS_UCI_SNAPSHOT:-0}" != 1 ]; then
		setting="$(uci_get "$1" "${2:-}")"
		return
	fi
	case "$1" in '' | *[!a-zA-Z0-9_]*) return 1 ;; esac
	case "$settings_uci_seen" in
	*" $1 "*) eval 'setting="${settings_uci_'"$1"':-}"' ;;
	esac
	[ -n "$setting" ] || setting="${2:-}"
}

# Per-subscription settings (key:default): only these belong to the provider;
# router-only options never do.
SUBSCRIPTION_SETTINGS="mode:core discord_voice:0 disable_quic: dns_hijack:1 block_client_ipv6: lists_interval:0 core_log_level:warning geodata_interval:provider subscription_interval:provider"

settings_provider_key() {
	case " $SUBSCRIPTION_SETTINGS " in *" $1:"*) return 0 ;; esac
	return 1
}

settings_provider_entries() {
	local entry=""

	profile_entries set | while IFS= read -r entry; do
		if settings_provider_key "${entry%% *}"; then printf '%s\n' "$entry"; fi
	done
}

contains_override() {
	case " $PROVIDER_OVERRIDES " in *" $1 "*) return 0 ;; esac
	return 1
}

# UCI value, or the provider's when it sets the option and it is not overridden.
settings_value() {
	local entry=""

	if provider_locked "$1" || ! contains_override "$1"; then
		while IFS= read -r entry; do
			case "$entry" in "$1 "*) setting="${entry#* }"; return 0 ;; esac
		done <<EOF_PROVIDER
$provider
EOF_PROVIDER
	fi
	settings_uci_read "$1" "${2:-}"
}

# url / profile of the active subscription. Without one (a hand-written
# config) the server choice stays in settings.profile.
settings_subscription_option() {
	settings_uci_read subscription
	if subscription_id_valid "$setting"; then
		settings_uci_read "sub_${setting}_$1"
	elif [ "$1" = profile ]; then
		settings_uci_read profile
	else
		setting=""
	fi
}

settings_bool() {
	settings_value "$1" "$2"
	case "$setting" in
	1 | on | true | yes | enabled) setting=1 ;;
	*) setting=0 ;;
	esac
}

lan_device_detect() {
	local dev=""

	dev="$(uci -q get network.lan.device 2>/dev/null)" || dev=""
	dev="${dev%% *}"
	is_valid_iface_name "$dev" && {
		printf '%s' "$dev"
		return 0
	}
	printf 'br-lan'
}

# The provider's profile-update-interval is usable if it is 1..8760 hours.
settings_interval_valid() {
	is_uint "$1" && [ "$1" -gt 0 ] && [ "$1" -le 8760 ]
}

# Auto-update on: the provider's profile-update-interval (no valid header =
# no automatic updates, the provider's choice). Off: 0.
settings_subscription_interval() {
	local header="" setting=""

	settings_uci_read subscription_interval provider
	[ "$setting" = never ] && ! provider_locked subscription_interval ||
		header="$(xraywrt-json get header_interval empty "${SUBSCRIPTION_META_FILE:-/etc/xraywrt/subscription.json}" 2>/dev/null)"
	if settings_interval_valid "$header"; then
		uint_norm "$header"
	else
		echo 0
	fi
}

# PROVIDER_LOCKS from the profile. A locked interval without a valid
# header has nothing to lock: the user's switch stays available.
provider_locks_load() {
	PROVIDER_LOCKS="$(profile_entries locked | tr '\n' ' ')"
	if provider_locked subscription_interval && [ "$(settings_subscription_interval)" = 0 ]; then
		PROVIDER_LOCKS="$(printf '%s' "$PROVIDER_LOCKS" | sed 's/subscription_interval //g')"
	fi
}

settings_invalid() {
	ensure_dir "$PKG_STATE_DIR" && : >"$CONFIG_INVALID_FILE"
	err "Invalid $1: $2"
	return 1
}

settings_require() {
	[ "${SETTINGS_LOADED:-0}" = 1 ] || settings_load
}

settings_load() {
	local setting="" provider="" key="" iface="" SETTINGS_UCI_SNAPSHOT=1 settings_uci_seen=" "

	# UCI show uses shell-quoted scalars and space-separated quoted list items.
	# Decode once, then quote literal values again before eval (never eval UCI).
	# The url and profile of every subscription section come along as sub_<id>_<option>.
	eval "$(uci -q show "$PKG_CONFIG" 2>/dev/null | awk -v prefix="$PKG_CONFIG.settings." -v config="$PKG_CONFIG." '
		function json_string(s,    out, j, ch) {
			# Control bytes cannot be represented safely in profile records.
			if (s ~ /[[:cntrl:]]/) return "\"invalid UCI entry\""
			out = "\""
			for (j = 1; j <= length(s); j++) {
				ch = substr(s, j, 1)
				if (ch == "\\" || ch == "\"") out = out "\\" ch
				else out = out ch
			}
			return out "\""
		}
		index($0, config) == 1 {
			if (index($0, prefix) == 1) {
				pos = index($0, "=")
				key = substr($0, length(prefix) + 1, pos - length(prefix) - 1)
			} else if (match(substr($0, length(config) + 1), /^[a-z0-9_]+\.(url|profile)=/)) {
				pos = length(config) + RLENGTH
				key = substr($0, length(config) + 1, RLENGTH - 1)
				sub(/\./, "_", key)
				key = "sub_" key
			} else next
			if (key !~ /^[a-zA-Z0-9_]+$/) next
			raw = substr($0, pos + 1)
			value = ""; quoted = 0; assets = ""; q = sprintf("%c", 39)
			for (i = 1; i <= length(raw); i++) {
				c = substr(raw, i, 1)
				if (c == q) quoted = !quoted
				else if (!quoted && c == "\\") value = value substr(raw, ++i, 1)
				else if (key == "geodata_asset" && !quoted && c == " ") {
					assets = assets (assets == "" ? "" : ",") json_string(value)
					value = ""
				} else value = value c
			}
			if (key == "geodata_asset")
				value = quoted ? "[\"invalid UCI entry\"]" : "[" assets (assets == "" ? "" : ",") json_string(value) "]"
			escaped = q
			for (i = 1; i <= length(value); i++) {
				c = substr(value, i, 1)
				escaped = escaped (c == q ? q "\\" q q : c)
			}
			print "local settings_uci_" key "=" escaped q
			seen = seen key " "
		}
		END { print "settings_uci_seen=\" " seen "\"" }
	')"

	SETTINGS_LOADED=0
	settings_uci_read provider_override; PROVIDER_OVERRIDES="$setting"
	settings_generator_load || return 1
	# Mode and fake-IP follow the generated profile; none = no config yet.
	profile_ensure 2>/dev/null || {
		[ ! -f "$PROFILE_FILE" ] || profile_schema_valid || return 1
	}
	PROVIDER_LOCKS=""
	[ -z "$SUBSCRIPTION_URL" ] || provider_locks_load
	# Mode, and spec 8: fake-IP nft rules and the direct listener follow fakedns
	# activation in the generated config.
	POLICY_MODE=core DNS_MODE=redir-host DIRECT_LISTENER=0 UPDATE_MIRRORS=""
	while IFS= read -r key; do
		case "$key" in
		"mode fake-ip") POLICY_MODE=fake-ip ;;
		"fake-enabled 1") DNS_MODE=fake-ip DIRECT_LISTENER=1 ;;
		"update-mirror "*) [ -z "$SUBSCRIPTION_URL" ] || UPDATE_MIRRORS="${UPDATE_MIRRORS:+$UPDATE_MIRRORS
}${key#* }" ;;
		"set "*)
			key="${key#* }"
			settings_provider_key "${key%% *}" || continue
			provider="$provider$key
"
			;;
		esac
	done <<EOF_PROFILE
$(grep -E '^(mode|fake-enabled|update-mirror|set) ' "$PROFILE_FILE" 2>/dev/null)
EOF_PROFILE

	settings_uci_read source_network_interfaces; SOURCE_INTERFACES="$setting"
	[ -n "$SOURCE_INTERFACES" ] || SOURCE_INTERFACES="$(lan_device_detect)"
	for iface in $SOURCE_INTERFACES; do
		is_valid_iface_name "$iface" || settings_invalid source_network_interfaces "$iface" || return 1
	done

	settings_uci_read package_update_interval daily; PACKAGE_UPDATE_INTERVAL="$setting"
	# Set by install.sh (XRAYWRT_CHANNEL) and the Advanced page, never by the provider; anything
	# but beta is stable. The updater (update.sh) removes it at the next stable release.
	settings_uci_read update_channel; UPDATE_CHANNEL=stable
	[ "$setting" != beta ] || UPDATE_CHANNEL=beta
	settings_bool dns_hijack 1; DNS_HIJACK="$setting"
	settings_bool disable_quic 1; DISABLE_QUIC="$setting"
	settings_bool discord_voice 0; DISCORD_VOICE="$setting"
	settings_bool block_client_ipv6 1; BLOCK_CLIENT_IPV6="$setting"

	# A saved http:// link still loads: only its download is refused.
	[ -z "$SUBSCRIPTION_URL" ] || is_http_url "$SUBSCRIPTION_URL" || settings_invalid subscription_url 'not an http(s) link' || return 1
	settings_value lists_interval 0
	is_uint "$setting" && [ "$setting" -le 8760 ] || settings_invalid lists_interval "$setting" || return 1
	LISTS_INTERVAL="$(uint_norm "$setting")"

	SETTINGS_LOADED=1
	return 0
}

# Generator inputs (spec 6.1, 13) from UCI only: the provider's own values
# come from the config itself, so they cannot feed its generation.
settings_generator_load() {
	local setting=""

	settings_uci_read mode core; UCI_MODE="$setting"
	case "$UCI_MODE" in
	core | fake-ip) ;;
	*) settings_invalid mode "$UCI_MODE" || return 1 ;;
	esac
	MODE_OVERRIDE=0
	! contains_override mode || MODE_OVERRIDE=1
	settings_subscription_option profile; PROFILE_NAME="$setting"
	settings_uci_read geodata_asset '[]'; GEODATA_ASSETS_JSON="$setting"
	settings_subscription_option url; SUBSCRIPTION_URL="$setting"
	settings_uci_read geodata_interval provider; GEODATA_INTERVAL="$setting"
	settings_uci_read cron_minute 17; CRON_MINUTE="$setting"
	is_uint "$CRON_MINUTE" && [ "$CRON_MINUTE" -le 59 ] || CRON_MINUTE=17
	CRON_MINUTE="$(uint_norm "$CRON_MINUTE")"
	LOG_LEVEL_OVERRIDE=0
	! contains_override core_log_level || LOG_LEVEL_OVERRIDE=1
	settings_uci_read core_log_level warning; UCI_CORE_LOG_LEVEL="$setting"
	case "$UCI_CORE_LOG_LEVEL" in
	debug | info | warning | error | none) ;;
	*) settings_invalid core_log_level "$UCI_CORE_LOG_LEVEL" || return 1 ;;
	esac
}

# Generate per-device values once: the cron minute that spreads
# subscription requests across the hour.
settings_ensure_generated() {
	local minute=""

	minute="$(uci_get cron_minute)"
	if ! is_uint "$minute" || [ "$minute" -gt 59 ]; then
		uci_set cron_minute "$((0x$(random_hex 1) % 60))" && uci_commit
	fi
}

# uci_list_items <section> <option>: one per line, nothing when absent (uci show quotes them).
uci_list_items() {
	uci -q show "$PKG_CONFIG.$1.$2" 2>/dev/null | awk '
		{
			raw = $0; sub(/^[^=]*=/, "", raw); value = ""; quoted = 0; q = sprintf("%c", 39)
			for (i = 1; i <= length(raw); i++) {
				c = substr(raw, i, 1)
				if (c == q) quoted = !quoted
				else if (!quoted && c == "\\") value = value substr(raw, ++i, 1)
				else if (!quoted && c == " ") { if (value != "") print value; value = "" }
				else value = value c
			}
			if (value != "") print value
		}'
}

settings_balancer_overrides() {
	uci_list_items settings balancer_override
}
