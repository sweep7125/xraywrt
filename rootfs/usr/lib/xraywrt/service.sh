#!/bin/ash

# Service lifecycle: runtime directories, policy apply/cleanup, the procd payload with its
# DNS watchdog, reload and scheduled updates.

# Private runtime directories; nothing in the core directory is moved or linked.
runtime_dirs_init() {
	ensure_dir "$PKG_TMP_DIR" && ensure_dir "$PKG_STATE_DIR" || return 1
	chmod 700 "$PKG_STATE_DIR" "$PKG_TMP_DIR" || return 1
	lists_ensure_files
}

apply_partial_message() {
	code_message apply_partial 'Settings were accepted, but routing could not be applied. Restart XrayWRT to retry; review the system log if it fails again.'
}

# After a failed service_reload: the reason it stored for refused settings, else the general text.
apply_failed_message() {
	if grep -qF '[E:apply_rejected]' "$APPLY_WARNING_FILE" 2>/dev/null; then
		grep -Ev "$LISTS_WARNING_PATTERN" "$APPLY_WARNING_FILE"
	else
		apply_partial_message
	fi
}

# A running service uses older settings than the saved ones: a restart would build the refused ones.
settings_refused() {
	service_running && grep -qF '[E:apply_rejected]' "$APPLY_WARNING_FILE" 2>/dev/null
}

# Drop (-Ev) or keep only (-E) the list lines of the stored warning; no file when nothing is left.
apply_warning_lists() {
	local rest=""

	[ -f "$APPLY_WARNING_FILE" ] || return 0
	rest="$(grep "$1" "$LISTS_WARNING_PATTERN" "$APPLY_WARNING_FILE")" || :
	if [ -n "$rest" ]; then atomic_write "$APPLY_WARNING_FILE" "$rest"; else rm -f "$APPLY_WARNING_FILE"; fi
}

# True when the last apply left work undone. A failed list is not: a reload would not load it.
apply_warning_pending() {
	grep -qEv "$LISTS_WARNING_PATTERN" "$APPLY_WARNING_FILE" 2>/dev/null
}

# Extend accepted-operation results without changing their legacy action/changed fields.
apply_result() {
	local result="$1" warning="${2:-}" status=applied apply_pending="" warnings='[]'

	if [ -n "$warning" ]; then
		ensure_dir "$PKG_STATE_DIR" && atomic_write "$APPLY_WARNING_FILE" "$warning" || return 1
		status=partial
		warnings="$(printf '%s\n' "$warning" | xraywrt-json lines)" || return 1
	elif ! service_ready; then
		status=saved
		if service_running; then
			if [ -f "$DEGRADED_FILE" ]; then apply_pending=degraded; else apply_pending=starting; fi
		elif [ ! -f "$USER_STOP_FILE" ] && supervisor_alive; then
			# The supervisor (preparing or backing off after a failed start) applies them itself.
			apply_pending=starting
		else
			apply_pending=stopped
		fi
	fi
	set -- --arg apply_status "$status" --argjson warnings "$warnings"
	[ -z "$apply_pending" ] || set -- "$@" --arg pending_reason "$apply_pending"
	printf '%s\n' "$result" | xraywrt-json merge object "$@"
}

policy_apply() {
	settings_require || return 1

	# A failed atomic nft transaction leaves the previous live policy intact.
	nft_apply || return 1
	if route_setup && dns_apply; then
		apply_warning_lists -E
		# A ruleset that is already live (supervisor reload, respawn after a crash) is not logged again.
		[ "$NFT_LOADED" != 1 ] || log "Policy applied ($POLICY_MODE)"
		return 0
	fi
	[ ! -f "$USER_STOP_FILE" ] || policy_cleanup
	return 1
}

# run_service is long-lived: reload settings, a cron update or a UCI change
# may have switched mode, DNS or lists since it started.
policy_reapply() {
	settings_load && policy_apply
}

policy_reapply_ready() {
	policy_reapply && echo "$$" >"$RUNNING_MARKER"
}

policy_cleanup() {
	dns_cleanup
	nft_cleanup
	route_cleanup
	return 0
}

service_pid() {
	local pid=""

	{ IFS= read -r pid <"$SERVICE_PID_FILE"; } 2>/dev/null || :
	is_uint "$pid" && kill -0 "$pid" 2>/dev/null || return 1
	grep -q "$XRAY_BIN" "/proc/$pid/cmdline" 2>/dev/null || return 1
	echo "$pid"
}

service_running() {
	service_pid >/dev/null
}

supervisor_alive() {
	pgrep -f "$SUPERVISOR_PATTERN" >/dev/null 2>&1
}

# Ready = policy applied to a live Xray (run_service writes the marker).
service_ready() {
	[ -f "$RUNNING_MARKER" ] && service_running
}

