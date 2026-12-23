#!/bin/ash

# Policy lists: one entry per line, IPv4, IPv6 or MAC (device lists only).
#   addr[/prefix][;ports[;tcp|udp]]  e.g. 1.1.1.1, 2001:db8::/32;443;udp
#   ;ports                  any address on these ports
#   URL[;ports[;tcp|udp]]   remote list (cached)
# Remote URLs are fetched by lists_update_remote and read from the cache, so
# applying policy never waits on the network. The provider may ship dst and
# direct lists (xraywrt proxy-ips/direct-ips); they are always used as they
# are. The user's own sites and addresses are one ordered list, My rules
# ($RULES_FILE): `<what> [target]` per line, read by xraywrt-json rules. Its
# addresses bypass or go to the core. Device lists are plain files.
# Rows of a remote list carry no ports or protocol: those of the URL line apply
# to all. A cache of a My rules link may also hold site rows (lists_site_rows);
# the address readers (lists_resolve, each_address of the generator) skip them.

LISTS_REMOTE_MAX_BYTES="${LISTS_REMOTE_MAX_BYTES:-1048576}"
LISTS_OWN_MAX_BYTES=1048576
LISTS_REMOTE_MAX_URLS="${LISTS_REMOTE_MAX_URLS:-32}"
LISTS_REMOTE_TIMEOUT="${LISTS_REMOTE_TIMEOUT:-30}"

lists_rules() {
	if provider_locked rules; then
		XRAY_DIRECT_ONLY=1 xraywrt-json rules "$@"
	else
		xraywrt-json rules "$@"
	fi
}

lists_file() {
	case "$1" in
	rules) printf '%s' "$RULES_FILE" ;;
	src) printf '%s' "$SRC_LIST_FILE" ;;
	direct_src) printf '%s' "$DIRECT_SRC_LIST_FILE" ;;
	*) return 1 ;;
	esac
}

# True when the provider ships this list (key present, even if empty).
lists_provided() {
	case "$1" in
	dst) profile_has proxy-ips ;;
	direct) profile_has direct-ips ;;
	*) return 1 ;;
	esac
}

# Provider URLs may point only to public HTTPS hosts. DNS resolution is not
# checked here; this policy excludes local/reserved literals, not DNS rebinding.
lists_provider_url_ok() {
	local url="$1" host=""

	case "$url" in https://?*) ;; *) return 1 ;; esac
	is_http_url "$url" || return 1
	host="$(url_host "${url%%#*}" | tr '[:upper:]' '[:lower:]')"
	case "$host" in '' | localhost | localhost. | *%*) return 1 ;; esac
	# curl accepts shortened, integer, hex and octal IPv4. Numeric hosts must
	# instead be canonical decimal dotted quads before the public-range check.
	printf '%s\n' "$host" | awk -F. '
		{
			n = NF; if ($n == "") n--
			for (i = 1; i <= n; i++)
				if ($i !~ /^[0-9]+$/ && $i !~ /^0x[0-9a-f]+$/) exit 0
			if (NF != 4 || n != 4) exit 1
			for (i = 1; i <= n; i++)
				if ($i !~ /^(0|[1-9][0-9]*)$/ || $i + 0 > 255) exit 1
		}
	' || return 1
	if is_ipv4 "$host"; then
		printf '%s\n' "$host" | awk -F. '
			{ exit ($1 == 0 || $1 == 10 || $1 == 127 || $1 >= 224 ||
				($1 == 100 && $2 >= 64 && $2 <= 127) ||
				($1 == 169 && $2 == 254) ||
				($1 == 172 && $2 >= 16 && $2 <= 31) ||
				($1 == 192 && (($2 == 0 && ($3 == 0 || $3 == 2)) ||
					($2 == 88 && $3 == 99) || $2 == 168)) ||
				($1 == 198 && ($2 == 18 || $2 == 19 || ($2 == 51 && $3 == 100))) ||
				($1 == 203 && $2 == 0 && $3 == 113)) ? 1 : 0 }
		'
	elif is_ipv6 "$host"; then
		# Expand :: to reject mapped/compat IPv4 regardless of spelling.
		printf '%s\n' "$host" | awk '
			function group(s) { sub(/^0+/, "", s); return s == "" ? "0" : s }
			{
				dbl = index($0, "::")
				if (dbl) {
					left = substr($0, 1, dbl - 1); right = substr($0, dbl + 2)
					nl = left == "" ? 0 : split(left, l, ":")
					nr = right == "" ? 0 : split(right, r, ":")
					for (i = 1; i <= 8; i++)
						a[i] = i <= nl ? l[i] : (i > 8 - nr ? r[i - (8 - nr)] : "0")
				} else split($0, a, ":")
				zero = 1
				for (i = 1; i <= 5; i++) if (group(a[i]) != "0") zero = 0
				if (zero && (group(a[6]) == "0" || group(a[6]) == "ffff")) exit 1
				first = group(a[1])
				if (first ~ /^f[cd][0-9a-f][0-9a-f]$/ ||
					first ~ /^fe[89a-f][0-9a-f]$/ || first ~ /^ff[0-9a-f][0-9a-f]$/) exit 1
				if (first == "64" && group(a[2]) == "ff9b") {
					zero = 1
					for (i = 3; i <= 6; i++) if (group(a[i]) != "0") zero = 0
					if (zero) exit 1
				}
			}
		'
	else
		# A colon-bearing host that is not a valid IPv6 literal is not public.
		case "$host" in *:*) return 1 ;; esac
	fi
}

