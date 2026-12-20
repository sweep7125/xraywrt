#!/bin/ash

# Read-only status for LuCI and the CLI.

service_enabled() {
	local link=""

	for link in /etc/rc.d/S*xraywrt; do
		[ -e "$link" ] && return 0
	done
	return 1
}

service_state() {
	local running="${1:-}"

	[ -n "$running" ] || running="$(json_bool service_running)"
	if [ "$running" = true ]; then
		if [ -f "$DEGRADED_FILE" ]; then echo degraded
		elif [ -f "$RUNNING_MARKER" ]; then echo running
		else echo starting
		fi
	elif [ -f "$USER_STOP_FILE" ]; then echo stopped
	elif [ -f "$LAST_ERROR_FILE" ]; then echo failed
	# A boot start builds the config in the supervisor before Xray runs.
	elif supervisor_alive; then echo starting
	else echo stopped
	fi
}

# Read small snapshots without an external cat; callers strip trailing newlines.
status_file_read() {
	local line=""

	{
		while IFS= read -r line || [ -n "$line" ]; do
			printf '%s\n' "$line"
		done <"$1"
	} 2>/dev/null || :
}

health_json() {
	case "$(status_file_read "$HEALTH_FILE")" in
	ok) echo true ;;
	fail) echo false ;;
	*) echo null ;;
	esac
}

degraded_reason() {
	[ -f "$DEGRADED_FILE" ] || return 0
	case "$(status_file_read "$DEGRADED_FILE")" in
	observatory) echo observatory ;;
	*) echo dns ;;
	esac
}

service_state_json() {
	local running=false policy=false

	service_running && running=true
	nft_active && route_active && policy=true
	xraywrt-json build service --argjson running "$running" --argjson policy "$policy" \
		--argjson enabled "$(json_bool service_enabled)" \
		--arg state "$(service_state "$running")" \
		--arg degraded_reason "$(degraded_reason)" \
		--argjson dns_ok "$(health_json)" \
		--arg apply_warning "$(error_text "$APPLY_WARNING_FILE" 2>/dev/null)" \
		--arg last_error "$(error_text "$LAST_ERROR_FILE" 2>/dev/null)"
}

# Last recorded check of the installed config: true, false or null (unknown).
# Status never runs the core itself (slow and memory-hungry on routers).
config_valid_json() {
	if [ -f "$CONFIG_OK_FILE" ] && ! [ "$XRAY_CONFIG" -nt "$CONFIG_OK_FILE" ]; then
		echo true
	elif [ -f "$CONFIG_ERR_FILE" ] && ! [ "$XRAY_CONFIG" -nt "$CONFIG_ERR_FILE" ]; then
		echo false
	else
		echo null
	fi
}

# version_older <a.b.c> <a.b.c>: the first is older; anything else is not.
version_older() {
	local version="$1" minimum="$2" v m

	case "$version" in
	.* | *. | *..* | *.*.*.*) return 1 ;;
	*.*.*) ;;
	*) return 1 ;;
	esac
	while :; do
		v="${version%%.*}"
		m="${minimum%%.*}"
		[ "$v" -eq "$m" ] || { [ "$v" -lt "$m" ]; return; }
		[ "$version" != "$v" ] || return 1
		version="${version#*.}"
		minimum="${minimum#*.}"
	done
}

# The firewall requirement depends on the upstream version, not the package revision.
core_outdated() {
	version_older "${1%%[!0-9.]*}" "${MIN_CORE%-r*}"
}

