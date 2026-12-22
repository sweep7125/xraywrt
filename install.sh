#!/bin/sh
# XrayWRT installer: installs or updates the LuCI package (and the optional
# Russian translation) with apk (OpenWrt 25.12+), and uses
# /usr/bin/xraywrt to install or update the core from its release repository
# (spec 4.5). The app version, package URLs and sha256 come from the signed
# update manifest, as for the app's own updater (update.sh).
# Non-interactive: XRAYWRT_ACTION=install|remove XRAYWRT_LANGUAGE=en|ru
# XRAYWRT_CHANNEL=stable|beta (default: the router's channel, stable on a fresh router).
# Beta lasts until the next stable publication; XRAYWRT_CHANNEL=beta starts it again.
# Tests: XRAYWRT_RELEASE_URL serves <channel>-v1.json(.sig) and the APKs by file name;
# XRAYWRT_UPDATE_KEYS replaces the embedded public keys.
# -f: signed URL lists are split unquoted and must not undergo pathname expansion.
set -euf

REPO="sweep7125/xraywrt"
RELEASE_URL="${XRAYWRT_RELEASE_URL:-}"
# resolve_channel sets it in do_install.
CHANNEL=stable
# The updater's state (constants.sh): its "published" is the replay floor of its "channel".
UPDATE_STATE="/etc/xraywrt/update.json"
# The package's preinst creates it (constants.sh).
SKIP_START_FILE="/tmp/xraywrt.skip-start"
# GITHUB_PROXIES of constants.sh (spec 4.1); not for an XRAYWRT_RELEASE_URL mirror.
GITHUB_PROXIES="gh-proxy.com ghproxy.net"
[ -z "$RELEASE_URL" ] || GITHUB_PROXIES=""
PKG="luci-app-xraywrt"
I18N_PKG="luci-i18n-xraywrt-ru"
CORE_PKG="xraywrt-core"
MIN_CORE="0.30.0-r1"
# The first app whose core-update takes the core from the signed manifest; older
# apps take the core repository's latest release.
MANIFEST_APP="0.2.1-r1"
DEPS="luci-base cgi-io nftables ucode ucode-mod-fs kmod-nft-tproxy curl ca-bundle usign"
CORE="/opt/xraywrt/bin/xray"
XRAYWRT_BIN="/usr/bin/xraywrt"
FW4_BIN="/sbin/fw4"
WORK=""
EXT="apk"
# install_packages keeps a newer installed app.
APP_KEPT=0
# The channel to put back when an update fails before its app is installed.
OLD_CHANNEL=""

log() { printf '%s\n' "$*"; }
err() { printf 'Error: %s\n' "$*" >&2; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
die() {
	err "$*"
	# A refused update leaves the channel as it was.
	[ -z "$OLD_CHANNEL" ] || { CHANNEL="$OLD_CHANNEL"; save_channel || :; }
	exit 1
}

cleanup() {
	[ -z "$WORK" ] || rm -rf "$WORK"
}

can_prompt() {
	[ -c /dev/tty ] && ( : </dev/tty ) 2>/dev/null
}

# ask <question> <option1> <option2>: prints 1 or 2 (default 1).
ask() {
	local answer=""

	printf '%s\n1. %s (default)\n2. %s\n' "$1" "$2" "$3" >/dev/tty
	while :; do
		printf 'Choose [1-2]: ' >/dev/tty
		IFS= read -r answer </dev/tty || return 1
		case "$answer" in
		'' | 1) echo 1; return 0 ;;
		2) echo 2; return 0 ;;
		esac
	done
}

# Shared functions are verbatim copies of rootfs/usr/lib/xraywrt/pkg.sh (tests/test_pkg.sh checks parity);
# pkg_installed, pkg_install and pkg_update are the installer's own.

# pkg_installed <name>: apk also resolves virtual names.
pkg_installed() {
	apk info -e "$1" >/dev/null 2>&1
}

# pkg_version <name>: installed "<version>-<release>", empty when not installed.
# From the database: apk 3 `info -v <name>` prints the description instead.
pkg_version() {
	[ -f /lib/apk/db/installed ] || return 0
	awk -v p="P:$1" '$0 == p { f = 1 } f && /^V:/ { print substr($0, 3); exit } /^$/ { f = 0 }' /lib/apk/db/installed
}

