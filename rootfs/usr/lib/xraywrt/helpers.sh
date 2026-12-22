#!/bin/ash

log() {
	logger -p daemon.info -t "xraywrt" "$*"
}

# XRAYWRT_QUIET=1: a scratch build whose warnings the real build logs again.
warn() {
	[ "${XRAYWRT_QUIET:-0}" = 1 ] || logger -p daemon.warn -t "xraywrt" "$*"
}

# Errors go to syslog and stderr so LuCI can show the reason to the user.
err() {
	logger -p daemon.err -t "xraywrt" "$*"
	printf 'Error: %s\n' "$*" >&2
}

# Arguments are one-line fields; delimiters must not create extra code fields.
code_message() {
	local code="$1" fmt="$2" arg="" tail="" count=0
	shift 2
	count=$#
	while [ "$count" -gt 0 ]; do
		arg="$(printf '%s' "$1" | tr '|]\r\n' '////')"
		shift
		set -- "$@" "$arg"
		tail="$tail|$arg"
		count=$((count - 1))
	done
	# shellcheck disable=SC2059 # callers supply the format, never user input
	printf "$fmt" "$@"
	printf ' [E:%s%s]' "$code" "$tail"
}

err_code() {
	err "$(code_message "$@")"
}

warn_code() {
	warn "$(code_message "$@")"
}