# Live core: ready, or degraded (policy retained).
service_live() {
	service_ready || { service_running && [ -f "$DEGRADED_FILE" ]; }
}

# Remove leftovers of a crashed or killed service. An Xray without its
# run-service supervisor is an orphan and is stopped too.
service_recover() {
	local pid=""

	pgrep -f "$SUPERVISOR_PATTERN" >/dev/null 2>&1 && return 0
	# Only our service form (core_spawn), never a short `version`/`run -test`
	# run or another Xray instance with its own config.
	for pid in $(service_pid) $(pgrep -f "^$XRAY_BIN run -c $RUNTIME_CONFIG\$" 2>/dev/null); do
		kill -9 "$pid" 2>/dev/null
	done
	[ ! -f "$USER_STOP_FILE" ] || policy_cleanup
	rm -f "$RUNNING_MARKER" "$SERVICE_PID_FILE" "$SUPERVISOR_PID_FILE"
}

# Called under the runtime lock, after init stop was attempted outside it.
uninstall_cleanup() {
	service_recover
	# Uninstall must restore direct routing even if run-service is still alive.
	policy_cleanup
	# Inert while stopped (nothing sets the intercept mark): only uninstall removes it.
	nft_fw4_input_cleanup
	cron_sync "$CRON_MARKER" 0 ""
	# Spec 12: the xraywrt-core package removes its own binary.
	rm -rf "$XRAY_BIN.new" "$XRAY_BIN.old" "$CORE_FLASH_STAGE_DIR" "$XRAY_SHARE_DIR" "$XRAY_SUBS_DIR"/*/share
	# A journal left behind would be replayed after a reinstall.
	rm -f "$XRAY_SUBS_DIR/.switch" "$PKG_PERSIST_DIR/subscription.json" "$CORE_JSON_FILE"
	rm -rf "$POLICY_CACHE_DIR" "$PKG_TMP_DIR" "$PKG_STATE_DIR"
}

# Build and check a runtime config from $XRAY_CONFIG; remember the result.
# Without the core the generated config stays for status, the check fails.
runtime_config_build() {
	local key="" inputs="" params="" XRAY_RULE_REMOTE="" quiet="${XRAYWRT_QUIET:-0}"

	geodata_recover
	# Recovery or a completed switch during the lock wait may have changed the active settings.
	subscription_recover || warn "Cannot repair an interrupted subscription switch; the next start tries again"
	settings_load || return 1
	cron_update || warn "Failed to update cron schedule"

	xray_config_prepare "$XRAY_CONFIG"
	runtime_config_key_store ""
	# A failed build leaves no file: the respawned supervisor then rebuilds
	# from the current config rather than running a stale or rejected one.
	# A retry of a remembered rejection: the first build already logged the warnings.
	[ -z "$(find "$CONFIG_REJECTED_FILE" -mmin -30 2>/dev/null)" ] || quiet=1
	XRAYWRT_QUIET="$quiet" xray_config_generate "$XRAY_CONFIG" "$1" "$params" start || {
		# A rejected config fails the same way on every hotplug retry.
		# The parser's reason is already the last error; the check itself failed.
		[ "$?" != 2 ] || { CONFIG_TEST_OUTPUT="" GEODATA_TRANSIENT=0; config_check_record err && : >"$CONFIG_INVALID_FILE"; }
		rm -f "$1"
		return 1
	}
	[ -x "$XRAY_BIN" ] || { xray_config_test "$1"; return 1; }
	# Spec 10: files nothing needs only take flash; before the stamp key,
	# which hashes the remaining geodata.
	geodata_prune "$1.profile"
	# No core runs yet: its snapshot saves core_spawn a second pass over the files.
	geodata_snapshot || :
	key="$(xray_config_test_key "$1")" || key=""
	# The supervisor retries every few seconds: do not download geodata and test
	# the same rejected config again. A Start, or a new config, core or geodata, retests.
	# The key misses geodata downloaded during the test: retry after 30 min in case it was stale.
	if [ -n "$key" ] && [ "$key" = "$(cat "$CONFIG_REJECTED_FILE" 2>/dev/null)" ] &&
		[ -n "$(find "$CONFIG_REJECTED_FILE" -mmin -30 2>/dev/null)" ]; then
		# Without a new text Home keeps the first reason.
		: >"$CONFIG_INVALID_FILE"
		rm -f "$1"
		return 1
	fi
	if { [ -n "$key" ] && [ "$key" = "$(cat "$CONFIG_TESTED_FILE" 2>/dev/null)" ]; } ||
		xray_config_test "$1" "$XRAY_BIN" "$key"; then
		config_check_record ok
		runtime_config_key_store "$inputs"
		return 0
	fi
	config_check_record err
	# Only Xray's own verdict repeats; a failed download, low memory or an OOM kill may pass on the next retry.
	[ "${CONFIG_REJECTED:-0}" != 1 ] || [ -z "$key" ] || atomic_write "$CONFIG_REJECTED_FILE" "$key"
	rm -f "$1"
	return 1
}

cron_update() {
	settings_require || return 1

	cron_sync "$CRON_MARKER" 1 "$CRON_MINUTE * * * * /usr/bin/xraywrt auto-update >/dev/null 2>&1"
}

# Kill a process with its children, frozen first so that none is missed.
kill_tree() {
	local child=""

	kill -STOP "$1" 2>/dev/null || return 0
	for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
	kill -9 "$1" 2>/dev/null
}

# Everything that can fail before procd starts Xray, with clear errors.
service_prepare() {
	# A restored backup can hold the settings of an older version. When they cannot be
	# saved, the start goes on with the converted values that uci keeps in RAM.
	# An interrupted switch is repaired first: the conversion commits everything that is
	# staged, the user's own uncommitted `uci set` too.
	[ "$(uci_get update_default_migrated)" = 1 ] || { subscription_recover && migrate; } || warn "Failed to save the converted settings"
	settings_ensure_generated || warn "Failed to save the generated settings"
	runtime_dirs_init || return 1
	runtime_config_build "$RUNTIME_CONFIG"
}

# last_error_record <stderr-file>: the start error shown in the UI.
last_error_record() {
	local error=""

	error="$(error_text "$1" 2>/dev/null)"
	atomic_write "$LAST_ERROR_FILE" "${error:-$(code_message service_start "XrayWRT could not start. See the system log.")}"
	return 0
}

# Run service_prepare for run_service (its pid, stop and prepared). In a child: a stop signal ends it
# at once, and a download left alive would hold the runtime lock.
service_prepare_run() {
	local errfile="$LAST_ERROR_FILE.err"

	with_lock service_prepare 2>"$errfile" 9>&- &
	pid=$!
	if wait "$pid"; then
		cat "$errfile" >&2
		rm -f "$errfile"
		prepared=1
		return 0
	fi
	if [ "$stop" -eq 1 ]; then
		kill_tree "$pid"
		rm -rf "$GEODATA_TMP_DIR"
	else
		cat "$errfile" >&2
		# A repeated rejection is silent: its reason is already stored.
		[ ! -s "$errfile" ] && [ -s "$LAST_ERROR_FILE" ] || last_error_record "$errfile"
	fi
	rm -f "$errfile" "$RUNTIME_CONFIG"
	return 1
}

# For callers that need the result of a Start; prints the start error.
service_wait_started() {
	core_wait_ready && return 0
	cat "$LAST_ERROR_FILE" >&2 2>/dev/null || err_code service_start "XrayWRT could not start. See the system log."
	return 1
}

port_listening() {
	local proto="$1" port="" file=""

	port="$(printf ':%04X' "$2")"
	for file in "/proc/net/$proto" "/proc/net/${proto}6"; do
		[ -r "$file" ] || continue
		awk -v p="$port" -v tcp="$([ "$proto" = tcp ] && echo 1)" \
			'$2 ~ p"$" && (!tcp || $4 == "0A") { f = 1 } END { exit !f }' "$file" && return 0
	done
	return 1
}

wait_for_ready() {
	local pid="$1" i=0

	while [ "$i" -lt 30 ]; do
		# Called from run_service: abort when a stop was requested.
		[ "${stop:-0}" -eq 0 ] || return 1
		kill -0 "$pid" 2>/dev/null || return 1
		[ -S "$XRAY_API_SOCKET" ] && port_listening tcp "$XRAY_TPROXY_PORT" &&
			{ dns_passthrough || port_listening udp "$XRAY_DNS_PORT"; } && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}

# An A answer from the core DNS inbound, asked past dnsmasq: the core takes,
# routes and resolves queries. -retry=0 is rejected by BusyBox.
dns_probe() {
	if dns_passthrough; then
		xray_api statsquery "$XRAY_API_TIMEOUT" >/dev/null 2>&1
		return $?
	fi
	nslookup -type=a -port="$XRAY_DNS_PORT" -timeout=5 -retry=1 "$WATCHDOG_PROBE_DOMAIN" 127.0.0.1 >/dev/null 2>&1
}

# pid is always our own child (core_spawn): wait for it directly, so an exit
# before the wait is not missed; signals for our traps re-enter the wait.
# The timer starts before TERM so no fork delays the wait after it.
stop_child() {
	local pid="$1" timer=""

	# ash takes an empty pid as its own process group.
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 0
	{ sleep 5; kill -9 "$pid" 2>/dev/null; } 9>&- &
	timer=$!
	kill "$pid" 2>/dev/null
	while kill -0 "$pid" 2>/dev/null; do
		wait "$pid" 2>/dev/null
	done
	# A just-forked timer still has our TERM handler and would lose a TERM.
	kill -9 "$timer" 2>/dev/null
	wait "$timer" 2>/dev/null
	return 0
}

# Start the core on $RUNTIME_CONFIG; sets pid (run_service local).
core_spawn() {
	local tz=""

	pid=""
	core_package_installed || return 1
	chmod 700 "$PKG_STATE_DIR" || return 1
	# The core leaves the socket after SIGKILL. Its lock is released by the kernel.
	if [ -S "$XRAY_API_SOCKET" ]; then
		flock -n "$XRAY_API_SOCKET.lock" rm -f "$XRAY_API_SOCKET" || return 1
	fi
	rm -f "$OBSERVATORY_FILE"
	geodata_snapshot || { rm -f "$RUNTIME_CONFIG.geodata" "$RUNTIME_CONFIG.geodata.tmp.$$"; warn "Cannot record core geodata state; hot apply disabled"; }
	# The core runs geodata.cron in TZ, else in /etc/localtime, which OpenWrt
	# leaves without zone data (UTC); the router's zone is in /etc/TZ.
	tz="$(cat "$SYSTEM_TZ_FILE" 2>/dev/null)" || tz=""
	(
		if [ -n "$tz" ]; then export TZ="$tz"; else unset TZ; fi
		XRAY_LOCATION_ASSET="$XRAY_SHARE_DIR" exec "$XRAY_BIN" run -c "$RUNTIME_CONFIG"
	) 9>&- &
	pid=$!
	echo "$pid" >"$SERVICE_PID_FILE"
}

# Restart the core on the published $RUNTIME_CONFIG (spec 9.3) through the
# supervisor: nft stays in place, so a restart never sends proxied traffic
# direct. Caller holds the runtime lock, which also pauses the watchdog.
core_restart() {
	local sup="" i=0 result=""

	sup="$(cat "$SUPERVISOR_PID_FILE" 2>/dev/null)" || return 1
	is_uint "$sup" && kill -0 "$sup" 2>/dev/null || return 1
	rm -f "$RESTART_RESULT_FILE"
	kill -USR1 "$sup" 2>/dev/null || return 1
	while [ "$i" -lt "$CORE_READY_WAIT" ]; do
		{ IFS= read -r result <"$RESTART_RESULT_FILE"; } 2>/dev/null || :
		[ -z "$result" ] || break
		# Stop pressed meanwhile: the supervisor never answers; not a config failure.
		[ ! -f "$USER_STOP_FILE" ] || { rm -f "$RESTART_RESULT_FILE"; return 0; }
		kill -0 "$sup" 2>/dev/null || break
		sleep 1
		i=$((i + 1))
	done
	rm -f "$RESTART_RESULT_FILE"
	# A "fail" answer after Stop is the supervisor giving up its readiness wait.
	[ "$result" = ok ] || [ -f "$USER_STOP_FILE" ]
}

# Publish a generated and tested candidate (<file> with <file>.profile) as
# the runtime config after API apply, or restart for unsupported changes/errors.
# A failed restart restores the previous runtime (spec 9.3 step 4).
runtime_publish() {
	local candidate="$1" file="" running=0 hot=0 attempted=0 snapshot="$RUNTIME_CONFIG.geodata.next"

	RUNTIME_RESTARTED=0 RUNTIME_HOT_RELOADED=0
	service_running && [ -f "$SUPERVISOR_PID_FILE" ] && running=1
	# A starting supervisor answers only after its own readiness wait: a restart request could time out twice.
	if [ "$running" = 1 ] && ! service_ready && [ ! -f "$DEGRADED_FILE" ]; then
		err_code runtime_busy "The router is busy with another task (process %s). Try again in a minute." "$(cat "$SUPERVISOR_PID_FILE" 2>/dev/null)"
		return 1
	fi
	rm -f "$RUNTIME_CONFIG.prev" "$PROFILE_FILE.prev"
	for file in "$RUNTIME_CONFIG" "$PROFILE_FILE"; do
		[ ! -f "$file" ] || cp -p "$file" "$file.prev" || {
			rm -f "$RUNTIME_CONFIG.prev" "$PROFILE_FILE.prev"
			return 1
		}
	done
	runtime_config_key_store ""
	if [ "$running" -eq 1 ] && geodata_unchanged &&
		xray_api_plan "$RUNTIME_CONFIG" "$candidate" "$snapshot"; then
		attempted=1
		xray_api_apply "$candidate" && geodata_unchanged "$snapshot" && hot=1
	fi
	if ! { mv -f "$candidate.profile" "$PROFILE_FILE" && mv -f "$candidate" "$RUNTIME_CONFIG"; }; then
		runtime_restore_prev
		# The core's state after partial API work is unknown: without a snapshot
		# every change restarts until the next core_spawn records one.
		[ "$attempted" -eq 0 ] || core_restart || {
			rm -f "$RUNTIME_CONFIG.geodata"
			warn "Cannot restore the running config after hot apply"
		}
		rm -f "$snapshot" "$snapshot.tmp.$$"
		err "Cannot publish the runtime config"
		return 1
	fi
	if [ "$hot" -eq 1 ]; then
		balancer_overrides_apply 1 && geodata_unchanged "$snapshot" && mv -f "$snapshot" "$RUNTIME_CONFIG.geodata" || hot=0
	fi
	rm -f "$snapshot" "$snapshot.tmp.$$"
	if [ "$hot" -eq 1 ]; then
		RUNTIME_HOT_RELOADED=1
		log "Xray hot reloaded with the new config"
	elif [ "$running" -eq 1 ]; then
		if ! core_restart; then
			runtime_restore_prev
			core_restart || {
				[ "$attempted" -eq 0 ] || rm -f "$RUNTIME_CONFIG.geodata"
				warn "The previous config did not start either"
			}
			err_code config_start 'new config failed to start, previous restored'
			return 1
		fi
		RUNTIME_RESTARTED=1
		log "Xray restarted with the new config"
	fi
	# dnsmasq would keep answers of the old site lists until their TTL ends.
	[ "$running" -eq 0 ] || killall -HUP dnsmasq 2>/dev/null || :
	rm -f "$RUNTIME_CONFIG.prev" "$PROFILE_FILE.prev"
}

runtime_restore_prev() {
	local file=""

	for file in "$RUNTIME_CONFIG" "$PROFILE_FILE"; do
		if [ -f "$file.prev" ]; then
			mv -f "$file.prev" "$file"
		else
			rm -f "$file"
		fi
	done
}

service_error() {
	atomic_write "$LAST_ERROR_FILE" "$*"
	err "$*"
}

# Recovery runs outside the supervisor: runtime_refresh may wait for its USR1 reply.
service_recovery_schedule() {
	[ -z "$recovery_pid" ] || ! kill -0 "$recovery_pid" 2>/dev/null || return 0
	"${SUPERVISOR_CMD% *}" reload recovered 6>&- 8>&- 9>&- </dev/null >/dev/null 2>&1 &
	recovery_pid=$!
}

# Trap handlers end the watchdog sleep (run_service local): a signal that arrives just
# before the wait would otherwise be noticed only at the next tick. KILL: a just-forked
# sleep still has our TERM handler.
tick_end() {
	kill -9 "$tick" 2>/dev/null || :
}

# procd payload. Exit 0 = stopped on request; exit 1 = failure, procd respawns.
run_service() {
	local pid="" fails=0 oks=0 stop=0 rc=1 degraded=0 error="" health="" restart=0 reason="" recovery_pid="" tick="" retry=0 observe_ok=1 observe_wait=0 hung=0
	# ready: the core passed its readiness check. policy_done: the policy is applied for it.
	local ready=1 policy_done=0 interval="" prepared=0

	# A long-lived supervisor must never retain its caller's lock.
	exec 9>&-
	LOCK_HELD=0

	ensure_dir "$PKG_STATE_DIR" || return 1
	rm -f "$RUNNING_MARKER" "$HEALTH_FILE" "$DEGRADED_FILE" "$OBSERVATORY_FILE"
	error="$LAST_ERROR_FILE.err.$$"
	trap 'stop=1; XRAYWRT_STOP=1; tick_end' INT TERM HUP
	trap 'restart=1; tick_end' USR1
	# After a crash the tested runtime config is used again at once, without the runtime lock.
	while [ "$stop" -eq 0 ] && [ ! -s "$RUNTIME_CONFIG" ] && ! service_prepare_run; do
		# A Start removes the error: try again now.
		retry="$PREPARE_RETRY_WAIT"
		while [ "$stop" -eq 0 ] && [ "$retry" -gt 0 ] && [ -f "$LAST_ERROR_FILE" ]; do
			sleep 1
			retry=$((retry - 1))
		done
	done
	pid=""
	echo "$$" >"$SUPERVISOR_PID_FILE"
	# A core left by a killed supervisor holds the ports: the new one would die.
	for pid in $(pgrep -f "^$XRAY_BIN run -c $RUNTIME_CONFIG\$" 2>/dev/null); do
		# The kernel frees the ports a moment after the kill.
		kill -9 "$pid" 2>/dev/null && sleep 1
	done
	if [ "$stop" -eq 1 ]; then
		:
	elif ! { { [ "$prepared" -eq 1 ] || settings_load; } && core_spawn && wait_for_ready "$pid"; }; then
		# This core will not be restarted: answer the lock's owner instead of letting it time out.
		trap 'atomic_write "$RESTART_RESULT_FILE" fail' USR1
		[ "$restart" -eq 0 ] || atomic_write "$RESTART_RESULT_FILE" fail
		[ -f "$USER_STOP_FILE" ] || with_lock policy_reapply
		# Settings saved meanwhile may be the cure: the next try builds a new config.
		# Refused ones are not: the last working config stays.
		apply_warning_pending || rm -f "$RUNTIME_CONFIG"
		service_error "$(code_message core_not_ready 'Xray started but did not become ready. XrayWRT keeps trying by itself; the VPN does not work until then. If this keeps happening, update the subscription or see the log on the Help page.')"
	else
		while [ "$stop" -eq 0 ]; do
			# A task may hold the lock for minutes: look for it every second, so that Stop,
			# a restart request from that task and a dead core are handled meanwhile.
			interval="$WATCHDOG_INTERVAL"
			[ "$hung" -eq 0 ] || interval=1
			if [ "$policy_done" -eq 0 ]; then
				if lock_busy; then interval=1; else interval=0; fi
			fi
			if [ "$restart" -eq 0 ] && [ "$interval" != 0 ]; then
				# SIGCHLD ends the wait at once when the core dies, so clients
				# are not left on a dead tproxy port until the next tick.
				trap tick_end CHLD
				sleep "$interval" 9>&- &
				tick=$!
				while [ "$stop" -eq 0 ] && [ "$restart" -eq 0 ] &&
					kill -0 "$tick" 2>/dev/null && kill -0 "$pid" 2>/dev/null; do
					wait "$tick" 2>/dev/null || :
				done
				trap - CHLD
				tick=""
			fi
			[ "$stop" -eq 0 ] || break
			if [ "$restart" -eq 1 ]; then
				# core_restart asked for the new runtime config.
				restart=0
				# A start not finished yet is finished after this restart.
				[ "$ready" -eq 1 ] || [ -f "$DEGRADED_FILE" ] || policy_done=0
				ready=0
				# Until the new core is ready the state is "starting", without the old DNS verdict.
				rm -f "$RUNNING_MARKER" "$HEALTH_FILE"
				stop_child "$pid"
				if core_spawn && wait_for_ready "$pid"; then
					ready=1
					balancer_overrides_apply
				fi
				# A newer request: its owner must not read the answer to the abandoned one.
				[ "$restart" -eq 0 ] || continue
				if [ "$ready" -eq 1 ]; then
					# Before the answer: the caller applies the policy only to a ready service.
					[ "$policy_done" -eq 0 ] || [ -f "$DEGRADED_FILE" ] || atomic_write "$RUNNING_MARKER" "$$"
					atomic_write "$RESTART_RESULT_FILE" ok
				else
					atomic_write "$RESTART_RESULT_FILE" fail
				fi
				fails=0 hung=0
				oks=0
				observe_ok=1
				observe_wait=0
				continue
			fi
			kill -0 "$pid" 2>/dev/null || break
			if [ "$policy_done" -eq 0 ]; then
				[ "$interval" = 0 ] || continue
				if RUNTIME_LOCK_TIMEOUT=0 lock_acquire 2>"$error"; then
					# An unready core gets the policy too, or clients stay direct while DNS is broken.
					if [ "$ready" -eq 1 ]; then balancer_overrides_apply; policy_reapply_ready; else policy_reapply; fi 2>"$error" && policy_done=1
					lock_release
				elif [ "$stop" -eq 1 ] || grep -qF '[E:runtime_busy|' "$error"; then
					rm -f "$error"
					sleep 1
					continue
				fi
				if [ "$policy_done" -eq 0 ]; then
					last_error_record "$error"
					rm -f "$error"
					error="$(cat "$LAST_ERROR_FILE")"
					service_error "$(code_message routing_apply "Failed to apply routing rules: %s" "${error% \[E:*}")"
					rc=1
					break
				fi
				cat "$error" >&2
				rm -f "$error"
				[ "$ready" -eq 1 ] || continue
				rm -f "$LAST_ERROR_FILE"
				log "XrayWRT ready (Xray pid $pid)"
				rc=0
				# Catch settings saved before or during startup; unchanged inputs are a no-op.
				"${SUPERVISOR_CMD% *}" reload 6>&- 8>&- 9>&- </dev/null >/dev/null 2>&1 &
				continue
			fi
			lock_busy && continue
			health=""
			{ IFS= read -r health <"$HEALTH_FILE"; } 2>/dev/null || :
			reason=""
			if dns_probe; then
				[ "$health" = ok ] || atomic_write "$HEALTH_FILE" ok
				# A core that missed its restart deadline answers now: finish it like a start.
				[ "$ready" -eq 1 ] || [ -f "$DEGRADED_FILE" ] || { ready=1; policy_done=0; continue; }
			else
				[ "$health" = fail ] || atomic_write "$HEALTH_FILE" fail
				reason=dns
			fi
			# Each check forks the core CLI: skip it on most ticks while the last result was good.
			if [ "$observe_ok" -eq 1 ] && [ "$observe_wait" -gt 0 ] && [ "$degraded" -eq 0 ]; then
				observe_wait=$((observe_wait - 1))
			elif watchdog_observatory_ok; then
				observe_ok=1
				observe_wait=$((WATCHDOG_OBSERVE_TICKS - 1))
			else
				observe_ok=0
				[ -n "$reason" ] || reason=observatory
			fi
			# The external recovery worker clears the shared degraded state.
			[ -f "$DEGRADED_FILE" ] || degraded=0
			if [ -z "$reason" ]; then
				fails=0 hung=0
				[ "$degraded" -eq 1 ] || continue
				oks=$((oks + 1))
				[ "$oks" -ge 3 ] || continue
				service_recovery_schedule
				oks=0
				continue
			fi
			oks=0
			fails=$((fails + 1))
			[ "$degraded" -eq 1 ] || warn "watchdog: Xray $reason check failed ($fails/$WATCHDOG_FAILS)"
			# Broken upstream DNS can recover in place; a hung API needs a new core: check again soon.
			if [ "$reason" = dns ] && ! xray_api statsquery "$XRAY_API_TIMEOUT" >/dev/null 2>&1; then
				# Three silent answers in a row: failures with a living API do not count.
				[ "$hung" -eq 1 ] || fails=1
				hung=1
			elif [ "$hung" -eq 1 ]; then
				hung=0 fails=1 # quick checks do not count towards degraded
			fi
			[ "$fails" -ge "$WATCHDOG_FAILS" ] || continue
			if [ "$hung" -eq 1 ]; then
				service_error "$(code_message core_hung 'Xray is not responding. XrayWRT is restarting it automatically.')"
				rc=1
				break
			fi
			[ "$degraded" -eq 1 ] && continue
			RUNTIME_LOCK_TIMEOUT=0 lock_acquire 2>/dev/null || continue
			atomic_write "$DEGRADED_FILE" "$reason"
			rm -f "$RUNNING_MARKER"
			lock_release
			degraded=1
			warn "watchdog: Xray $reason unresponsive, retaining policy"
		done
		[ "$stop" -eq 1 ] || kill -0 "$pid" 2>/dev/null || {
			service_error "$(code_message core_exited 'Xray stopped unexpectedly. XrayWRT is starting it again by itself; the VPN does not work until then. If this keeps happening, update the subscription or see the log on the Help page.')"
			rc=1
		}
	fi

	# A second stop signal or a late core_restart request must not kill us
	# before the cleanup; procd's term_timeout bounds a hung one.
	# (A no-op handler, not '': children would inherit an ignored TERM.)
	trap : INT TERM HUP
	trap '' USR1
	XRAYWRT_STOP=0
	# The stop file is read after the marker is gone; a Stop that comes later cleans up
	# itself (service_wait_stopped). Without a Stop the policy stays and no lock is needed.
	rm -f "$RUNNING_MARKER"
	if [ -f "$USER_STOP_FILE" ]; then
		# Restore direct DNS/routing first: a hung Xray may need SIGKILL. Bound
		# the lock wait for procd's 30 s stop budget.
		RUNTIME_LOCK_TIMEOUT=10 lock_acquire || warn "Runtime lock busy at stop; cleaning up without it"
		policy_cleanup
		lock_release
	fi
	[ "$hung" -eq 0 ] || kill -9 "$pid" 2>/dev/null # a frozen core does not obey TERM
	stop_child "$pid"
	rm -f "$SERVICE_PID_FILE" "$SUPERVISOR_PID_FILE" "$HEALTH_FILE" "$DEGRADED_FILE" "$OBSERVATORY_FILE"
	[ "$stop" -eq 1 ] && {
		log "XrayWRT stopped"
		return 0
	}
	return "$rc"
}

# Called after procd sent the stop signal: wait until run-service finished its
# cleanup so `stop` is synchronous, then clear anything left behind.
service_wait_stopped() {
	local i=0 pid=""

	while supervisor_alive && [ "$i" -lt 35 ]; do
		sleep 1
		i=$((i + 1))
	done
	# procd has given up on it by now. Only after a timeout: a supervisor seen after a
	# clean wait belongs to a new Start.
	[ "$i" -lt 35 ] || for pid in $(pgrep -f "$SUPERVISOR_PATTERN"); do kill_tree "$pid"; done
	RUNTIME_LOCK_TIMEOUT=10 with_lock service_recover || service_recover
}

# Apply changed UCI settings to a running service (spec 9.3): the same
# generation key and unchanged geodata only re-apply policy; otherwise test
# and hot apply or restart, with the previous config back if it does not start.
# recovered (from the watchdog): a degraded core is healthy again and gets its policy back.
service_reload() {
	local recovered="${1:-}" rc=0 warning="" errors="$PKG_TMP_DIR/reload.$$.err"

	settings_load || return 1
	cron_update || warn "Failed to update cron schedule"
	# A starting supervisor needs this lock for initial readiness; it reloads once ready.
	service_live || return 0
	[ -z "$recovered" ] || [ -f "$DEGRADED_FILE" ] || return 0
	[ ! -f "$USER_STOP_FILE" ] || return 0
	ensure_dir "$PKG_TMP_DIR" || return 1
	runtime_refresh 2>"$errors" || rc=$?
	cat "$errors" >&2
	# Refused or not started: the previous config is back. A restart would build the new one again and block clients.
	[ "$rc" -eq 0 ] || warning="$(code_message apply_rejected 'The changes are saved but not in use yet. First fix the cause, then press Restart on the Home page. If you restart earlier, VPN traffic will be blocked. Cause:'; printf '\n'; error_text "$errors")"
	rm -f "$errors"
	[ "$rc" -ne 0 ] || apply_warning_lists -E
	# A degraded live core accepts runtime updates, but only the watchdog restores policy.
	if [ -n "$recovered" ] || { [ "$rc" -ne 1 ] && service_ready; }; then
		# Stop may arrive while core_restart waits for the supervisor.
		[ ! -f "$USER_STOP_FILE" ] || return 0
		if ! policy_apply; then
			[ -n "$warning" ] || warning="$(apply_partial_message)"
		elif [ -n "$recovered" ]; then
			cat "$SUPERVISOR_PID_FILE" >"$RUNNING_MARKER"
			[ ! -f "$USER_STOP_FILE" ] || { rm -f "$RUNNING_MARKER"; policy_cleanup; return 0; }
			rm -f "$DEGRADED_FILE" "$LAST_ERROR_FILE"
			log "watchdog: Xray recovered, policy restored"
		fi
	fi
	[ -n "$warning" ] || return 0
	# Last: an applied policy drops the stored warning.
	atomic_write "$APPLY_WARNING_FILE" "$warning"
	return 1
}

# Regenerate the runtime config of a running core; a changed one is tested
# and published (hot apply or restart, rollback on failure). Unchanged output
# with the same core geodata never restarts the core. 0 = up to date, 1 = rejected (live config kept),
# 2 = publish failed.
runtime_refresh() {
	local candidate="$PKG_TMP_DIR/config.candidate.json" rc=0

	runtime_refresh_candidate || rc=$?
	rm -f "$candidate" "$candidate.profile"
	return "$rc"
}

runtime_refresh_candidate() {
	local inputs="" stored="" params="" XRAY_RULE_REMOTE=""

	xray_config_prepare "$XRAY_CONFIG"
	{ IFS= read -r stored <"$RUNTIME_CONFIG.inputs"; } 2>/dev/null || :
	if [ -n "$inputs" ] && [ "$inputs" = "$stored" ] && [ -f "$RUNTIME_CONFIG" ] && [ -f "$PROFILE_FILE" ] && geodata_unchanged; then
		dns_guard live || return 1
		config_check_record ok
		return 0
	fi
	SETTINGS_LOADED=0 # they follow the profile
	xray_config_generate "$XRAY_CONFIG" "$candidate" "$params" live || return 1
	if cmp -s "$candidate" "$RUNTIME_CONFIG" && geodata_unchanged; then
		mv -f "$candidate.profile" "$PROFILE_FILE" || return 1
		runtime_config_key_store "$inputs"
		config_check_record ok
		return 0
	fi
	xray_config_test "$candidate" || { config_check_record err; return 1; }
	config_check_record ok
	runtime_publish "$candidate" || return 2
	runtime_config_key_store "$inputs"
}

# Hourly cron entry: downloads run unlocked, applying takes the runtime lock.
auto_update() {
	local urls="" result="" op="" rc=0 errfile="$SUBSCRIPTION_ERROR_FILE.$$"

	settings_load || return 1
	if subscription_due; then
		# Only the scheduled update keeps its reason; Update now and Connect show theirs.
		subscription_update 2>"$errfile" || { rc=1; cp "$errfile" "$SUBSCRIPTION_ERROR_FILE"; }
		cat "$errfile" >&2
		rm -f "$errfile"
	fi
	urls="$(lists_due_urls)" || { urls=""; rc=1; }
	if [ -n "$urls" ]; then
		result="$(lists_update_remote 0 "$urls")" || rc=1
		# A stopped core applies them on its next start.
		[ "$result" != changed ] || ! service_ready || with_lock lists_policy_apply || rc=1
	fi
	for op in $(packages_due); do
		date +%s >"$PKG_STATE_DIR/tried-$op" || :
		package_update "$op" >/dev/null || rc=1
	done
	return "$rc"
}
