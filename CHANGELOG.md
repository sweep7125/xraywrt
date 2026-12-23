# Changelog

## 0.3.1

- Daily automatic installs run every night. Before, they usually skipped every second night.
- Automatic core updates continue after the core package was installed by hand or the power was lost at the end of an update. Before, the core was downloaded every night and not installed. If the router has no copy of that core to go back to, the page asks you to update once by hand, and nothing is downloaded at night.
- When the router runs out of memory during a core update, the check of the new core is stopped, not the working VPN.
- A long list with a port or protocol that mixes IPv4 and IPv6 addresses loads much faster and uses less memory.
- After a switch from Fake-IP to Core, the direct address lists of the subscription are already downloaded.
- The Rules page keeps showing warnings and a running operation after you save.
- While the DNS servers do not answer, the log is no longer filled with the same line.

## 0.3.0

- New versions of XrayWRT and its core are now installed automatically once a day, usually between 04:00 and 05:00 router time; the first time, or when the router was off at night, at another hour. The VPN is interrupted for a few seconds. A schedule you have set (Daily, Every 3 days, Weekly) stays. "Never" was the default until now and is changed to "Daily" once, also if you had chosen it yourself: to turn automatic installs off, choose "Never" again in Updates → Install automatically.
- The names of servers and groups on the Rules page are always behind the button "Servers and groups".
- An uploaded rule database is listed on the Updates page also when no setting uses it yet. Its Source column now says whether a rule database came from the subscription, from your own link or from a file you uploaded.
- After a rule change, connections that were already open follow the new rule sooner.
- UDP connections of programs on the router itself could go past the VPN after a pause; this is fixed. Devices in the network were not affected.
- After a new installation with kept settings, the installer says to press Start instead of asking for the subscription again.

## 0.2.5

- Upgrading from 0.1.10 or 0.2.0 no longer sends traffic of your devices past the VPN for several seconds. In our tests the interruption during such an upgrade also became shorter: about 3 to 4 seconds instead of 8 to 10.
- After Stop and Start, DNS queries of devices that kept an old connection open go through XrayWRT again. Before, they could keep going directly.
- After a rule change, connections that were already open follow the new rule also with flow offloading on. Before, they could stay direct as long as they were open.
- UDP connections that were quiet for about a minute (games, calls) stay in the VPN when the server is the first to send again. Before, the replies of the device could go directly.
- When a network restart removes the route XrayWRT needs, XrayWRT puts it back by itself, and packets already marked for the VPN are blocked meanwhile instead of leaving directly. A few UDP packets can still go directly during a network restart.
- Stop also ends a start or a rule database download that is still running, and the last press of Stop or Start wins.
- Home says whether traffic goes through the VPN, goes directly or is blocked, and offers Stop whenever traffic does not go directly.
- When the core stops during a long download of a rule database, it is started again without waiting for the download. Before, XrayWRT could stop the new, working core again and again until the download ended.
- Start while XrayWRT is already running applies the saved settings. Before, it could replace the configuration under the running core.
- When the router's storage is full, the XrayWRT pages refuse to save instead of losing all settings.
- When saved settings cannot be used, Home and Rules show the reason and what to do. An update of the app waits until they work.
- When the core stops or does not become ready, Home explains it in plain words, in Russian too.
- A failed core update keeps or restores the working core and starts the service again.
- Updates wait up to a minute when another package installation is running on the router, and then say so instead of leaving the service stopped.
- The check for updates no longer runs only at night: a router that has never checked does it within the hour, and one without a successful check for two days catches up in any hour, at most once a day.
- A missing or damaged core is installed again within the hour, not only at night. If that fails, it is tried again once a day.
- The switch "Get beta versions" is now on Advanced → Router; the channel choice on the Updates page is gone. Turning it off installs nothing and never downgrades.
- A power loss while XrayWRT saves its update records no longer blocks later updates.
- If the links of rule databases change while the files are being downloaded, nothing is replaced and the page asks you to start the update again.
- The Updates page marks rule databases that the core could not check yet as "Available, not checked".
- A rule in Sites and IP addresses that needs a rule database which is not on the router is refused, and the message names the line and the file. Upload the file on the Updates page first, or remove the line.
- A downloaded list that has content but no usable line (for example an error page) is refused, now also on the first download. If there is a previous copy, it is kept.
- When a list cannot be updated, the message names its host and the reason.
- After saving Sites and IP addresses, the page names the lines that are not used and says why.
- Many single addresses with `direct` followed by a rule with a port need much less memory: 19 MB instead of 210 MB for 3,000 scattered addresses in our test.
- When a subscription has several servers with the same name, the later ones get " (2)", " (3)", so each of them can be chosen.
- A subscription whose servers use only protocols that XrayWRT does not support is refused with a message that names the protocols.
- Rule databases are also found in rules that exclude them (`!geoip:`) or list several values in one line, so they are downloaded, checked and kept like the others.
- A restored backup with the settings of an older version is converted when the service starts.
- Home, Updates and Help open faster with long lists of your own: reading the status took 24 ms instead of 231 ms with 10,000 lines in our test.
- The downloadable report no longer counts the rows of the address lists.
- Validate on the configuration page runs in the background, so a slow check no longer ends with a timeout in the browser.
- The first press of Save in Sites and IP addresses is no longer lost when a note appears under the field.
- Many messages and hints are written in plainer words, in English and in Russian.
- The installer waits up to a minute for another package installation, and after a short network failure it tries all download sources a second time.
- When a file is not found (404) at every source, the installer reports it about 20 seconds later than before, because of this second try.

