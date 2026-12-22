#!/bin/ash

# Package-manager adapter for apk (OpenWrt 25.12+).
# install.sh carries a verbatim copy of the functions both need (tests/test_pkg.sh checks parity).

# Read names directly: no package-manager process or per-package queries.
pkg_installed_names() {
	[ -f /lib/apk/db/installed ] || return 0
	awk '/^P:/ { print substr($0, 3) }' /lib/apk/db/installed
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

pkg_space_error() {
	case "$1" in
	*'No space left on device'*|*ENOSPC*) return 0 ;;
	*) return 1 ;;
	esac
}

# Another apk process held the package database for the whole wait: nothing was changed.
pkg_busy_error() {
	# Other reasons after the colon (read-only flash) do not pass by themselves.
	case "$1" in
	*'Unable to lock database: Interrupted'*|*'Unable to lock database: Resource temporarily unavailable'*) return 0 ;;
	*) return 1 ;;
	esac
}

pkg_remove() {
	apk del --wait 60 "$@"
}

# pkg_file_installed_size <path>: installed-size of a package file's metadata.
pkg_file_installed_size() {
	apk adbdump "$1" 2>/dev/null | awk '$1 == "installed-size:" { print $2; exit }'
}

# Unpack only the payload for candidate tests, without installation or scripts.
pkg_file_extract() {
	apk extract --allow-untrusted --destination "$2" "$1"
}

# Check the package name and exact revision, not just the binary version.
pkg_file_matches() {
	local meta=""
	meta="$(apk adbdump "$1" 2>/dev/null | awk '$1 == "name:" { n = $2 } $1 == "version:" { print n, $2; exit }')"
	[ "$meta" = "$2 $3" ]
}
