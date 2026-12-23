# XrayWRT user guide

[English README](../README.md) · [Русский](../README.ru.md)

## Configuration and subscriptions

XrayWRT needs native Xray JSON with outbounds. YAML and share links are not
supported. On **Subscriptions**, enter a JSON subscription URL and press
**Connect**. You can save several subscriptions and select **Use** to switch;
only one is active and configurations are not merged. Each subscription keeps
its own rules and server choice. Automatic updates cover the active subscription.
After a successful update, XrayWRT saves the last link in the initial sequence
of permanent redirects (301 or 308). Temporary redirects do not change the link.

Alternatively, enter your own JSON under **Advanced → Xray configuration → Open editor**.
Subscription updates replace the current `config.json`; its previous version is
kept as `config.json.bak` and can be restored in the editor. Review your config
before switching or updating. Subscriptions keep loopback listeners, but network and file listeners, TUN,
non-local metrics and log file paths are removed. The provider's log level stays
in effect unless you override it in **Advanced**. Manual configurations
are your responsibility. Deleting the last subscription
removes its configuration and its settings return to defaults: the router gets
the default configuration of a fresh install, which sends all traffic direct.
A provider can set `xraywrt.hide-config` to `true` to hide the JSON, its editor and the configuration part of reports in LuCI; it is ignored while no subscription is active. Logs and error text from the core are not filtered. This is UI privacy only, and root can still read the files. If any profile requests this or the privacy check fails, the entire source is protected from viewing and editing.
Treat subscription links as secrets: a LuCI read-only user may read stored links.
Subscriptions, URL lists and rule databases download only over `https://`. A saved `http://` link keeps its installed configuration or list, but updating it fails until you replace the link.
A subscription response without servers (only stub addresses such as `0.0.0.0` or `127.0.0.1`) is refused and the current configuration is kept.

If a subscription contains multiple profiles, select one on Home. A provider-pinned
profile is read-only. When available, **Choose server** appears below the profile. The provider's
routing and balancers decide where traffic goes; XrayWRT does not create its own
server selector. Home can show a dropdown to pin an available provider balancer
to a server. A pinned server has no automatic fallback if it fails; choose **Automatic**
to return control to the balancer.

## Traffic and rules

On **Rules**, select **From subscription: …** to follow the subscription or choose a mode. Press **Save & Apply** to save changes:

- **Core** (`core`) sends client traffic to the core except direct rules and devices.
- **Fake-IP** (`fake-ip`) sends fake addresses, selected addresses and selected devices
  to Xray. Other traffic goes direct. This mode requires both a FakeDNS server and
  a regular DNS server in the configuration. Without them, applying it fails.

Saved modes are migrated on upgrade and when an old settings backup is restored. Subscriptions may still use `proxy-first`
for Core and `direct-first` for Fake-IP.

**Sites and IP addresses** is an ordered list of sites and addresses. Put one entry per line,
optionally followed by a target. In both modes, omitting the target is the same as
writing `core`: the subscription rules decide. This applies to sites, IP addresses,
subnets and list URLs. In **Core**, traffic already follows the
subscription rules, so these entries usually change little. Use `direct` for exceptions:

```text
example.com direct
geosite:youtube
example.org core
203.0.113.0/24 my-server
```