# Profile warnings for the Overview (spec 15): `warn`, `ignored`.
status_warnings() {
	local minimum=""

	# Compare the installed package, not stale core.json or a custom binary's version.
	if [ -n "${1:-}" ] && core_outdated "$1"; then
		code_message core_outdated 'Update the Xray core to %s or newer.' "${MIN_CORE%-r*}"
		printf '\n'
	fi
	if [ "${DISCORD_VOICE:-0}" = 1 ] && [ "${POLICY_MODE:-}" = fake-ip ] &&
		{ [ "$(status_file_read "$NFT_APPLIED_FILE.discord_voice")" != 1 ] || ! nft_active; }; then
		code_message discord_voice_accounting 'Discord Voice inactive: enable conntrack accounting if needed (nf_conntrack_acct=1) and restart XrayWRT.'
		printf '\n'
	fi
	[ -r "$PROFILE_FILE" ] || return 0
	# Compared at every status, so the notice goes away once the app is updated.
	minimum="$(sed -n 's/^min-version //p' "$PROFILE_FILE" | head -n 1)"
	if [ -n "$minimum" ] && version_older "$PKG_VERSION" "$minimum"; then
		code_message app_outdated "The provider's configuration is made for XrayWRT %s or newer. Installed: %s." "$minimum" "$PKG_VERSION"
		printf '\n'
	fi
	# Cached warning records can belong to the previous subscription or a repaired selection.
	if config_hidden; then
		# These warnings include tags, including in their translated arguments.
		sed -En '/\[E:(outbound_mark|inbound_listen|inbound_socket|inbound_tun|rules_target_missing|rules_too_large|rule_ignored)\|/d; s/^warn //p' "$PROFILE_FILE"
	else
		sed -n 's/^warn //p' "$PROFILE_FILE"
	fi
	sed -n 's/^ignored //p' "$PROFILE_FILE" | while IFS= read -r setting; do
		code_message setting_ignored "ignored invalid or unknown setting '%s'" "$setting"
		printf '\n'
	done
	return 0
}

# Pass only display records, not provider lists or asset URLs, to the JSON builder.
status_profile_records() {
	[ -r "$PROFILE_FILE" ] || return 0
	sed -En '/^(profile|profile-pinned|mode-source|fake-enabled|fake-domains|direct-domains|sniff|geodata-ref) /p; s/^(geodata [^ ]*) .*/\1/p' "$PROFILE_FILE"
}

# Check the local catalog without waiting for Xray's live API. The generator
# records the answer; a profile written before that record parses the config.
status_has_balancers() {
	[ "${1:-}" = true ] || return 1
	case "$(profile_get balancer-choice)" in
	1) return 0 ;;
	0) ;;
	*)
		if grep -q '"balancers"' "$RUNTIME_CONFIG" 2>/dev/null && xraywrt-json balancers has-choice "$RUNTIME_CONFIG" 2>/dev/null; then
			return 0
		fi
		;;
	esac
	[ -n "$(settings_balancer_overrides 2>/dev/null)" ]
}

status_json() {
	local running=false policy=false policy6=false config_valid=null config_error="" errors="" installed_core=""

	settings_load 2>/dev/null || {
		errors="$(code_message settings_invalid "Invalid XrayWRT settings")"
		# Hide rejected records from all status readers if the invalid cache could not be removed.
		if [ -f "$PROFILE_FILE" ] && ! profile_schema_valid; then
			local PROFILE_FILE=""
		fi
	}
	service_running && running=true
	nft_active && route_active && policy=true
	[ "$policy" = false ] || ! route_rule_present 6 || policy6=true
	config_valid="$(config_valid_json)"
	[ "$config_valid" = false ] && config_error="$(error_text "$CONFIG_ERR_FILE" 2>/dev/null)"
	route_state_read 2>/dev/null

	installed_core="$(pkg_version "$CORE_PACKAGE")" || installed_core=""
	xraywrt-json build status \
		--arg observatory_signal "$(test -f "$OBSERVATORY_FILE" && echo 1)" \
		--arg has_balancers "$(status_has_balancers "$running" && echo 1)" \
		--argjson running "$running" \
		--argjson enabled "$(json_bool service_enabled)" \
		--argjson dns_ok "$(health_json)" \
		--arg state "$(service_state "$running")" \
		--arg degraded_reason "$(degraded_reason)" \
		--arg apply_warning "$(error_text "$APPLY_WARNING_FILE" 2>/dev/null)" \
		--arg last_error "$(error_text "$LAST_ERROR_FILE" 2>/dev/null)" \
		--arg subscription_error "$(error_text "$SUBSCRIPTION_ERROR_FILE" 2>/dev/null)" \
		--argjson policy "$policy" --argjson policy6 "$policy6" \
		--argjson config_valid "$config_valid" \
		--argjson config_backup "$(json_bool test -f "$XRAY_CONFIG_BACKUP")" \
		--arg config_error "$config_error" \
		--arg dns_mode "${DNS_MODE:-}" \
		--arg update_state "$UPDATE_STATE" --arg package_update_interval "${PACKAGE_UPDATE_INTERVAL:-never}" --arg update_channel "${UPDATE_CHANNEL:-}" \
		--arg geodata_interval "${GEODATA_INTERVAL:-provider}" --arg lists_override "$(contains_override lists_interval && echo 1)" \
		--arg lists_interval "${LISTS_INTERVAL:-0}" --arg lists_updated "$(date -r "$PKG_STATE_DIR/lists-stamp" +%s 2>/dev/null)" \
		--arg geodata_cron "$(profile_get geodata-cron)" \
		--arg version "$PKG_VERSION" \
		--arg core "$([ -n "$installed_core" ] && core_version)" --arg core_package "$installed_core" \
		--arg mode "${POLICY_MODE:-}" \
		--arg provider "$(settings_provider_entries)" --arg overrides "$PROVIDER_OVERRIDES" \
		--arg block_client_ipv6 "${BLOCK_CLIENT_IPV6:-0}" \
		--arg dns_hijack "${DNS_HIJACK:-}" --arg disable_quic "${DISABLE_QUIC:-}" \
		--arg url "${SUBSCRIPTION_URL:-}" \
		--arg custom "$(dns_global_custom_servers | tr '\n' ' ')" \
		--arg table "${ROUTE_TABLE:-}" \
		--arg priority "${ROUTE_PRIORITY:-}" \
		--arg interfaces "${SOURCE_INTERFACES:-}" \
		--arg dst "$(lists_count dst)" --arg src "$(lists_count src)" --arg direct "$(lists_count direct)" \
		--arg direct_src "$(lists_count direct_src)" \
		--arg errors "$errors" \
		--arg profile_name "${PROFILE_NAME:-}" --arg records "$(status_profile_records)" \
		--arg warnings "$(status_warnings "$installed_core")" \
		--arg share_dir "$XRAY_SHARE_DIR"
}

