#!/bin/ash

# Runtime Xray config from the provider's JSON (spec 6): xray-config.uc does
# the work through `xraywrt-json gen`; this wrapper feeds it the router
# parameters, keys the result and runs `xray run -test`.

# Router parameters for the generator, from settings_load (spec 6.1).
xray_params_json() {
	local rules="" remote=""

	[ ! -f "$RULES_FILE" ] || rules="$RULES_FILE"
	remote="$(lists_rules_remote_json)" || return 1
	# shellcheck disable=SC2086 # UCI list: one value per word
	xraywrt-json build object \
		--arg mode "${UCI_MODE:-core}" \
		--argjson mode_override "$(json_bool test "${MODE_OVERRIDE:-0}" = 1)" \
		--arg profile "${PROFILE_NAME:-}" \
		--argjson from_subscription "$(json_bool test -n "${SUBSCRIPTION_URL:-}${SUBSCRIPTION_INSTALLING:-}")" \
		--argjson geodata_asset "${GEODATA_ASSETS_JSON:-[]}" \
		--arg geodata_interval "${GEODATA_INTERVAL:-provider}" --argjson cron_minute "${CRON_MINUTE:-17}" \
		--arg log_level "${UCI_CORE_LOG_LEVEL:-warning}" \
		--argjson log_level_override "$(json_bool test "${LOG_LEVEL_OVERRIDE:-0}" = 1)" \
		--argjson mark "$((XRAY_ROUTING_MARK))" \
		--argjson ipv6 "$(json_bool route_ipv6_enabled)" \
		--arg api_listen "$XRAY_API_SOCKET,0600" \
		--argjson ports "{\"tproxy\":$XRAY_TPROXY_PORT,\"direct\":$XRAY_DIRECT_TPROXY_PORT,\"dns\":$XRAY_DNS_PORT}" \
		--arg fakeip_range "$FAKEIP_RANGE" \
		--arg fakeip_range6 "$FAKEIP_RANGE6" \
		--argjson wan_dns "$(dns_wan_servers | xraywrt-json lines)" \
		--arg rules_file "$rules" \
		--argjson rules_remote "$remote"
}

# Fingerprint of every generator input: params, source, domain lists and the
# generator itself. xray_config_key <src> [params]
xray_config_key() {
	local src="$1" params="${2:-}" lib="" key="" source_hash="" lib_hash="" rules_hash="" remote_hashes=""

	[ -r "$src" ] || {
		err_code config_missing "Xray config not found: %s" "$src"
		return 1
	}
	lib="$(xraywrt_lib_dir)"
	[ -n "$params" ] || params="$(xray_params_json)" || return 1
	source_hash="$(sha256sum <"$src")" || return 1
	lib_hash="$(sha256sum <"$lib/xray-config.uc")" || return 1
	if [ -f "$RULES_FILE" ]; then
		rules_hash="$(sha256sum <"$RULES_FILE")" || return 1
	fi
	remote_hashes="$(lists_rules_remote_hashes)" || return 1
	key="$(printf '%s\n' "$params" "$source_hash" "$lib_hash" "$rules_hash" "$remote_hashes" | sha256sum)" || return 1
	printf '%s\n' "${key%% *}"
}

