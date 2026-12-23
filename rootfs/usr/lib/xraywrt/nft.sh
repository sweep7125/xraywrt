#!/bin/ash

# nftables policy for IPv4 and IPv6. The whole table is rendered into one file
# and replaced atomically with a single `nft -f` (one kernel transaction:
# packets see the old or the new ruleset, never none). With unchanged inputs
# nothing is rendered or applied again.

nft_line() {
	printf '%s\n' "$*"
}

nft_rule() {
	local chain="$1"
	shift
	nft_line "add rule inet $NFT_TABLE_NAME $chain $*"
}

# Load the plain addresses of the resolved lists in $1, files named like their sets (512 per line).
nft_fill_sets() {
	local dir="$1" name=""

	set --
	for name in proxy_dst proxy_dst6 proxy_src proxy_src6 proxy_src_mac \
		direct_dst direct_dst6 direct_src direct_src6 direct_src_mac; do
		[ ! -s "$dir/$name" ] || set -- "$@" "$dir/$name"
	done
	[ $# -gt 0 ] || return 0
	# Written piece by piece: joining a chunk into one string is quadratic in BusyBox awk.
	awk -v t="$NFT_TABLE_NAME" '
		function end_line() { if (n) print " }"; n = 0 }
		FNR == 1 { end_line(); name = FILENAME; sub(/.*\//, "", name) }
		/;/ { next }
		{ printf "%s%s", (n++ ? "," : "add element inet " t " " name " { "), $0 }
		n == 512 { end_line() }
		END { end_line() }
	' "$@"
}

# Rules of one resolved list, IPv4 file $1 and IPv6 file ${1}6: one per family for
# the set of the same name, then one per port spec in first-appearance order, at
# most 512 addresses each. Port-only entries emit one family-wide rule per spec.
# $2 chain, $3 field (daddr|saddr), $4 action, $5 match of the set rule.
nft_list_rules() {
	local file="$1" chain="$2" field="$3" action="$4" match="${5:-}"

	[ -s "$file" ] || [ -s "${file}6" ] || return 0
	awk -F ';' -v rule="add rule inet $NFT_TABLE_NAME $chain " -v field=" $field " \
		-v name="${file##*/}" -v action="$action" -v set_match="$match" '
		!/;/ { plain[fam] = 1; next }
		{
			spec = fam ";" $2 ";" $3
			if (!(spec in seen)) { seen[spec] = 1; order[++specs] = spec }
			if ($1 == "") { wildcard[spec] = 1; next }
			n = count[spec]++
			chunk = int(n / 512) + 1
			addresses[spec, chunk] = addresses[spec, chunk] (n % 512 ? ", " : "") $1
		}
		END {
			if (plain["ip"]) print rule "ip" field "@" name " " set_match action
			if (plain["ip6"]) print rule "ip6" field "@" name "6 " set_match action
			for (i = 1; i <= specs; i++) {
				spec = order[i]
				split(spec, part, ";")
				ports = " meta l4proto " (part[3] == "" ? "{ tcp, udp }" : part[3]) \
					(part[2] == "" ? "" : " th dport { " part[2] " }") " " action
				for (chunk = 1; (spec, chunk) in addresses; chunk++)
					print rule part[1] field "{ " addresses[spec, chunk] " }" ports
				if (wildcard[spec])
					print rule "meta nfproto " (part[1] == "ip" ? "ipv4" : "ipv6") ports
			}
		}
	' fam=ip "$file" fam=ip6 "${file}6"
}

# Main-table connected routes only, as "SET PREFIX" lines; default-route devices are WAN links.
nft_connected_prefixes() {
	{
		ip -4 route show table main
		echo --ipv6--
		ip -6 route show table main
	} | awk '
		BEGIN { set = "localv4" }
		$1 == "--ipv6--" { set = "localv6"; next }
		# The hops of a multipath route follow it.
		$1 != "nexthop" { is_default = ($1 == "default" || $2 == "default") }
		{
			unreachable = ($1 == "unreachable")
			prefix = unreachable ? $2 : $1
			dev = ""
			for (i = 1; i <= NF; i++) {
				if ($i == "via" && !is_default) next
				if ($i == "dev") dev = $(i + 1)
			}
			if (is_default) { if (dev != "") wan[set, dev] = 1; next }
			# IPv4 /16-/32 and IPv6 /32-/128; no length is a host.
			if (set == "localv4") {
				if (prefix !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/(1[6-9]|2[0-9]|3[0-2]))?$/) next
			} else if (prefix !~ /^[0-9a-fA-F]*:[0-9a-fA-F:]*(\/(3[2-9]|[4-9][0-9]|1[01][0-9]|12[0-8]))?$/) next
			found[++n] = set " " prefix
			link[n] = set SUBSEP (unreachable ? "" : dev)
		}
		END { for (i = 1; i <= n; i++) if (!(link[i] in wan)) print found[i] }
	' | sort -u
}

# Disabling IPv6 changes the rendered ruleset even when prefixes stay the same.
nft_net_state() {
	route_ipv6_enabled && printf '%s\n' '--ipv6--'
	nft_connected_prefixes
}

nft_render_base() {
	local iface="" t="$NFT_TABLE_NAME" set="" prefix=""

	nft_line "add table inet $t"
	nft_line "delete table inet $t"
	nft_line "add table inet $t"
	for set in proxy_dst proxy_src direct_dst direct_src localv4; do
		nft_line "add set inet $t $set { type ipv4_addr; flags interval; auto-merge; }"
	done
	for set in proxy_dst6 proxy_src6 direct_dst6 direct_src6 localv6; do
		nft_line "add set inet $t $set { type ipv6_addr; flags interval; auto-merge; }"
	done
	for set in proxy_src_mac direct_src_mac; do
		nft_line "add set inet $t $set { type ether_addr; }"
	done
	nft_line "add set inet $t source_ifaces { type ifname; }"
	nft_line "add element inet $t localv4 { $(echo "$LOCAL_NETS_V4" | sed 's/ /, /g') }"
	nft_line "add element inet $t localv6 { $(echo "$LOCAL_NETS_V6" | sed 's/ /, /g') }"
	# Separate additions let interval auto-merge absorb overlaps with fixed
	# ranges and delegated aggregates. Sort for stable refresh comparisons.
	printf '%s\n' "${NFT_NET_STATE-$(nft_net_state)}" | while read -r set prefix; do
		[ -z "$prefix" ] || nft_line "add element inet $t $set { $prefix }"
	done
	for iface in $SOURCE_INTERFACES; do
		nft_line "add element inet $t source_ifaces { \"$iface\" }"
	done
	nft_line "add chain inet $t dns_hijack { type nat hook prerouting priority dstnat; policy accept; }"
	nft_line "add chain inet $t mangle_prerouting { type filter hook prerouting priority mangle; policy accept; }"
	nft_line "add chain inet $t prerouting_policy"
	nft_line "add chain inet $t mangle_output { type route hook output priority mangle; policy accept; }"
	nft_line "add chain inet $t proxy_redirect { type filter hook prerouting priority dstnat; policy accept; }"
	# Without the local route (lo went down) a marked packet would follow the main table to WAN,
	# and without lo's address so would the router's own DNS queries to dnsmasq.
	nft_line "add chain inet $t postrouting_guard { type filter hook postrouting priority mangle; policy accept; }"
	nft_rule postrouting_guard "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK oifname != \"lo\" counter drop"
	nft_rule postrouting_guard "ip daddr 127.0.0.0/8 oifname != \"lo\" counter drop"
	nft_rule postrouting_guard "ip6 daddr ::1 oifname != \"lo\" counter drop"
}

# Reject only forwarded non-local client IPv6; returns leave fw4 in control.
nft_render_client_ipv6() {
	[ "${BLOCK_CLIENT_IPV6:-0}" = "1" ] && [ "$POLICY_MODE" = "fake-ip" ] || return 0

	nft_line "add chain inet $NFT_TABLE_NAME client_ipv6_egress { type filter hook forward priority -1; policy accept; }"
	nft_rule client_ipv6_egress "ct direction reply ct mark & $NFT_SWAPPED_CT_MARK == 0 return"
	nft_rule client_ipv6_egress "meta nfproto != ipv6 return"
	nft_rule client_ipv6_egress "iifname != @source_ifaces return"
	nft_rule client_ipv6_egress "fib daddr type local return"
	nft_rule client_ipv6_egress "ip6 daddr @localv6 return"
	nft_rule client_ipv6_egress "meta nfproto ipv6 meta l4proto tcp counter reject with tcp reset"
	nft_rule client_ipv6_egress "meta nfproto ipv6 counter reject with icmpv6 type admin-prohibited"
	return 0
}

# DNS redirect and policy return must agree even for private fake pools.
nft_render_local_guards() {
	local chain="$1" exclude4="" exclude6=""

	if [ "$DNS_MODE" = fake-ip ]; then
		[ -z "$FAKEIP_RANGE" ] || exclude4="ip daddr != $FAKEIP_RANGE "
		[ -z "$FAKEIP_RANGE6" ] || exclude6="ip6 daddr != $FAKEIP_RANGE6 "
	fi
	nft_rule "$chain" "${exclude4}ip daddr @localv4 return"
	nft_rule "$chain" "${exclude6}ip6 daddr @localv6 return"
}

nft_render_guards() {
	local chain="$1"

	route_ipv6_enabled || nft_rule "$chain" "meta nfproto ipv6 return"
	nft_rule "$chain" "fib daddr type local return"
	nft_render_local_guards "$chain"
	nft_rule "$chain" "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK return"
	return 0
}

# Adjacent tuples with the same verdict and transport share one bounded rule per family:
# an address of one family cannot match the other, so their order does not matter.
# A direct accept exits this hook; a proxy return resumes the existing device,
# fallback marking, and QUIC handling. In core the device may still bypass.
nft_render_personal_addresses() {
	local file="$1" proxy="return"

	[ -s "$file" ] || return 0
	[ "$POLICY_MODE" != fake-ip ] || proxy="$NFT_MARK_SET return"
	nft_line "add chain inet $NFT_TABLE_NAME personal_addresses"
	awk -F ';' -v rule="add rule inet $NFT_TABLE_NAME personal_addresses " -v proxy="$proxy" '
		function flush() {
			if (list["ip"] != "") print rule "ip daddr { " list["ip"] " } " rest
			if (list["ip6"] != "") print rule "ip6 daddr { " list["ip6"] " } " rest
			count = 0; list["ip"] = list["ip6"] = ""
		}
		/^#/ { next }
		{
			key = $1 ";" $4 ";" $5
			if (key != last || count == 512) flush()
			last = key; count++
			rest = ($1 == "direct" ? "accept" : proxy)
			if ($4 != "") rest = "th dport { " $4 " } " rest
			if ($1 != "direct" || $4 $5 != "") rest = "meta l4proto " ($5 == "" ? "{ tcp, udp }" : $5) " " rest
			list[$2] = list[$2] (list[$2] == "" ? "" : ", ") $3
		}
		END { flush() }
	' "$file"
}

# Goto makes real-IP returns leave the policy instead of resuming proxy capture.
nft_render_direct_devices() {
	local chain="$1" dir="$2" action="goto direct_device_policy" family="" range=""

	nft_line "add chain inet $NFT_TABLE_NAME direct_device_policy"
	for family in ip ip6; do
		range="$FAKEIP_RANGE"
		[ "$family" = ip ] || range="$FAKEIP_RANGE6"
		[ -n "$range" ] || continue
		nft_rule direct_device_policy "$family daddr != $range return"
		[ "$DISABLE_QUIC" = "1" ] && nft_rule direct_device_policy "$family daddr $range udp dport 443 reject"
		if [ "$DNS_MODE" = "fake-ip" ] && [ "${DIRECT_LISTENER:-0}" = "1" ]; then
			nft_rule direct_device_policy "$family daddr $range meta l4proto { tcp, udp } $NFT_MARK_SET | $NFT_DIRECT_MARK accept"
		fi
		nft_rule direct_device_policy "$family daddr $range reject"
	done
	[ ! -s "$dir/direct_src_mac" ] || nft_rule "$chain" "ether saddr @direct_src_mac $action"
	nft_list_rules "$dir/direct_src" "$chain" saddr "$action"
}

nft_render_fakeip() {
	local chain="$1" family="" range=""

	[ "$DNS_MODE" = fake-ip ] || return 0
	for family in ip ip6; do
		range="$FAKEIP_RANGE"
		[ "$family" = ip ] || range="$FAKEIP_RANGE6"
		[ -n "$range" ] || continue
		[ "$DISABLE_QUIC" = 1 ] && nft_rule "$chain" "$family daddr $range udp dport 443 reject"
		nft_rule "$chain" "$family daddr $range meta l4proto { tcp, udp } $NFT_MARK_SET accept"
	done
}

nft_render_tproxy() {
	local mark="$1" port="$2"

	nft_rule proxy_redirect "meta mark & $mark == $mark meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:$port accept"
	! route_ipv6_enabled || nft_rule proxy_redirect "meta mark & $mark == $mark meta nfproto ipv6 meta l4proto { tcp, udp } tproxy ip6 to [::1]:$port accept"
}

# The detector counts packets of a flow, which needs conntrack accounting.
nft_discord_ready() {
	[ "${DISCORD_VOICE:-0}" = 1 ] && [ "$POLICY_MODE" = fake-ip ] &&
		[ "$(cat "${ROUTE_PROC_ROOT:-/proc}/sys/net/netfilter/nf_conntrack_acct" 2>/dev/null)" = 1 ]
}

# Render the full ruleset. Lists are resolved into $2 (a work directory).
nft_render() {
	local file="$1" dir="$2" kind="" set="" lists="" only="" personal="$2/personal-addresses"

	# A provider may use several pools in one family and none in the other.
	if [ "$DNS_MODE" = fake-ip ]; then
		local ranges4 ranges6
		ranges4="$(profile_get fake-ip)"
		ranges6="$(profile_get fake-ip6)"
		if [ -n "$ranges4$ranges6" ]; then
			local FAKEIP_RANGE="$ranges4" FAKEIP_RANGE6="$ranges6"
			case "$ranges4" in *' '*) FAKEIP_RANGE="{ $(echo "$ranges4" | sed 's/ /, /g') }" ;; esac
			case "$ranges6" in *' '*) FAKEIP_RANGE6="{ $(echo "$ranges6" | sed 's/ /, /g') }" ;; esac
		fi
	fi
	lists="direct:direct_dst direct_src:direct_src"
	[ "$POLICY_MODE" = core ] || lists="dst:proxy_dst src:proxy_src $lists"
	if [ -s "$RULES_FILE" ]; then
		lists_rules_remote_json >"$dir/personal-caches.json" || return 1
		lists_rule_targets | lists_rules packet-addresses "$RULES_FILE" "$dir/personal-caches.json" "$RUNTIME_CONFIG" "$(profile_get skip-direct)" "$(profile_entries skip-sites)" >"$personal" || return 1
	else
		: >"$personal" || return 1
	fi
	[ ! -s "$personal" ] || only=provider
	for kind in $lists; do
		set="$dir/${kind#*:}"
		lists_resolve "${kind%:*}" "$set" "${set}6" "${set}_mac" "$only" || return 1
	done
	nft_render_rules "$dir" "$personal" >"$file"
}

