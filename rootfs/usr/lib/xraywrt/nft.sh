#!/bin/ash

# nftables policy for IPv4 and IPv6. The whole table is rendered into one file
# and replaced atomically with a single `nft -f` (one kernel transaction:
# packets see the old or the new ruleset, never none). An identical ruleset
# is not applied again.

NFT_FILE=""

nft_line() {
	printf '%s\n' "$*" >>"$NFT_FILE"
}

nft_rule() {
	local chain="$1"
	shift
	nft_line "add rule inet $NFT_TABLE_NAME $chain $*"
}

# Load plain addresses of one resolved list file into a set (512 per line).
nft_fill_set() {
	local set="$1" file="$2"

	[ -s "$file" ] || return 0
	# Written piece by piece: joining a chunk into one string is quadratic in BusyBox awk.
	awk -v t="$NFT_TABLE_NAME" -v s="$set" '
		index($0, ";") { next }
		{ printf "%s%s", (n++ ? "," : "add element inet " t " " s " { "), $0 }
		n == 512 { print " }"; n = 0 }
		END { if (n) print " }" }
	' "$file" >>"$NFT_FILE"
}

nft_has_plain_entries() {
	[ -s "$1" ] && grep -qv ';' "$1"
}

# Group exact port specs in first-appearance order, at most 512 addresses per
# rule. Port-only entries emit one family-wide rule per spec.
# $1 chain, $2 file, $3 family keyword (ip|ip6), $4 field (daddr|saddr),
# $5 action.
nft_port_rules() {
	local chain="$1" file="$2" fam="$3" field="$4" action="$5"
	local ports="" proto="" match="" transport="" port_match=""

	[ -s "$file" ] || return 0
	{ grep ';' "$file" || true; } | awk -F ';' -v fam="$fam" -v field="$field" '
		{
			spec = $2 ";" $3
			if (!(spec in seen)) { seen[spec] = 1; order[++specs] = spec }
			if ($1 == "") { wildcard[spec] = 1; next }
			chunk = int(count[spec]++ / 512) + 1
			key = spec SUBSEP chunk
			addresses[key] = addresses[key] (addresses[key] == "" ? "" : ", ") $1
		}
		END {
			for (i = 1; i <= specs; i++) {
				spec = order[i]
				for (chunk = 1; chunk <= int((count[spec] + 511) / 512); chunk++)
					print spec ";" fam " " field " { " addresses[spec SUBSEP chunk] " }"
				if (wildcard[spec])
					print spec ";meta nfproto " (fam == "ip" ? "ipv4" : "ipv6")
			}
		}
	' | while IFS=';' read -r ports proto match; do
		transport="$proto"
		[ -n "$transport" ] || transport='{ tcp, udp }'
		port_match=""
		[ -z "$ports" ] || port_match=" th dport { $ports }"
		nft_rule "$chain" "$match meta l4proto $transport$port_match $action"
	done
}


