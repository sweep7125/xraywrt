#!/bin/ash

# HTTP fetch with size/time limits, device headers and update routes.

# --- device identity (stable across upgrades: the stored value wins) -------

device_hwid() {
	local file="$PKG_PERSIST_DIR/hwid" hwid="" material="" path="" mac=""

	hwid="$(head -n 1 "$file" 2>/dev/null | tr -d ' \r')"
	case "$hwid" in
	'' | *[!0-9a-f]*) ;;
	*)
		[ "${#hwid}" -eq 16 ] || [ "${#hwid}" -eq 64 ] && {
			echo "$hwid"
			return 0
		}
		;;
	esac

	for path in /sys/firmware/devicetree/base/serial-number /proc/device-tree/serial-number \
		/sys/class/dmi/id/product_uuid /sys/class/dmi/id/board_serial /sys/class/dmi/id/product_serial; do
		[ -r "$path" ] || continue
		material="$(tr -d '\000-\037' <"$path" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
		case "$(echo "$material" | tr '[:upper:]' '[:lower:]')" in
		'' | 0 | unknown | none | unset | 00000000-0000-0000-0000-000000000000) material="" ;;
		*)
			material="serial:$material"
			break
			;;
		esac
	done
	if [ -z "$material" ]; then
		material="$(for path in /sys/class/net/*/address; do
			[ "${path%/address}" = /sys/class/net/lo ] && continue
			mac="$(tr '[:upper:]' '[:lower:]' <"$path" 2>/dev/null)"
			case "$mac" in
			00:00:00:00:00:00 | ff:ff:ff:ff:ff:ff | *[!0-9a-f:]*) ;;
			??:??:??:??:??:??) echo "$mac" ;;
			esac
		done | sort -u | awk 'NF { printf "%s%s", s, $0; s = "," }')"
		[ -z "$material" ] || material="macs:$material"
	fi
	if [ -n "$material" ]; then
		hwid="$(printf 'xraywrt-hwid-v1\n%s\n' "$material" | sha256sum | cut -c1-16)"
	else
		hwid="$(random_hex 8)"
	fi
	ensure_dir "$PKG_PERSIST_DIR" && (umask 077 && echo "$hwid" >"$file")
	echo "$hwid"
}

device_model() {
	local path=""

	for path in /tmp/sysinfo/model /sys/firmware/devicetree/base/model /tmp/sysinfo/board_name; do
		[ -r "$path" ] && {
			tr -d '\000-\037' <"$path"
			return 0
		}
	done
	echo unknown
}

device_os_version() {
	sed -n "s/^DISTRIB_RELEASE='\(.*\)'$/\1/p" "$OPENWRT_RELEASE_FILE" 2>/dev/null | head -n 1
}

# --- HTTP ------------------------------------------------------------------

# curl --compressed fails (exit 4) when libcurl has no zlib/brotli/zstd, so ask once per process.
# --max-filesize counts wire bytes only (cw_download runs in CURL_CW_PROTOCOL, before the
# content decoder), so a gzip bomb passes it: http_fetch also caps the decoded file with ulimit -f.
FETCH_CURL_ENCODING=""
fetch_curl_encoding() {
	[ -n "$FETCH_CURL_ENCODING" ] || if curl -V 2>/dev/null | grep -Eq '^Features:.* (libz|brotli|zstd)( |$)'; then
		FETCH_CURL_ENCODING=1
	else
		FETCH_CURL_ENCODING=0
	fi
	[ "$FETCH_CURL_ENCODING" = 1 ]
}