# lists_profile_filter <profile>: drop provider list URLs the policy rejects.
# Runs once per config build, so readers of the profile never re-check them.
lists_profile_filter() {
	local profile="$1" line="" url=""

	[ -f "$profile" ] || return 0
	grep -qE '^(proxy|direct)-ip .*://' "$profile" || {
		[ "$?" -eq 1 ] && return 0
		return 1
	}
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in
		"proxy-ip "*://* | "direct-ip "*://*)
			url="$(printf '%s\n' "${line#* }" | lists_clean_lines)"
			url="${url%%;*}"
			lists_provider_url_ok "$url" || {
				warn "xraywrt: ignored list URL $(url_host "$url") (only public https URLs)"
				continue
			}
			;;
		esac
		printf '%s\n' "$line"
	done <"$profile" >"$profile.tmp" || {
		rm -f "$profile.tmp"
		return 1
	}
	mv -f "$profile.tmp" "$profile"
}

lists_provider_entries() (
	set -o pipefail
	[ ! -e "$PROFILE_FILE" ] || [ -r "$PROFILE_FILE" ] || return 1
	case "$1" in
	dst) profile_entries proxy-ip | lists_clean_lines ;;
	direct) profile_entries direct-ip | lists_clean_lines ;;
	*) return 1 ;;
	esac
)

# Target tags of the configuration, as the generator recorded them.
lists_rule_targets() {
	profile_entries rules-target
}

# Addresses and list links of My rules whose target is direct, or all others
# (core and tags). Lines whose target is not in the configuration are skipped,
# as in the generator.
lists_rules_entries() (
	set -o pipefail
	[ -s "$RULES_FILE" ] || return 0
	[ -r "$RULES_FILE" ] || return 1
	if [ "$1" = direct ] && [ "$(profile_get skip-direct)" = 1 ]; then return 0; fi
	lists_rule_targets | lists_rules entries "$RULES_FILE" "$1"
)

# Every list link of My rules, whatever its target.
lists_rules_urls() {
	[ -s "$RULES_FILE" ] || return 0
	[ -r "$RULES_FILE" ] || return 1
	lists_rules urls "$RULES_FILE"
}

# Capture URL-to-cache mappings once for a generation operation.
lists_rules_remote_pairs() {
	local url="" cache="" urls=""
	urls="$(lists_rules_urls)" || return 1
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		cache="$(lists_cache_file "$url")" || return 1
		printf '%s\t%s\n' "$url" "$cache"
	done <<EOF
$urls
EOF
}

# Where the generator finds the cache of each link of My rules.
lists_rules_remote_json() {
	local pairs=""
	pairs="${XRAY_RULE_REMOTE-$(lists_rules_remote_pairs)}" || return 1
	printf '%s\n' "$pairs" | xraywrt-json pairs
}

# Include the cache identity and missing state, not just existing bytes.
lists_rules_remote_hashes() {
	local url="" cache="" hash="" pairs="" tab=""
	tab="$(printf '\t')"
	pairs="${XRAY_RULE_REMOTE-$(lists_rules_remote_pairs)}" || return 1
	while IFS="$tab" read -r url cache; do
		[ -n "$url" ] || continue
		printf '%s\n' "$cache"
		if [ -f "$cache" ]; then
			hash="$(sha256sum <"$cache")" || return 1
			printf 'present %s\n' "$hash"
		else
			printf 'missing\n'
		fi
	done <<EOF
$pairs
EOF
}

# Cleaned entries for one kind. Only core uses the provider direct list.
# The ordered personal policy resolves its own destinations separately.
lists_source() {
	local kind="$1" only="${2:-}" file=""

	case "$kind" in
	dst)
		lists_provider_entries dst || return 1
		[ "$only" = provider ] || lists_rules_entries proxy || return 1
		;;
	direct)
		[ "${POLICY_MODE:-}" != core ] || lists_provider_entries direct || return 1
		[ "$only" = provider ] || lists_rules_entries direct || return 1
		;;
	src | direct_src)
		if [ "$kind" = src ] && provider_locked rules; then return 0; fi
		file="$(lists_file "$kind")"
		[ ! -e "$file" ] || { [ -r "$file" ] && lists_clean_lines "$file"; } || return 1
		;;
	*) return 1 ;;
	esac
	return 0
}

lists_ensure_files() {
	local file=""

	ensure_dir "$LIST_DIR" || return 1
	for file in "$RULES_FILE" "$SRC_LIST_FILE" "$DIRECT_SRC_LIST_FILE"; do
		[ -f "$file" ] || : >"$file"
	done
}