## 0.2.4

- Beta updates last until the next stable release: then the router returns to stable updates by itself. Beta is turned on only with the install command (`XRAYWRT_CHANNEL=beta`); the Updates page only offers the way back to Stable.

## 0.2.3

- When the core rejects a configuration, the error shows its reason instead of a list of deprecation warnings, even for a subscription with many servers.
- XrayWRT core 0.30.0 or newer is required. Updating from the Updates page or with the install command installs it together with the app. Home warns about an older core without stopping the service.
- XrayWRT starts, saves and refreshes its pages faster with large lists in Sites and IP addresses (for example a full country list).
- The warning about a list that refers to other lists (`include:`) names its line in Sites and IP addresses, so lists from one host can be told apart.
- Restart and Stop finish about a second faster: XrayWRT no longer waits out a full second after the core has already stopped.
- The Xray core can now be installed and updated on routers with little free memory: when memory is short, the downloaded core is checked on flash instead, and the backup copy of the previous core is kept on flash.
- Site lines of Sites and IP addresses with `direct` or a server or group now need the standard tags in the configuration (`xwrt-direct`, `xwrt-dns-to-direct`, `xwrt-dns-to-proxy`); XrayWRT no longer guesses the direct exit and the DNS servers.
- A rule database whose link the provider changed (same file name) is downloaded again when the subscription is updated or a configuration is saved, and replaces the old file only if the core accepts the new configuration with it. Before, the old file was kept and every update was refused (`code ... not found in loaded geodata`); such a router heals on its next subscription update.
- Lines in Sites and IP addresses that send sites or addresses to a provider's `loopback` outbound (or to a group of them) work: the connection no longer matches the same line again and breaks.

## 0.2.2

- Checking for updates takes seconds instead of up to a minute: a signed manifest from GitHub itself is used at once, and the manifest and its signature wait at most 10 seconds per source.
- Choose the update channel (Stable or Beta) on the Updates page; the page then checks the chosen channel. Nothing is installed or downgraded by the switch.
- After an update the browser can no longer run pages of the previous version: the version is part of the address of every XrayWRT page file. A tab left open across an update (also with a theme that switches pages without reloading, such as Footstrap) reloads itself once to get the new pages.
- A list link in Sites and IP addresses may list sites too (no `geosite:` or `ext:`). Rows of a downloaded list carry no ports or protocol: those of the link apply to every row, and rows with their own are ignored. Hosts files and ad-blocker lists are not read; `@tags` are dropped and `include:` is not followed (Home warns). A list with a `regexp:` the installed core rejects is refused and the previous copy is kept.