# xray_config_generate <src> <dst> [params] [start|live]
# Returns 2 when the config itself is rejected ("config: ..."), 1 otherwise.
xray_config_generate() {
	local src="$1" dst="$2" tmp="" params="${3:-}" line="" hash=""

	[ -r "$src" ] || {
		err_code config_missing "Xray config not found: %s" "$src"
		return 1
	}
	[ -n "$params" ] || params="$(xray_params_json)" || return 1
	case "$dst" in */*) ensure_dir "${dst%/*}" || return 1 ;; esac
	tmp="$dst.tmp.$$"
	printf '%s\n' "$params" >"$tmp.params" || return 1
	# Pin one inode for both reads: an install or rollback can rename the source.
	if ! {
		hash="$(sha256sum <&3)" && (
			# The generator parses up to 8 MiB: let the kernel kill it before the router.
			{ printf '1000\n' >/proc/self/oom_score_adj; } 2>/dev/null || :
			exec xraywrt-json gen /proc/self/fd/3 "$tmp" "$tmp.params"
		)
	} 2>"$tmp.err" 3<"$src"; then
		line="$(sed -n 's/^xraywrt-json: //p' "$tmp.err" | tail -n 1)"
		rm -f "$tmp" "$tmp.profile" "$tmp.params" "$tmp.err"
		# The generator only knows the pinned descriptor path.
		case "$line" in *' /proc/self/fd/3') line="${line% /proc/self/fd/3} $src" ;; esac
		case "$line" in
		'config: no WAN DNS server '*)
			err "$line"
			# Empty WAN DNS at boot: not the config's fault, the WAN ifup retries.
			[ -n "$(dns_wan_servers)" ] || return 1
			return 2
			;;
		config:*)
			err "$line"
			return 2
			;;
		esac
		err "Failed to generate runtime config${line:+: $line}"
		return 1
	fi
	rm -f "$tmp.params" "$tmp.err"
	sed -n 's/^warn //p' "$tmp.profile" | while IFS= read -r line; do warn "config: $line"; done
	sed -n 's/^ignored //p' "$tmp.profile" | while IFS= read -r line; do
		warn_code setting_ignored "xraywrt: ignored invalid or unknown setting '%s'" "$line"
	done
	if ! lists_profile_filter "$tmp.profile" || ! printf 'source %s\n' "${hash%% *}" >>"$tmp.profile"; then
		rm -f "$tmp" "$tmp.profile"
		err "Failed to generate runtime config"
		return 1
	fi
	# Guard the generated profile before either file replaces a live one.
	if [ -n "${4:-}" ] && ! PROFILE_FILE="$tmp.profile" dns_guard "$4"; then
		rm -f "$tmp" "$tmp.profile"
		return 1
	fi
	chmod 600 "$tmp" && mv -f "$tmp.profile" "$dst.profile" && mv -f "$tmp" "$dst"
}

# Populate the caller's local snapshot; generation retries capture if it fails.
xray_config_prepare() {
	if XRAY_RULE_REMOTE="$(lists_rules_remote_pairs)"; then
		if params="$(xray_params_json)"; then
			inputs="$(xray_config_key "$1" "$params" 2>/dev/null)" || inputs=""
		else
			params=""
		fi
	else
		unset XRAY_RULE_REMOTE
	fi
}

# Remember the inputs $RUNTIME_CONFIG was generated from, or forget them with
# no key. Callers drop the key before replacing the config and store it only
# once the new config is live, so it never claims a file it does not describe.
runtime_config_key_store() {
	local file="$RUNTIME_CONFIG.inputs"

	rm -f "$file"
	[ -n "$1" ] || return 0
	{ printf '%s\n' "$1" >"$file.tmp.$$" && chmod 600 "$file.tmp.$$" && mv -f "$file.tmp.$$" "$file"; } ||
		rm -f "$file" "$file.tmp.$$"
	return 0
}

# Optional source digest lets the fresh path check all records in one pass.
profile_schema_valid() {
	awk -v hash="${1:-}" '
		$0 == "profile-schema 1" { schema = 1 }
		/^fake-enabled [01]$/ { fake = 1 }
		$0 == "source " hash { matched = 1 }
		END { exit !(schema && fake && (hash == "" || matched)) }
	' "$PROFILE_FILE"
}

profile_fresh() {
	local hash=""

	[ -r "$XRAY_CONFIG" ] && [ -f "$PROFILE_FILE" ] || return 1
	hash="$(sha256sum <"$XRAY_CONFIG")" || return 1
	profile_schema_valid "${hash%% *}"
}

# A racing rebuild may publish after rollback; the next reader detects it.
profile_ensure() {
	local scratch="$PKG_TMP_DIR/profile.$$.json" XRAYWRT_QUIET=1

	profile_fresh && return 0
	if [ -f "$PROFILE_FILE" ] && ! profile_schema_valid; then
		# A failed rebuild must not leave legacy records trusted by readers.
		rm -f "$PROFILE_FILE" || return 1
	fi
	[ -r "$XRAY_CONFIG" ] || return 1
	ensure_dir "$PKG_TMP_DIR" || return 1
	if xray_config_generate "$XRAY_CONFIG" "$scratch" 2>/dev/null &&
		mv -f "$scratch.profile" "$PROFILE_FILE"; then
		rm -f "$scratch"
		return 0
	fi
	rm -f "$scratch" "$scratch.profile"
	return 1
}

# The source digest tracks freshness, not a change in schedule or policy.
config_profile_content() {
	sed '/^source /d' "$1"
}

profile_get() {
	[ -r "$PROFILE_FILE" ] || return 0
	sed -n "/^$1 /{s/^$1 //p;q;}" "$PROFILE_FILE"
}

# Provider only: never consult provider_override. A profile built without the
# subscription notes `has hide-config`; check the source then, and on cold boot.
config_hidden() {
	local id="" name="" hidden

	[ "$(profile_get 'set hide_config')" != 1 ] || return 0
	id="$(uci_get subscription)"
	# Same gate as from_subscription: hide-config of a hand-entered config has no effect.
	# Another lock holder may be installing a first subscription, saved to UCI only afterwards.
	[ -n "$(subscription_option "$id" url)${SUBSCRIPTION_INSTALLING:-}" ] || lock_busy || return 1
	if [ ! -e "$XRAY_CONFIG" ]; then
		[ -e "$RUNTIME_CONFIG" ]
		return
	fi
	if [ "${1:-}" = source ]; then
		hidden="$(xraywrt-json config-hidden "$XRAY_CONFIG" 2>/dev/null)" || return 0
		[ "$hidden" != false ]
		return
	fi
	if [ "${1:-}" != runtime ] && profile_fresh && ! profile_has hide-config; then
		return 1
	fi
	if subscription_id_valid "$id"; then
		name="$(subscription_option "$id" profile)"
	else
		name="$(uci_get profile)"
	fi
	hidden="$(xraywrt-json config-hidden "$XRAY_CONFIG" "$name" 2>/dev/null)" || return 0
	[ "$hidden" != false ]
}

profile_has() {
	[ -r "$PROFILE_FILE" ] && grep -qx "has $1" "$PROFILE_FILE"
}

profile_entries() {
	[ -r "$PROFILE_FILE" ] || return 0
	sed -n "s/^$1 //p" "$PROFILE_FILE"
}

# A start may reuse a successful test only for these bytes, this core and
# the same geodata files.
xray_config_test_key() {
	local hash="" version="" share=""

	hash="$(sha256sum "$1" 2>/dev/null)" || return 1
	version="$(core_version "${2:-$XRAY_BIN}" 2>/dev/null)" || return 1
	[ -n "$version" ] || return 1
	local file=""
	set --
	for file in "$XRAY_SHARE_DIR"/*.dat; do
		[ ! -f "$file" ] || set -- "$@" "$file"
	done
	if [ "$#" -gt 0 ]; then share="$(sha256sum "$@")" || return 1; fi
	share="$(printf '%s' "$share" | sha256sum)" || return 1
	printf '%s %s %s\n' "${hash%% *}" "$version" "${share%% *}"
}

# Always execute the core on these assets, without publishing or caching them.
# Returns the core's status: above 128 means a signal, usually the OOM killer.
xray_config_test_run() {
	local config="$1" bin="$2" assets="$3" rc=0 reason=""

	CONFIG_TEST_OUTPUT="$(
		{ printf '1000\n' >/proc/self/oom_score_adj; } 2>/dev/null || :
		XRAY_LOCATION_ASSET="$assets" exec "$bin" run -test -c "$config" 2>&1
	)" || rc=$?
	[ "$rc" != 0 ] || return 0
	# Deprecation warnings (one per server) would push the reason out of the stored 4096 bytes.
	# Keep them only if nothing else was printed.
	reason="$(printf '%s\n' "$CONFIG_TEST_OUTPUT" | grep -Ev '^(Xray|ferrum) [^ ]+ \(|^A unified platform|^[0-9/]+ [0-9:.]+ \[(Info|Debug|Warning)\] ')" || :
	[ -z "$reason" ] || CONFIG_TEST_OUTPUT="$reason"
	printf '%s\n' "$CONFIG_TEST_OUTPUT" | tail -n 20 >&2
	return "$rc"
}

# Validate a generated config with Xray itself (`run -test`). Its own error
# text is the most useful message for the user, so it is passed through.
# <previous>: see geodata_ensure. <settle>: hold keeps the geodata backups for config_install.
xray_config_test() {
	local config="$1" bin="${2:-$XRAY_BIN}" key="${3:-}" previous="${4:-}" settle="${5:-ok}" assets="$XRAY_SHARE_DIR" file="" warning="" rc=0

	CONFIG_TEST_OUTPUT=""
	CONFIG_REJECTED=0
	GEODATA_TRANSIENT=0
	[ -x "$bin" ] || {
		CONFIG_TEST_OUTPUT="$(code_message core_missing "core missing, run core-update")"
		err "$CONFIG_TEST_OUTPUT"
		return 1
	}
	# Missing files are staged in RAM; the core must read the candidate set.
	geodata_ensure "$config.profile" 0 "$previous" || {
		CONFIG_TEST_OUTPUT="$GEODATA_ERROR"
		case "$GEODATA_ERROR" in
		*'[E:geodata_missing|'*)
			# No asset provides the file: every retry fails the same way, like Xray's own verdict.
			CONFIG_REJECTED=1
			err "$GEODATA_ERROR"
			;;
		# The start error; procd or init's "Start failed" logs it once per attempt.
		?*) printf 'Error: %s\n' "$GEODATA_ERROR" >&2 ;;
		esac
		geodata_settle err
		return 1
	}
	for file in $GEODATA_FETCHED; do
		grep -qxF "geodata-ref $file" "$config.profile" && continue
		warning="$(code_message geodata_unverified 'These files are not used by the current settings, so they cannot be checked now. They will be checked when settings start using them.')"
		grep -qxF "warn $warning" "$config.profile" || printf 'warn %s\n' "$warning" >>"$config.profile"
		warn "$warning"
	done
	[ -z "$GEODATA_FETCHED" ] || { key=""; assets="$GEODATA_TMP_DIR/assets"; }
	xray_config_test_run "$config" "$bin" "$assets" || rc=$?
	if [ "$rc" = 0 ]; then
		if ! geodata_publish || ! geodata_settle "$settle"; then
			geodata_settle err
			CONFIG_TEST_OUTPUT="$GEODATA_ERROR"
			return 1
		fi
		if [ -n "$key" ] || key="$(xray_config_test_key "$config" "$bin")"; then
			ensure_dir "$PKG_STATE_DIR" && atomic_write "$CONFIG_TESTED_FILE" "$key"
		fi
		return 0
	fi
	if [ "$rc" = 137 ]; then
		# Killed, not rejected (OOM): same as a failed download, a retry may help.
		GEODATA_TRANSIENT=1
		CONFIG_TEST_OUTPUT="$(code_message config_test_oom "Not enough memory to check the configuration")"
		err "$CONFIG_TEST_OUTPUT"
	else
		CONFIG_REJECTED=1
		err_code config_rejected "Xray rejected the configuration"
	fi
	geodata_settle err
	return 1
}

# Remember the last check of a config built from $XRAY_CONFIG, so status
# never has to run the core. ok|err (err keeps Xray's last 20 lines).
config_check_record() {
	ensure_dir "$PKG_STATE_DIR" || return 1
	# runtime_config_build remembers a new rejection after this.
	rm -f "$CONFIG_REJECTED_FILE"
	if [ "$1" = ok ]; then
		rm -f "$CONFIG_ERR_FILE" "$CONFIG_INVALID_FILE"
		touch "$CONFIG_OK_FILE"
	else
		# A rejection waits for config/UCI changes or a manual Start; a failed
		# geodata download is retried by the next hotplug.
		[ ! -x "$XRAY_BIN" ] || [ "${GEODATA_TRANSIENT:-0}" = 1 ] || : >"$CONFIG_INVALID_FILE"
		rm -f "$CONFIG_OK_FILE"
		printf '%s\n' "$CONFIG_TEST_OUTPUT" | tail -n 20 | error_text >"$CONFIG_ERR_FILE"
	fi
}