# One awk pass validates and classifies entries (a fork per entry is far too
# slow on router CPUs). Prints "<family> <entry>", family 4, 6, mac or any; with
# bad=1 prints only invalid lines. Optional output paths instead receive each
# family and diagnostics (total count, then at most 20 invalid-line samples).
lists_classify() {
	awk -v bad="${1:-0}" -v kind="${2:-}" \
		-v o4="${3:-}" -v o6="${4:-}" -v omac="${5:-}" -v diag="${6:-}" '
		function port_ok(p) { return p ~ /^[0-9]+$/ && p + 0 >= 1 && p + 0 <= 65535 }
		function ports_ok(s,   n, i, a, r) {
			if (s == "" || s ~ /^,|,$|,,/) return 0
			n = split(s, a, ",")
			for (i = 1; i <= n; i++) {
				if (split(a[i], r, "-") == 2) {
					if (!port_ok(r[1]) || !port_ok(r[2]) || r[1] + 0 > r[2] + 0) return 0
				} else if (!port_ok(a[i])) return 0
			}
			return 1
		}
		function prefix_ok(p, max) { return p ~ /^[0-9]+$/ && p + 0 <= max }
		# Canonical decimals: nft reads leading zeros as octal or a hostname.
		function nprefix(s) { return index(s, "/") ? substr(s, 1, index(s, "/") - 1) "/" (substr(s, index(s, "/") + 1) + 0) : s }
		function nv4(s,   a) { s = nprefix(s); split(s, a, "[./]"); return (a[1] + 0) "." (a[2] + 0) "." (a[3] + 0) "." (a[4] + 0) (index(s, "/") ? "/" a[5] : "") }
		function nports(s,   n, i, a, r, out) {
			n = split(s, a, ",")
			for (i = 1; i <= n; i++)
				out = out (i > 1 ? "," : "") (split(a[i], r, "-") == 2 ? (r[1] + 0) "-" (r[2] + 0) : a[i] + 0)
			return out
		}
		function v4(s,   n, i, a) {
			if (index(s, "/")) { if (!prefix_ok(substr(s, index(s, "/") + 1), 32)) return 0; s = substr(s, 1, index(s, "/") - 1) }
			if (split(s, a, ".") != 4) return 0
			for (i = 1; i <= 4; i++) if (a[i] !~ /^[0-9][0-9]?[0-9]?$/ || a[i] + 0 > 255) return 0
			return 1
		}
		function mac(s,   i, a) {
			if (split(tolower(s), a, ":") != 6) return 0
			for (i = 1; i <= 6; i++) if (a[i] !~ /^[0-9a-f][0-9a-f]$/) return 0
			return 1
		}
		function v6(s,   n, i, a, g, dbl) {
			if (index(s, "/")) { if (!prefix_ok(substr(s, index(s, "/") + 1), 128)) return 0; s = substr(s, 1, index(s, "/") - 1) }
			if (s !~ /:/ || s ~ /[^0-9A-Fa-f:]/ || s ~ /:::/) return 0
			dbl = gsub(/::/, "&", s)
			if (dbl > 1) return 0
			if (s ~ /^:[^:]/ || s ~ /[^:]:$/) return 0
			n = split(s, a, ":"); g = 0
			for (i = 1; i <= n; i++) if (a[i] != "") { if (length(a[i]) > 4) return 0; g++ }
			return dbl ? g <= 7 : g == 8
		}
		diag != "" && $0 == "https://" { remote = 1; next }
		# Fast path, one regexp per row: canonical IPv4 and IPv6 prefixes, as most
		# rows of a list and of its cache are, are valid and in normal form.
		!index($0, ";") {
			fam = ""
			if ($0 ~ /^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\/(3[0-2]|[12]?[0-9]))?$/) fam = "4"
			else if ($0 ~ /^[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4}){0,6}::(\/(12[0-8]|1[01][0-9]|[1-9]?[0-9]))?$/) fam = "6"
			if (fam != "") {
				if (bad) next
				if (o4 == "") print fam " " $0
				else print >(fam == "4" ? o4 : o6)
				next
			}
		}
		{
			n = split($0, parts, ";"); addr = parts[1]; ports = parts[2]; proto = parts[3]
			fam = ""
			if (n > 3 || (n == 3 && (kind == "src" || kind == "direct_src")) || (n == 2 && !ports_ok(ports)) || (n == 3 && ((ports != "" && !ports_ok(ports)) || (proto != "tcp" && proto != "udp")))) fam = ""
			else if (addr == "") fam = (ports != "" || proto != "") ? "any" : ""
			else if (v4(addr)) fam = "4"
			else if (v6(addr)) fam = "6"
			else if (!index($0, ";") && mac(addr) && kind != "dst" && kind != "direct") { fam = "mac"; $0 = tolower($0) }
			if (fam == "") {
				if (diag != "" && !remote) { invalid++; if (invalid <= 20) samples[invalid] = $0 }
				if (bad) print
				next
			}
			if (bad) next
			if (fam != "mac") {
				if (fam == "4") addr = nv4(addr)
				else if (fam == "6") addr = nprefix(addr)
				$0 = addr (n >= 2 ? ";" (ports != "" ? nports(ports) : "") : "") (n == 3 ? ";" proto : "")
			}
			if (o4 == "") { print fam " " $0; next }
			if (fam == "4" || fam == "any") print >o4
			if (fam == "6" || fam == "any") print >o6
			if (fam == "mac" && omac != "") print >omac
		}
		END {
			if (diag != "") {
				print invalid + 0 >diag
				for (i = 1; i <= invalid && i <= 20; i++) print samples[i] >diag
			}
		}
	'
}

