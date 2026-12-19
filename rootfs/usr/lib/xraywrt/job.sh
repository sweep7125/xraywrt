#!/bin/ash

job_id_valid() {
	case "$1" in
	*-*) is_uint "${1%%-*}" && is_uint "${1#*-}" ;;
	*) return 1 ;;
	esac
}

job_usage() {
	err "Usage: job-start <connect <url>|add-subscription <url>|use-subscription <id>|delete-subscription <id>|update-subscription [url]|update-lists|apply-lists <path|-> <path|-> <path|->|save-config <path>|restore-config|core-update|update-check|update|geodata-update [--force|--file <path> --name <file>]|auto-update|service <start|stop|restart>>"
	return 1
}

job_validate() {
	local op="${1:-}" path=""

	[ $# -gt 0 ] || { job_usage; return 1; }
	shift
	case "$op" in
	connect | add-subscription)
		[ $# -eq 1 ] || { job_usage; return 1; }
		is_https_url "$1" || { err_code subscription_url "The link must start with https://."; return 1; }
		;;
	use-subscription | delete-subscription)
		[ $# -eq 1 ] || { job_usage; return 1; }
		subscription_id_valid "$1" || { err "Invalid subscription id: $1"; return 1; }
		;;
	update-subscription)
		[ $# -le 1 ] || { job_usage; return 1; }
		[ -z "${1:-}" ] || is_https_url "$1" || { err_code subscription_url "The link must start with https://."; return 1; }
		;;
	geodata-update)
		geodata_args_valid "$@" || { job_usage; return 1; }
		;;
	update-lists | restore-config | core-update | update-check | update | auto-update)
		[ $# -eq 0 ] || { job_usage; return 1; }
		;;
	apply-lists)
		[ $# -eq 3 ] || { job_usage; return 1; }
		for path in "$@"; do
			[ "$path" = - ] || upload_path_allowed /tmp/xraywrt-policy-list. "$path" || {
				err "List path not allowed: $path"
				return 1
			}
		done
		;;
	save-config)
		[ $# -eq 1 ] || { job_usage; return 1; }
		config_temp_path_allowed "$1" || { err "Config path not allowed: $1"; return 1; }
		;;
	service)
		[ $# -eq 1 ] || { job_usage; return 1; }
		case "$1" in
		start | stop | restart) ;;
		*) job_usage; return 1 ;;
		esac
		;;
	*) err "Unknown operation: $op"; return 1 ;;
	esac
}

job_dir_prepare() {
	ensure_dir "$JOBS_DIR" && chmod 700 "$JOBS_DIR"
}

# Serialize only metadata changes, not operations or the runtime lock. In
# particular, stale-slot recovery must not unlink a newer starter's slot.
job_with_state_lock() (
	exec 8>>"$JOBS_DIR/state.flock" || exit 1
	flock 8 || exit 1
	"$@"
)

job_slot_release() {
	[ "$(readlink "$JOBS_DIR/active" 2>/dev/null)" != "$1" ] || rm -f "$JOBS_DIR/active"
	return 0
}

# Replace complete JSON only: status readers never see a partial write.
job_finish() {
	local id="$1" state="$2" result="$3" error="$4" tmp="$JOBS_DIR/$1.json.tmp.$$"

	xraywrt-json merge finish --arg state "$state" --argjson result "$result" --arg error "$error" \
		--argjson finished "$(date +%s)" \
		"$JOBS_DIR/$id.json" >"$tmp" && mv -f "$tmp" "$JOBS_DIR/$id.json"
}

# Alive = the pid runs and is still ours (job-start or job-run): a pid reused
# by another process after a reboot or crash must not hold the slot.
job_pid_alive() {
	is_uint "$1" && [ "$(uint_norm "$1")" -gt 0 ] && kill -0 "$1" 2>/dev/null &&
		tr '\000' ' ' <"${JOB_PROC_DIR:-/proc}/$1/cmdline" 2>/dev/null | grep -q 'xraywrt job-'
}

# A starter records its own live pid before claiming the slot, then replaces
# it with the detached child's pid. There is no pid-less startup window.
job_reconcile() {
	local id="$1" pid=""

	job_id_valid "$id" || return 1
	pid="$(cat "$JOBS_DIR/$id.pid" 2>/dev/null)"
	job_pid_alive "$pid" && return 0
	[ "$(xraywrt-json get state "$JOBS_DIR/$id.json" 2>/dev/null)" = running ] || {
		job_slot_release "$id"
		return 0
	}
	job_finish "$id" error null "$(code_message operation_interrupted "Interrupted: the operation was stopped before it finished.")" || return 1
	job_slot_release "$id"
}

