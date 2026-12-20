# Use the FakeDNS golden for shared service objects, not provider policy.
$src[0] as $p | $fake[0] as $s |
([$p.outbounds[] | select(.protocol == "dns")][0].tag) as $dns |
{ip:["203.0.113.100"], outboundTag:$p.outbounds[-1].tag, ruleTag:"xraywrt-rule-1"} as $mine |
($p | del(.xraywrt) |
 .api = $s.api |
 .outbounds[].streamSettings.sockopt.mark = 268435456 |
 if $dns then
   ([.dns.servers[] | select(.address == "localhost") | .tag // "xraywrt-dns-internal"] | unique) as $tags |
   (if $tags | index("xraywrt-dns-internal") then .dns.tag = "xraywrt-dns-internal" else . end) |
   (.dns.servers[] | select(.address == "localhost")) += {address:"192.0.2.53",port:53} |
   .outbounds += [($s.outbounds[-2] | .settings.firewall |= [{action:"allow",network:"tcp,udp",ip:["192.0.2.53"],port:"53"}] + .)] |
   .inbounds += (($s.inbounds[:2] | map(.sniffing = $p.inbounds[0].sniffing)) + [$s.inbounds[-1]]) |
   .routing.rules = [{inboundTag:["xraywrt-dns-in"],outboundTag:$dns},
     {inboundTag:($tags|reverse),ip:["192.0.2.53"],port:53,outboundTag:"xraywrt-direct"}, $mine] + .routing.rules
 else
   .outbounds += $s.outbounds[-2:] |
   .inbounds = $s.inbounds |
   .routing.rules = $s.routing.rules[:3] + [$mine] + .routing.rules
 end |
 # With a loopback outbound My rules name their sources: tagged inbounds and DNS tags.
 if any($p.outbounds[]; .protocol == "loopback") then
   ([.dns.tag, .inbounds[].tag, (.dns.servers[] | objects | .tag)] | map(select(. != null))
    | reduce .[] as $t ([]; if any(.[]; . == $t) then . else . + [$t] end)) as $sources |
   (.routing.rules[] | select(.ruleTag == "xraywrt-rule-1")) |= {inboundTag: $sources} + .
 else . end) as $expected |
if . != $expected then error("unexpected runtime sections: \([keys[] as $k | select(.[$k] != $expected[$k]) | $k])") else . end |

# Profile records in wire order; derive the long tag lists from the source.
$p | [
  "profile-schema 1",
  (if .xraywrt then
    "set mode fake-ip", "has proxy-ips", "proxy-ip \(.xraywrt["proxy-ips"][0])",
    "has direct-ips", "set dns_hijack 1", "set disable_quic 1",
    "set discord_voice 1", "set lists_interval 24",
    "set block_client_ipv6 1"
  else empty end),
  "mode \($mode)", "mode-source user",
  "sniff \(if .inbounds then .inbounds[0].sniffing.destOverride | join(",") else 0 end)",
  (.routing.balancers[]? | "observe-balancer \(.tag)"),
  (if .log then "set core_log_level \(.log.loglevel)" else empty end),
  ((.outbounds[] | select(.protocol == "loopback" or .protocol == "socks")), .routing.balancers[]? | "rules-target \(.tag)"),
  (if $dns then "warn localhost DNS replaced with 192.0.2.53 [E:dns_localhost|192.0.2.53]", "uses-wan-dns" else empty end),
  "direct-domains 0",
  (if $dns then
    "provider-fake-domains 0", "fake-domains 0", "fake-enabled 0",
    (if .routing.balancers then "geodata-ref geoip.dat", "geodata-ref geosite.dat" else empty end)
  else
    "provider-fake-domains 5", "fake-domains 5", "fake-enabled 1", "fake-ip 198.18.0.0/15", "fake-ip6 2001:2::/48",
    "geodata-cron \(.geodata.cron)", "geodata geosite.dat \(.geodata.assets[0].url)", "geodata-ref geosite.dat"
  end),
  # A settable balancer whose selector picks more than one outbound.
  ([.outbounds[].tag] as $tags | [.routing.balancers[]? | select(.tag | contains("=") | not) |
    .selector as $sel | [$tags[] | select(. as $t | any($sel[]; . as $p | $t | startswith($p)))] | length > 1] |
    "balancer-choice \(if any then 1 else 0 end)")
] | join("\n")