# Rows of a fetched list without comments and without the @tags of geosite
# sources after the first word; words are joined by one space.
lists_remote_rows() {
	sed 's/#.*//' "$@" | LC_ALL=C awk '
		# A byte order mark is no row.
		NR == 1 { sub(/^\357\273\277/, "") }
		{ gsub(/[[:space:]]/, " "); out = $1; for (i = 2; i <= NF; i++) if (substr($i, 1, 1) != "@") out = out " " $i }
		NF { print out }
	'
}

# Site rows of a fetched list of My rules (lists_remote_rows), written as typed
# sites without ports (no prefix = domain:). Names need a dot and no inner
# spaces, so the words of an error page or a hosts file are not sites. include:
# rows are kept only to warn that the list is incomplete. Valid rows stay in
# file order, repeats included; at most RULES_SITES_LIMIT site rows (as many as
# xray-config.uc reads) are kept, and one more that tells it the list was cut.
lists_site_rows() {
	LC_ALL=C awk -v max="$((RULES_SITES_LIMIT + 1))" '
		/^include:[!-~]+$/ { print; next }
		n >= max { next }
		/^regexp:[!-~]+$/ || /^keyword:[!-9<-~]+$/ { n++; print; next }
		# A name has no slash: skip address prefixes without the checks below.
		index($0, "/") { next }
		{
			kind = "domain"; v = $0
			if (match($0, /^(domain|full):/)) { kind = substr($0, 1, RLENGTH - 1); v = substr($0, RLENGTH + 1) }
			v = tolower(v)
			if (length(v) <= 253 && v ~ /\./ && v !~ /^[0-9.-]+$/ &&
				v ~ /^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/) { n++; print kind ":" v }
		}
	' "$1"
}

# The site rows of a cache (none when it is missing).
lists_site_lines() {
	awk '/^(domain|full|keyword|regexp|include):/' "$1" 2>/dev/null || :
}

# Strip comments and whitespace.
lists_clean_lines() {
	sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$@"
}

lists_url_key() {
	local hash=""
	hash="$(printf '%s' "$1" | sha256sum)" || return 1
	printf '%.16s' "$hash"
}

lists_cache_file() {
	local key=""
	key="$(lists_url_key "$1")" || return 1
	printf '%s/%s.txt' "$POLICY_CACHE_DIR" "$key"
}

# lists_urls [used]: every list link. The provider's direct links work only in core mode, but a mode
# switch does not download, so fake-ip keeps them too: last, where the link limit cuts first.
# "used" leaves them out in fake-ip.
lists_urls() (
	local kind="" mode="" POLICY_MODE=core
	set -o pipefail
	if [ -e "$XRAY_CONFIG" ]; then
		[ -r "$XRAY_CONFIG" ] || return 1
		profile_ensure || return 1
		mode="$(profile_get mode)" || return 1
	fi

	{
		for kind in dst src direct direct_src; do
			[ "$kind:$mode" = direct:fake-ip ] || lists_source "$kind" provider || exit 1
		done
		lists_rules_urls || exit 1
		[ "$mode" != fake-ip ] || [ "${1:-}" = used ] || lists_provider_entries direct || exit 1
	} | awk '{ sub(/;.*/, "") } /^https?:\/\// && !seen[$0]++'
)

# Retain caches for every current URL, including those beyond the fetch cap.
lists_cache_gc() {
	local keys="" cache="" url="" urls="" key=""

	urls="${1-$(lists_urls)}" || return 1
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		key="$(lists_url_key "$url")" || return 1
		keys="$keys
$key"
	done <<EOF
$urls
EOF
	for cache in "$POLICY_CACHE_DIR"/*.txt; do
		[ -f "$cache" ] || continue
		key="${cache##*/}"
		key="${key%.txt}"
		case "$keys
" in
		*"
$key
"*) ;;
		*) rm -f "$cache" "$(lists_stamp_file "$cache")" ;;
		esac
	done
}

# File arguments preserve UTF-8, escaping and trailing newlines without shell
# argument-size limits; a missing file has the same contents as /dev/null.
lists_json() {
	local kind="" file=""

	set --
	for kind in rules src direct_src; do
		file="$(lists_file "$kind")" || return 1
		[ -f "$file" ] || file=/dev/null
		set -- "$@" --rawfile "$kind" "$file"
	done
	if provider_locked rules; then
		xraywrt-json direct-lists "$3" "$9"
	else
		xraywrt-json build object "$@"
	fi
}

