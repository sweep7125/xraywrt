#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

backend="$tmpdir/backend"
cat >"$backend" <<'B'
#!/bin/sh
echo "backend $*"
B
chmod +x "$backend"
read_cli="$ROOT_DIR/rootfs/usr/bin/xraywrt-read"

assert_eq "backend status-json" "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" status-json)" "read command passes"
for bad in "select-proxy a b" "save-config /tmp/x" "read-config" "read-config /tmp/xraywrt-config.abc" "read-config /etc/hosts" "status-json extra" "core-update" "profile-json x" "lists-json x" "geodata-update --name x.dat" "geodata-update --file /tmp/x --name ../x.dat"; do
	# shellcheck disable=SC2086
	if XRAYWRT_BACKEND="$backend" sh "$read_cli" $bad >/dev/null 2>&1; then
		fail "read wrapper must reject: $bad"
	fi
done
pass "read wrapper rejects writes"

out="$(sh "$ROOT_DIR/rootfs/usr/bin/xraywrt" bogus 2>&1 || true)"
[[ "$out" == *"Usage: xraywrt"* ]] || fail "usage on unknown command: $out"
pass "cli usage"

assert_eq 'backend profile-json' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" profile-json)" "profile-json read wrapper"
assert_eq 'backend profile-json --compact' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" profile-json --compact)" "compact profile passes read ACL wrapper"
assert_false 'read wrapper rejects additional compact arguments' env XRAYWRT_BACKEND="$backend" sh "$read_cli" profile-json --compact extra
# A14.1: the Overview profile list is a read; config-check runs the core (write ACL).
assert_eq 'backend profiles' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" profiles)" "profiles read wrapper"
assert_false 'read wrapper rejects profiles arguments' env XRAYWRT_BACKEND="$backend" sh "$read_cli" profiles x
# The subscription link is a credential: the read wrapper always asks for the masked form.
assert_eq 'backend subscription-json --mask' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" subscription-json)" 'read wrapper masks the subscription link'
assert_false 'read wrapper rejects subscription-json arguments' env XRAYWRT_BACKEND="$backend" sh "$read_cli" subscription-json x
assert_false 'read wrapper rejects config-check' env XRAYWRT_BACKEND="$backend" sh "$read_cli" config-check
# Execute dispatch of the real CLI, not a duplicated case.
xraywrt_cli_copy >"$tmpdir/cli.sh"
export XRAYWRT_LIB_DIR
for alias in add-subscription use-subscription delete-subscription update-lists geodata-update recover; do
 assert_false "no standalone $alias" grep -q "^$alias)" "$tmpdir/cli.sh"
done
sed '/^case "$cmd" in/i profile_json() { printf "profile:%s\\n" "$*"; }' "$tmpdir/cli.sh" >"$tmpdir/profile-cli.sh"
assert_eq 'profile:--compact' "$(sh "$tmpdir/profile-cli.sh" profile-json --compact)" 'compact profile reaches backend'
assert_eq 'profile:' "$(sh "$tmpdir/profile-cli.sh" profile-json)" 'default profile unchanged'
assert_false 'backend rejects unknown profile argument' sh "$tmpdir/profile-cli.sh" profile-json --other >/dev/null 2>&1
assert_false 'backend rejects extra compact arguments' sh "$tmpdir/profile-cli.sh" profile-json --compact extra >/dev/null 2>&1
for n in 1 2 3 4; do printf '%s\n' "$n" >"$tmpdir/list$n"; done
# The real CLI argument boundary is exercised with a harmless apply stub.
sed -i '/^case "$cmd" in/i lists_apply() { local IFS=:; printf "lists:%s\\n" "$*"; }' "$tmpdir/cli.sh"
assert_eq "lists:$tmpdir/list1:$tmpdir/list2:$tmpdir/list3" "$(sh "$tmpdir/cli.sh" apply-lists "$tmpdir/list1" "$tmpdir/list2" "$tmpdir/list3")" "three list CLI args"
assert_false "two lists rejected" sh "$tmpdir/cli.sh" apply-lists a b >/dev/null 2>&1
assert_false "four lists rejected" sh "$tmpdir/cli.sh" apply-lists a b c d >/dev/null 2>&1
sed -i '/^case "$cmd" in/i subscription_update() { printf "update:%s\\n" "$1"; }' "$tmpdir/cli.sh"
assert_eq 'update:https://new.example/sub' "$(sh "$tmpdir/cli.sh" update-subscription https://new.example/sub)" 'update URL forwarded'
assert_false 'extra update args rejected' sh "$tmpdir/cli.sh" update-subscription a b >/dev/null 2>&1
pass 'optional subscription URL CLI boundary'