# --wait: a short database lock of another apk (LuCI's package page, cron) must not fail a change.
# pkg_install_file <path>...: a downloaded package file (apk needs --allow-untrusted).
# With the network, apk first asks every repository for its index, minutes when none answers:
# use it only when a dependency is missing.
pkg_install_file() {
	set -- --allow-untrusted "$@"
	if apk add --simulate --no-network "$@" >/dev/null 2>&1; then set -- --no-network "$@"; fi
	apk add --wait 60 "$@"
}

# pkg_install <name>...: packages from the configured feeds.
pkg_install() {
	apk add --wait 60 "$@"
}

pkg_remove() {
	apk del --wait 60 "$@"
}

pkg_update() {
	apk update --wait 60
}

# dep_installed <name>: nftables is satisfied by either variant.
dep_installed() {
	case "$1" in
	nftables) pkg_installed nftables || pkg_installed nftables-json || pkg_installed nftables-nojson ;;
	*) pkg_installed "$1" ;;
	esac
}

# check_platform: only OpenWrt 25.12+ (apk) with fw4/nftables is supported.
check_platform() {
	command -v apk >/dev/null 2>&1 ||
		die "this installer needs OpenWrt 25.12 or newer (apk); OpenWrt 24.10 (opkg) is not supported"
	[ -x "$FW4_BIN" ] || die "this installer needs OpenWrt 25.12 or newer with firewall4 (fw4 and nftables)"
}

resolve_action() {
	local choice=""

	case "${XRAYWRT_ACTION:-}" in
	install | update | package) echo install ;;
	remove | uninstall) echo remove ;;
	'')
		can_prompt || die "no terminal: set XRAYWRT_ACTION=install or remove"
		choice="$(ask "XrayWRT installer" "Install or update" "Remove XrayWRT and the Xray core")" || die "cancelled"
		case "$choice" in
		1) echo install ;;
		2) echo remove ;;
		*) die "cancelled" ;;
		esac
		;;
	*) die "invalid XRAYWRT_ACTION: $XRAYWRT_ACTION" ;;
	esac
}

# Updates keep the current language unless XRAYWRT_LANGUAGE says otherwise.
resolve_language() {
	case "${XRAYWRT_LANGUAGE:-}" in
	en | EN) echo en; return 0 ;;
	ru | RU) echo ru; return 0 ;;
	'') ;;
	*) die "invalid XRAYWRT_LANGUAGE: $XRAYWRT_LANGUAGE" ;;
	esac
	if pkg_installed "$PKG"; then
		pkg_installed "$I18N_PKG" && echo ru || echo en
	elif can_prompt; then
		[ "$(ask "Choose language / Выберите язык" "English" "Русский")" = 2 ] && echo ru || echo en
	else
		echo en
	fi
}

# Updates keep the router's channel (settings.sh) unless XRAYWRT_CHANNEL says otherwise.
resolve_channel() {
	case "${XRAYWRT_CHANNEL:-}" in
	stable | beta) echo "$XRAYWRT_CHANNEL" ;;
	'') [ "$(uci -q get xraywrt.settings.update_channel 2>/dev/null)" = beta ] && echo beta || echo stable ;;
	*) die "invalid XRAYWRT_CHANNEL: $XRAYWRT_CHANNEL" ;;
	esac
}

# save_channel: the updater (settings.sh) reads only "beta"; stable is the absent option.
# beta_since is the updater's record of the consent (update.sh): an explicit choice starts
# a new term, a plain command on a beta router keeps it.
save_channel() {
	if [ "$CHANNEL" = beta ]; then
		uci set xraywrt.settings.update_channel=beta
	else
		uci -q delete xraywrt.settings.update_channel || true
	fi && if [ "$CHANNEL" = stable ] || [ -n "${XRAYWRT_CHANNEL:-}" ]; then
		uci -q delete xraywrt.settings.beta_since || true
	fi && uci commit xraywrt
}

