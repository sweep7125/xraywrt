#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh settings.sh xray-config.sh lists.sh dns.sh migration.sh
setup_runtime_paths "$tmpdir"
XRAY_DIR="$tmpdir/xray"
XRAY_CONFIG="$XRAY_DIR/config.json"
DNS_AUTO_RESOLVFILE="$tmpdir/resolv.auto"
ROUTE_STATE_FILE="$PKG_STATE_DIR/route.state"
CRON_FILE="$tmpdir/crontab"
setup_list_paths "$tmpdir"
mkdir -p "$XRAY_DIR" "$LIST_DIR"
printf 'nameserver 192.0.2.53\n' >"$DNS_AUTO_RESOLVFILE"
# Observe the retained generation boundary without generating random settings.
settings_ensure_generated() {
 echo generated >>"$tmpdir/generated.calls"
}
uci() {
 case " $* " in *' commit '*) echo commit >>"$tmpdir/commit.calls" ;; esac
 # Real uci fails when the option to delete is absent: the migration must not stop there.
 case " $* " in *' delete xraywrt.settings.dns_raw_upstream '*) command uci "$@"; return 1 ;; esac
 # The fake has no staging: the option is absent in the committed file or not.
 case " $* " in *' changes '*) echo changed; return ;; esac
 command uci "$@"
}
subscription_ids() { :; }

(
 subscription_ids() { echo parked; }
 for opt in bypass_ntp bypass_subscription_dns netbird_proxy netbird_mark netbird_interface; do
  fake_uci_set "xraywrt.settings.$opt" 1
 done
 fake_uci_set xraywrt.parked.mode direct-first
 fake_uci_set xraywrt.settings.mode proxy-first
 fake_uci_set xraywrt.parked.bypass_ntp 1
 fake_uci_set xraywrt.settings.disable_quic 0
 fake_uci_set xraywrt.settings.block_client_ipv6 1
 fake_uci_set xraywrt.settings.provider_override 'disable_quic dns_forward_other_types block_client_ipv6'
 fake_uci_set xraywrt.parked.block_client_ipv6 0
 fake_uci_set xraywrt.parked.disable_quic 1
 fake_uci_set xraywrt.parked.provider_override 'block_https_svcb block_client_ipv6 disable_quic bypass_ntp'
 migrate
 for opt in bypass_ntp bypass_subscription_dns netbird_proxy netbird_mark netbird_interface; do
  assert_false "obsolete $opt removed" uci -q get "xraywrt.settings.$opt"
 done
 assert_eq core:fake-ip "$(uci_get mode):$(uci get xraywrt.parked.mode)" 'active and parked modes migrated'
 assert_false 'parked obsolete setting removed' uci -q get xraywrt.parked.bypass_ntp
 assert_eq ':1:block_client_ipv6' "$(uci_get disable_quic):$(uci_get block_client_ipv6):$(uci_get provider_override)" 'only active old defaults and obsolete overrides removed'
 assert_false 'parked old IPv6 default removed' uci -q get xraywrt.parked.block_client_ipv6
 assert_eq '1:disable_quic mode' "$(uci get xraywrt.parked.disable_quic):$(uci get xraywrt.parked.provider_override)" 'parked explicit value retained'
 fake_uci_set xraywrt.parked.block_client_ipv6 0
 fake_uci_set xraywrt.settings.disable_quic 0
 migrate
 assert_eq '0:0' "$(uci_get disable_quic):$(uci get xraywrt.parked.block_client_ipv6)" 'later explicit off survives upgrades'
)
fake_uci_reset
(
 subscription_ids() { echo parked; }
 fake_uci_set xraywrt.settings.provider_defaults_migrated 1
 fake_uci_set xraywrt.settings.dns_hijack 0
 fake_uci_set xraywrt.settings.provider_override 'dns_hijack disable_quic'
 fake_uci_set xraywrt.parked.dns_hijack 0
 migrate
 assert_eq ':disable_quic' "$(uci_get dns_hijack):$(uci_get provider_override)" 'old DNS default and override cleared independently of earlier migrations'
 assert_false 'parked DNS default cleared' uci -q get xraywrt.parked.dns_hijack
 fake_uci_set xraywrt.parked.dns_hijack 0
 migrate
 assert_eq 0 "$(uci get xraywrt.parked.dns_hijack)" 'parked DNS opt-out survives later upgrades'
)
fake_uci_reset
rm -f "$tmpdir/commit.calls" "$tmpdir/generated.calls"
migrate
assert_eq '::::' "$(uci_get dns_hijack):$(uci_get disable_quic):$(uci_get netbird_proxy):$(uci_get bypass_ntp):$(uci_get bypass_subscription_dns)" 'obsolete flags stay unset'
assert_eq 0 "$(uci_get lists_interval)" 'lists_interval empty becomes 0'
assert_eq warning "$(uci_get core_log_level)" 'core_log_level empty becomes warning'
assert_eq '' "$(uci_get geodata_cron)" 'no old cron field'
fake_uci_set xraywrt.settings.subscription_auto_update 0
fake_uci_set xraywrt.settings.geodata_cron '0 5 * * *'
migrate_settings
assert_eq never "$(uci_get subscription_interval)" 'manual subscription stays manual'
assert_eq '' "$(uci_get geodata_cron)" 'legacy geodata cron removed'
assert_eq ':core:' "$(uci_get dns_forward_other_types):$(uci_get mode):$(uci_get block_https_svcb)" 'new options filled'
assert_eq '' "$(uci_get dns_raw_upstream)" 'DNS options stay empty: no public resolvers'
assert_eq $'commit\ncommit' "$(cat "$tmpdir/commit.calls")" 'migrate commits retained defaults'
assert_eq generated "$(cat "$tmpdir/generated.calls")" 'migrate ensures generated settings'
pass 'obsolete flags stay unset; lists_interval empty becomes 0'