# Main-table connected routes only; default-route devices are WAN links.
nft_connected_prefixes() {
	local fam="$1"

	{
		ip -"$fam" route show default
		printf '%s\n' '--main--'
		ip -"$fam" route show table main
	} | awk -v fam="$fam" '
		$0 == "--main--" { main = 1; next }
		!main {
			for (i = 1; i < NF; i++) if ($i == "dev") wan[$(i + 1)] = 1
			next
		}
		$1 == "default" { next }
		{
			unreachable = ($1 == "unreachable")
			prefix = unreachable ? $2 : $1
			dev = ""
			for (i = 1; i <= NF; i++) {
				if ($i == "via") next
				if ($i == "dev") dev = $(i + 1)
			}
			if (!unreachable && (dev in wan)) next
			n = split(prefix, parts, "/")
			if (n > 2 || (n == 2 && parts[2] !~ /^[0-9]+$/)) next
			if (fam == 4) {
				if (parts[1] !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
				bits = n == 2 ? parts[2] + 0 : 32
				if (bits < 16 || bits > 32) next
			} else {
				if (parts[1] !~ /:/ || parts[1] !~ /^[0-9a-fA-F:]+$/) next
				bits = n == 2 ? parts[2] + 0 : 128
				if (bits < 32 || bits > 128) next
			}
			print prefix
		}
	'
}

# Connected prefixes of family $1: the snapshot nft_apply captured, else live.
nft_prefixes() {
	if [ "${NFT_PREFIXES_CAPTURED:-0}" != 1 ]; then nft_connected_prefixes "$1"
	elif [ "$1" = 4 ]; then [ -z "$NFT_PREFIXES_4" ] || printf '%s\n' "$NFT_PREFIXES_4"
	else [ -z "$NFT_PREFIXES_6" ] || printf '%s\n' "$NFT_PREFIXES_6"; fi
}

# Disabling IPv6 changes the rendered ruleset even when prefixes stay the same.
nft_net_state() {
	route_ipv6_enabled && printf '%s\n' '--ipv6--'
	{ nft_prefixes 4; nft_prefixes 6; } | sort -u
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
	for set in 4 6; do
		nft_prefixes "$set" | sort -u | while IFS= read -r prefix; do
			[ -n "$prefix" ] || continue
			nft_line "add element inet $t localv$set { $prefix }"
		done
	done
	for iface in $SOURCE_INTERFACES; do
		nft_line "add element inet $t source_ifaces { \"$iface\" }"
	done
	nft_line "add chain inet $t dns_hijack { type nat hook prerouting priority dstnat; policy accept; }"
	nft_line "add chain inet $t mangle_prerouting { type filter hook prerouting priority mangle; policy accept; }"
	nft_line "add chain inet $t prerouting_policy"
	nft_line "add chain inet $t mangle_output { type route hook output priority mangle; policy accept; }"
	nft_line "add chain inet $t proxy_redirect { type filter hook prerouting priority dstnat; policy accept; }"
}

# Reject only forwarded non-local client IPv6; returns leave fw4 in control.
nft_render_client_ipv6() {
	[ "${BLOCK_CLIENT_IPV6:-0}" = "1" ] && [ "$POLICY_MODE" = "fake-ip" ] || return 0

	nft_line "add chain inet $NFT_TABLE_NAME client_ipv6_egress { type filter hook forward priority -1; policy accept; }"
	nft_rule client_ipv6_egress "ct direction reply return"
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

# Mark traffic selected by one list kind in one chain.
# $1 chain, $2 v4 file, $3 v6 file, $4 field, $5 set base name.
nft_render_list_marks() {
	local chain="$1" f4="$2" f6="$3" field="$4" set="$5"

	nft_has_plain_entries "$f4" && nft_rule "$chain" "ip $field @$set meta l4proto { tcp, udp } $NFT_MARK_SET"
	nft_has_plain_entries "$f6" && nft_rule "$chain" "ip6 $field @${set}6 meta l4proto { tcp, udp } $NFT_MARK_SET"
	nft_port_rules "$chain" "$f4" ip "$field" "$NFT_MARK_SET"
	nft_port_rules "$chain" "$f6" ip6 "$field" "$NFT_MARK_SET"
}

nft_render_direct_returns() {
	local chain="$1" f4="$2" f6="$3"

	nft_has_plain_entries "$f4" && nft_rule "$chain" "ip daddr @direct_dst return"
	nft_has_plain_entries "$f6" && nft_rule "$chain" "ip6 daddr @direct_dst6 return"
	nft_port_rules "$chain" "$f4" ip daddr return
	nft_port_rules "$chain" "$f6" ip6 daddr return
}

# Adjacent tuples with the same verdict and transport share one bounded rule.
# A direct accept exits this hook; a proxy return resumes the existing device,
# fallback marking, and QUIC handling. In core the device may still bypass.
nft_render_personal_addresses() {
	local file="$1" proxy="return" action="" fam="" field="" ports="" proto=""

	[ -s "$file" ] || return 0
	[ "$POLICY_MODE" != fake-ip ] || proxy="$NFT_MARK_SET return"
	nft_line "add chain inet $NFT_TABLE_NAME personal_addresses"
	awk -F ';' '
		function flush() {
			if (count) print last ";" (addresses == "" ? "" : "{ " addresses " }")
			count = 0; addresses = ""
		}
		/^#/ { next }
		{
			key = $1 ";" $2 ";" $4 ";" $5 ";" ($3 == "")
			if (key != last || count == 512) flush()
			last = key; count++
			if ($3 != "") addresses = addresses (addresses == "" ? "" : ", ") $3
		}
		END { flush() }
	' "$file" | while IFS=';' read -r action fam ports proto _ field; do
		if [ "$action" = direct ]; then
			action=accept
		else
			action="$proxy"
		fi
		[ -z "$field" ] || field="$fam daddr $field "
		if [ "$action" != accept ] || [ -n "$ports$proto" ]; then
			[ -n "$proto" ] || proto='{ tcp, udp }'
			field="${field}meta l4proto $proto "
		fi
		[ -z "$ports" ] || field="${field}th dport { $ports } "
		nft_rule personal_addresses "$field$action"
	done
}

# Goto makes real-IP returns leave the policy instead of resuming proxy capture.
nft_render_direct_devices() {
	local chain="$1" f4="$2" f6="$3" fmac="$4" action="goto direct_device_policy"

	nft_line "add chain inet $NFT_TABLE_NAME direct_device_policy"
	local family="" range=""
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
	nft_has_plain_entries "$fmac" && nft_rule "$chain" "ether saddr @direct_src_mac $action"
	nft_has_plain_entries "$f4" && nft_rule "$chain" "ip saddr @direct_src $action"
	nft_has_plain_entries "$f6" && nft_rule "$chain" "ip6 saddr @direct_src6 $action"
	nft_port_rules "$chain" "$f4" ip saddr "$action"
	nft_port_rules "$chain" "$f6" ip6 saddr "$action"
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

nft_render_catch_all() {
	local chain="$1"

	nft_rule "$chain" "meta l4proto { tcp, udp } $NFT_MARK_SET"
}

# Render the full ruleset. Lists are resolved into $2 (a work directory).
nft_render() {
	local file="$1" dir="$2" kind="" kinds="" only="" personal="$2/personal-addresses"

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
	local discord_voice_ready=0
	if [ "${DISCORD_VOICE:-0}" = 1 ] && [ "$POLICY_MODE" = fake-ip ]; then
		if [ "${DISCORD_ACCOUNTING-$(cat "${ROUTE_PROC_ROOT:-/proc}/sys/net/netfilter/nf_conntrack_acct" 2>/dev/null)}" = 1 ]; then
			discord_voice_ready=1
		else
			warn "Discord Voice inactive: enable conntrack accounting if needed (nf_conntrack_acct=1) and restart XrayWRT."
		fi
	fi
	NFT_FILE="$file"
	NFT_MARK_SET="meta mark set meta mark | $NFT_INTERCEPT_MARK"
	: >"$NFT_FILE" || return 1
	if [ "$POLICY_MODE" = "core" ]; then
		kinds="direct direct_src"
	else
		kinds="dst src direct direct_src"
	fi
	if [ -s "$RULES_FILE" ]; then
		lists_rules_remote_json >"$dir/personal-caches.json" || return 1
		lists_rule_targets | lists_rules packet-addresses "$RULES_FILE" "$dir/personal-caches.json" "$RUNTIME_CONFIG" "$(profile_get skip-direct)" "$(profile_entries skip-sites)" >"$personal" || return 1
	else
		: >"$personal" || return 1
	fi
	[ ! -s "$personal" ] || only=provider
	for kind in $kinds; do
		lists_resolve "$kind" "$dir/$kind.4" "$dir/$kind.6" "$dir/$kind.mac" "$only" || return 1
	done

	nft_render_base
	nft_render_client_ipv6
	nft_render_personal_addresses "$personal"
	nft_fill_set proxy_dst "$dir/dst.4"
	nft_fill_set proxy_dst6 "$dir/dst.6"
	nft_fill_set proxy_src "$dir/src.4"
	nft_fill_set proxy_src6 "$dir/src.6"
	nft_fill_set proxy_src_mac "$dir/src.mac"
	nft_fill_set direct_dst "$dir/direct.4"
	nft_fill_set direct_dst6 "$dir/direct.6"
	nft_fill_set direct_src "$dir/direct_src.4"
	nft_fill_set direct_src6 "$dir/direct_src.6"
	nft_fill_set direct_src_mac "$dir/direct_src.mac"

	# DNS hijack to dnsmasq (spec 7.1; the core DNS inbound is loopback-only).
	local dns_query="udp dport 53 udp length >= 20 @th,80,7 0 @th,96,16 1 @th,112,32 0 @th,144,16 < 4"
	nft_rule dns_hijack "fib daddr type local return"
	if [ "$DNS_HIJACK" = "1" ]; then
		nft_render_local_guards dns_hijack
		nft_rule dns_hijack "iifname @source_ifaces $dns_query redirect to :53"
	fi

	# Client traffic.
	nft_rule mangle_prerouting "iifname @source_ifaces jump prerouting_policy"
	nft_rule prerouting_policy "ct direction reply return"
	nft_render_guards prerouting_policy
	[ "$DNS_HIJACK" = "1" ] && nft_rule prerouting_policy "$dns_query return"
	nft_render_direct_devices prerouting_policy "$dir/direct_src.4" "$dir/direct_src.6" "$dir/direct_src.mac"
	# A fake address needs core mapping even inside a direct prefix.
	nft_render_fakeip prerouting_policy
	nft_render_direct_returns prerouting_policy "$dir/direct.4" "$dir/direct.6"
	[ ! -s "$personal" ] || nft_rule prerouting_policy "jump personal_addresses"
	if [ "$POLICY_MODE" = "core" ]; then
		nft_render_catch_all prerouting_policy
	else
		nft_render_list_marks prerouting_policy "$dir/dst.4" "$dir/dst.6" daddr proxy_dst
		nft_render_list_marks prerouting_policy "$dir/src.4" "$dir/src.6" saddr proxy_src
		# Ethernet source headers are available on received L2 frames here,
		# never on the router-originated output path.
		if [ -s "$dir/src.mac" ]; then
			nft_rule prerouting_policy "ether saddr @proxy_src_mac meta l4proto { tcp, udp } $NFT_MARK_SET"
		fi
		if [ "$discord_voice_ready" = 1 ]; then
			# The audited conntrack bit persists while OFF; live marked flows can resume on re-enable.
			local discord_voice_ports='{ 19294-19344, 50000-50099 }'
			nft_rule prerouting_policy "meta nfproto ipv4 meta mark & $NFT_INTERCEPT_MARK == 0 meta l4proto udp udp dport $discord_voice_ports ct direction original ct original packets 1 udp length 82 @th,64,32 0x00010046 @th,128,128 0x0 @th,256,128 0x0 @th,384,128 0x0 @th,512,128 0x0 ct mark set ct mark | $NFT_DISCORD_VOICE_CT_MARK"
			nft_rule prerouting_policy "meta nfproto ipv4 meta mark & $NFT_INTERCEPT_MARK == 0 meta l4proto udp udp dport $discord_voice_ports ct direction original ct mark & $NFT_DISCORD_VOICE_CT_MARK == $NFT_DISCORD_VOICE_CT_MARK $NFT_MARK_SET"
		fi
	fi

	# Clear the matched bit so ICMP's reverse lookup cannot select our LOCAL route.
	[ "$DISABLE_QUIC" = "1" ] && nft_rule prerouting_policy "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK udp dport 443 meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"

	# TPROXY marked packets (client traffic and rerouted router traffic).
	if [ "$DNS_MODE" = "fake-ip" ] && [ "${DIRECT_LISTENER:-0}" = "1" ]; then
		nft_rule proxy_redirect "meta mark & $NFT_DIRECT_MARK == $NFT_DIRECT_MARK meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:$XRAY_DIRECT_TPROXY_PORT accept"
		route_ipv6_enabled && nft_rule proxy_redirect "meta mark & $NFT_DIRECT_MARK == $NFT_DIRECT_MARK meta nfproto ipv6 meta l4proto { tcp, udp } tproxy ip6 to [::1]:$XRAY_DIRECT_TPROXY_PORT accept"
	fi
	nft_rule proxy_redirect "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:$XRAY_TPROXY_PORT accept"
	route_ipv6_enabled && nft_rule proxy_redirect "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK meta nfproto ipv6 meta l4proto { tcp, udp } tproxy ip6 to [::1]:$XRAY_TPROXY_PORT accept"
	# No core listener: never deliver to the router's own sockets nor forward.
	# TCP gets a reset: ICMP is only a soft error for an open connection, which then hangs.
	nft_rule proxy_redirect "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK meta l4proto tcp meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject with tcp reset"
	nft_rule proxy_redirect "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"

	# Router-originated traffic. Xray's own sockets carry the routing mark.
	nft_rule mangle_output "meta mark & $XRAY_ROUTING_MARK == $XRAY_ROUTING_MARK return"
	nft_rule mangle_output "ct direction reply return"
	nft_rule mangle_output "meta l4proto { tcp, udp } th dport $XRAY_TPROXY_PORT return"
	nft_render_guards mangle_output
	nft_rule mangle_output "meta l4proto { tcp, udp } th dport 53 return"
	nft_rule mangle_output "meta mark & $ZAPRET_DESYNC_MARK == $ZAPRET_DESYNC_MARK return"
	nft_rule mangle_output "meta mark & $ZAPRET_DESYNC_MARK_POSTNAT == $ZAPRET_DESYNC_MARK_POSTNAT return"
	# The router's own DHCP/DHCPv6 client talks to the LAN, never to the proxy.
	[ "$POLICY_MODE" != "core" ] || nft_rule mangle_output "udp dport { 67, 547 } return"
	nft_render_fakeip mangle_output
	# http_fetch's direct fallback; after fake IPs, which only Xray can handle, before any catch-all.
	nft_rule mangle_output "tcp sport $ROUTER_DIRECT_PORTS counter return"
	nft_render_direct_returns mangle_output "$dir/direct.4" "$dir/direct.6"
	[ ! -s "$personal" ] || nft_rule mangle_output "jump personal_addresses"
	if [ "$POLICY_MODE" = "core" ]; then
		nft_render_catch_all mangle_output
	else
		nft_render_list_marks mangle_output "$dir/dst.4" "$dir/dst.6" daddr proxy_dst
	fi
	[ "$DISABLE_QUIC" = "1" ] && nft_rule mangle_output "meta mark & $NFT_INTERCEPT_MARK == $NFT_INTERCEPT_MARK udp dport 443 meta mark set meta mark ^ $NFT_INTERCEPT_MARK reject"
	return 0
}

# Hash renderer inputs before resolving lists. The rendered hash alone only
# avoids the kernel transaction, not the expensive Save & Apply second pass.
nft_input_hash() {
	local file="" files=""

	set --
	for file in "$RUNTIME_CONFIG" "$RULES_FILE" "$SRC_LIST_FILE" \
		"$DIRECT_SRC_LIST_FILE" "$POLICY_CACHE_DIR"/*.txt; do
		[ ! -f "$file" ] || set -- "$@" "$file"
	done
	[ $# -eq 0 ] || files="$(sha256sum "$@")" || return 1
	# The profile's source digest tracks freshness, not policy inputs.
	[ ! -f "$PROFILE_FILE" ] || files="$files
$(config_profile_content "$PROFILE_FILE" | sha256sum)" || return 1
	{
		printf '%s\n' "$files" \
			"${POLICY_MODE:-}" "${DNS_MODE:-}" "${DIRECT_LISTENER:-0}" \
			"${SOURCE_INTERFACES:-}" "${DNS_HIJACK:-}" "${DISABLE_QUIC:-}" \
			"${BLOCK_CLIENT_IPV6:-0}" "${DISCORD_VOICE:-0}" \
			"${DISCORD_ACCOUNTING-$(cat "${ROUTE_PROC_ROOT:-/proc}/sys/net/netfilter/nf_conntrack_acct" 2>/dev/null)}" \
			"$NFT_TABLE_NAME" "$NFT_INTERCEPT_MARK" "$NFT_DIRECT_MARK" "$NFT_DISCORD_VOICE_CT_MARK" \
			"$ROUTER_DIRECT_PORTS" \
			"$XRAY_ROUTING_MARK" "$XRAY_DNS_PORT" "$XRAY_TPROXY_PORT" \
			"$XRAY_DIRECT_TPROXY_PORT" "$FAKEIP_RANGE" "$FAKEIP_RANGE6" \
			"$ZAPRET_DESYNC_MARK" "$ZAPRET_DESYNC_MARK_POSTNAT" \
			"$LOCAL_NETS_V4" "$LOCAL_NETS_V6"
		nft_net_state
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
		case "$ifaces" in
		*"\"$iface\""*) ;;
		*) ifaces="$ifaces${ifaces:+, }\"$iface\"" ;;
		esac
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

nft_discord_readiness_save() {
	local ready=0
	[ "${DISCORD_VOICE:-0}" != 1 ] || [ "$POLICY_MODE" != fake-ip ] || [ "$DISCORD_ACCOUNTING" != 1 ] || ready=1
	atomic_write "$NFT_APPLIED_FILE.discord_voice" "$ready" || rm -f "$NFT_APPLIED_FILE.discord_voice"
}

# NFT_LOADED=1: this call loaded a new ruleset; read it only after success.
nft_apply() {
	NFT_LOADED=0
	rm -f "$NET_FP_FILE"
	settings_require || return 1

	local dir="$PKG_TMP_DIR/nft" rc=0 hash="" previous="" inputs="" previous_inputs=""
	local DISCORD_ACCOUNTING NFT_PREFIXES_CAPTURED=1 NFT_PREFIXES_4 NFT_PREFIXES_6
	NFT_PREFIXES_4="$(nft_connected_prefixes 4)"
	NFT_PREFIXES_6="$(nft_connected_prefixes 6)"
	DISCORD_ACCOUNTING="$(cat "${ROUTE_PROC_ROOT:-/proc}/sys/net/netfilter/nf_conntrack_acct" 2>/dev/null)" || DISCORD_ACCOUNTING=""

	inputs="$(nft_input_hash)" || inputs=""
	inputs="${inputs%% *}"
	{ IFS= read -r previous <"$NFT_APPLIED_FILE"; } 2>/dev/null || :
	{ IFS= read -r previous_inputs <"$NFT_APPLIED_FILE.inputs"; } 2>/dev/null || :
	if [ -n "$inputs" ] && [ -n "$previous" ] &&
		[ "$inputs $previous" = "$previous_inputs" ] && nft_active; then
		[ -f "$NFT_APPLIED_FILE.discord_voice" ] || nft_discord_readiness_save
		nft_fw4_input_apply
		return $?
	fi
	# Stale list files of an earlier run must not be loaded.
	rm -rf "$dir"
	ensure_dir "$dir" || return 1
	nft_render "$dir/ruleset.nft" "$dir" || rc=1
	if [ "$rc" -eq 0 ]; then
		hash="$(sha256sum "$dir/ruleset.nft")" || rc=1
		hash="${hash%% *}"
	fi
	if [ "$rc" -eq 0 ] && [ "$hash" = "$previous" ] && nft_active; then
		nft_discord_readiness_save
		[ -z "$inputs" ] || atomic_write "$NFT_APPLIED_FILE.inputs" "$inputs $hash" || rm -f "$NFT_APPLIED_FILE.inputs"
		rm -rf "$dir"
		nft_fw4_input_apply
		return $?
	fi
	# Stop may have given up on the lock and cleaned up unlocked: a late job
	# must not bring the table back.
	[ "$rc" -ne 0 ] || [ ! -f "$USER_STOP_FILE" ] || { rm -rf "$dir"; return 1; }
	[ "$rc" -eq 0 ] && nft -f "$dir/ruleset.nft" || rc=1
	if [ "$rc" -ne 0 ]; then
		rm -f "$NFT_APPLIED_FILE" "$NFT_APPLIED_FILE.inputs"
		err_code nft_policy "Failed to apply nftables policy (see %s)" "$dir/ruleset.nft"
		return 1
	fi
	NFT_LOADED=1
	nft_discord_readiness_save
	atomic_write "$NFT_APPLIED_FILE" "$hash" || rm -f "$NFT_APPLIED_FILE"
	[ -z "$inputs" ] || atomic_write "$NFT_APPLIED_FILE.inputs" "$inputs $hash" || rm -f "$NFT_APPLIED_FILE.inputs"
	rm -rf "$dir"
	nft_fw4_input_apply
}

nft_apply_if_ready() {
	service_ready || return 0
	nft_apply
}

# Keep the harmless fw4 include across stops and watchdog flaps; only uninstall removes it.
nft_cleanup() {
	rm -f "$NET_FP_FILE" "$NFT_APPLIED_FILE" "$NFT_APPLIED_FILE.inputs"
	if nft delete table inet "$NFT_TABLE_NAME" 2>/dev/null || ! nft_active; then
		rm -f "$NFT_APPLIED_FILE.discord_voice"
	fi
}

nft_active() {
	nft -t list table inet "$NFT_TABLE_NAME" >/dev/null 2>&1
}