free_kb() {
	df -k "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# Package reserve only; core-update checks the flash for the core itself.
check_space() {
	local need=2048 free=""

	mkdir -p /opt/xraywrt
	free="$(free_kb /opt/xraywrt)"
	[ -n "$free" ] || return 0
	[ "$free" -ge "$need" ] ||
		die "not enough flash: need $((need / 1024)) MiB, free $((free / 1024)) MiB"
}

# download_file <url> <out> [curl option]...: the options override the defaults.
# HTTPS cannot redirect to another protocol; other schemes are for local test
# mirrors (file://).
download_file() {
	local url="$1" out="$2"

	shift 2
	case "$url" in https://*) set -- --proto =https --proto-redir =https "$@" ;; esac
	curl -fsSLg --connect-timeout 15 --max-time 300 "$@" -o "$out" "$url"
}

# write_keys <dir>: the usign public keys of rootfs/usr/share/xraywrt/keys,
# named by fingerprint as usign -P expects (tests/test_install.sh checks parity).
write_keys() {
	mkdir -p "$1" &&
		printf 'untrusted comment: signify public key\n%s\n' RWRoK6T2eZiCwpJzLp6HTQTtarkK6tKb7xLcd1Yc3qZ2vZvCUvLS1oq8 >"$1/682ba4f6799882c2" &&
		printf 'untrusted comment: signify public key\n%s\n' RWS2sqt9UUAf5buBfEZQZP5NNofsRP+SnsZ6BEQ2HeJ08u3SJ9lhodKA >"$1/b6b2ab7d51401fe5"
}

# manifest_sources: update_sources of update.sh without provider mirrors, or
# only the XRAYWRT_RELEASE_URL copy.
manifest_sources() {
	local name="$CHANNEL-v1.json" raw="https://raw.githubusercontent.com/$REPO/updates/$CHANNEL-v1.json" proxy=""

	if [ -n "$RELEASE_URL" ]; then
		echo "$RELEASE_URL/$name"
		return 0
	fi
	echo "$raw"
	echo "https://cdn.jsdelivr.net/gh/$REPO@updates/$name"
	for proxy in $GITHUB_PROXIES; do echo "https://$proxy/$raw"; done
}

# manifest_plan <manifest> <lang>: the checks of xraywrt-json update-plan for the
# app, with the channel and its published floor of $UPDATE_STATE; prints published, version, sha256 and URLs of the app package,
# those of the Russian package when <lang> is ru and the manifest has it (else two empty lines), then the revoked app versions.
manifest_plan() {
	ucode -e '
import { readfile } from "fs";
function reject(msg) { warn(msg, "\n"); exit(1); }
function has_control(s) { return index(s, "\x00") >= 0 || match(s, /[[:cntrl:]]/); }
function version(v) { return type(v) == "string" && !has_control(v) && match(v, /^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$/); }
function asset(a) {
	return type(a?.sha256) == "string" && !has_control(a.sha256) && match(a.sha256, /^[a-f0-9]{64}$/) && type(a.urls) == "array" && length(a.urls) &&
		!length(filter(a.urls, (u) => type(u) != "string" || has_control(u) ||
			!match(u, /^https:\/\/[^[:space:]\/?#]+\/([^[:space:]?#]*\/)?[a-zA-Z0-9._+-]+\.apk$/)));
}
let m = null;
try { m = json(readfile(ARGV[0])); } catch (e) { reject("release manifest is not valid JSON"); }
let app = m?.app, pkg = app?.assets?.["luci-app-xraywrt"], ru = app?.assets?.["luci-i18n-xraywrt-ru"];
if (m?.schema !== 1) reject("unsupported release manifest schema; use the latest installer");
if (type(m.published) != "int" || m.published <= 0) reject("invalid release manifest");
if (m.channel !== ARGV[3]) reject("release manifest of another update channel");
// No state, an unreadable one or one of another channel is no floor.
let state = null;
try { state = json(readfile(ARGV[2])); } catch (e) {}
if (state?.channel == ARGV[3] && type(state.published) == "int" && m.published < state.published)
	reject("release manifest is older than the last one this router saw");
if (!version(app?.version) || type(app.revoked) != "array" || length(filter(app.revoked, (v) => !version(v))) ||
	app.version in app.revoked || !asset(pkg))
	reject("invalid app release in the manifest");
print(m.published, "\n", app.version, "\n", pkg.sha256, "\n", join(" ", pkg.urls), "\n");
if (ARGV[1] == "ru" && asset(ru)) print(ru.sha256, "\n", join(" ", ru.urls), "\n"); else print("\n\n");
print(join(" ", app.revoked), "\n");
' "$1" "$2" "$UPDATE_STATE" "$CHANNEL"
}

# manifest_fetch <lang>: as update_fetch in update.sh, an accepted manifest of the
# origin (first source) ends the search; otherwise every source is asked and
# the usign-verified manifest with the newest "published" wins; its
# manifest_plan goes to $WORK/plan. No valid manifest: XrayWRT is not installed.
manifest_fetch() {
	local url="" file="$WORK/candidate" keys="${XRAYWRT_UPDATE_KEYS:-$WORK/keys}" published="" best=0 n=0

	[ -n "${XRAYWRT_UPDATE_KEYS:-}" ] || write_keys "$keys" || die "cannot write the update keys"
	for url in $(manifest_sources); do
		n=$((n + 1))
		[ "$n" != 2 ] || [ "$best" = 0 ] || break
		download_file "$url" "$file" --max-filesize 65536 --max-time 10 || continue
		download_file "$url.sig" "$file.sig" --max-filesize 4096 --max-time 10 || continue
		usign -V -q -m "$file" -x "$file.sig" -P "$keys" </dev/null || continue
		manifest_plan "$file" "$1" >"$file.plan" 2>>"$WORK/rejected" || continue
		published="$(sed -n 1p "$file.plan")"
		[ "$published" -gt "$best" ] || continue
		best="$published"
		mv "$file.plan" "$WORK/plan" || die "cannot save the release manifest"
	done
	[ "$best" = 0 ] || return 0
	[ ! -s "$WORK/rejected" ] || die "$(tail -n 1 "$WORK/rejected"); XrayWRT was not installed or updated"
	die "cannot download a verified release manifest; XrayWRT was not installed or updated"
}

# asset_routes <url>...: as github_routes in fetch.sh, all manifest URLs, then
# github.com ones via each GitHub proxy; or only the XRAYWRT_RELEASE_URL copy.
asset_routes() {
	local url="" proxy=""

	if [ -n "$RELEASE_URL" ]; then
		echo "$RELEASE_URL/${1##*/}"
		return 0
	fi
	for url in "$@"; do echo "$url"; done
	for url in "$@"; do
		case "$url" in https://github.com/*) for proxy in $GITHUB_PROXIES; do echo "https://$proxy/$url"; done ;; esac
	done
}

# fetch_asset <out> <sha256> <url>...: every body must match the manifest
# sha256; a mismatching body without a good one aborts; returns 1 when no route served the file.
# The routes get a second round: a short network failure must not end the installation.
fetch_asset() {
	local out="$1" want="$2" name="${3##*/}" round="" route="" host="" bad=0

	shift 2
	for round in 1 2; do
		# As long as curl's own retries spanned on three routes (3 x 7 s).
		[ "$round" = 1 ] || sleep 20
		for route in $(asset_routes "$@"); do
			host="${route#*://}"
			host="${host%%/*}"
			download_file "$route" "$out" --max-filesize 4194304 || continue
			if [ "$(sha256sum "$out" | awk '{ print $1 }')" = "$want" ]; then
				# A mirror is the only route: nothing to name.
				[ "$route" = "$1" ] || [ -n "$RELEASE_URL" ] || log "Downloaded $name via $host"
				return 0
			fi
			rm -f "$out"
			bad=1
			warn "sha256 mismatch for $name from ${host:-$route}"
		done
	done
	[ "$bad" = 0 ] || die "sha256 mismatch for $name; XrayWRT was not installed or updated"
	return 1
}

install_packages() {
	local lang="$1" version="" installed="" ru_sha="" with_ru=0 dep="" missing=""

	for dep in $DEPS; do
		dep_installed "$dep" || missing="${missing:+$missing }$dep"
	done
	if [ -n "$missing" ]; then
		log "Installing dependencies..."
		pkg_update >/dev/null || die "apk update failed"
		# shellcheck disable=SC2086
		pkg_install $missing >/dev/null || die "cannot install dependencies: $missing"
	fi
	check_space

	log "Downloading the latest XrayWRT release..."
	manifest_fetch "$lang"
	version="$(sed -n 2p "$WORK/plan")"
	installed="$(pkg_version "$PKG")"
	# No downgrade (a return to stable keeps the newer beta) unless the manifest revokes the installed version, as in update.sh.
	if [ -n "$installed" ] && [ "$(apk version -t "$installed" "$version")" = '>' ]; then
		case " $(sed -n 7p "$WORK/plan") " in
		*" $installed "*) ;;
		*)
			log "Keeping XrayWRT $installed: newer than the $CHANNEL release $version"
			[ -z "${XRAYWRT_LANGUAGE:-}" ] || warn "XRAYWRT_LANGUAGE is not applied: the installed XrayWRT is kept"
			# The app kept on this channel keeps it.
			OLD_CHANNEL=""
			APP_KEPT=1
			return 0
			;;
		esac
	fi
	ru_sha="$(sed -n 5p "$WORK/plan")"
	# shellcheck disable=SC2046 # manifest URLs have no whitespace
	fetch_asset "$WORK/$PKG.$EXT" "$(sed -n 3p "$WORK/plan")" $(sed -n 4p "$WORK/plan") || die "cannot download $PKG.$EXT"
	if [ "$lang" = ru ]; then
		# shellcheck disable=SC2046
		if [ -n "$ru_sha" ] && fetch_asset "$WORK/$I18N_PKG.$EXT" "$ru_sha" $(sed -n 6p "$WORK/plan"); then
			with_ru=1
		else
			warn "release has no Russian translation package"
		fi
	fi

	# A failing apk add (postinst) can leave the new app installed: keep its channel.
	OLD_CHANNEL=""
	log "Installing $version..."
	# Ctrl+C or a lost SSH session must not leave the marker behind.
	trap '' HUP INT TERM
	pkg_install_file "$WORK/$PKG.$EXT" >/dev/null || {
		# preinst armed the marker for a postinst that did not run.
		rm -f "$SKIP_START_FILE"
		die "package installation failed"
	}
	trap - HUP INT TERM
	if [ "$with_ru" = 1 ]; then
		pkg_install_file "$WORK/$I18N_PKG.$EXT" >/dev/null || err "Russian translation failed to install"
	elif [ "$lang" != ru ] && pkg_installed "$I18N_PKG"; then
		pkg_remove "$I18N_PKG" >/dev/null || true
	fi
}

core_compatible() {
	local version="" comparison=""
	version="$(pkg_version "$CORE_PKG")"
	[ -n "$version" ] && comparison="$(apk version -t "$version" "$MIN_CORE")" || return 1
	case "$comparison" in '=' | '>') return 0 ;; *) return 1 ;; esac
}

# The packages are consistent either way: a service that cannot start is reported, not fatal.
service_warn() {
	local i=0 json=""

	/etc/init.d/xraywrt enabled 2>/dev/null || return 0
	while json="$("$XRAYWRT_BIN" service-state-json 2>/dev/null)"; do
		case "$(printf '%s' "$json" | xraywrt-json get state 2>/dev/null)" in
		starting) [ "$i" -lt 14 ] || return 0 ;; # at most 15 polls
		failed) warn "the XrayWRT service is not running: $(printf '%s' "$json" | xraywrt-json get last_error empty)"; return 0 ;;
		*) return 0 ;;
		esac
		sleep 1
		i=$((i + 1))
	done
}