## 0.2.1

- Upgrade from 0.1.10 with the install command: it installs the new app first, then the new app installs XrayWRT core 0.29.0 or newer, which is required. Home warns about older core packages without stopping the service.
- In Fake-IP mode (formerly direct-first) the configuration itself must contain FakeDNS and a regular DNS server: XrayWRT no longer adds FakeDNS. Without them the service does not start, and the installer says so.
- Keep the provider’s Xray configuration largely unchanged. Add a dedicated direct outbound only for DNS bootstrap.
- Follow the provider’s DNS configuration. Remove the DNS forwarding and HTTPS/SVCB options.
- Support both IPv4 and IPv6 in FakeDNS. Reserve socket mark `0x10000000` for Xray traffic.
- Keep DNS going through Xray during service restarts.
- The installer takes the app version and packages from the signed update manifest, like the updater, instead of the unsigned `SHA256SUMS`.
- Try upcoming versions on the beta update channel: install with the `beta` branch's installer and `XRAYWRT_CHANNEL=beta`; once the version is released as stable, return with `XRAYWRT_CHANNEL=stable` (see README).
- Install app and core updates together on the Updates page. XrayWRT verifies the signed update manifest and checks package hashes. A manually installed core binary is no longer supported; install the core package.
- Choose how often the app and core update on the Updates page: Never (default), Daily, Every 3 days or Weekly. Installs happen in the 04:00 hour (router time), or in any hour once twice the interval has passed, so a router that is off at night still updates; a nightly check still reports available updates on Home. Only you choose this schedule: the provider key `xraywrt.package_auto_update` is ignored. Providers can set `xraywrt.update_mirrors`.
- Updates use the newest signed manifest from all sources, repair a missing core in any hour, and still update the app when no core is published for the router. A manual update retries a version that failed an automatic install, and a manual update or a replacement of a revoked version proceeds without a rollback copy when that copy cannot be downloaded.
- Show the subscription, URL lists and rule database schedules on the Updates page, each with an update button. Each follows the subscription by default and can be turned off; URL lists and rule databases can also run Daily, Every 3 days or Weekly.
- Let providers lock settings with `xraywrt.locked`. Locked settings are hidden in LuCI (a locked rule list stays visible but accepts only direct rules), and your own overrides of them are ignored while that subscription is active.
- Accept gzip-compressed subscriptions and save the new URL after a permanent redirect (301 or 308).
- Deleting the last subscription removes its configuration and resets its settings: the router gets the default configuration of a fresh install, which sends all traffic direct.
- Let providers hide the Xray configuration in LuCI.
- Simplify server selection on Home and make automatic selection clearer.
- Add the provider standard: tags `xwrt-direct`, `xwrt-dns-to-direct` and `xwrt-dns-to-proxy` name the direct exit, local DNS and DNS through the proxy. Without them, an outbound tagged `direct` of any protocol is the direct exit, else the first tagged `freedom` that does not block everything; DNS servers are recognized by the provider routing rule for their tag. Sites from Sites and IP addresses use copies of the provider's DNS servers, in Core too: local DNS for `direct`, FakeDNS and DNS through the proxy for server and balancer tags.
- Rename Lists to Rules and add device pickers. A site or address without a target now means `core`.
- Block QUIC for VPN traffic by default. In direct-first mode, IPv6 blocking defaults on and Discord calls via VPN default off. Reapply saved Off choices for QUIC and IPv6 after upgrading.
- Keep traffic blocked while Xray has crashed, hangs or fails to restart instead of sending it direct. XrayWRT keeps restarting Xray; press Stop for direct access. Router downloads (updates, subscription, lists, rule databases) go through Xray first and retry once directly after a network error. After boot, or a Start following Stop, traffic stays direct until the configuration can be built; once it is built, traffic stays blocked even if Xray never becomes ready.
- Remove the public IP check from Home and the command line.
- Load LuCI pages faster, especially for large subscriptions.
- Download subscriptions and URL lists only over `https://` and send the device headers on every subscription request. A saved `http://` link keeps working until its next update, which fails.
- Refuse a subscription response without servers (only stub addresses such as `0.0.0.0` or `127.0.0.1`) and keep the current configuration. The error shows the provider's profile names, or says that the device limit is reached or the device ID was not accepted.
- Home and the Help report show why the last scheduled subscription update failed, until an update succeeds.
- Subscription requests name the core version in the User-Agent: `xraywrt/<app> core/<core>`.
- A provider can set `xraywrt.min-version`; Home says when the installed XrayWRT is older.
- Home shows when the subscription traffic resets, if the provider sends the date.
- Xray updates rule databases on the `geodata.cron` schedule in router time, not UTC. Xray log times and the time in routing scripts are in router time too.