fake_uci_set xraywrt.settings.dns_hijack 0
fake_uci_set xraywrt.settings.disable_quic 0
fake_uci_set xraywrt.settings.lists_interval 24
fake_uci_set xraywrt.settings.core_log_level debug
fake_uci_set xraywrt.settings.geodata_interval weekly
before="$(cat "$FAKE_UCI_DB")"
migrate
assert_eq "$before" "$(cat "$FAKE_UCI_DB")" 'existing Traffic flags and lists_interval kept'
fake_uci_set xraywrt.settings.lists_interval 0
migrate
assert_eq 0 "$(uci_get lists_interval)" 'existing disabled lists_interval kept'
pass 'existing flags and lists_interval kept'

echo 'proxy-ip http://10.0.0.1/old' >"$PROFILE_FILE"
migrate
assert_false 'profile from an older version removed' test -e "$PROFILE_FILE"
pass 'migrate drops the old provider profile'

mkdir -p "$XRAY_DIR"
jq '.xraywrt = {"block-client-ipv6": true}' "$ROOT_DIR/tests/fixtures/xray/src/single.json" >"$XRAY_CONFIG"
printf 'mode core\nignored block-client-ipv6\n' >"$PROFILE_FILE"
uci delete xraywrt.settings.block_client_ipv6 2>/dev/null || true
migrate
assert_false 'stale profile ignoring the new key removed' test -e "$PROFILE_FILE"
settings_load
assert_file_contains "$PROFILE_FILE" 'set block_client_ipv6 1' 'profile rebuilt with the provider key'
assert_eq 1 "$BLOCK_CLIENT_IPV6" 'rebuilt profile applies the provider key'
assert_false 'migration writes no client IPv6 option' uci -q get xraywrt.settings.block_client_ipv6
cp "$ROOT_DIR/tests/fixtures/xray/src/single.json" "$XRAY_CONFIG"
rm -f "$PROFILE_FILE"
settings_load
assert_eq 1 "$BLOCK_CLIENT_IPV6" 'absent option defaults on'
rm -f "$XRAY_CONFIG" "$PROFILE_FILE"
pass 'migrate rebuilds the profile for block-client-ipv6'

# polish: removed migrations
assert_true 'removed migrations' absent -rE 'migrate_(dns_uci|route_07|list_suffix|cron|list_headers)|OLD_DNS_BACKUP_FILE|OLD_SUBSCRIPTION_OPTIONS|dns.backup' "$ROOT_DIR/rootfs"
pass 'removed migrations'

assert_true 'no MihoWRT clean-up in the migration' absent -E 'mihomo_log_level|dashboard|runtime\.lock' "$ROOT_DIR/rootfs/usr/lib/xraywrt/migration.sh"

for opt in dns_forward_other_types block_https_svcb dns_raw_lost dns_raw_upstream dns_raw_via; do
 fake_uci_set "xraywrt.settings.$opt" 1
 migrate
 assert_false "$opt removed" uci -q get "xraywrt.settings.$opt"
done
pass 'obsolete DNS settings removed'

# B3 / spec 16: empty list needs no placeholder; existing overrides survive upgrades.
assert_eq '' "$(settings_balancer_overrides)" 'no saved overrides by default'
fake_uci_set xraywrt.settings.balancer_override "'main=node-a' 'backup=node-b'"
migrate
assert_eq $'main=node-a\nbackup=node-b' "$(settings_balancer_overrides)" 'migration preserves balancer overrides'
pass 'balancer override migration'