IP and subnet `direct` rules bypass the core for real-IP traffic, regardless of DNS mode.
The direct exit is the outbound tagged `xwrt-direct` (see [Provider standard](#provider-standard)).
That outbound may itself chain through a proxy. Without a direct exit,
both modes still work, but XrayWRT skips `direct` lines in **Sites and IP addresses**.
Direct devices then use normal VPN routing for Fake-IP sites. XrayWRT
reserves socket mark `0x10000000` to keep core traffic out of interception.
`core` lets the configuration choose, and a server or balancer tag selects that target. Available tags appear under the list unless the provider hides the configuration. In that case, ask the provider for the tags and type them as usual. If several
lines match a site, the first one wins, but a `core` line or a line without a
target gives way to a later line with another target. Bare address lists keep direct bypasses ahead of
overlapping addresses. With address selectors, the first matching personal
address rule wins. Provider direct and device bypasses still apply. If a tag
disappears, affected rules are skipped. Home warns unless the provider hides
the configuration. Domain recognition can depend on provider sniffing; encrypted DNS
or handshakes can limit it.

A remote list holds one address, subnet or site per line, without ports or a protocol:
`example.com`, `domain:`, `full:`, `keyword:` or `regexp:`. A site without a
prefix, with `domain:` or `full:` needs a dot. Tags such as `@cn` after a site are
dropped. `include:` lines are not followed; Home warns that the list is incomplete. A
downloaded list with a `regexp:` the core rejects is not used, and the previous copy stays.
`geosite:`, `ext:`, lines with `;` (except `regexp:`), hosts files, ad-blocker and dnsmasq lists are not
read; such lines are ignored. Every line takes the link's target, ports and protocol, as
if typed on its line, and list sites count toward the 10,000-site limit. Lists are read up to
10,000 site rows in total, in line order; the rest is ignored with the same warning. For a big list
of sites, use a rule database (`geosite:`).

Append `;ports`, `;ports;tcp`, or `;ports;udp` to a site, IP address, subnet, or list
URL to match destination ports and transport. Qualified sites require an explicit `direct` or
named target, not `core`. They apply only to traffic already intercepted and
recognized by Xray; they do not add FakeDNS or capture traffic themselves. In
fake-ip mode use an address or subnet for exact capture. The `regexp:` form
does not support qualifiers: semicolons remain part of the expression. For example,
`203.0.113.0/24;443;udp direct` bypasses only UDP destination port 443.
Use `;80,443,8000-8080` for several ports or ranges, and `;;udp` for UDP on any
port. Without a protocol, a port selector matches TCP and UDP.

Choose the address type before selecting a device: selecting it adds the address to the editable list. If a MAC is unavailable, the picker adds the IP instead. Choosing IP when none is available adds nothing. A changing private Wi-Fi MAC may stop
matching; keep it fixed for this network. MAC matching requires the same local
network segment. IPv4 entries do not cover IPv6. Direct devices bypass the core for real-IP traffic regardless of DNS mode.
Their Fake-IP traffic uses the direct exit when available.
Like provider domains, Sites and IP addresses rules allow real internal DNS lookups.
Their FakeDNS copy answers only the address families of the provider's FakeDNS server; other lookups
get real addresses, so with an IPv4-only FakeDNS keep client IPv6 blocking enabled (the fake-ip default).

On **Advanced**, **Router** and **Connection** share one **Save & Apply** button.
Under **Connection**, client IPv6 blocking (on by default) and Discord calls via VPN
appear only in fake-ip. **Block QUIC for VPN traffic** rejects UDP/443 sent
into Xray before Sites and IP addresses and provider rules. It defaults on. The subscription can set these defaults and
you can override them. On the first upgrade, previously saved off values for QUIC and IPv6 blocking
are treated as old defaults and cleared, even if chosen manually. Reapply off
if needed. Saved on values and subsequent explicit choices are retained.

## DNS

**Hijack DNS** in **Advanced** is on by default. The first upgrade clears stored off values, including manual choices. You can turn it off again afterward.
Only packets that look like DNS queries on UDP port 53 are redirected to dnsmasq.
TCP port 53, other UDP traffic and encrypted DNS (DoH/DoT) follow the normal
traffic policy. Clients querying the router directly can still use TCP or UDP.

Without provider DNS, dnsmasq keeps its normal upstreams, even with site rules.
Which DNS servers sites from Sites and IP addresses use is described in [Provider standard](#provider-standard).
Provider pools are preserved in both modes. Without explicit pools, Ferrum uses
`198.18.0.0/15` for `UseIPv4`, `2001:2::/48` for `UseIPv6`, or both for the
default global `dns.queryStrategy`. A core restart loses the mappings.

To avoid loops, localhost and 127.x resolvers use the first IPv4 WAN DNS server,
and `::1` uses the first IPv6 server, on port 53. If necessary XrayWRT uses the
other family. With neither available, configuration generation fails.

For Xray DNS, the first provider routing rule that references a `dns` outbound
selects it, regardless of port. Otherwise XrayWRT uses the first DNS outbound
or adds a minimal one if none exists.

When dnsmasq forwards to Xray, a service restart keeps forwarding in place.
Queries may pause while Xray starts. Only Stop or uninstall restores normal DNS.

A conflicting DNS server or global dnsmasq forward can prevent startup. Stop the
other server or remove global forwards, and configure resolvers on WAN or in the
Xray configuration. Interception stays in place through failures and restarts. The watchdog
restarts a crashed or hung core; upstream outages can recover in place. Use Stop for direct access.
After boot, or a Start following Stop, traffic stays direct until the configuration can be built; once it is built,
traffic stays blocked even if Xray never becomes ready.
The router's own downloads (subscription, updates, geodata, lists) go through Xray first; after a
network error they retry once directly, resolved through the WAN DNS, so an update can still repair it.

## Provider standard

A provider configuration names its parts for XrayWRT with standard tags (any letter case).
XrayWRT finds these parts only by their tags; it does not guess them from other tags or rules:

- outbound `xwrt-direct`: the direct exit used for `direct` lines and direct devices;
- DNS server `xwrt-dns-to-direct`: the local DNS server, reached without the proxy;
- DNS server `xwrt-dns-to-proxy`: the DNS server reached through the proxy.

In Sites and IP addresses, a `direct` site needs `xwrt-direct` and `xwrt-dns-to-direct`; a site
with a server or balancer tag needs `xwrt-dns-to-proxy`. This holds with `;ports` or a protocol
too. `direct` IP addresses and subnets need only `xwrt-direct`; `core` lines and named addresses
need no tag. A line whose tag is missing is skipped as if it were not there, and Home and the
Rules page name the missing tag; saving still accepts it. For a list link, only the sites of the
list are skipped, its addresses still apply. Without `xwrt-direct` all `direct` lines are
skipped and direct devices use the VPN for Fake-IP sites.

Put `xwrt-dns-to-direct` and `xwrt-dns-to-proxy` on regular DNS servers: a tag on a `fakedns` entry is not counted.

The provider routes the DNS servers itself, with routing rules for their tags. XrayWRT does not
check that `xwrt-dns-to-proxy` really goes through the proxy or `xwrt-dns-to-direct` really goes
out directly. For example:

```json
{
  "dns": {"servers": [
    {"tag": "xwrt-dns-to-direct", "address": "77.88.8.8"},
    {"tag": "xwrt-dns-to-proxy", "address": "1.1.1.1"}
  ]},
  "outbounds": [
    {"tag": "proxy", "protocol": "vless", "settings": {}},
    {"tag": "xwrt-direct", "protocol": "freedom"}
  ],
  "routing": {"rules": [
    {"inboundTag": ["xwrt-dns-to-direct"], "outboundTag": "xwrt-direct"},
    {"inboundTag": ["xwrt-dns-to-proxy"], "outboundTag": "proxy"}
  ]}
}
```

The `xraywrt` block of the configuration
sets XrayWRT options: `mode`, `dns-hijack`, `disable-quic`, `block-client-ipv6`, `discord-voice`,
`lists-interval`, `proxy-ips`, `direct-ips`, `update-mirrors`, `hide-config`, `min-version` and `locked`
(see [Provider locks](#provider-locks)). `_` may be written instead of `-` in these keys.
`min-version` (a version such as `"0.3.0"`) is the oldest XrayWRT the subscription is made for:
with an older app, **Home** shows a notice that links to **Updates**. The configuration is still
installed and used, and the notice goes away once the app is updated.

For each group of adjacent sites in Sites and IP addresses with the same target and no `;ports` or protocol, XrayWRT
puts DNS servers in front of the provider's. They are copies of the provider's servers
limited to these sites; the provider's own servers are not changed:

- **Fake-IP**: `direct` sites use `xwrt-dns-to-direct`; a server or balancer tag uses FakeDNS,
  then `xwrt-dns-to-proxy` for the router's own lookups; `core` uses FakeDNS.
- **Core** with a provider FakeDNS server and FakeDNS sniffing: `direct` sites use FakeDNS,
  then `xwrt-dns-to-direct`; a tag uses FakeDNS, then `xwrt-dns-to-proxy`; `core` adds nothing.
- **Core** otherwise: `direct` uses `xwrt-dns-to-direct`, a tag uses `xwrt-dns-to-proxy`, `core` adds nothing.

The FakeDNS copy takes the first FakeDNS server of the configuration. The copied server is the last one asked for these sites:
if it is down, the name does not resolve instead of leaking to another server.
IP addresses and qualified sites get routing rules only.

## Start, stop and update

Use **Home** for Start, Stop and status. Stop lasts until reboot. Set **Advanced → Router → Start on boot** or use `service xraywrt enable` / `service xraywrt disable`
to control autostart.

Choose **Updates → Check for updates → Install update** or run `xraywrt update-check`
then `xraywrt update`. For background operations use `xraywrt job-start update-check`
or `xraywrt job-start update`, then `xraywrt job-status <id>`. Only a newer or
explicitly revoked version is replaced. The signed stable manifest pairs the app
(including Russian if installed) with the packaged core. `xraywrt core-update` remains for installing a missing core. Check free
flash and RAM. A stopped service stays stopped.

**Updates** has a section for each kind of update, with its schedule (**Install automatically** for
the app and core, **Update automatically** for the rest), the last update and an update button. XrayWRT's own updates (app with core; **Check for updates**, **Install update**) come
first, then the subscription and URL lists (**Update now**) and the rule databases (geodata; **Update rule
databases** once a rule database has a link). The subscription has only the checkbox
**Update automatically**: on means the interval the subscription asks for (shown beside it); a
subscription without an interval is not updated automatically. URL lists and rule databases
default to **From subscription** (the provider's `lists-interval` and `geodata.cron`, router time; none means
never; your own rule-database choice writes the cron at the router's cron minute). A changed router time zone reaches Xray after XrayWRT is restarted, because the core reads the zone when it starts. You can choose
**Never**, **Daily**, **Every 3 days** or **Weekly** instead. App and core are set by
you only (default **Daily**; a provider cannot change it). An install runs in the 04:00 hour
(router time, set the time zone) when the chosen interval has passed. A nightly check without
installing always runs; **Home** then shows "XrayWRT update available". A router that is off
at night catches up in any hour: an install once twice the interval has passed since the last
one (or if there was none yet), a check once two days have passed since the last successful check.
Outside the 04:00 hour, these catch-ups run at most once a day. A router that has never checked
makes a check, without installing, within the hour. A missing or damaged core is installed again
within the hour. If that fails, it is tried again once a day and in the 04:00 hour, and also
after a restart of the router or a successful check. A provider may supply
`xraywrt.update-mirrors` (one HTTPS base URL or an array of up to four, used only for the active
subscription after the official sources). A signed manifest from GitHub itself is used at once,
since no copy can be newer; otherwise every source is checked and the newest signed
manifest is used, so a stale mirror cannot hold back updates.
Old checkboxes migrate: subscription on is **From subscription**, off is **Never**; app and core
get **Daily**, whatever the old checkbox was. In the rule database table, **Available, not checked** marks a file that may
contain errors: the core checks a file only when the settings use it, the core is installed and no
other needed file is missing.

Beta is turned on with **Get beta versions** on **Advanced**, section **Router**, or with the
install command and `XRAYWRT_CHANNEL=beta` (see README). It lasts until the next stable release:
then the router returns to stable updates by itself. While it is on, **Updates** says so and
links to the switch. Turning it off installs nothing and never downgrades; after **Save & Apply**
a check of the stable channel starts. If another job is running, it does not start: open
**Updates** later and press **Check for updates**.

### Provider locks

A subscription may list `"locked": [...]` in its `xraywrt` block. Locked settings disappear from
LuCI and your own values are ignored while that subscription is active; your own configuration
has no locks. Values (locked only if the provider also sets them): `mode`, `dns_hijack`,
`disable_quic`, `block_client_ipv6`, `discord_voice`, `core_log_level`, `subscription_interval`,
`lists_interval` (`-` may be written instead of `_`). Rights: `geodata` hides the geodata schedule and your own rule databases;
`rules` allows only `direct` Sites and IP addresses rules, direct URL lists and direct devices. Other rules stay saved
but are not applied until you use an unlocked subscription. Start on boot, interfaces, Stop,
the update buttons and the app and core schedule are never locked. Unknown keys are ignored with a warning.
Mirrors cannot authorize packages: usign verifies the manifest and SHA-256
verifies each APK. Older manifests are rejected.

If a running service fails readiness, the updater tries to restore the previous
package and skips that failed version in later automatic updates; a manual
update tries it again. Network errors can be retried next night. App rollback needs a previously accepted manifest for the
installed app; the first update without one reports a warning. Core rollback
needs the recorded package in `/etc/xraywrt/core.json`; `xraywrt core-update --no-rollback`
explicitly accepts that risk. When the rollback package cannot be downloaded, automatic
updates wait; a manual update, or an update replacing a revoked version, continues without it.

Before installing the app APK directly, update any existing core to
`xraywrt-core` `0.30.0-r1` or newer. Only the packaged core is supported. The app uses the core
API through a private Unix socket.

Geodata is supplied by the configuration or by you, not bundled. Add a rule
database on Updates if a configuration requires one. Downloaded geodata has no
checksum; use a source you trust. When GitHub is unreachable, public GitHub proxies
(gh-proxy.com, ghproxy.net) may serve rule databases hosted on GitHub. After sysupgrade, reinstall the app and core;
configuration and lists are retained by the package backup settings.

## Install from local files

Use OpenWrt 25.12 (apk), 256 MB RAM recommended and about 32 MB free flash.
128 MB can work with limits: install `zram-swap` and have at least 28 MB
available before the installation, about 50 MB is comfortable (check with
`free`). If a core update reports too little memory, press Stop, update, press
Start.

On the router run `cat /etc/apk/arch` and choose the core APK with exactly that
architecture. Obtain the app APK, optional Russian translation APK, and core
APK from a trusted release or local build. App releases are in
`sweep7125/xraywrt`; core releases are in `sweep7125/xraywrt-core`. Verify
`SHA256SUMS` and `SHA256SUMS-core` from the respective releases before transfer.
Latest selects stable releases, not prereleases. Packages are not signed; checksums do not
authenticate their source.

Copy files to `/tmp`, for example using `scp -O`, then run on the router:

```sh
apk update && apk add luci-base cgi-io ucode ucode-mod-fs nftables kmod-nft-tproxy curl ca-bundle usign
apk add --allow-untrusted /tmp/luci-app-xraywrt*.apk /tmp/xraywrt-core_*.apk
# Optional Russian UI:
apk add --allow-untrusted /tmp/luci-i18n-xraywrt-ru*.apk
apk add luci-i18n-base-ru
```

Remove transferred APKs from `/tmp` afterward to free RAM. A locally installed
core APK may lack a verified rollback package; automatic updates stop rather than continue
without a backup. Use the explicit CLI option above only if you accept the recovery risk.

## NetBird

Running NetBird on the same router as XrayWRT is not supported.

## If internet is lost

1. Open LuCI at your router address and choose **Services → XrayWRT → Home → Stop**,
   or run `service xraywrt stop` over SSH.
2. Stop removes XrayWRT DNS redirection and routing policy, restoring direct access.
3. Check **Help → Technical details → System log** or run `logread -e xraywrt`. **Copy summary** leaves out all
   lists, configuration and raw log lines. **Download detailed report** saves a
   local text file with settings, personal rules, the current runtime config if
   available, and up to 1,000 recent XrayWRT and Xray log lines at any recorded
   level. Server keys and passwords in the configuration are replaced with `***`;
   server addresses, your rules, device addresses, log lines and Xray error
   messages are not masked.
   The file is saved on your device and is not sent anywhere. Do not post it publicly.
4. To prevent restart on reboot, disable **Start on boot** or run
   `service xraywrt disable`.

## Remove

Run `XRAYWRT_ACTION=remove sh install.sh`, or use `apk del` for the installed
`luci-app-xraywrt`, `luci-i18n-xraywrt-ru` and `xraywrt-core` packages. Removal
stops the service and clears its network policy. Configuration, lists and UCI
settings remain for reinstall. `xraywrt uninstall` performs cleanup but does not
remove the packages.

### Discord calls via VPN

Advanced offers Discord calls via VPN, off by default. When a subscription
sets `xraywrt.discord-voice`, the menu offers **From subscription**, **Enabled**
and **Disabled**. With the flag absent, it shows a checkbox.

Discord calls via VPN applies only in **Fake-IP** mode. It sends detected IPv4 discovery
traffic from selected client interfaces to Xray, which picks the route. Device
and address rules still apply. Detection requires conntrack accounting
(`net.netfilter.nf_conntrack_acct=1`) and may miss some calls.

The detector uses conntrack mark bit `0x01000000`, preserving other bits. Packet mark values are separate, but third-party firewall, QoS or VPN rules can copy marks between namespaces or reuse this bit. Enable it only when XrayWRT has exclusive ownership of that conntrack bit on a known supported stack. Arbitrary third-party use of the same bit is unsupported. Flow offload can bypass packet inspection and is not certified. Turning the option off does not clear existing conntrack marks; an existing marked flow can resume detection when re-enabled. XrayWRT also uses bit `0x02000000`, with or without this option, for connections the core reopened towards a client.