# polish: read wrapper
(
 set -e
 assert_eq 'backend runtime-config' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" runtime-config)" 'read wrapper allows runtime-config'
 assert_false 'read wrapper rejects runtime-config arguments' env XRAYWRT_BACKEND="$backend" sh "$read_cli" runtime-config x >/dev/null 2>&1
)
pass 'runtime-config read wrapper'

# polish: runtime-config usage
(
 set -e
 read_usage="$(sh "$read_cli" 2>&1 || true)"
 [[ "$read_usage" == *runtime-config* ]] || fail 'read wrapper usage lists runtime-config'
 backend_usage="$(sh "$tmpdir/cli.sh" 2>&1 || true)"
 [[ "$backend_usage" == *runtime-config* ]] || fail 'backend usage lists runtime-config'
)
pass 'runtime-config usage'

# polish: runtime-config backend dispatch
(
 set -e
 sed '/^case "$cmd" in/i runtime_config_json() { echo runtime-config-dispatched; }' "$tmpdir/cli.sh" >"$tmpdir/runtime-cli.sh"
 assert_eq runtime-config-dispatched "$(sh "$tmpdir/runtime-cli.sh" runtime-config)" 'runtime-config backend dispatch'
 assert_false 'runtime-config backend rejects arguments' sh "$tmpdir/runtime-cli.sh" runtime-config x >/dev/null 2>&1
)
pass 'runtime-config backend dispatch'

xraywrt_cli_copy >"$tmpdir/core-cli.sh"
export CORE_STATE_DIR="$tmpdir/core-state"
mkdir -p "$CORE_STATE_DIR"
sed -i '/^cmd=/i PKG_STATE_DIR="$CORE_STATE_DIR"' "$tmpdir/core-cli.sh"
# polish: core update busy
(
 set -e
 start_runtime_lock_holder "$CORE_STATE_DIR/core.flock" "$tmpdir/core-holder.ready"
 core_holder=$LOCK_HOLDER_PID
 trap 'kill "$core_holder" 2>/dev/null; wait "$core_holder" 2>/dev/null || true' EXIT
 busy_rc=0
 busy_out="$(UPDATED=true UPDATE_RC=0 RUNNING=0 RESTART_RC=0 EXPECT_RESTART=0 sh "$tmpdir/core-cli.sh" core-update 2>"$tmpdir/core-busy.err")" || busy_rc=$?
 assert_eq 1 "$busy_rc" 'core update busy status'
 assert_eq 'Another core update is running [E:core_busy]' "$(jq -r .error <<<"$busy_out")" 'core update busy error'
 assert_eq false "$(jq -r .updated <<<"$busy_out")" 'busy update does not update'
 assert_eq false "$(jq -r .restarted <<<"$busy_out")" 'busy update does not restart'
 assert_file_contains "$tmpdir/core-busy.err" 'Error: Another core update is running' 'busy stderr'
)
pass 'core update busy'

assert_eq 'backend lists-json' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" lists-json)" 'lists-json read wrapper'
sed -i '/^case "$cmd" in/i lists_json() { echo lists-json; }' "$tmpdir/cli.sh"
assert_eq lists-json "$(sh "$tmpdir/cli.sh" lists-json)" 'lists-json CLI dispatch'
assert_false 'lists-json backend extra args rejected' sh "$tmpdir/cli.sh" lists-json x >/dev/null 2>&1
assert_eq 'lists:-:/tmp/xraywrt-policy-list.a:-' "$(sh "$tmpdir/cli.sh" apply-lists - /tmp/xraywrt-policy-list.a -)" 'CLI forwards unchanged sentinels'
pass 'lists-json and partial apply CLI boundary'

assert_eq 'backend job-status' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" job-status)" 'active job read wrapper'
assert_eq 'backend job-status 123-456' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" job-status 123-456)" 'specific job read wrapper'
for bad in 'job-start update-lists' 'job-run 1-2 update-lists' 'job-status ../x' 'job-status 1-2 x' 'job-status 1-x'; do
 # shellcheck disable=SC2086
 assert_false "read wrapper rejects $bad" env XRAYWRT_BACKEND="$backend" sh "$read_cli" $bad >/dev/null 2>&1
done
sed -i '/^case "$cmd" in/i job_start() { printf "job-start:%s\\n" "$*"; }; job_status() { printf "job-status:%s\\n" "$*"; }; job_run() { printf "job-run:%s\\n" "$*"; }' "$tmpdir/cli.sh"
assert_eq 'job-start:update-lists' "$(sh "$tmpdir/cli.sh" job-start update-lists)" 'job-start CLI dispatch'
assert_eq 'job-status:1-2' "$(sh "$tmpdir/cli.sh" job-status 1-2)" 'job-status CLI dispatch'
assert_eq 'job-run:1-2 service stop' "$(sh "$tmpdir/cli.sh" job-run 1-2 service stop)" 'internal job-run CLI dispatch'
pass 'job CLI boundary'