# Provider profile for the Lists page: mode, DNS, provider settings,
# the user's overrides and provider list state.
profile_json() {
	local configured_url=""
	if [ "${1:-}" = --compact ]; then
		set --
		if settings_load 2>/dev/null; then
			configured_url="$SUBSCRIPTION_URL"
			set -- --arg mode "$POLICY_MODE" --arg locked "${PROVIDER_LOCKS:-}" --arg provider "$(settings_provider_entries)" \
				--arg provider_lists "$({ lists_provided dst || lists_provided direct; } && echo 1)" --arg valid 1
		else
			configured_url="$(subscription_option "$(uci_get subscription)" url)"
		fi
		xraywrt-json build profile-compact "$@" \
			--arg hide_config "$(config_hidden && echo 1)" \
			--arg configured "$([ -n "$configured_url" ] && echo 1)" \
			--arg backup "$([ -f "$XRAY_CONFIG_BACKUP" ] && echo 1)" \
			--arg auto "$(uci_get subscription_interval provider)" \
			--arg effective "$([ -z "$configured_url" ] || settings_subscription_interval)"
		return
	fi
	settings_load || return 1
	if config_hidden; then
		set -- --arg hide_config 1
	else
		set -- --arg sniff_skipped_targets "$(profile_entries rules-sniff-skipped-target)" \
			--arg targets "$(lists_rule_targets)" --arg reserved "$(profile_entries rules-reserved)"
	fi
	# Fixed tag names only, so not hidden with the configuration.
	set -- "$@" --arg site_tag_warnings "$(profile_entries warn | grep -E '\[E:(rules_(direct|proxy)_tags\||direct_missing\])')"
	xraywrt-json build profile "$@" \
		--arg mode "$POLICY_MODE" --arg locked "${PROVIDER_LOCKS:-}" --arg records "$(status_profile_records)" --arg dns "$DNS_MODE" \
		--arg provider "$(settings_provider_entries)" \
		--arg overrides "$PROVIDER_OVERRIDES" \
		--arg provider_lists "$({ lists_provided dst || lists_provided direct; } && echo 1)"
}