# Optional fourth argument receives device MACs, separately from IP families.
# Pass "provider" as the fifth argument to omit personal destinations.
lists_resolve() {
	local kind="$1" out4="$2" out6="$3" outmac="${4:-}" only="${5:-}" src="" line="" url="" ports="" cache="" bad="" bad_count=0 out=""

	src="$PKG_TMP_DIR/list.$kind.$$"
	ensure_dir "$PKG_TMP_DIR" || return 1
	lists_source "$kind" "$only" >"$src" || { rm -f "$src"; return 1; }
	if ! { : >"$out4" && : >"$out6" && { [ -z "$outmac" ] || : >"$outmac"; }; }; then
		rm -f "$src"
		return 1
	fi
	{
		grep -v '^https\?://' "$src" || true
		# Bare "https://" cannot be a local line here: it ends the diagnosed part.
		printf '%s\n' 'https://'
		# Remote entries take the URL's ports; rows with their own are of old caches.
		sed -n '/^https\?:\/\//p' "$src" | while IFS= read -r line; do
			url="${line%%;*}"
			ports=""
			[ "$url" = "$line" ] || ports="${line#*;}"
			if [ "$url" != "$line" ] && [ -z "$(printf '1.1.1.1;%s\n' "$ports" | lists_classify 0 "$kind")" ]; then
				continue
			fi
			cache="$(lists_cache_file "$url")"
			[ -r "$cache" ] || continue
			# Site rows are never valid addresses: an IPv6 group has at most 4 digits, full: is no group.
			awk -v p="$ports" '!index($0, ";") && index($0, ":") <= 5 && substr($0, 1, 5) != "full:" { print $0 (p != "" ? ";" p : "") }' "$cache"
		done
	} | lists_classify 0 "$kind" "$out4" "$out6" "$outmac" "$src.bad" || {
		rm -f "$src" "$src.bad"
		return 1
	}
	{
		IFS= read -r bad_count
		while IFS= read -r line; do bad="$bad$line "; done
	} <"$src.bad"
	if [ "$bad_count" -gt 0 ]; then
		[ "$bad_count" -le 20 ] || bad="$bad($bad_count total; first 20 shown)"
		warn "Ignoring invalid $kind entries: $bad"
	fi
	rm -f "$src" "$src.bad"
	# BusyBox sort on OpenWrt has no -o.
	for out in "$out4" "$out6" ${outmac:+"$outmac"}; do
		atomic_output "$out" sort -u "$out" || return 1
	done
}

# Check times are kept in tmpfs so an unchanged list never writes to flash.
# The stamp is named like its cache; after a reboot the cache mtime decides.
lists_stamp_file() {
	local key="${1##*/}"

	printf '%s/lists-stamp/%s' "$PKG_STATE_DIR" "${key%.txt}"
}

# True when the cache for a URL is missing or its last check is older than
# LISTS_INTERVAL hours.
lists_remote_due() {
	local cache="$1" checked=""

	[ -f "$cache" ] || return 0
	[ "${LISTS_INTERVAL:-0}" -gt 0 ] || return 1
	checked="$(lists_stamp_file "$cache")"
	[ -f "$checked" ] || checked="$cache"
	[ -n "$(find "$checked" -mmin +$((LISTS_INTERVAL * 60 - 5)) 2>/dev/null)" ]
}

# All remote list URLs when the hourly tick has to fetch one that the mode uses, else nothing.
lists_due_urls() (
	[ "$LISTS_INTERVAL" -gt 0 ] || return 0
	urls="$(lists_urls used)" || return 1
	count=0
	set -f
	for url in $urls; do
		[ "$count" -lt "$LISTS_REMOTE_MAX_URLS" ] || break
		count=$((count + 1))
		if ! cache="$(lists_cache_file "$url")" || lists_remote_due "$cache"; then
			lists_urls
			return # its status: a partial set would delete good caches.
		fi
	done
)

# lists_remote_fail <message> <code> <url>
# Record a failure of the caller's $host in its first_error, first_code, first_host and failed
# (dynamic scope). A link that the current mode does not use is only logged; the caller keeps
# the links in use in used_urls, read at the first failure ("end": read, even if there are none).
lists_remote_fail() {
	warn "$1"
	[ -n "$used_urls" ] || used_urls="$(lists_urls used && echo end)" || used_urls=""
	[ -z "$used_urls" ] || case "
$used_urls
" in *"
$3
"*) ;; *) return 0 ;; esac
	[ -n "$first_error" ] || { first_error="$1"; first_code="$2"; first_host="$host"; }
	failed=$((failed + 1))
}

# A regexp the installed core rejects would stop it at the next start: new
# regexp rows are tested with a config of one rule before they reach the cache.
# Prints the error code and the reason when they cannot be used.
lists_regexps_check() {
	local new="$1" cache="$2" config="$PKG_TMP_DIR/list-regexp.$$.json" domains="" rc=0

	grep -q '^regexp:' "$new" || return 0
	[ "$(grep '^regexp:' "$new" | sha256sum)" != "$(grep '^regexp:' "$cache" 2>/dev/null | sha256sum)" ] || return 0
	[ -x "$XRAY_BIN" ] || { echo "lists_core_missing the core is missing to check its regexp rows"; return 1; }
	if ! domains="$(grep '^regexp:' "$new" | xraywrt-json lines)" ||
		! printf '{"routing":{"rules":[{"domain":%s,"outboundTag":"direct"}]},"outbounds":[{"protocol":"freedom","tag":"direct"}]}\n' "$domains" >"$config"; then
		rm -f "$config"
		echo "lists_unread its regexp rows could not be checked"
		return 1
	fi
	xray_config_test_run "$config" "$XRAY_BIN" "$XRAY_SHARE_DIR" || rc=$?
	rm -f "$config"
	# Killed (OOM, like config_test_oom): the regexp is not to blame.
	[ "$rc" -le 128 ] || { echo "lists_unread not enough memory to check its regexp rows"; return 1; }
	[ "$rc" = 0 ] || { echo "lists_regexp the core does not accept a regexp in it"; return 1; }
}

