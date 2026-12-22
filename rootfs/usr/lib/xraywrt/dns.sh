#!/bin/ash

# Point dnsmasq at Xray with a conf-dir file (spec 7.1). Nothing in UCI changes, so
# there is nothing to back up: removing the file (or a reboot, it lives in
# tmpfs) restores the user's DNS setup.

# -X prints real names (cfg01411c) for anonymous sections, as dnsmasq's init
# script uses them for the default confdir.
dns_confdirs() {
	local section="" dir=""

	for section in $(uci -q -X show dhcp 2>/dev/null | sed -n 's/^dhcp\.\([^.=]*\)=dnsmasq$/\1/p'); do
		dir="$(uci -q get "dhcp.$section.confdir" 2>/dev/null)" || dir=""
		[ -n "$dir" ] || dir="/tmp/dnsmasq.$section.d"
		printf '%s\n' "${dir%%,*}"
	done
}

# DNS servers of the WAN interfaces, as learned by netifd (provider or custom).
dns_wan_servers() {
	[ -r "$DNS_AUTO_RESOLVFILE" ] || return 0
	awk '$1 == "nameserver" && $2 !~ /^(127\.|::1$|0\.0\.0\.0$)/ && $2 !~ /%/ { print $2 }' "$DNS_AUTO_RESOLVFILE"
}

# Plain DNS names only: anything else could inject dnsmasq syntax.
dns_host_name() {
	case "$1" in
	'' | *[!A-Za-z0-9.-]* | .* | *..*) return 1 ;;
	esac
	is_ipv4 "$1" && return 1
	printf '%s\n' "$1"
}

# Hosts that must resolve even when Xray is broken or loops (spec 7.1, 7.4):
# core releases, geodata URLs and the proxy servers themselves.
dns_bypass_hosts() {
	local host="" url=""

	# shellcheck disable=SC2086 # a fixed space-separated host list
	printf '%s\n' $CORE_RELEASE_HOSTS
	profile_entries server-host | while IFS= read -r host; do dns_host_name "$host"; done
	profile_entries geodata | while IFS=' ' read -r _ url; do dns_host_name "$(url_host "$url")"; done
}

dns_render() {
	local out="$1" host="" server="" servers=""

	servers="$(dns_wan_servers)"
	{
		printf 'no-resolv\n'
		printf 'server=127.0.0.1#%s\n' "$XRAY_DNS_PORT"
		[ -z "$servers" ] || for host in $(dns_bypass_hosts | sort -u); do
			for server in $servers; do
				printf 'server=/%s/%s\n' "$host" "$server"
			done
		done
	} >"$out"
}

dns_restart_dnsmasq() {
	[ -x /etc/init.d/dnsmasq ] || return 0
	# One retry: the conf file is already new, so a later call would find nothing to restart for.
	/etc/init.d/dnsmasq restart 6>&- 9>&- >/dev/null 2>&1 ||
		/etc/init.d/dnsmasq restart 6>&- 9>&- >/dev/null 2>&1
}

dns_passthrough() {
	grep -qx dns-passthrough "$PROFILE_FILE" 2>/dev/null
}

dns_apply() {
	rm -f "$NET_FP_FILE"
	settings_require || return 1
	if dns_passthrough; then dns_cleanup; return $?; fi

	local dir="" tmp="" changed=0 rc=0

	tmp="$PKG_TMP_DIR/dns.conf.$$"
	ensure_dir "$PKG_TMP_DIR" || return 1
	dns_render "$tmp" || {
		rm -f "$tmp"
		return 1
	}
	for dir in $(dns_confdirs); do
		cmp -s "$tmp" "$dir/$DNS_CONF_NAME" && continue
		# dnsmasq ignores dotfiles if it reloads while the copy is in progress.
		if ! { ensure_dir "$dir" && atomic_copy "$tmp" "$dir/$DNS_CONF_NAME" "$dir/.$DNS_CONF_NAME.new.$$"; }; then
			err "Failed to write $dir/$DNS_CONF_NAME"
			rc=1
			break
		fi
		changed=1
	done
	rm -f "$tmp"
	[ "$changed" -eq 1 ] || return "$rc"
	dns_restart_dnsmasq || {
		err "dnsmasq restart failed"
		return 1
	}
	[ "$rc" -eq 0 ] || return "$rc"
	log "dnsmasq now uses Xray DNS 127.0.0.1#$XRAY_DNS_PORT"
}

dns_cleanup() {
	rm -f "$NET_FP_FILE"
	local file="" removed=0

	for file in $(dns_confdirs | sed "s|\$|/$DNS_CONF_NAME|") /tmp/dnsmasq*.d/"$DNS_CONF_NAME"; do
		[ -e "$file" ] || continue
		rm -f "$file" || return 1
		removed=1
	done
	[ "$removed" -eq 1 ] || return 0
	dns_restart_dnsmasq || {
		err "dnsmasq restart failed"
		return 1
	}
	log "dnsmasq DNS restored"
}