nft_render_rules() {
	local dir="$1" personal="$2" NFT_MARK_SET="meta mark set meta mark | $NFT_INTERCEPT_MARK"

	nft_render_base
	nft_render_client_ipv6
	nft_render_personal_addresses "$personal"
	nft_fill_sets "$dir"

	# DNS hijack to dnsmasq (spec 7.1; the core DNS inbound is loopback-only).
	local dns_query="udp dport 53 udp length >= 20 @th,80,7 0 @th,96,16 1 @th,112,32 0 @th,144,16 < 4"
	nft_rule dns_hijack "fib daddr type local return"
	if [ "$DNS_HIJACK" = "1" ]; then
		nft_render_local_guards dns_hijack
		nft_rule dns_hijack "iifname @source_ifaces $dns_query redirect to :53"
	fi

	# Client traffic.
	nft_rule mangle_prerouting "iifname @source_ifaces jump prerouting_policy"
	nft_rule prerouting_policy "ct direction reply ct mark & $NFT_SWAPPED_CT_MARK == 0 return"
	nft_render_guards prerouting_policy
	[ "$DNS_HIJACK" = "1" ] && nft_rule prerouting_policy "$dns_query return"
	nft_render_direct_devices prerouting_policy "$dir"
	# A fake address needs core mapping even inside a direct prefix.
	nft_render_fakeip prerouting_policy
	nft_list_rules "$dir/direct_dst" prerouting_policy daddr return
	[ ! -s "$personal" ] || nft_rule prerouting_policy "jump personal_addresses"
	if [ "$POLICY_MODE" = "core" ]; then
		nft_rule prerouting_policy "meta l4proto { tcp, udp } $NFT_MARK_SET"
	else
		nft_list_rules "$dir/proxy_dst" prerouting_policy daddr "$NFT_MARK_SET" "meta l4proto { tcp, udp } "
		nft_list_rules "$dir/proxy_src" prerouting_policy saddr "$NFT_MARK_SET" "meta l4proto { tcp, udp } "
		# Ethernet source headers are available on received L2 frames here,
		# never on the router-originated output path.
		[ ! -s "$dir/proxy_src_mac" ] || nft_rule prerouting_policy "ether saddr @proxy_src_mac meta l4proto { tcp, udp } $NFT_MARK_SET"
		if nft_discord_ready; then
			# The audited conntrack bit persists while OFF; live marked flows can resume on re-enable.
			local discord_voice_ports='{ 19294-19344, 50000-50099 }'
			nft_rule prerouting_policy "meta nfproto ipv4 meta mark & $NFT_INTERCEPT_MARK == 0 meta l4proto udp udp dport $discord_voice_ports ct direction original ct original packets 1 udp length 82 @th,64,32 0x00010046 @th,128,128 0x0 @th,256,128 0x0 @th,384,128 0x0 @th,512,128 0x0 ct mark set ct mark | $NFT_DISCORD_VOICE_CT_MARK"
			nft_rule prerouting_policy "meta nfproto ipv4 meta mark & $NFT_INTERCEPT_MARK == 0 meta l4proto udp udp dport $discord_voice_ports ct direction original ct mark & $NFT_DISCORD_VOICE_CT_MARK == $NFT_DISCORD_VOICE_CT_MARK $NFT_MARK_SET"
		elif [ "${DISCORD_VOICE:-0}" = 1 ]; then
			warn "Discord Voice inactive: enable conntrack accounting if needed (nf_conntrack_acct=1) and restart XrayWRT."
		fi
	fi

	# Clear the matched bit so ICMP's reverse lookup cannot select our LOCAL route.
	[ "$DISABLE_QUIC" = "1" ] && nft_rule prerouting_policy "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK udp dport 443 meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"

	# TPROXY marked packets (client traffic and rerouted router traffic).
	[ "$DNS_MODE" != fake-ip ] || [ "${DIRECT_LISTENER:-0}" != 1 ] || nft_render_tproxy "$NFT_DIRECT_MARK" "$XRAY_DIRECT_TPROXY_PORT"
	nft_render_tproxy "$NFT_INTERCEPT_MARK" "$XRAY_TPROXY_PORT"
	# No core listener: never deliver to the router's own sockets nor forward.
	# TCP gets a reset: ICMP is only a soft error for an open connection, which then hangs.
	nft_rule proxy_redirect "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK meta l4proto tcp meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject with tcp reset"
	nft_rule proxy_redirect "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"

	# Router-originated traffic. Xray's own sockets carry the routing mark.
	# After a pause the core's packet to a client or (by lo) to a program on the router can open the
	# conntrack entry; their packets then count as replies and must not skip the policy.
	nft_rule mangle_output "oifname @source_ifaces ct direction original meta l4proto { tcp, udp } fib saddr type != local ct mark set ct mark | $NFT_SWAPPED_CT_MARK"
	nft_rule mangle_output "oifname \"lo\" ct direction original meta l4proto { tcp, udp } fib saddr type != local ct mark set ct mark | $NFT_SWAPPED_CT_MARK"
	nft_rule mangle_output "meta mark & $XRAY_ROUTING_MARK == $XRAY_ROUTING_MARK return"
	nft_rule mangle_output "ct direction reply ct mark & $NFT_SWAPPED_CT_MARK == 0 return"
	nft_render_guards mangle_output
	nft_rule mangle_output "meta l4proto { tcp, udp } th dport 53 return"
	nft_rule mangle_output "meta mark & $ZAPRET_DESYNC_MARK == $ZAPRET_DESYNC_MARK return"
	nft_rule mangle_output "meta mark & $ZAPRET_DESYNC_MARK_POSTNAT == $ZAPRET_DESYNC_MARK_POSTNAT return"
	# The router's own DHCP/DHCPv6 client talks to the LAN, never to the proxy.
	[ "$POLICY_MODE" != "core" ] || nft_rule mangle_output "udp dport { 67, 547 } return"
	nft_render_fakeip mangle_output
	# http_fetch's direct fallback; after fake IPs, which only Xray can handle, before any catch-all.
	nft_rule mangle_output "tcp sport $ROUTER_DIRECT_PORTS counter return"
	nft_list_rules "$dir/direct_dst" mangle_output daddr return
	[ ! -s "$personal" ] || nft_rule mangle_output "jump personal_addresses"
	if [ "$POLICY_MODE" = "core" ]; then
		nft_rule mangle_output "meta l4proto { tcp, udp } $NFT_MARK_SET"
	else
		nft_list_rules "$dir/proxy_dst" mangle_output daddr "$NFT_MARK_SET" "meta l4proto { tcp, udp } "
	fi
	[ "$DISABLE_QUIC" = "1" ] && nft_rule mangle_output "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK udp dport 443 meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"
	return 0
}