job_prune() {
	local id="" ids=""

	ids="$(xraywrt-json history sort-prune "$JOBS_DIR"/*.json 2>/dev/null)" || return 1
	for id in $ids; do
		job_id_valid "$id" || continue
		rm -f "$JOBS_DIR/$id.json" "$JOBS_DIR/$id.pid" "$JOBS_DIR/$id.out" "$JOBS_DIR/$id.err"
	done
}

job_start() {
	job_validate "$@" || return 1
	job_dir_prepare || return 1
	job_with_state_lock job_start_locked "$@"
}

job_start_locked() {
	job_start_attempt "$@" && return 0
	job_upload_drop "$@"
	return 1
}

# Under the state lock, drop only uploads the active job does not own.
job_upload_drop() {
	local arg="" active="" pid="" owned=""

	case "$1" in save-config | apply-lists | geodata-update) ;; *) return 0 ;; esac
	if [ -L "$JOBS_DIR/active" ]; then
		active="$(readlink "$JOBS_DIR/active")" && job_id_valid "$active" || return 1
		IFS= read -r pid <"$JOBS_DIR/$active.pid" && is_uint "$pid" || return 1
		# Preserve trailing newlines in the final argument across command substitution.
		owned="$(tr '\000' '\n' <"${JOB_PROC_DIR:-/proc}/$pid/cmdline" && printf .)" || return 1
		[ "$owned" != . ] || return 1
	fi

	for arg in "$@"; do
		case "$1:$arg" in
		geodata-update:/tmp/xraywrt-geodata.* | save-config:/tmp/xraywrt-config.* | apply-lists:/tmp/xraywrt-policy-list.*)
			case "$owned" in
			*"
$arg
"*) continue ;;
			esac
			rm -f "$arg" ;;
		esac
	done
}

job_start_attempt() {
	local op="$1" id="" active="" started="" pid="" busy_op=""
	started="$(date +%s)"
	id="$started-$$"
	# Direct shell callers may start twice in the same second and process.
	while [ -e "$JOBS_DIR/$id.json" ]; do
		sleep 1
		started="$(date +%s)"
		id="$started-$$"
	done
	xraywrt-json build job --arg id "$id" --arg op "$op" --argjson started "$started" >"$JOBS_DIR/$id.json.tmp.$$" &&
		mv -f "$JOBS_DIR/$id.json.tmp.$$" "$JOBS_DIR/$id.json" || return 1
	printf '%s\n' "$$" >"$JOBS_DIR/$id.pid" || return 1
	while ! ln -s "$id" "$JOBS_DIR/active" 2>/dev/null; do
		active="$(readlink "$JOBS_DIR/active" 2>/dev/null)"
		if ! job_id_valid "$active"; then
			err "Cannot claim the operation slot"
			rm -f "$JOBS_DIR/$id.json" "$JOBS_DIR/$id.pid"
			return 1
		fi
		job_reconcile "$active" || return 1
		if [ "$(readlink "$JOBS_DIR/active" 2>/dev/null)" = "$active" ]; then
			busy_op="$(xraywrt-json get op "$JOBS_DIR/$active.json")"
			rm -f "$JOBS_DIR/$id.json" "$JOBS_DIR/$id.pid"
			if [ "$op" = auto-update ]; then
				log "skipped: another operation is running"
				return 0
			fi
			err_code operation_busy "Another operation is running: %s" "$busy_op"
			return 1
		fi
	done
	job_prune
	( /usr/bin/xraywrt job-run "$id" "$@" ) 8>&- 9>&- </dev/null >/dev/null 2>&1 &
	pid=$!
	printf '%s\n' "$pid" >"$JOBS_DIR/$id.pid"
	xraywrt-json build object --arg id "$id"
}

# Do not wrap this dispatcher in the runtime lock: init restarts acquire it
# in a new process. Each operation owns only its documented lock sections.
job_execute() {
	local op="$1"

	shift
	case "$op" in
	connect) subscription_connect "$1" ;;
	add-subscription) subscription_add "$1" ;;
	use-subscription) subscription_use "$1" ;;
	delete-subscription) with_lock subscription_delete "$1" ;;
	update-subscription) subscription_update "${1:-}" ;;
	update-lists) lists_refresh ;;
	apply-lists) lists_apply "$@" ;;
	save-config) with_lock config_save "$1" ;;
	restore-config) with_lock config_restore ;;
	core-update | update-check | update) package_update "$op" "$@" ;;
	geodata-update) with_lock geodata_update "$@" ;;
	auto-update) auto_update ;;
	service) /etc/init.d/xraywrt "$1" 9>&- >/dev/null && printf '{}\n' ;;
	esac
}