# http_fetch <url> <out> <max_bytes> <timeout_seconds|core|geodata> <device_headers 0|1> [headers_file]
# Sets FETCH_ERROR (network|too_large|http_<code>|invalid_url), FETCH_HTTP_STATUS
# and FETCH_HDR (the explicit headers_file, otherwise empty).
http_fetch() {
	local url="$1" out="$2" max="$3" timeout="$4" device="${5:-0}" headers="${6:-}" size="" rc=0 fsize="" direct="" agent="xraywrt/$PKG_VERSION" core=""

	FETCH_ERROR=""
	FETCH_HTTP_STATUS=""
	# Per process: downloads run without the lock and may overlap.
	FETCH_HDR="$headers"
	[ -n "$headers" ] || headers="$PKG_TMP_DIR/fetch.headers.$$"
	is_https_url "$url" || {
		FETCH_ERROR=invalid_url
		return 1
	}
	ensure_dir "$PKG_TMP_DIR" || return 1
	: >"$headers"
	# The installed package version from the apk database: no Xray run per download.
	core="$(pkg_version "$CORE_PACKAGE" 2>/dev/null)" || core=""
	[ -z "$core" ] || agent="$agent core/$core"
	set -- -fsSLg --proto '=https' --proto-redir '=https' --max-redirs 5 \
		--max-filesize "$max" --connect-timeout 15 \
		-A "$agent"
	case "$timeout" in
	# A trickling server must not hold the core lock for ever.
	core) set -- "$@" --speed-limit 2048 --speed-time 60 --retry 2 --max-time 1800 ;;
	# Geodata runs under the runtime lock: a slow server must not hold it for ever.
	# No --retry: the cap is per attempt and the caller already tries every route.
	geodata) set -- "$@" --speed-limit 2048 --speed-time 60 --max-time 1800 ;;
	*) set -- "$@" --max-time "$timeout" ;;
	esac
	# ulimit -f counts 512-byte blocks in ash; +2 leaves slack, the size check below is exact.
	if fetch_curl_encoding; then
		set -- "$@" --compressed
		fsize=$((max / 512 + 2))
	fi
	# Subscriptions ask for Xray JSON (spec 5.3).
	[ "$device" != 1 ] || set -- "$@" --suppress-connect-headers -H "Accept: application/json"
	# Device headers identify the router to the provider.
	[ "$device" != 1 ] || set -- "$@" -H "x-hwid: $(device_hwid)" -H "x-device-os: OpenWrt" \
		-H "x-ver-os: $(device_os_version)" -H "x-device-model: $(device_model)"
	while :; do
		rc=0
		# Ignored SIGXFSZ: curl stops with a write error, leaving a file over max for the size check.
		( [ -z "$fsize" ] || { ulimit -f "$fsize"; trap '' XFSZ; }; curl "$@" -D "$headers" -o "$out" "$url" ) 2>/dev/null || rc=$?
		FETCH_HTTP_STATUS="$(awk '/^HTTP\// { s = $2 } END { print s }' "$headers" 2>/dev/null)"
		size=""
		[ -f "$out" ] && size="$(wc -c <"$out" | tr -d ' ')"
		FETCH_ERROR=""
		if [ "$rc" -eq 63 ] || { is_uint "$size" && [ "$size" -gt "$max" ]; }; then
			FETCH_ERROR=too_large
		elif [ "$rc" -eq 22 ]; then
			FETCH_ERROR="http_$FETCH_HTTP_STATUS"
		# The URL is https (checked above), so curl's unsupported protocol is a redirect to another scheme.
		elif [ "$rc" -eq 1 ]; then
			FETCH_ERROR=invalid_url
		elif [ "$rc" -ne 0 ]; then
			FETCH_ERROR=network
		fi
		# The core may be down or its route broken: retry once outside Xray so
		# updates can still repair the router. Without our nft table nothing is
		# intercepted and a retry cannot help.
		if [ "$FETCH_ERROR" != network ] || [ -n "$direct" ] || ! nft_active ||
			! direct="$(fetch_direct_resolve "$url")"; then
			break
		fi
		log "Download from $(url_host "$url") failed; retrying directly"
		set -- "$@" --local-port "$ROUTER_DIRECT_PORTS"
		[ "$direct" = literal ] || set -- "$@" --resolve "$direct"
	done
	[ -n "$FETCH_HDR" ] || rm -f "$headers"
	[ -z "$FETCH_ERROR" ] && return 0
	rm -f "$out"
	return 1
}

# fetch_direct_resolve <url>: curl --resolve value from the WAN DNS servers (router
# dport 53 is never sent to Xray), or "literal" for an address URL.
# shortcut: a redirect to another host resolves via dnsmasq (works for dns_bypass_hosts only),
# upgrade if a fallback download must follow redirects across hosts.
fetch_direct_resolve() {
	local host="" port="" rest="${1#*://}" server="" addr=""

	host="$(url_host "$1")"
	if is_ipv4 "$host" || is_ipv6 "$host"; then
		echo literal
		return 0
	fi
	rest="${rest%%[/?#]*}"
	rest="${rest##*@}"
	case "$rest" in
	\[*\]:*) port="${rest##*\]:}" ;;
	\[*) ;;
	*:*) port="${rest##*:}" ;;
	esac
	[ -n "$port" ] || port=443
	for server in $(dns_wan_servers); do
		addr="$(nslookup "$host" "$server" 2>/dev/null | awk '
			/^Name:/ { name = 1; next }
			name && /^Address/ { sub(/^Address[^:]*:[[:space:]]*/, ""); if (index($0, ":")) { if (v6 == "") v6 = "[" $0 "]" } else if (v4 == "") v4 = $0 }
			END { print (v4 != "" ? v4 : v6) }')"
		[ -z "$addr" ] || {
			echo "$host:$port:$addr"
			return 0
		}
	done
	return 1
}

# All publisher URLs precede proxies; mirrors serve the first URL's filename.
github_routes() {
	local proxy="" url="" first="${1%%
*}"

	printf '%s\n' "$1"
	while IFS= read -r url; do
		case "$url" in https://github.com/*) ;; *) continue ;; esac
		for proxy in $GITHUB_PROXIES; do
			printf 'https://%s/%s\n' "$proxy" "$url"
		done
	done <<EOF
$1
EOF
	update_mirror_routes "${first##*/}"
}

update_mirror_routes() {
	local base=""
	while IFS= read -r base; do
		[ -z "$base" ] || printf '%s/%s\n' "$base" "$1"
	done <<EOF
${UPDATE_MIRRORS:-}
EOF
}