# Interface updates change both DNS servers and connected/delegated routes.
net_refresh() {
	service_live || return 0
	[ ! -f "$USER_STOP_FILE" ] || return 0
	local rc=0 fingerprint="" previous="" new_dns="" old_dns="" new_v6=0 old_v6=0 retry=0
	fingerprint="$(
		nft_net_state
		printf '%s\n' '--dns--'
		dns_wan_servers
	)"
	previous="$(cat "$NET_FP_FILE" 2>/dev/null)" || :
	new_dns="${fingerprint#*--dns--}"
	# No event reports a lost WAN: settings refused meanwhile for lack of its DNS server can meet the old fingerprint.
	if [ -n "$new_dns" ] && settings_refused && grep -qF 'config: no WAN DNS server ' "$APPLY_WARNING_FILE"; then retry=1; fi
	# A flushed policy table or a lost local route must still be restored by the next interface event.
	[ "$retry" = 1 ] || [ "$fingerprint" != "$previous" ] || ! nft_active || ! route_active || return 0
	settings_load || return 1
	# Only loopback replacements embed WAN resolvers in the runtime config.
	case "$previous" in *--dns--*) old_dns="${previous#*--dns--}" ;; esac
	# The generator emits the ::1 tproxy inbound only while IPv6 routing is on.
	case "$fingerprint" in "--ipv6--"*) new_v6=1 ;; esac
	case "$previous" in "--ipv6--"*) old_v6=1 ;; esac
	if [ "$retry" = 1 ]; then
		# Stores the new reason of a failure, which is not retried: a core that does not start would restart at every event.
		service_reload || :
		settings_load || return 1
	elif [ "$new_v6" != "$old_v6" ] ||
		{ [ "$new_dns" != "$old_dns" ] && grep -qx uses-wan-dns "$PROFILE_FILE" 2>/dev/null; }; then
		if ! runtime_refresh; then rc=1
		# The saved settings are in use now.
		elif settings_refused; then apply_warning_lists -E; fi
		settings_load || return 1
	fi
	# Degraded keeps the policy: bypass DNS, prefixes and rules follow the network too.
	[ ! -f "$USER_STOP_FILE" ] || return "$rc"
	dns_apply || rc=1
	route_setup || rc=1
	# New prefixes must reach nft even when dnsmasq could not be updated.
	nft_apply || rc=1
	[ "$rc" -ne 0 ] || printf '%s' "$fingerprint" >"$NET_FP_FILE"
	return "$rc"
}

# fd 6 coalesces interface bursts without holding the runtime lock while idle.
net_refresh_coalesced() {
	local pending="$PKG_STATE_DIR/net-refresh.pending" rc=0

	NET_REFRESH_DELAY="${NET_REFRESH_DELAY:-2}"
	ensure_dir "$PKG_STATE_DIR" || return 1
	while :; do
		exec 6>>"$PKG_STATE_DIR/net-refresh.flock"
		: >"$pending" || { exec 6>&-; return 1; }
		if ! flock -n 6; then
			exec 6>&-
			return "$rc"
		fi
		sleep "$NET_REFRESH_DELAY"
		rm -f "$pending"
		rc=0
		with_lock net_refresh || rc=$?
		flock -u 6
		exec 6>&-
		# An event that arrived meanwhile found the lock taken and left: serve it here.
		[ -f "$pending" ] || return "$rc"
	done
}

# Plain upstream servers in dnsmasq bypass Xray; domain-scoped ones are fine.
dns_global_custom_servers() {
	uci -q show dhcp 2>/dev/null | sed -n "s/^dhcp\.[^.]*\.server='\(.*\)'$/\1/p" | tr "' " '\n' | sed -n '/^[^/]/p'
}

# BusyBox UDP has no State column: the owner is always the last field.
dns_guard_port() {
	local owners="" owner="" unresolved=0

	owners="$(netstat -lnp 2>/dev/null | awk '
		$1 ~ /^(tcp|udp)/ && $4 ~ /:53$/ { owner = $NF; sub(/^[0-9]+\//, "", owner); print owner }
	' | sort -u)"
	while IFS= read -r owner; do
		[ -n "$owner" ] || continue
		[ "$owner" != dnsmasq ] || continue
		# ifup can add dnsmasq sockets after netstat has scanned /proc/*/fd.
		if [ "$owner" = - ]; then
			if [ "${1:-}" != retry ]; then
				unresolved=1
				continue
			fi
			owner="unknown program"
		fi
		err_code dns_port_busy "port 53 is used by %s; disable it, XrayWRT routes the router DNS itself" "$owner"
		return 1
	done <<EOF
$owners
EOF
	[ "$unresolved" = 1 ] || return 0
	sleep 1
	dns_guard_port retry
}

dns_guard() {
	local servers=""

	# A running Xray may already own port 53.
	[ "${1:-}" = live ] || dns_guard_port || return 1
	dns_passthrough && return 0
	servers="$(dns_global_custom_servers | tr '\n' ' ' | sed 's/ $//')"
	[ -z "$servers" ] || {
		err_code dns_forwarders "dnsmasq forwards DNS to %s; part of the queries would bypass the VPN. Remove them: Network → DHCP and DNS → Forwards" "$servers"
		return 1
	}
	return 0
}