# Exercise real config locking and CLI dispatch with harmless config operations.
xraywrt_cli_copy >"$tmpdir/config-cli.sh"
sed '/^cmd=/,$d' "$tmpdir/config-cli.sh" >"$tmpdir/config-prefix.sh"
cat >>"$tmpdir/config-prefix.sh" <<'STUBS'
. "$XRAYWRT_LIB_DIR/config.sh"
settings_load() { echo settings >>"$CONFIG_ORDER"; }
with_lock() { echo lock >>"$CONFIG_ORDER"; "$@"; }
config_save() { printf 'save:%s\n' "$1" >>"$CONFIG_ORDER"; return "${CONFIG_RC:-0}"; }
config_restore() { echo restore >>"$CONFIG_ORDER"; return "${CONFIG_RC:-0}"; }
STUBS
sed -n '/^cmd=/,$p' "$tmpdir/config-cli.sh" >>"$tmpdir/config-prefix.sh"
mv "$tmpdir/config-prefix.sh" "$tmpdir/config-cli.sh"
export CONFIG_ORDER="$tmpdir/config-order"
: >"$CONFIG_ORDER"
sh "$tmpdir/config-cli.sh" restore-config
# No API wait any more (spec 9.4): config operations go straight to the lock.
assert_eq $'lock\nrestore' "$(cat "$CONFIG_ORDER")" 'cli restore runs under the lock'
pass 'cli restore runs under the lock'
: >"$CONFIG_ORDER"
sh "$tmpdir/config-cli.sh" save-config /tmp/xraywrt-config.test
assert_eq $'lock\nsave:/tmp/xraywrt-config.test' "$(cat "$CONFIG_ORDER")" 'cli save runs under the lock'
for op in save-config restore-config; do
 rc=0
 set -- "$op"
 [ "$op" != save-config ] || set -- "$@" /tmp/xraywrt-config.test
 CONFIG_RC=7 sh "$tmpdir/config-cli.sh" "$@" || rc=$?
 assert_eq 7 "$rc" "$op returns locked operation status"
done
pass 'config CLI lock and return status'

# core-update CLI (spec 4.3): options pass unchanged through the real lock wrapper.
sed '/^case "$cmd" in/i package_update() { shift; for a; do command printf "[%s]" "$a"; done >"$CORE_STATE_DIR/file-args"; echo '\''{"updated":false,"version":"1.2.3","error":null}'\''; }' "$tmpdir/core-cli.sh" >"$tmpdir/offline-cli.sh"
forwarded() {
 : >"$CORE_STATE_DIR/file-args"
 EXPECT_RESTART=0 sh "$tmpdir/offline-cli.sh" core-update "$@" >/dev/null || fail "core-update $* rejected"
 cat "$CORE_STATE_DIR/file-args"
}
assert_eq '' "$(forwarded)" 'no options: XrayWRT core package'
assert_false 'removed channel option rejected' sh "$tmpdir/offline-cli.sh" core-update --channel Jolymmiles/Xray-core >/dev/null 2>&1
assert_eq '[--no-rollback]' "$(forwarded --no-rollback)" 'no-rollback forwarded'
assert_false 'removed channel with no-rollback rejected' sh "$tmpdir/offline-cli.sh" core-update --channel a/b --no-rollback >/dev/null 2>&1
for args in '--file /tmp/xray' '--file' '--channel' '--unknown path' '--no-rollback --file /tmp/xray' 'path' '--no-rollback --no-rollback' '--channel a/b --channel c/d'; do
 # shellcheck disable=SC2086
 assert_false "invalid core arguments rejected: $args" sh "$tmpdir/offline-cli.sh" core-update $args >/dev/null 2>&1
done
assert_false 'empty channel rejected' sh "$tmpdir/offline-cli.sh" core-update --channel '' >/dev/null 2>&1
acl="$ROOT_DIR/rootfs/usr/share/rpcd/acl.d/luci-app-xraywrt.json"
assert_eq 'null' "$(jq -c '."luci-app-xraywrt".write.file["/tmp/xraywrt-core.*"] // null' "$acl")" 'no ACL to upload a core file'
pass 'core-update CLI options'