# Hash of everything the renderer reads: resolving large lists is the expensive part.
nft_input_hash() {
	local file=""

	set --
	for file in "$RUNTIME_CONFIG" "$RULES_FILE" "$SRC_LIST_FILE" \
		"$DIRECT_SRC_LIST_FILE" "$POLICY_CACHE_DIR"/*.txt; do
		[ ! -f "$file" ] || set -- "$@" "$file"
	done
	{
		# The version stands for the rules and constants of the package: an upgrade keeps the live table.
		printf '%s\n' "$PKG_VERSION-$PKG_RELEASE" \
			"${POLICY_MODE:-}" "${DNS_MODE:-}" "${DIRECT_LISTENER:-0}" \
			"${SOURCE_INTERFACES:-}" "${DNS_HIJACK:-}" "${DISABLE_QUIC:-}" \
			"${BLOCK_CLIENT_IPV6:-0}" "${DISCORD_VOICE:-0}"
		nft_discord_ready && echo discord-ready
		printf '%s\n' "${NFT_NET_STATE-$(nft_net_state)}"
		[ $# -eq 0 ] || sha256sum "$@"
		# The profile's source digest tracks freshness, not policy inputs.
		[ ! -f "$PROFILE_FILE" ] || config_profile_content "$PROFILE_FILE"
	} | sha256sum
}

# A stopped firewall is not ours to start: fw4 start picks the include up later.
nft_fw4_input_reload() {
	local error=""

	nft list table inet fw4 6>&- 7>&- 8>&- 9>&- >/dev/null 2>&1 || return 0
	if ! error="$(fw4 reload 6>&- 7>&- 8>&- 9>&- 2>&1 >/dev/null)"; then
		warn "Failed to reload firewall4 input rules: ${error%%'
'*}"
		return 1
	fi
}

# fw4 input REJECT must not discard TPROXY traffic or redirected guest DNS.
nft_fw4_input_apply() {
	local iface="" ifaces="" content=""

	for iface in $SOURCE_INTERFACES; do
		ifaces="$ifaces${ifaces:+, }\"$iface\""
	done
	content="meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK accept"
	[ -z "$ifaces" ] || content="$content
iifname { $ifaces } meta l4proto {tcp,udp} th dport 53 ct status dnat accept"
	[ -f "$FW4_INPUT_INCLUDE" ] && printf '%s\n' "$content" | cmp -s - "$FW4_INPUT_INCLUDE" 2>/dev/null && return 0
	if ! { ensure_dir "${FW4_INPUT_INCLUDE%/*}" && atomic_write "$FW4_INPUT_INCLUDE" "$content"; }; then
		warn "Failed to write firewall4 input rules"
		return 0
	fi
	# A rejected include would make the next boot's `fw4 start` fail as a whole.
	nft_fw4_input_reload || { rm -f "$FW4_INPUT_INCLUDE"; nft_fw4_input_reload; }
	return 0
}

nft_fw4_input_cleanup() {
	[ -e "$FW4_INPUT_INCLUDE" ] || return 0
	# Remove before reload: re-entered cleanup cannot trigger another reload.
	rm -f "$FW4_INPUT_INCLUDE" || return 1
	nft_fw4_input_reload
	return 0
}

# NFT_LOADED=1: this call loaded a new ruleset; read it only after success.
nft_apply() {
	NFT_LOADED=0
	rm -f "$NET_FP_FILE"
	settings_require || return 1

	local dir="$PKG_TMP_DIR/nft" rc=0 inputs="" previous="" ready=0 NFT_NET_STATE=""
	NFT_NET_STATE="$(nft_net_state)"
	inputs="$(nft_input_hash)"
	inputs="${inputs%% *}"
	{ IFS= read -r previous <"$NFT_APPLIED_FILE"; } 2>/dev/null || :
	if [ -n "$inputs" ] && [ "$inputs" = "$previous" ] && nft_active; then
		nft_fw4_input_apply
		return 0
	fi
	# Stale list files of an earlier run must not be loaded.
	rm -rf "$dir"
	ensure_dir "$dir" || return 1
	nft_render "$dir/ruleset.nft" "$dir" || rc=1
	# Stop may have given up on the lock and cleaned up unlocked: a late job
	# must not bring the table back.
	[ "$rc" -ne 0 ] || [ ! -f "$USER_STOP_FILE" ] || { rm -rf "$dir"; return 1; }
	[ "$rc" -eq 0 ] && nft -f "$dir/ruleset.nft" || rc=1
	if [ "$rc" -ne 0 ]; then
		rm -f "$NFT_APPLIED_FILE"
		err_code nft_policy "Failed to apply nftables policy (see %s)" "$dir/ruleset.nft"
		return 1
	fi
	NFT_LOADED=1
	# The status page warns from this file.
	nft_discord_ready && ready=1
	atomic_write "$NFT_APPLIED_FILE.discord_voice" "$ready" || rm -f "$NFT_APPLIED_FILE.discord_voice"
	atomic_write "$NFT_APPLIED_FILE" "$inputs" || rm -f "$NFT_APPLIED_FILE"
	rm -rf "$dir"
	# First: the firewall step below can take seconds, and old flows bypass the new rules until then.
	nft_flows_clear
	nft_fw4_input_apply
}

nft_apply_if_ready() {
	service_ready || return 0
	nft_apply
}

# Keep the harmless fw4 include across stops and watchdog flaps; only uninstall removes it.
nft_cleanup() {
	rm -f "$NET_FP_FILE" "$NFT_APPLIED_FILE"
	if nft delete table inet "$NFT_TABLE_NAME" 2>/dev/null || ! nft_active; then
		rm -f "$NFT_APPLIED_FILE.discord_voice"
	fi
}

# Two kinds of open flows miss new rules until their conntrack entry is gone: DNS (the redirect
# is NAT, decided once per connection) and [OFFLOAD] or [HW_OFFLOAD] (packets skip the rules).
# Writing an address deletes every entry with it, so the router's own (SSH, LuCI) are skipped.
# Only the first dst= and dport= of a line, the direction that opened the flow, count.
nft_flows_clear() {
	local root="${ROUTE_PROC_ROOT:-/proc}" addr=""

	[ -f "$root/net/nf_conntrack" ] || return 0
	{
		{ ip -4 addr show; cat "$root/net/if_inet6" "$root/net/nf_conntrack"; } | awk '
			$1 == "inet" { sub(/\/.*/, "", $2); own[$2] = 1; known = 1; next }
			$1 !~ /^ipv/ { own[$1] = 1; next }
			!/OFFLOAD\]/ && !/ dport=53 / { next }
			{
				dst = port = ""
				for (i = 1; i <= NF && port == ""; i++) {
					if (dst == "" && $i ~ /^dst=/) dst = substr($i, 5)
					else if ($i ~ /^dport=/) port = substr($i, 7)
				}
				# /proc prints IPv6 in full in both files, one of them without colons.
				key = dst
				if ($1 == "ipv6") gsub(/:/, "", key)
				if ((port == "53" || /OFFLOAD\]/) && !(key in own)) found[dst] = 1
			}
			END { if (known) for (dst in found) print dst }
		' | while read -r addr; do
			echo "$addr" >>"$root/net/nf_conntrack" || break
		done
	} 2>/dev/null || :
}

nft_active() {
	nft -t list table inet "$NFT_TABLE_NAME" >/dev/null 2>&1
}