do_install() {
	local lang="" fresh=1 result="" reason="" before="" after="" core_updated=0

	# A beta router's own check first: a stable release since the consent returns it to stable (update.sh).
	if [ -z "${XRAYWRT_CHANNEL:-}" ] && [ "$(resolve_channel)" = beta ] && pkg_installed "$PKG" && [ -x "$XRAYWRT_BIN" ]; then
		log "Checking for updates..."
		"$XRAYWRT_BIN" update-check >/dev/null 2>&1 || :
	fi
	CHANNEL="$(resolve_channel)" || exit 1
	lang="$(resolve_language)"
	if pkg_installed "$PKG"; then
		fresh=0
		before="$(pkg_version "$PKG")"
	fi
	WORK="$(mktemp -d /tmp/xraywrt-install.XXXXXX)" || die "cannot create a temporary directory"
	# An installed app's core-update below reads the target channel; a fresh router gets it after the app.
	if [ "$fresh" = 0 ]; then
		OLD_CHANNEL="$(XRAYWRT_CHANNEL='' resolve_channel)"
		save_channel || die "cannot save the update channel"
	fi
	# Keep the running service on the old app until its managed core can be updated.
	# An app older than $MANIFEST_APP cannot install that core: the new app does it below.
	if [ "$fresh" = 0 ] && pkg_installed "$CORE_PKG" && [ "$(apk version -t "$before" "$MANIFEST_APP")" != '<' ]; then
		reason="Xray core $MIN_CORE or newer is required"
		if [ -x "$XRAYWRT_BIN" ]; then
			log "Updating the Xray core..."
			# A core that already meets MIN_CORE goes on: the new app's core-update below retries.
			result="$("$XRAYWRT_BIN" core-update)" && core_updated=1 || reason="Xray core update failed"
			# Another update holds the core lock: its app and core steps would race this install.
			case "$result" in *core_busy*) die "another XrayWRT update is running; XrayWRT was not updated" ;; esac
		fi
		core_compatible || die "$reason; XrayWRT was not updated"
	fi
	install_packages "$lang"
	# Before the core step: its updater reads the same channel.
	[ "$fresh" = 0 ] || save_channel || die "cannot save the update channel"

	# The default core source is the core package: install it, or update it.
	if [ ! -x "$CORE" ] || [ "$core_updated" = 0 ]; then
		log "Installing the Xray core..."
		# stdout is the JSON; the backend's own "Error: ..." line stays on stderr.
		result="$("$XRAYWRT_BIN" core-update)" || {
			reason="$(printf '%s' "$result" | xraywrt-json get error empty 2>/dev/null)" || reason=""
			case "$reason" in
			*"[E:core_arch|"*)
				# Spec 12: the package stays, the service stays disabled.
				log ""
				log "XrayWRT is installed, but the core is not available for this router."
				log "No alternate core is supported. Install a trusted xraywrt-core package for this architecture with: apk add --allow-untrusted xraywrt-core_*.apk, then enable the service."
				return 0
				;;
			esac
			die "Xray core installation failed${reason:+: $reason}; retry from LuCI → Services → XrayWRT"
		}
	fi
	if pkg_installed "$CORE_PKG" && ! core_compatible; then
		die "XrayWRT is installed, but Xray core $MIN_CORE or newer is required; the service was not enabled"
	fi
	log ""
	if [ "$fresh" = 1 ]; then
		/etc/init.d/xraywrt enable
		# Settings of an earlier installation are kept.
		if [ -n "$(uci -q get xraywrt.settings.subscription 2>/dev/null)" ]; then reason="press Start"; else reason="connect your subscription"; fi
		log "XrayWRT is installed. Open your router’s settings page in a browser, then Services → XrayWRT, and $reason."
	else
		after="$(pkg_version "$PKG")"
		if [ "$APP_KEPT" = 1 ]; then
			log "XrayWRT $after is kept."
		elif [ -n "$before" ] && [ -n "$after" ] && [ "$before" != "$after" ]; then
			log "XrayWRT is updated."
		else
			log "XrayWRT is reinstalled (version unchanged)."
		fi
		service_warn
	fi
}

do_remove() {
	local removed=0

	log "Removing XrayWRT..."
	if pkg_installed "$I18N_PKG"; then
		pkg_remove "$I18N_PKG" >/dev/null
		removed=1
	fi
	if pkg_installed "$PKG"; then
		pkg_remove "$PKG" >/dev/null
		removed=1
	fi
	# After the app: its prerm stops the service that runs this core.
	if pkg_installed "$CORE_PKG"; then
		pkg_remove "$CORE_PKG" >/dev/null
		removed=1
	fi
	if [ "$removed" = 1 ]; then
		log "XrayWRT and the Xray core are removed. Your configs stay in /opt/xraywrt."
	else
		log "XrayWRT is not installed."
	fi
}

main() {
	local action=""

	check_platform
	trap cleanup EXIT
	action="$(resolve_action)" || exit 1
	case "$action" in
	install) do_install ;;
	remove) do_remove ;;
	esac
}

main "$@"