ensure_dir() {
	[ ! -d "$1" ] || return 0
	case "$1" in
	"${PKG_TMP_DIR:-/tmp/xraywrt}" | "${PKG_TMP_DIR:-/tmp/xraywrt}"/* | "${PKG_STATE_DIR:-/var/run/xraywrt}" | "${PKG_STATE_DIR:-/var/run/xraywrt}"/*)
		(umask 077 && mkdir -p "$1") ;;
	*) mkdir -p "$1" ;;
	esac
}

# Publish a complete value without exposing a truncated file to status readers.
atomic_write() {
	local f="$1"

	if printf '%s\n' "$2" >"$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"; then
		return 0
	fi
	rm -f "$f.tmp.$$"
	return 1
}

# Stage beside the destination so publication is a same-filesystem rename.
atomic_copy() {
	local src="$1" dst="$2" staging="${3:-$2.new.$$}"

	if cp "$src" "$staging" && mv -f "$staging" "$dst"; then
		return 0
	fi
	rm -f "$staging"
	return 1
}

# Replace <dst> with a command's output only when the command succeeds.
atomic_output() {
	local dst="$1"

	shift
	if "$@" >"$dst.tmp.$$" && mv -f "$dst.tmp.$$" "$dst"; then
		return 0
	fi
	rm -f "$dst.tmp.$$"
	return 1
}

# For atomic_output: the new content reaches flash before the rename.
synced() {
	"$@" && sync
}

# MEM_AVAIL: MemAvailable in bytes; fails when it cannot be read.
mem_avail() {
	MEM_AVAIL="$(awk '$1 == "MemAvailable:" { print $2; exit }' "$MEMINFO_FILE" 2>/dev/null)"
	is_uint "$MEM_AVAIL" || return 1
	MEM_AVAIL=$(($(uint_norm "$MEM_AVAIL") * 1024))
}

uci_get() {
	local value=""

	value="$(uci -q get "$PKG_CONFIG.settings.$1" 2>/dev/null)" || value=""
	[ -n "$value" ] || value="${2:-}"
	printf '%s' "$value"
}

uci_set() {
	uci -q set "$PKG_CONFIG.settings.$1=$2"
}

# On a full flash `uci commit` succeeds and leaves an empty config: check first that it fits.
uci_space_check() {
	local probe="$PKG_PERSIST_DIR.space" error=""

	[ -f "$PKG_CONFIG_FILE" ] || return 0
	error="$({ umask 077; cat "$PKG_CONFIG_FILE" "$PKG_CONFIG_FILE" >"$probe"; } 2>&1)" && rm -f "$probe" && return
	rm -f "$probe"
	case "$error" in *'No space left on device'*) err_code storage_full 'Cannot save the settings: the storage is full'; return 1 ;; esac
	err 'Cannot save the settings. Check the free space on the router.'
	return 1
}

uci_commit() {
	uci_space_check || return 1
	uci -q commit "$PKG_CONFIG" && return
	err 'Cannot save the settings. Check the free space on the router.'
	return 1
}

# Saved subscriptions are UCI sections of type subscription (url, profile,
# updated); settings.subscription names the active one. Ids end up in UCI names
# and directory names: lowercase letters, digits and _ only.
subscription_id_valid() {
	case "$1" in
	'' | *[!a-z0-9_]*) return 1 ;;
	esac
	[ "${#1}" -le 32 ]
}

provider_locked() {
	case " ${PROVIDER_LOCKS:-} " in *" $1 "*) return 0 ;; esac
	return 1
}

subscription_option() {
	subscription_id_valid "$1" || return 0
	uci -q get "$PKG_CONFIG.$1.$2" 2>/dev/null || :
}

subscription_option_set() {
	uci -q set "$PKG_CONFIG.$1.$2=$3"
}

subscription_ids() {
	uci -q show "$PKG_CONFIG" 2>/dev/null | sed -n "s/^$PKG_CONFIG\.\([a-z0-9_]\{1,32\}\)=subscription\$/\1/p"
}

random_hex() {
	hexdump -n "$1" -v -e '/1 "%02x"' /dev/urandom 2>/dev/null
}

subscription_new_id() {
	local id="" random=""

	while :; do
		random="$(random_hex 4)" && [ -n "$random" ] || return 1
		id="s$random"
		[ -n "$(uci -q get "$PKG_CONFIG.$id" 2>/dev/null)" ] || break
	done
	printf '%s' "$id"
}

# fd 9 is reserved for the runtime lock; background/daemon children close it.
# The kernel owns exclusion. The owner pid is diagnostic metadata only.
lock_acquire() {
	local lock="${RUNTIME_LOCK_FILE:-/var/run/xraywrt/runtime.flock}"
	local owner="" waited=0 timeout="${RUNTIME_LOCK_TIMEOUT:-120}"

	is_uint "$timeout" || {
		err "Invalid RUNTIME_LOCK_TIMEOUT: $timeout"
		return 1
	}
	timeout="$(uint_norm "$timeout")"
	ensure_dir "${lock%/*}" || return 1
	command exec 9>>"$lock" || return 1
	while :; do
		# A stop signal can arrive while waiting for the lock.
		[ "${XRAYWRT_STOP:-0}" = 0 ] || {
			exec 9>&-
			return 1
		}
		if flock -n 9; then
			if ! echo "$$" >"$lock.owner"; then
				flock -u 9
				exec 9>&-
				return 1
			fi
			LOCK_HELD=1
			return 0
		fi
		[ "$waited" -lt "$timeout" ] || {
			owner="$(cat "$lock.owner" 2>/dev/null)"
			err_code runtime_busy "The router is busy with another task (process %s). Try again in a minute." "$owner"
			exec 9>&-
			return 1
		}
		sleep 1
		waited=$((waited + 1))
	done
}

lock_release() {
	local lock="${RUNTIME_LOCK_FILE:-/var/run/xraywrt/runtime.flock}"

	[ "${LOCK_HELD:-0}" = 1 ] || return 0
	LOCK_HELD=0
	# Remove metadata before unlocking so a new owner's pid cannot be removed.
	rm -f "$lock.owner"
	flock -u 9
	exec 9>&-
}

# Probe through a separate fd; re-opening our own lock would report it busy.
lock_busy() {
	local lock="${RUNTIME_LOCK_FILE:-/var/run/xraywrt/runtime.flock}"

	[ "${LOCK_HELD:-0}" = 0 ] || return 1
	[ -d "${lock%/*}" ] || return 1
	! ( exec 8>>"$lock"; exec flock -n 8 )
}

with_lock() {
	local rc=0

	# Subshells inherit fd 9 and the flag: never open a second lock fd.
	[ "${LOCK_HELD:-0}" = 0 ] || { "$@"; return; }
	lock_acquire || return 1
	"$@" || rc=$?
	lock_release
	return "$rc"
}

# Add or remove one marked crontab line; restart cron only on change.
cron_sync() {
	local marker="$1" enabled="$2" line="$3"
	local file="${CRON_FILE:-/etc/crontabs/root}" cand="" rc=0

	cand="$(mktemp /tmp/xraywrt-cron.XXXXXX 2>/dev/null)" || return 1
	# grep -v exits 1 when nothing is left; 2 is a real error (e.g. ENOSPC).
	{ [ ! -e "$file" ] || grep -vF "$marker" "$file" >"$cand" 2>/dev/null || [ "$?" = 1 ]; } &&
		{ [ "$enabled" != 1 ] || printf '%s %s\n' "$line" "$marker" >>"$cand"; } || rc=1
	if [ "$rc" = 0 ] && { [ -e "$file" ] || [ -s "$cand" ]; } && ! cmp -s "$cand" "$file" 2>/dev/null; then
		if ensure_dir "${file%/*}" && atomic_copy "$cand" "$file"; then
			[ ! -x /etc/init.d/cron ] || /etc/init.d/cron restart 9>&- >/dev/null 2>&1 || :
		else
			rc=1
		fi
	fi
	rm -f "$cand"
	return "$rc"
}

# LuCI uploads land in /tmp/<prefix><suffix>: a plain file, no subdirectory,
# no symlink.
upload_path_allowed() {
	local prefix="$1" path="$2"

	case "$path" in
	"$prefix"?*) ;;
	*) return 1 ;;
	esac
	case "${path#/tmp/}" in
	*/*) return 1 ;;
	esac
	[ -f "$path" ] && [ ! -L "$path" ]
}