# Fetch due remote lists into the cache. Prints "changed" or "unchanged".
lists_update_remote() {
	local force="${1:-0}" urls="" url="" cache="" tmp="" reason="" count=0 changed=0 failed=0 first_error="" first_code="" first_host="" first_detail="" host=""
	local total="" rule_urls="" old_sites="" used_urls=""

	urls="${2-$(lists_urls)}" || return 1
	rule_urls="$(lists_rules_urls)" || return 1
	ensure_dir "$POLICY_CACHE_DIR" && ensure_dir "$PKG_STATE_DIR/lists-stamp" || return 1
	lists_cache_gc "$urls" || return 1
	tmp="$PKG_TMP_DIR/list.$$"
	ensure_dir "$PKG_TMP_DIR" || return 1
	# URLs come from providers too: no pathname expansion.
	set -f
	for url in $urls; do
		[ "$count" -lt "$LISTS_REMOTE_MAX_URLS" ] || {
			warn "Too many remote lists; only $LISTS_REMOTE_MAX_URLS are used"
			break
		}
		count=$((count + 1))
		host="$(url_host "$url")"
		cache="$(lists_cache_file "$url")" || return 1
		[ "$force" = "1" ] || lists_remote_due "$cache" || continue
		if ! http_fetch "$url" "$tmp" "$LISTS_REMOTE_MAX_BYTES" "$LISTS_REMOTE_TIMEOUT" 0; then
			reason="$FETCH_ERROR"
			lists_remote_fail "Remote list fetch failed: $host ($reason)" lists_download "$url"
			[ "$failed" -ne 1 ] || [ -n "$first_detail" ] || first_detail="$reason"
			continue
		fi
		lists_remote_rows "$tmp" >"$tmp.rows"
		# Ports and protocols belong to the link line, not to rows of the list.
		{ grep -v ';' "$tmp.rows" || :; } | lists_clean_lines | lists_classify | cut -d' ' -f2- >"$tmp.clean"
		# Only links of My rules may carry sites; provider and device lists stay addresses.
		case "
$rule_urls
" in *"
$url
"*) lists_site_rows "$tmp.rows" >>"$tmp.clean" || {
			lists_remote_fail "Remote list not used, its sites could not be read: $host" lists_unread "$url"
			continue
		} ;; esac
		# An error page is no list, and an empty body must not wipe a working one.
		if ! grep -qv '^include:' "$tmp.clean" && { [ -s "$tmp.rows" ] || [ -s "$cache" ]; }; then
			lists_remote_fail "Remote list has no valid entries, not used: $host" lists_refused "$url"
			continue
		fi
		if cmp -s "$tmp.clean" "$cache"; then
			: >"$(lists_stamp_file "$cache")" && touch "$PKG_STATE_DIR/lists-stamp"
		elif ! reason="$(lists_regexps_check "$tmp.clean" "$cache")"; then
			lists_remote_fail "Remote list not used, ${reason#* }: $host" "${reason%% *}" "$url"
		else
			# All caches with the new one, less the one it replaces. Globbing is off for
			# provider URLs; on again only in this subshell.
			total="$(set +f; { cat "$tmp.clean" "$POLICY_CACHE_DIR"/*.txt 2>/dev/null || :; } | wc -c)"
			if [ $((total - $({ cat "$cache" 2>/dev/null || :; } | wc -c))) -gt "$LISTS_CACHE_MAX_TOTAL" ]; then
				lists_remote_fail "Remote lists exceed 8 MiB in total" lists_large "$url"
				continue
			fi
			old_sites="$(lists_site_lines "$cache" | sha256sum)"
			if atomic_copy "$tmp.clean" "$cache"; then
				changed=1
				# Sites live in the runtime config: lists_policy_apply rebuilds it.
				[ "$old_sites" = "$(lists_site_lines "$cache" | sha256sum)" ] || : >"$PKG_STATE_DIR/lists-sites-changed"
				: >"$(lists_stamp_file "$cache")" && touch "$PKG_STATE_DIR/lists-stamp"
			else
				lists_remote_fail "Remote list cache write failed: $host" lists_storage "$url"
			fi
		fi
	done
	set +f
	rm -f "$tmp" "$tmp.rows" "$tmp.clean"
	if [ "$changed" -eq 1 ]; then
		echo changed
	else
		echo unchanged
	fi
	if [ "$failed" -gt 0 ]; then
		reason="${first_error%: *}"
		set -- "$failed" "$count" "$first_host"
		case "$first_code" in
		lists_download) err_code lists_download "Failed to update %s of %s remote lists: $reason: %s (%s)" "$@" "$first_detail" ;;
		lists_large) err_code lists_large "Failed to update %s of %s remote lists: $first_error" "$failed" "$count" ;;
		*) err_code "$first_code" "Failed to update %s of %s remote lists: $reason: %s" "$@" ;;
		esac
		return 1
	fi
	return 0
}