# update-check: real dispatch, no arguments, not in the read wrapper (network + core.flock).
sed '/^case "$cmd" in/i package_update() { echo "check:$1"; }' "$tmpdir/core-cli.sh" >"$tmpdir/check-cli.sh"
assert_eq 'check:update-check' "$(sh "$tmpdir/check-cli.sh" update-check)" 'update-check dispatch'
assert_false 'update-check rejects arguments' sh "$tmpdir/check-cli.sh" update-check x >/dev/null 2>&1
assert_false 'read wrapper rejects update-check' env XRAYWRT_BACKEND="$backend" sh "$read_cli" update-check >/dev/null 2>&1
usage="$(sh "$tmpdir/cli.sh" 2>&1 || true)"
[[ "$usage" == *'core-update [--no-rollback]'* && "$usage" == *update-check* ]] || fail "usage lists core commands: $usage"
pass 'update-check CLI'

# B3: read-only list, state-changing override under the existing runtime lock.
assert_eq 'backend balancers' "$(XRAYWRT_BACKEND="$backend" sh "$read_cli" balancers)" 'balancers read wrapper'
assert_false 'read wrapper denies balancer-set' env XRAYWRT_BACKEND="$backend" sh "$read_cli" balancer-set main node-a
sed '/^case "$cmd" in/i balancers_json() { echo listed; }; balancer_set() { printf "set:%s:%s\\n" "$1" "$2"; }; with_lock() { printf "locked:"; "$@"; }' "$tmpdir/cli.sh" >"$tmpdir/balancer-cli.sh"
assert_eq listed "$(sh "$tmpdir/balancer-cli.sh" balancers)" 'balancers dispatch'
assert_eq 'locked:set:main:' "$(sh "$tmpdir/balancer-cli.sh" balancer-set main '')" 'empty target preserved under lock'
assert_false 'set needs target argument' sh "$tmpdir/balancer-cli.sh" balancer-set main
assert_false 'list has no arguments' sh "$tmpdir/balancer-cli.sh" balancers extra
pass 'balancer CLI boundary'

sh "$tmpdir/offline-cli.sh" core-update --channel a/b >"$tmpdir/channel.out" 2>&1 && fail 'removed channel accepted'

# Exercise the real auto-update dispatcher with controlled discovery outcomes.
xraywrt_cli_copy >"$tmpdir/auto-cli.sh"
sed -i '/^case "$cmd" in/i\
settings_load() { LISTS_INTERVAL="$TEST_INTERVAL"; }\
subscription_due() { [ "$TEST_SUB_DUE" = 1 ]; }\
lists_urls() { echo called >>"$TEST_CALLS"; printf "%s\\n" "$TEST_URLS"; return "$TEST_URL_RC"; }\
packages_due() { printf "%s" "$TEST_PACKAGES"; }\
job_start() { echo "$1" >>"$TEST_JOBS"; }' "$tmpdir/auto-cli.sh"
export TEST_CALLS="$tmpdir/auto-calls" TEST_JOBS="$tmpdir/auto-jobs"
export TEST_PACKAGES='' TEST_INTERVAL=1 TEST_SUB_DUE=0 TEST_URLS='https://partial.example/list' TEST_URL_RC=1
assert_false 'auto-update reports failed URL discovery' sh "$tmpdir/auto-cli.sh" auto-update
assert_false 'failed discovery does not start a job' test -e "$TEST_JOBS"
TEST_PACKAGES=update-check sh "$tmpdir/auto-cli.sh" auto-update
assert_eq auto-update "$(cat "$TEST_JOBS")" 'failed discovery does not hold back due package work'
rm -f "$TEST_JOBS"
export TEST_URLS='' TEST_URL_RC=0
sh "$tmpdir/auto-cli.sh" auto-update
assert_false 'empty URL set does not start a job' test -e "$TEST_JOBS"
export TEST_URLS='https://example.test/list'
sh "$tmpdir/auto-cli.sh" auto-update
assert_eq auto-update "$(cat "$TEST_JOBS")" 'nonempty URL set starts a job'
rm -f "$TEST_CALLS" "$TEST_JOBS"
export TEST_INTERVAL=0 TEST_URL_RC=1
sh "$tmpdir/auto-cli.sh" auto-update
assert_false 'disabled interval skips URL discovery' test -e "$TEST_CALLS"
assert_false 'disabled interval starts no job' test -e "$TEST_JOBS"
export TEST_INTERVAL=1 TEST_SUB_DUE=1
sh "$tmpdir/auto-cli.sh" auto-update
assert_false 'due subscription skips URL discovery' test -e "$TEST_CALLS"
assert_eq auto-update "$(cat "$TEST_JOBS")" 'due subscription starts a job independently'
pass 'auto-update CLI preserves discovery errors and independent schedules'
