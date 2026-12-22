#!/bin/ash

# Upgrade steps for the settings of published versions (0.1.0 and later). Every step is
# idempotent, and a cut between two of them is repaired by the next run.

# $1: settings, or the section of a saved subscription.
migrate_provider_options() {
	local section="$1" opt="" key=""

	key="$PKG_CONFIG.$section.mode"
	case "$(uci -q get "$key")" in
	proxy-first) uci set "$key=core" || return 1 ;;
	direct-first)
		case " $(uci -q get "$PKG_CONFIG.$section.provider_override") " in
		*" mode "*) ;;
		*) uci add_list "$PKG_CONFIG.$section.provider_override=mode" || return 1 ;;
		esac
		uci set "$key=fake-ip" || return 1
		;;
	esac
	for opt in dns_forward_other_types block_https_svcb bypass_ntp bypass_subscription_dns netbird_proxy netbird_mark netbird_interface dns_hijack disable_quic block_client_ipv6; do
		key="$PKG_CONFIG.$section.$opt"
		case "$opt" in
		dns_hijack)
			[ "$(uci_get dns_hijack_migrated)" != 1 ] && [ "$(uci -q get "$key")" = 0 ] || continue
			;;
		disable_quic | block_client_ipv6)
			# Only the first upgrade can treat zero as the old shipped default.
			[ "$(uci_get provider_defaults_migrated)" != 1 ] && [ "$(uci -q get "$key")" = 0 ] || continue
			;;
		esac
		# The value goes last: after a cut it still tells the next run to clear the override.
		# del_list records a change even when the item is not in the list.
		case " $(uci -q get "$PKG_CONFIG.$section.provider_override") " in
		*" $opt "*) uci -q del_list "$PKG_CONFIG.$section.provider_override=$opt" || : ;;
		esac
		if uci -q get "$key" >/dev/null; then uci -q delete "$key" || return 1; fi
	done
	for opt in dns_raw_upstream dns_raw_via dns_raw_lost; do
		uci -q delete "$PKG_CONFIG.$section.$opt" || :
	done
}

migrate_settings() {
	local opt="" section=""

	for section in settings $(subscription_ids); do
		migrate_provider_options "$section" || return 1
	done
	[ -n "$(uci_get lists_interval)" ] || uci_set lists_interval 0
	[ -n "$(uci_get core_log_level)" ] || uci_set core_log_level warning
	case "$(uci_get subscription_auto_update)" in
	0) uci_set subscription_interval never || return 1 ;;
	1) uci_set subscription_interval provider || return 1 ;;
	esac
	# Spec 13: new XrayWRT options; DNS upstreams stay empty (WAN DNS).
	[ -n "$(uci_get mode)" ] || uci_set mode core
	for opt in subscription_auto_update geodata_cron; do
		[ -z "$(uci_get "$opt")" ] || uci -q delete "$PKG_CONFIG.settings.$opt"
	done
	# balancer_override has no defaults; preserve every saved list item (spec 16).
	[ "$(uci_get provider_defaults_migrated)" = 1 ] || uci_set provider_defaults_migrated 1 || return 1
	[ "$(uci_get dns_hijack_migrated)" = 1 ] || uci_set dns_hijack_migrated 1 || return 1
	# 0.2.1 to 0.2.5 shipped 'never', so it does not say what the user wants: once, it becomes the new default.
	if [ "$(uci_get update_default_migrated)" != 1 ]; then
		[ "$(uci_get package_update_interval)" != never ] || uci -q delete "$PKG_CONFIG.settings.package_update_interval" || return 1
		uci_set update_default_migrated 1 || return 1
	fi
	# Nothing converted: a full flash must not fail the upgrade.
	[ -z "$(uci -q changes "$PKG_CONFIG")" ] || uci_commit
}

migrate() {
	migrate_settings || return 1
	# Rebuilt by the next settings_load through the provider URL filter.
	rm -f "$PROFILE_FILE"
	settings_ensure_generated
}