diagnostics_json() {
	local dns_error="" package="" installed="" conflicts="" flash="" ram="" rss="" pid="" tmp_xraywrt="" config_valid=""
	local uptime="" xray_uptime=""

	dns_error="$(dns_guard 2>&1)" || :
	installed="$(pkg_installed_names)"
	for package in $CONFLICT_PACKAGES; do
		case "
$installed
" in
		*"
$package
"*) conflicts="${conflicts}${package}
" ;;
		esac
	done
	tmp_xraywrt="$(du -sk "$PKG_TMP_DIR" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { print $1; exit }')"
	flash="$(df -kP /opt/xraywrt 2>/dev/null | awk 'END { if (NR > 1 && $4 ~ /^[0-9]+$/) print $4 }')"
	ram="$(awk '$1 == "MemAvailable:" && $2 ~ /^[0-9]+$/ { print $2; exit }' "$MEMINFO_FILE" 2>/dev/null)"
	uptime="$(awk '{ printf "%d\n", $1 }' /proc/uptime 2>/dev/null)"
	if pid="$(service_pid)"; then
		rss="$(awk '$1 == "VmRSS:" && $2 ~ /^[0-9]+$/ { print $2; exit }' "/proc/$pid/status" 2>/dev/null)"
		# Field 22 is the start time in USER_HZ ticks (100 on Linux); comm may hold spaces.
		xray_uptime="$(awk -v up="$uptime" '{ sub(/.*\) /, "") }
			up ~ /^[0-9]+$/ && $20 ~ /^[0-9]+$/ { print up - int($20 / 100) }' "/proc/$pid/stat" 2>/dev/null)"
	fi
	config_valid="$(config_valid_json)"
	xraywrt-json build diagnostics --arg model "$(head -c 256 /tmp/sysinfo/model 2>/dev/null)" \
		--arg conflicts "$conflicts" --arg flash "$flash" --arg ram "$ram" \
		--arg rss "$rss" --arg tmp_xraywrt "$tmp_xraywrt" \
		--arg openwrt "$(awk -F= '$1 ~ /^DISTRIB_(DESCRIPTION|TARGET|ARCH)$/ { gsub(/^[\047"]|[\047"]$/, "", $2); v[$1] = $2 }
			END { print v["DISTRIB_DESCRIPTION"] " " v["DISTRIB_TARGET"] " " v["DISTRIB_ARCH"] }' /etc/openwrt_release 2>/dev/null)" \
		--arg uptime "$uptime" --arg xray_uptime "$xray_uptime" \
		--arg local_time "$(TZ="$(cat "$SYSTEM_TZ_FILE" 2>/dev/null)" date '+%Y-%m-%d %H:%M %Z (%z)')" \
		--arg conntrack "$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)" \
		--arg conntrack_max "$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)" \
		--arg offload "$(uci -q get firewall.@defaults[0].flow_offloading)" --arg offload_hw "$(uci -q get firewall.@defaults[0].flow_offloading_hw)" \
		--arg wan_dns "$(dns_wan_servers)" \
		--arg dns_guard_error "$(printf '%s' "$dns_error" | error_text)" \
		--argjson config_valid "$config_valid" \
		--arg config_output "$([ "$config_valid" != false ] || cat "$CONFIG_ERR_FILE" 2>/dev/null)"
}

logs_json() {
	local limit="${1:-200}" detail="${2:-}" pattern='xraywrt|xray'

	is_uint "$limit" && [ "$limit" -ge 1 ] || limit=200
	[ "$limit" -le 1000 ] || limit=1000
	have_command logread || {
		xraywrt-json build logs --argjson available false
		return 0
	}
	# The report also keeps the system lines that explain our failures (not dnsmasq-dhcp:
	# leases carry device names); procd lines about the service already match xraywrt.
	[ "$detail" != full ] ||
		pattern="$pattern|dnsmasq\\[|out of memory|oom-kill|oom_reaper|nf_conntrack: table full|netifd: .*(is now (up|down)|link is (up|down))|fw4|firewall"
	# Drop every core line about DNS traffic to the core DNS port, not only the watchdog's
	# probe (one line every 15 s buries everything else).
	logread 2>/dev/null | grep -iE "$pattern" | {
		# The report keeps of dnsmasq (hundreds of lines per restart) only its starts, stops,
		# upstreams and problems, never query logging (it shows lookups); of the core's
		# start-up banner only the version line.
		if [ "$detail" = full ]; then awk '
			/dnsmasq\[[0-9]+\]: / && (/dnsmasq\[[0-9]+\]: ([0-9]+ [^ ]+ )?(query\[|forwarded |reply |cached |config |validation |dnssec-query\[|(ipset|nftset) add |\/)/ ||
				tolower($0) !~ /: started, version|: exiting|using nameserver|failed|error|warning|cannot|refused|maximum number of concurrent dns queries|bad |no servers found|dns-rebind/) { next }
			/A unified platform for anti-censorship\.$|\] infra\/conf\/serial: Reading config: / { next }
			{ print }'
		else grep -vF "handling DNS traffic to 127.0.0.1:$XRAY_DNS_PORT/udp"; fi
	} | tail -n "$limit" | xraywrt-json build logs --rawfile l /dev/stdin
}