# The coded error for the first bad line of My rules (lists_rules check
# lines: number, code, target, text), naming the valid targets.
lists_rules_error() {
	local line="" code="" target="" text="" tags=""

	IFS="$(printf '\t')" read -r line code target text
	tags="direct, core"
	config_hidden || tags="$tags$(lists_rule_targets | awk 'NR <= 20 { printf ", %s", $0 } NR == 21 { printf ", ..." }')"
	text="$(printf '%s' "$text" | cut -c1-90)"
	case "$code" in
	locked) rules_locked_error ;;
	limit) err_code rules_too_many "My rules has more than %s sites." "$RULES_SITES_LIMIT" ;;
	https) err_code rules_https "Line %s of My rules (%s): the link must start with https://." "$line" "$text" ;;
	qualified_domain_core) err_code rules_qualified_domain_core "Line %s of My rules (%s): for a site with ports or a protocol, add direct or a named target." "$line" "$text" ;;
	geodata) err_code rules_geodata "Line %s of My rules (%s) needs the rule database %s, which is not on the router. Upload this file on the Updates page and save again, or remove the line." "$line" "$text" "$target" ;;
	unknown_target) err_code rules_unknown_target "Line %s of My rules (%s): there is no target \"%s\". Use one of: %s." "$line" "$text" "$target" "$tags" ;;
	*) err_code rules_bad_entry "Line %s of My rules (%s) is not a site, an IP address, a subnet or a list link optionally followed by a target." "$line" "$text" ;;
	esac
}

# Install edited lists uploaded by LuCI (/tmp/xraywrt-policy-list.*) after
# validating every line. Runs under the runtime lock; prints 1 if changed.
# Arguments: My rules, devices via VPN, devices direct.
rules_locked_error() {
	err_code rules_locked 'This subscription allows only direct rules and direct devices.'
}

lists_install() {
	local kind="" tmp="" bad="" changed=0 dst="" size="" files="" rc=0 kinds="rules src direct_src"

	settings_load >/dev/null 2>&1 || :
	if [ "$2" != - ] && provider_locked rules; then rules_locked_error; return 1; fi
	for kind in $kinds; do
		tmp="$1"
		shift
		eval "LIST_TMP_$kind=\"\$tmp\""
		[ "$tmp" != - ] || continue
		upload_path_allowed /tmp/xraywrt-policy-list. "$tmp" || {
			err "List path not allowed: $tmp"
			return 1
		}
		size="$(wc -c <"$tmp" | tr -d ' ')"
		[ "$size" -le "$LISTS_OWN_MAX_BYTES" ] || {
			err_code list_large "List %s is larger than 1 MiB." "$kind"
			return 1
		}
		if [ "$kind" = rules ]; then
			# Targets come from the installed configuration's profile, built with the saved settings.
			profile_ensure 2>/dev/null || :
			# Rule databases on the router or with a link; never empty, so that a router without any is checked too.
			[ ! -f "$PROFILE_FILE" ] || files=".
$(profile_entries geodata | sed 's/ .*//')
$(uci_get geodata_asset | tr ' ' '\n' | sed 's/=.*//')
$(ls "$XRAY_SHARE_DIR" 2>/dev/null)"
			bad="$(lists_rule_targets | lists_rules check "$tmp" ${files:+"$files"})" || {
				err "My rules could not be checked"
				return 1
			}
			[ -z "$bad" ] || {
				printf '%s\n' "$bad" | head -n 1 | lists_rules_error
				return 1
			}
			continue
		fi
		# Samples appear twice in coded errors; keep stderr below 4096 bytes.
		bad="$(
			lists_clean_lines "$tmp" | lists_classify 1 "$kind" |
				LC_ALL=C awk 'NR <= 20 { printf "%s ", substr($0, 1, 90) } END { if (NR) printf "(%d total)", NR }'
		)"
		[ -z "$bad" ] || {
			err_code list_invalid "Invalid %s entries: %s" "$kind" "$bad"
			return 1
		}
	done
	lists_unstage
	lists_publish || rc=1
	lists_unstage
	[ "$rc" = 0 ] || return 1
	settings_load && cron_update
	echo "$changed"
}

# Copies of an install, also of an interrupted one.
lists_unstage() {
	for kind in $kinds; do
		rm -f "$(lists_file "$kind").new."*
	done
}

