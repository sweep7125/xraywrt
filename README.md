# XrayWRT

[Русский](README.ru.md)

XrayWRT adds a LuCI interface and transparent proxy routing to OpenWrt.
It uses an Xray JSON subscription or a manually supplied Xray JSON configuration.
Several subscriptions can be saved; only one is active at a time.
YAML subscriptions and share links such as `vless://` are not supported.

## Requirements

- OpenWrt **25.12**, with apk and firewall4/nftables; opkg is not supported.
- A supported 64-bit ARM core package matching `cat /etc/apk/arch`.
- **256 MB RAM recommended** and approximately **32 MB free flash** for installation.
  Core updates and geodata may require more space; download files also use RAM.
  128 MB can work with limits: install `zram-swap` and have at least 25 MB
  available before the installation, about 45 MB is comfortable (check with
  `free`). If a core update reports too little memory, press Stop, update, press
  Start.
- Hardware checked: Cudy WR3000S v1 with OpenWrt 25.12.6.
- Remove conflicting proxy and DNS packages before installation; the installer
  reports conflicts. Run only one proxy stack at a time.

## Install

On the router, as root:

```sh
wget -qO- https://raw.githubusercontent.com/sweep7125/xraywrt/main/install.sh | sh
```

Choose install and language. The installer verifies the signed update manifest
and the package checksums it lists, installs
LuCI packages and dependencies, and runs `xraywrt core-update` to install the
separate core package from `sweep7125/xraywrt-core`; app releases are in
`sweep7125/xraywrt`. Latest selects stable releases, not prereleases. If no core package matches the architecture, the app
remains installed with the service disabled. For Russian LuCI, also install
`luci-i18n-base-ru`.

1. Open **LuCI → Services → XrayWRT → Subscriptions**, enter a JSON subscription
   URL and press **Connect**. Or enter a manual configuration under
   **Advanced → Xray configuration → Open editor**.
2. Check **Home** and use **Rules** to set traffic mode and rules.
3. Use **Home** to start or stop the service and select a provider server when
   a selector is available. See the [user guide](docs/user-guide.md).

Subscriptions and URL lists download only over `https://`.
A subscription response without servers is refused and the current configuration is kept.

After a successful subscription update, XrayWRT keeps the last address of the
initial chain of permanent redirects (301 or 308). Temporary redirects do not
change the link.

## Updates

Use **Updates → Check for updates → Install update** or `xraywrt update-check` and
`xraywrt update`. The signed stable manifest covers the app, installed Russian
translation and packaged core. New versions are installed once a day by
default, usually between 04:00 and 05:00 router time; the first time, or when the router was off at
night, at another hour. You can choose another schedule or **Never** on **Updates → Install automatically**.
A nightly check always runs.
See the [user guide](docs/user-guide.md#start-stop-and-update) for the nightly
schedule and rollback limits. A stopped service stays stopped.

## No access to GitHub

If `raw.githubusercontent.com` is blocked, the release-pinned installer mirror
may help. This is a **third-party** trust point: its script runs as root. It
mirrors neither packages nor the core. The pin remains at the published v0.1.0
installer until v0.1.1 is released. The installed app determines the core
release location; the v0.1.0 app uses the legacy location.

```sh
wget -qO- https://cdn.jsdelivr.net/gh/sweep7125/xraywrt@v0.1.0/install.sh | sh
```

Alternatively, transfer release APKs from a trusted computer. Check app packages
from `sweep7125/xraywrt` against `SHA256SUMS` and the matching core APK from
`sweep7125/xraywrt-core` against `SHA256SUMS-core` before
copying. Checksums verify integrity, not release authenticity; packages are not
signed. Install dependencies on the router:

```sh
apk update && apk add luci-base cgi-io ucode ucode-mod-fs nftables kmod-nft-tproxy curl ca-bundle usign
```

Then follow [local installation](docs/user-guide.md#install-from-local-files).
A custom `XRAYWRT_RELEASE_URL` package mirror must serve `stable-v1.json`
(`beta-v1.json` for the beta channel), its `.sig` and the APKs named in it; the
installer verifies them. It does not provide the core.

## Beta versions

To test the next version before its release, turn on **Get beta versions** in LuCI:
**Services → XrayWRT → Advanced**, section **Router**. Then open **Updates** and press
**Check for updates**. Or install the beta with a command:

```sh
wget -qO- https://raw.githubusercontent.com/sweep7125/xraywrt/beta/install.sh | XRAYWRT_CHANNEL=beta sh
```

Updates then come from the beta channel until the next stable release: after it the
router returns to stable updates by itself, and the next beta comes only after you
turn beta on again. To return earlier, turn **Get beta versions** off; this installs
nothing. The installed version is kept until a newer stable one is released; there is no
downgrade. The command with `XRAYWRT_CHANNEL=stable` also returns to stable updates, but
installs a newer stable version at once if there is one. Before the first stable release the
stable channel has no update list: the command fails and the router stays on beta, and with
the switch turned off **Updates** shows that the check failed.

## If internet is lost

Open LuCI at the router address, go to **Services → XrayWRT → Home**, and press
**Stop**. Or connect by SSH and run:

```sh
service xraywrt stop
logread -e xraywrt
```

Stop removes XrayWRT DNS redirection and routing policy to restore direct access.
It lasts until reboot. Disable autostart in **Advanced → Router → Start on boot**
or run `service xraywrt disable`. This is not a kill switch.

## Remove

Run `XRAYWRT_ACTION=remove sh install.sh`, or remove installed packages:

```sh
apk del luci-i18n-xraywrt-ru luci-app-xraywrt xraywrt-core
```

Removal stops the service and clears its network policy. Configuration and list
files remain for reinstall; see the [guide](docs/user-guide.md#remove).

## Documentation

[User guide](docs/user-guide.md) · [Development](docs/development.md) ·
[Changelog](CHANGELOG.md) · [License](LICENSE)