# UX 6.1a: preserve an explicit old fake-ip choice, once.
assert_eq '' "$(uci_get provider_override)" 'core needs no mode override'
uci_set mode direct-first
uci add_list xraywrt.settings.provider_override=disable_quic
migrate
assert_eq 'disable_quic mode' "$(uci_get provider_override)" 'fake-ip migrated to override'
before="$(cat "$FAKE_UCI_DB")"
migrate
assert_eq "$before" "$(cat "$FAKE_UCI_DB")" 'mode migration idempotent'
uci -q del_list xraywrt.settings.provider_override=mode
migrate
assert_eq disable_quic "$(uci_get provider_override)" 'a later choice to follow the provider survives upgrade'
pass 'legacy mode migration'

# One example per generation of published settings: what is saved, and what it must become.
# s1 is the active subscription, s2 a parked one with its own settings.
subscription_ids() { echo s1; echo s2; }
example() {
 local section="" opt=""
 fake_uci_reset
 case "$1" in
 v0.1.0) set -- mode=proxy-first disable_quic=1 dns_hijack=1 bypass_ntp=1 bypass_subscription_dns=1 block_client_ipv6=0 \
   dns_forward_other_types=0 lists_interval=24 core_log_level=warning dns_raw_upstream=1.1.1.1 dns_raw_via=proxy dns_raw_lost=proxy ;;
 v0.1.10) set -- mode=direct-first discord_voice=0 disable_quic=0 dns_hijack=0 bypass_ntp=0 bypass_subscription_dns=0 block_client_ipv6=0 \
   dns_forward_other_types=1 block_https_svcb=0 lists_interval=0 core_log_level=debug provider_override='dns_hijack disable_quic bypass_ntp core_log_level' ;;
 v0.2) set -- mode=fake-ip discord_voice=1 disable_quic=0 dns_hijack=0 block_client_ipv6=0 lists_interval=12 core_log_level=error \
   subscription_interval=never provider_override='mode dns_hijack' ;;
 esac
 for section in settings s2; do
  for opt in "$@"; do fake_uci_set "xraywrt.$section.${opt%%=*}" "${opt#*=}"; done
 done
 case "$1" in
 mode=fake-ip)
  for opt in provider_defaults_migrated dns_hijack_migrated update_default_migrated; do fake_uci_set "xraywrt.settings.$opt" 1; done
  ;;
 *)
  fake_uci_set xraywrt.settings.netbird_proxy 0
  fake_uci_set xraywrt.settings.geodata_cron '0 5 * * *'
  fake_uci_set xraywrt.settings.subscription_auto_update 1
  ;;
 esac
}
result() { # <section>
 sed -n "s/^xraywrt\\.$1\\.//p" "$FAKE_UCI_DB" | sort | tr '\n' ' '
}
expect() { # <version> <settings> <s2>
 assert_eq "$2" "$(result settings)" "$1: settings"
 assert_eq "$3" "$(result s2)" "$1: a parked subscription"
}
example v0.1.0
migrate
expect v0.1.0 \
 'core_log_level=warning disable_quic=1 dns_hijack=1 dns_hijack_migrated=1 lists_interval=24 mode=core provider_defaults_migrated=1 subscription_interval=provider update_default_migrated=1 ' \
 'core_log_level=warning disable_quic=1 dns_hijack=1 lists_interval=24 mode=core '
v0110_settings='core_log_level=debug discord_voice=0 dns_hijack_migrated=1 lists_interval=0 mode=fake-ip provider_defaults_migrated=1 provider_override=core_log_level mode subscription_interval=provider update_default_migrated=1 '
v0110_s2='core_log_level=debug discord_voice=0 lists_interval=0 mode=fake-ip provider_override=core_log_level mode '
example v0.1.10
migrate
expect v0.1.10 "$v0110_settings" "$v0110_s2"
migrate
expect 'v0.1.10 twice' "$v0110_settings" "$v0110_s2"
example v0.2
before="$(sort "$FAKE_UCI_DB")"
migrate
assert_eq "$before" "$(sort "$FAKE_UCI_DB")" 'v0.3: nothing to convert'
# 0.2.x shipped "never": it becomes the new default once; every other schedule and a later Never stay.
for schedule in never: daily:daily 3days:3days weekly:weekly; do
 example v0.2
 uci delete xraywrt.settings.update_default_migrated
 fake_uci_set xraywrt.settings.package_update_interval "${schedule%%:*}"
 migrate
 assert_eq "${schedule#*:}" "$(uci_get package_update_interval)" "schedule ${schedule%%:*} of 0.2.x"