# Second half of lists_install (its variables): stage every checked list, then rename.
lists_publish() {
	for kind in $kinds; do
		eval "tmp=\"\$LIST_TMP_$kind\""
		[ "$tmp" != - ] || continue
		dst="$(lists_file "$kind")"
		case "$kind" in
		src | direct_src)
			# Only MAC lines are case-normalized; preserve comments and IP text.
			if ! { awk '
				{
					entry = $0; sub(/#.*/, "", entry); gsub(/[[:space:]]/, "", entry)
					if (split(entry, a, ":") == 6) {
						valid = 1
						for (i = 1; i <= 6; i++) if (a[i] !~ /^[0-9A-Fa-f][0-9A-Fa-f]$/) valid = 0
						if (valid) {
							comment = index($0, "#")
							$0 = comment ? tolower(substr($0, 1, comment - 1)) substr($0, comment) : tolower($0)
						}
					}
					print
				}
			' "$tmp" >"$tmp.normalized" && mv -f "$tmp.normalized" "$tmp"; }; then
				rm -f "$tmp.normalized"
				return 1
			fi
			;;
		esac
		if [ "$kind" = rules ] && provider_locked rules && [ -f "$dst" ]; then
			# Accepted: new direct lines fill old direct slots, extras go last, so first-match order against the hidden lines may shift.
			if ! { lists_rules merge-direct "$tmp" "$dst" >"$tmp.merged" &&
				[ "$(wc -c <"$tmp.merged")" -le "$LISTS_OWN_MAX_BYTES" ] && mv -f "$tmp.merged" "$tmp"; }; then
				rm -f "$tmp.merged"
				return 1
			fi
		fi
		if ! cmp -s "$tmp" "$dst"; then
			cp "$tmp" "$dst.new.$$" || return 1
			changed=1
		fi
	done
	# After a power loss a new name must not point to data that never reached the flash.
	[ "$changed" -eq 0 ] || sync
	for kind in $kinds; do
		dst="$(lists_file "$kind")"
		[ ! -f "$dst.new.$$" ] || mv -f "$dst.new.$$" "$dst" || return 1
	done
}

# Fetched lists changed: changed sites or a list that feeds a routing rule
# need the config rebuilt, any other only the firewall. Called under the
# runtime lock.
lists_policy_apply() {
	if [ -f "$PKG_STATE_DIR/lists-sites-changed" ] ||
		{ [ -r "$RULES_FILE" ] && [ -n "$(lists_rule_targets | lists_rules routed-urls "$RULES_FILE")" ]; }; then
		rm -f "$PKG_STATE_DIR/lists-sites-changed"
		service_reload
	else
		nft_apply_if_ready
	fi
}

# lists_fetch <what was saved> [arguments of lists_update_remote]: its result goes to the caller's
# remote; a failure returns 1 and sets warning, whose second line is the one with the reason.
lists_fetch() {
	local errors="$PKG_TMP_DIR/lists-update.$$.err" saved="$1" rc=0

	shift
	remote="$(lists_update_remote "$@" 2>"$errors")" || {
		rc=1
		if [ "$saved" = subscription ]; then
			warning="$(code_message subscription_lists 'The subscription was saved, but some remote lists could not be loaded. Retry Update remote lists.')"
		else
			warning="$(code_message apply_lists 'Lists were saved, but some remote lists could not be fetched. Retry Update remote lists.')"
		fi
		warning="$warning
$(grep -E "$LISTS_WARNING_PATTERN" "$errors" | error_text)"
	}
	cat "$errors" >&2
	rm -f "$errors"
	return "$rc"
}

# Apply the result; stale list warnings are dropped once nothing fails.
lists_result() {
	[ -n "$2" ] || apply_warning_lists -Ev
	apply_result "$1" "$2"
}

# apply-lists: install under the lock, fetch new remote URLs without it,
# then rebuild nft (and the config, when My rules changed) under the lock.
lists_apply() {
	local changed="" remote="" rc=0 tmp="" warning="" rules="${1:--}" skipped=""

	# My rules change the generated config, not only nft. The same rules are applied again if that failed before.
	if [ "$rules" != - ] && [ -f "$rules" ] && cmp -s "$rules" "$RULES_FILE" && ! apply_warning_pending; then
		rules=-
	fi
	changed="$(with_lock lists_install "$@")" || rc=1
	for tmp in "$@"; do
		[ "$tmp" = - ] || ! upload_path_allowed /tmp/xraywrt-policy-list. "$tmp" || rm -f "$tmp"
	done
	[ "$rc" -eq 0 ] || return 1
	if service_live; then
		if settings_load; then
			ensure_dir "$PKG_TMP_DIR"
			lists_fetch lists 0 || :
			if [ "$rules" != - ]; then
				# The new profile names the lines that are not in the config.
				if with_lock service_reload; then skipped="$(profile_get skipped-rules)"; else rc=1; fi
			elif service_ready; then
				if [ "$remote" = changed ]; then
					with_lock lists_policy_apply || rc=1
				else
					with_lock nft_apply_if_ready || rc=1
				fi
			fi
		else
			rc=1
		fi
	fi
	[ "$rc" -eq 0 ] || warning="$(apply_failed_message)"
	changed="$(xraywrt-json build changed --arg c "$changed")"
	[ -z "$skipped" ] || changed="$(printf '%s\n' "$changed" | xraywrt-json merge object --argjson skipped "$skipped")"
	lists_result "$changed" "$warning"
}

lists_refresh() {
	local remote="" rc=0 warning=""

	settings_load && ensure_dir "$PKG_TMP_DIR" || return 1
	lists_fetch lists 1 || rc=1
	if [ "$remote" = changed ]; then
		if service_ready; then
			with_lock lists_policy_apply || warning="$(apply_failed_message)"
		fi
	else
		[ "$rc" -eq 0 ] || return 1
	fi
	lists_result "$(xraywrt-json build changed --arg r "$remote")" "$warning"
}