## 0.1.10

- Resolve additional DNS record types through the core's configured DNS. Forwarding and HTTPS/SVCB responses are enabled by default. Upgrades preserve a saved Off value. Provider DNS preferences and FakeDNS protections still apply.
- For manual upgrades, install XrayWRT core 0.27.1-r1 or newer before updating the app.

## 0.1.9

- Show the installed core package version after manual APK updates.
- Refuse to use stale core metadata for rollback.

## 0.1.8

- Align the vertical spacing around the Show balancers button on Home.

## 0.1.7

- Move the Xray management API to a private Unix socket. For manual upgrades, install XrayWRT core 0.26.5-r2 or newer before updating the app. The installer checks managed core compatibility.
- Restore LuCI controls after lost job polling, simplify configuration views, and reduce the data loaded by Advanced and Help.
- Preserve cached lists and scheduled retries when URL discovery fails. Reuse inputs during configuration and firewall reloads.
- Harden watchdog recovery, subscription staging, and rollback.

## 0.1.6

- Add an optional Discord Voice detector for IPv4 in direct-first mode. It uses the existing Xray ingress and respects explicit bypass rules.
- Add an option to suppress HTTPS and SVCB DNS records. Keep app-added WAN DNS direct and preserve the provider's explicit DNS routing.
- Respect direct-device exceptions in both traffic modes, reuse unambiguous provider DIRECT and BLOCK outbounds, and keep stale FakeIP traffic from leaking to WAN.
- Use proxy-first and leave optional traffic settings off when no setting or provider preference exists. Keep existing saved preferences.

## 0.1.5

- Match provider and personal address rules by destination ports and TCP or UDP, including entries from cached lists. Qualified personal sites match traffic already intercepted and recognized by Xray.
- Preserve the resolver's routing tag and answer filters for direct domain rules in direct-first mode. If that resolver fails, do not fall back to FakeDNS for those domains.

## 0.1.3

- Left-align the subscription-pinned server on Home, with even vertical spacing.

## 0.1.2

- Split Help reports into a short summary and a detailed, local download. The detailed file can contain credentials and requires confirmation.
- Improve spacing on Home and Advanced, shorten the balancer warning, and make subscription address lists visibly read-only.

## 0.1.1

- Use the separate public core release repository for core updates and rollback.
- Improve diagnostics, support reports, and traffic and update guidance.

## 0.1.0

First release.

- LuCI app for OpenWrt 25.12 (apk), with transparent IPv4/IPv6 routing and DNS.
- Xray JSON subscriptions: save several and use one at a time; manual config is supported.
- Traffic modes, device lists and ordered site/address rules with direct, core or tagged targets.
- Provider profile and balancer selection on Home, when available.
- Manual core updates using the separate `xraywrt-core` package.
- Watchdog recovery and Stop restore direct networking; this is not a kill switch.
- English and Russian interfaces.
- Upgrades from the old separate lists convert entries to My rules. Old sites-via-VPN
  entries and entries with ports become comments until edited; previously disabled
  own lists can become active. Review the converted rules after upgrade.