done
fake_uci_set xraywrt.settings.package_update_interval never
migrate
assert_eq never "$(uci_get package_update_interval)" 'Never chosen after the change stays'
pass 'settings of the published versions'

# A cut before one uci write; the staged values stay, as after a kill.
for cut in 'del_list xraywrt.settings.provider_override=dns_hijack' 'set xraywrt.s2.mode=fake-ip' 'delete xraywrt.settings.subscription_auto_update' 'set xraywrt.settings.dns_hijack_migrated=1' 'set xraywrt.settings.update_default_migrated=1'; do
 example v0.1.10
 (
  uci() { case " $* " in *" $cut "*) : >"$tmpdir/cut"; exit 1 ;; esac; command uci "$@"; }
  migrate
 ) || :
 assert_true "cut before: $cut" rm "$tmpdir/cut"
 migrate
 expect "cut before: $cut" "$v0110_settings" "$v0110_s2"
done
pass 'an interrupted migration is finished by the next run'

# An old settings backup on the new app: the start converts it, also when it cannot be saved.
load_modules service.sh
subscription_recover() { :; }
runtime_dirs_init() { :; }
cron_update() { :; }
# The build loads the settings.
runtime_config_build() { uci_get mode >"$tmpdir/started"; }
settings_ensure_generated() { uci_commit; }
for commit in 0 1; do
 example v0.1.0
 uci() { case " $* " in *' commit '*) return "$commit" ;; esac; command uci "$@"; }
 service_prepare
 assert_eq core "$(cat "$tmpdir/started")" "an old backup starts (commit fails: $commit)"
done
(
 migrate() { fail 'a normal start migrates nothing'; }
 service_prepare
)
pass 'an old settings backup starts'

# A restored 0.2.x backup has the older marker only: the start converts its 'never' too.
example v0.2
uci delete xraywrt.settings.update_default_migrated
fake_uci_set xraywrt.settings.dns_hijack_migrated 1
fake_uci_set xraywrt.settings.package_update_interval never
uci() { command uci "$@"; }
service_prepare
assert_eq '' "$(uci_get package_update_interval)" "a restored 'never' of 0.2.x goes"
assert_eq 1 "$(uci_get update_default_migrated)" 'the new marker is set'
pass 'a restored 0.2.x backup is converted at start'

# `uci commit` on a full flash succeeds and empties the config: it must not run when the config does not fit.
(
 PKG_CONFIG_FILE="$tmpdir/xraywrt.config"
 PKG_PERSIST_DIR="$tmpdir/persist"
 printf 'config\n' >"$PKG_CONFIG_FILE"
 uci() { case " $* " in *' commit '*) : >"$tmpdir/committed" ;; esac; command uci "$@"; }
 mkdir "$PKG_PERSIST_DIR.space" # cannot be written, also by root
 assert_false 'a config that does not fit is not saved' uci_commit 2>"$tmpdir/commit.err"
 assert_false 'uci commit does not run' test -e "$tmpdir/committed"
 eval "$(module_function migrate_settings)"
 example() { :; }
 uci() { case " $* " in *' commit '*) : >"$tmpdir/committed" ;; *' changes '*) cat "$tmpdir/changes"; return ;; esac; command uci "$@"; }
 : >"$tmpdir/changes"
 assert_true 'nothing to convert: a full flash does not fail the upgrade' migrate_settings
 echo xraywrt.settings.mode=core >"$tmpdir/changes"
 assert_false 'converted settings that do not fit fail' migrate_settings 2>/dev/null
 assert_false 'converted settings that do not fit are not committed' test -e "$tmpdir/committed"
 assert_file_contains "$tmpdir/commit.err" 'Cannot save the settings' 'the reason is named'
 assert_false 'another reason is not a full storage' grep -q storage_full "$tmpdir/commit.err"
 rmdir "$PKG_PERSIST_DIR.space"
 cat() { echo 'cat: write error: No space left on device' >&2; return 1; }
 assert_false 'a full storage is refused' uci_space_check 2>"$tmpdir/space.err"
 unset -f cat
 assert_file_contains "$tmpdir/space.err" '[E:storage_full]' 'a full storage has its own code'
 assert_true 'a config that fits is saved' uci_commit
 assert_true 'uci commit runs' test -e "$tmpdir/committed"
 assert_false 'the copy is removed' test -e "$PKG_PERSIST_DIR.space"
)
pass 'a full flash does not empty the settings'