# IPv6 is routable only when the kernel has it and neither all nor lo disable it.
route_ipv6_enabled() {
	local root="${ROUTE_PROC_ROOT:-/proc}" scope="" disabled=""

	[ -e "$root/net/if_inet6" ] || return 1
	for scope in all lo; do
		disabled=""
		read -r disabled 2>/dev/null <"$root/sys/net/ipv6/conf/$scope/disable_ipv6" || true
		[ "$disabled" != 1 ] || return 1
	done
	return 0
}

xraywrt_lib_dir() {
	printf '%s' "${XRAYWRT_LIB_DIR:-/usr/lib/xraywrt}"
}

# Mutating and heavyweight commands retain the full module set.
XRAYWRT_MODULES="validate.sh settings.sh geodata.sh xray-config.sh fetch.sh subscription.sh lists.sh dns.sh nft.sh route.sh config.sh core.sh app.sh update.sh xray-api.sh service.sh pkg.sh status.sh migration.sh job.sh"

xraywrt_load_modules() {
	local module="" dir="" modules="$XRAYWRT_MODULES"

	case "${1:-}" in
	status-json) modules="validate.sh settings.sh xray-config.sh dns.sh lists.sh service.sh nft.sh route.sh core.sh pkg.sh status.sh" ;;
	profile-json) modules="validate.sh settings.sh xray-config.sh dns.sh lists.sh status.sh" ;;
	lists-json) modules="validate.sh settings.sh xray-config.sh dns.sh lists.sh" ;;
	diagnostics-json) modules="validate.sh dns.sh pkg.sh service.sh status.sh" ;;
	logs-json | report-logs) modules="validate.sh status.sh" ;;
	profiles) modules="config.sh" ;;
	read-config | report-config) modules="config.sh xray-config.sh" ;;
	subscription-json) modules="validate.sh settings.sh subscription.sh xray-config.sh" ;;
	balancers) modules="validate.sh settings.sh service.sh xray-api.sh xray-config.sh" ;;
	service-state-json) modules="validate.sh service.sh nft.sh route.sh status.sh" ;;
	job-status) modules="validate.sh job.sh" ;;
	space-check) modules="" ;;
	esac
	dir="$(xraywrt_lib_dir)"
	for module in $modules; do
		[ -r "$dir/$module" ] || {
			err "Required XrayWRT module missing: $dir/$module"
			return 1
		}
		# shellcheck disable=SC1090
		. "$dir/$module" || return 1
	done
}

# Bound diagnostics before they cross an exec argv boundary (BusyBox is byte-based).
error_text() {
	[ "$#" -eq 0 ] || [ -s "$1" ] || return 0
	LC_ALL=C awk '
		{ sub(/^Error: /, ""); line = substr($0, 1, 1000)
		  room = 4096 - used; if (room <= 1) next
		  line = substr(line, 1, room - 1); print line; used += length(line) + 1
		}
	' "$@"
}

# Run a test command and print its outcome as a JSON boolean.
json_bool() {
	if "$@"; then echo true; else echo false; fi
}
