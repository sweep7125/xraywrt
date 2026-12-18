#!/bin/ash

# Input validators. Values are checked once at the boundary (UCI, lists, UI);
# runtime code trusts validated state.

is_uint() {
	case "$1" in
	'' | *[!0-9]*) return 1 ;;
	esac
	# Reject values that would overflow 64-bit shell arithmetic.
	[ "${#1}" -le 18 ]
}

# Decimal digits only; callers validate with is_uint before normalization.
uint_norm() {
	local value="$1"

	while [ "${value#0}" != "$value" ]; do
		value="${value#0}"
	done
	printf '%s' "${value:-0}"
}

# Release tag from the network: used in URLs and core.json.
is_valid_core_tag() {
	case "$1" in
	'' | .* | *[!A-Za-z0-9._+-]*) return 1 ;;
	esac
	[ "${#1}" -le 128 ]
}

is_sha256_hex() {
	case "$1" in
	*[!0-9a-f]*) return 1 ;;
	esac
	[ "${#1}" -eq 64 ]
}

is_valid_iface_name() {
	case "$1" in
	'' | *[!A-Za-z0-9_.@-]*) return 1 ;;
	esac
	[ "${#1}" -le 15 ]
}

is_ipv4() {
	local value="$1" octet="" count=0 old_ifs="$IFS"

	case "$value" in
	*[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	IFS='.'
	for octet in $value; do
		count=$((count + 1))
		case "$octet" in
		? | ?? | ???) [ "$octet" -le 255 ] || count=9 ;;
		*) count=9 ;;
		esac
	done
	IFS="$old_ifs"
	[ "$count" -eq 4 ]
}

# Practical IPv6 check: hex groups, at most one "::", 2-8 groups.
is_ipv6() {
	local value="$1" rest="" groups=0 group="" old_ifs="$IFS"

	case "$value" in
	'' | *[!0-9A-Fa-f:]* | *:::*) return 1 ;;
	*::*::*) return 1 ;;
	*:*) ;;
	*) return 1 ;;
	esac
	rest="$value"
	case "$rest" in
	::*) rest="${rest#::}" ;;
	:*) return 1 ;;
	esac
	case "$rest" in
	*::) rest="${rest%::}" ;;
	*:) return 1 ;;
	esac
	IFS=':'
	for group in $rest; do
		# "::" leaves an empty field; it is not a group.
		[ -n "$group" ] || continue
		groups=$((groups + 1))
		[ "${#group}" -le 4 ] || groups=99
	done
	IFS="$old_ifs"
	case "$value" in
	*::*) [ "$groups" -le 7 ] ;;
	*) [ "$groups" -eq 8 ] ;;
	esac
}

is_http_url() {
	case "$1" in
	http://?* | https://?*) ;;
	*) return 1 ;;
	esac
	case "$1" in
	*[[:space:]]* | *[[:cntrl:]]*) return 1 ;;
	esac
	return 0
}

# Downloads take only https:// links.
is_https_url() {
	case "$1" in https://?*) is_http_url "$1" ;; *) return 1 ;; esac
}

# Host part of an http(s) URL without userinfo and port.
url_host() {
	local rest="${1#*://}"

	rest="${rest%%#*}"
	rest="${rest%%/*}"
	rest="${rest%%\?*}"
	rest="${rest##*@}"
	case "$rest" in
	\[*) rest="${rest#\[}"; rest="${rest%%\]*}" ;;
	*) rest="${rest%%:*}" ;;
	esac
	printf '%s' "$rest"
}