job_log_cap() {
	local file="$1" max="${JOB_LOG_MAX:-65536}" tmp=""

	[ -f "$file" ] || return 0
	[ "$(wc -c <"$file" 2>/dev/null)" -gt "$max" ] 2>/dev/null || return 0
	tmp="$file.cap.$$"
	if tail -c "$max" "$file" >"$tmp" 2>/dev/null && mv -f "$tmp" "$file"; then
		return 0
	fi
	rm -f "$tmp"
}

# Run in the detached CLI itself: job_start records its PID for reconciliation.
job_run() {
	local id="${1:-}" op="${2:-}" state=ok result=null error=""

	if ! job_id_valid "$id"; then
		err "Invalid job id: $id"
		return 1
	fi
	shift
	if ! error="$(job_validate "$@" 2>&1)"; then
		error="$(printf '%s\n' "$error" | sed 's/^Error: //')"
	elif [ "$(readlink "$JOBS_DIR/active" 2>/dev/null)" != "$id" ] ||
		[ "$(xraywrt-json get state:op "$JOBS_DIR/$id.json" 2>/dev/null)" != "running:$op" ]; then
		error="Job is not active: $id"
	fi
	# ash already loaded the job functions. Keep their JSON helper through
	# self-replacement too, including the final status write after apk exits.
	if [ -z "$error" ] && { [ "$op" = update ] || [ "$op" = auto-update ]; }; then
		# The CLI's EXIT trap runs after job_run's locals go out of scope.
		if JOB_HELPER_DIR="$(mktemp -d "$JOBS_DIR/bin.XXXXXX")"; then
			trap 'rm -rf "$JOB_HELPER_DIR"' EXIT
			cp /usr/bin/xraywrt-json "$JOB_HELPER_DIR/" || error='Cannot stage the job helper'
			PATH="$JOB_HELPER_DIR:$PATH"
		else
			error='Cannot stage the job helper'
		fi
	fi
	if [ -n "$error" ]; then
		job_with_state_lock job_fail_owned "$id" "$error"
		err "$error"
		return 1
	fi
	if ! job_execute "$@" >"$JOBS_DIR/$id.out" 2>"$JOBS_DIR/$id.err"; then
		state=error
		error="$(tail -n 20 "$JOBS_DIR/$id.err" | error_text)"
		[ -n "$error" ] || error='The operation failed.'
	fi
	result="$(xraywrt-json result "$JOBS_DIR/$id.out" 2>/dev/null)" || result=null
	job_log_cap "$JOBS_DIR/$id.out"
	job_log_cap "$JOBS_DIR/$id.err"
	job_with_state_lock job_complete "$id" "$state" "$result" "$error"
}

# Startup failures may finalize only the still-running slot they own.
job_fail_owned() {
	[ "$(readlink "$JOBS_DIR/active" 2>/dev/null)" = "$1" ] &&
		[ "$(xraywrt-json get state "$JOBS_DIR/$1.json" 2>/dev/null)" = running ] || return 0
	job_complete "$1" error null "$2"
}

job_complete() {
	job_finish "$@" || return 1
	job_slot_release "$1"
	job_prune
}

job_status() {
	[ $# -le 1 ] || { err 'Usage: job-status [id]'; return 1; }
	[ $# -eq 0 ] || job_id_valid "$1" || { err "Invalid job id: $1"; return 1; }
	job_dir_prepare || return 1
	job_with_state_lock job_status_locked "$@"
}

job_status_locked() {
	local id="${1:-}"
	if [ -z "$id" ]; then
		id="$(readlink "$JOBS_DIR/active" 2>/dev/null)"
		[ -n "$id" ] || id="$(xraywrt-json history sort-last "$JOBS_DIR"/*.json 2>/dev/null)"
	fi
	# The running code's version, never the stored one: a LuCI page of another version reloads.
	[ -n "$id" ] || { printf '{"state":"none","app":"%s"}\n' "$PKG_VERSION-r$PKG_RELEASE"; return 0; }
	job_id_valid "$id" && [ -f "$JOBS_DIR/$id.json" ] || { err "Job not found: $id"; return 1; }
	job_reconcile "$id" || return 1
	# Router clock for the UI: the browser clock may differ.
	xraywrt-json merge object --argjson now "$(date +%s)" --arg app "$PKG_VERSION-r$PKG_RELEASE" "$JOBS_DIR/$id.json"
}
