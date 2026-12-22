#!/usr/bin/env bash
# lists.sh: a fetched list of My rules may hold sites (lists_site_rows) next to
# addresses. Provider lists stay addresses; nft never sees site rows.

set -euo pipefail

source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

setup_fake_uci "$tmpdir"
load_modules constants.sh helpers.sh validate.sh xray-config.sh lists.sh service.sh
setup_runtime_paths "$tmpdir"
setup_list_paths "$tmpdir"
PKG_TMP_DIR="$tmpdir/tmp"
lists_ensure_files
mkdir -p "$PKG_STATE_DIR"
flag="$PKG_STATE_DIR/lists-sites-changed"

url=https://lists.example.com/mixed.txt
printf 'profile-schema 1\nrules-target proxy\n' >"$PROFILE_FILE"
printf '%s proxy\n' "$url" >"$RULES_FILE"
cache="$(lists_cache_file "$url")"
http_fetch() { cp "$tmpdir/body" "$2"; }
# The core checks new regexp rows (lists_regexps_check); every call is logged.
xray_test_bin 'regexp rows checked by the core' || XRAY_TEST_BIN=true
XRAY_BIN="$tmpdir/xray"
printf '#!/bin/sh\necho "$*" >>"%s/core-calls"\nexec %s "$@"\n' "$tmpdir" "$XRAY_TEST_BIN" >"$XRAY_BIN"
chmod +x "$XRAY_BIN"

cat >"$tmpdir/body" <<'L'
# sites and addresses
1.1.1.1
  Example.COM  
domain:a.example # comment
full:www.b.example
keyword:video
regexp:^cdn[0-9]+\.example$
2001:db8::/32
2001:db8::1;443
;443
geosite:youtube
ext:custom.dat:tag
https://other.example/list.txt
dotless
domain:dotless
c.example;443
keyword:a;443
1.2.3.4-1.2.3.9
0.0.0.0 hosts.example
||ads.example^
server=/d.example/1.2.3.4
Not Found
L
assert_eq changed "$(lists_update_remote 1)" 'a mixed list is stored'
assert_eq "$(printf '%s\n' 1.1.1.1 '2001:db8::/32' domain:example.com domain:a.example full:www.b.example keyword:video 'regexp:^cdn[0-9]+\.example$')" \
	"$(cat "$cache")" 'addresses as before, then sites written as typed; other lines dropped'
assert_true 'new sites mark the config for a rebuild' test -f "$flag"
pass 'mixed list classified'

# The nft input is the same as for the addresses alone.
lists_resolve dst "$tmpdir/v4" "$tmpdir/v6" 2>"$tmpdir/err"
cp "$cache" "$tmpdir/mixed"
printf '%s\n' 1.1.1.1 '2001:db8::/32' >"$cache"
lists_resolve dst "$tmpdir/a4" "$tmpdir/a6"
cp "$tmpdir/mixed" "$cache"
assert_eq '1.1.1.1' "$(cat "$tmpdir/v4")" 'IPv4 set'
assert_true 'site rows leave the IPv4 set unchanged' cmp -s "$tmpdir/v4" "$tmpdir/a4"
assert_true 'site rows leave the IPv6 set unchanged' cmp -s "$tmpdir/v6" "$tmpdir/a6"
assert_eq '' "$(cat "$tmpdir/err")" 'site rows are no invalid-entry warning'
pass 'site rows never reach nft'

# Only a change of the site rows rebuilds the config.
rm -f "$flag"
assert_eq unchanged "$(lists_update_remote 1)" 'same list is unchanged'
assert_false 'unchanged list marks nothing' test -f "$flag"
sed -i 's/^1\.1\.1\.1$/1.1.1.2/' "$tmpdir/body"
assert_eq changed "$(lists_update_remote 1)" 'changed addresses are stored'
assert_false 'changed addresses alone do not rebuild the config' test -f "$flag"
printf 'new.example\n' >>"$tmpdir/body"
assert_eq changed "$(lists_update_remote 1)" 'a new site is stored'
assert_true 'a new site marks the config for a rebuild' test -f "$flag"
(
	service_reload() { echo reload >>"$tmpdir/policy.log"; }
	nft_apply_if_ready() { echo nft >>"$tmpdir/policy.log"; }
	printf '%s direct\n' "$url" >"$RULES_FILE"
	lists_policy_apply
	lists_policy_apply
	assert_eq $'reload\nnft' "$(cat "$tmpdir/policy.log")" 'changed sites rebuild the config once, even for a direct link'
	assert_false 'the mark is consumed' test -f "$flag"
)
pass 'only site changes rebuild the config'

# A body without a valid row keeps the cache: error pages, JSON errors and
# foreign formats yield no site.
before="$(cat "$cache")"
bodies=(
	$'<!DOCTYPE html>\n<html><head><title>404 Not Found</title></head>\n<body>\n<h1>Not Found</h1>\nThe requested URL was not found on this server.\n</body></html>'
	'{"error": "Not Found", "status": 404}'
	$'{\n  "message": "Not Found",\n  "documentation_url": "https://docs.example.com/rest"\n}'
	$'127.0.0.1 localhost\n0.0.0.0 ads.example.com\n::1 localhost'
	$'||ads.example^\n@@||ok.example^'
	$'server=/d.example/1.2.3.4\naddress=/ads.example/0.0.0.0'
	'NotFound'
)
for body in "${bodies[@]}"; do
	printf '%s\n' "$body" >"$tmpdir/body"
	assert_false "body without rows fails: ${body%%$'\n'*}" lists_update_remote 1 >/dev/null 2>&1
	assert_eq "$before" "$(cat "$cache")" "body without rows keeps the cache: ${body%%$'\n'*}"
done
pass 'error pages and foreign formats keep the cache'

# Without an earlier copy (or with an empty one of an old version) the same bodies are refused too, and the
# error says why. The list stays due, so a repaired link needs no forced update.
first=https://lists.example.com/first.txt
first_cache="$(lists_cache_file "$first")"
refused() {
	if lists_update_remote 0 "$first" >"$tmpdir/out" 2>"$tmpdir/err"; then fail "refused as a first download: $1"; fi
	assert_eq unchanged "$(cat "$tmpdir/out")" "nothing changed: $1"
	assert_file_contains "$tmpdir/err" 'Failed to update 1 of 1 remote lists: Remote list has no valid entries, not used: lists.example.com' "the error says why: $1"
	assert_false "no copy is stored: $1" test -s "$first_cache"
}
printf '%s\n%s core\n' "$first" "$url" >"$RULES_FILE"
for body in "${bodies[@]}" $'\r\n<html><body>Log in</body></html>\r' '[]' 'include:other-list'; do
	printf '%s\n' "$body" >"$tmpdir/body"
	refused "${body%%$'\n'*}"
done
printf '\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x4b\x4c\x4a\x06\x00\xc2\x41\x24\x35\x03\x00\x00\x00' >"$tmpdir/body"
refused 'a gzip file'
printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06' >"$tmpdir/body"
refused 'a picture'
: >"$first_cache"
printf '<html>error</html>\n' >"$tmpdir/body"
if lists_update_remote 1 "$first" >/dev/null 2>&1; then fail 'an empty copy of an old version must not hide an error page'; fi
pass 'error pages are refused as a first download'

# An honest list that is empty or holds only comments is accepted when there is nothing to lose.
for body in '' $'\n\n' '# nothing here yet' $'# a\r\n\r\n  # b\r' $'\xef\xbb\xbf# comment after a byte order mark'; do
	rm -f "$first_cache"
	printf '%s\n' "$body" >"$tmpdir/body"
	assert_eq changed "$(lists_update_remote 0 "$first")" "an empty list is accepted: ${body%%$'\n'*}"
	assert_eq '' "$(cat "$first_cache")" "it has no rows: ${body%%$'\n'*}"
	assert_eq unchanged "$(lists_update_remote 0 "$first")" 'and is not due again'
done
# One valid row is enough: such a file is still a list.
rm -f "$first_cache"
printf '<html>\nads.example.com\n</html>\n' >"$tmpdir/body"
assert_eq changed "$(lists_update_remote 0 "$first")" 'a file with one valid row is accepted'
assert_eq domain:ads.example.com "$(cat "$first_cache")" 'only the valid row is stored'
printf '%s proxy\n' "$url" >"$RULES_FILE"
pass 'honest empty lists are accepted'

# Provider lists stay addresses: their sites are dropped, a body of sites alone keeps the cache.
provider=https://provider.example/ips.txt
printf 'has proxy-ips\nproxy-ip %s\n' "$provider" >>"$PROFILE_FILE"
printf '9.9.9.9\nexample.com\n' >"$tmpdir/body"
lists_update_remote 1 "$provider" >/dev/null
assert_eq '9.9.9.9' "$(cat "$(lists_cache_file "$provider")")" 'provider list keeps only addresses'
printf 'example.com\n' >"$tmpdir/body"
assert_false 'provider list of sites alone fails' lists_update_remote 1 "$provider" >/dev/null 2>&1
assert_eq '9.9.9.9' "$(cat "$(lists_cache_file "$provider")")" 'provider list of sites alone keeps the cache'
pass 'provider lists stay addresses'

# Provider lock "rules": only direct links are fetched, so only they carry sites.
(
	PROVIDER_LOCKS=rules
	printf 'https://lists.example.com/hidden.txt proxy\n%s direct\n' "$url" >"$RULES_FILE"
	assert_eq "$url" "$(lists_rules_urls)" 'locked rules: only the direct link'
	printf 'locked.example\n' >"$tmpdir/body"
	lists_update_remote 1 "$url
https://lists.example.com/hidden.txt" >/dev/null 2>&1 || :
	assert_eq 'domain:locked.example' "$(cat "$cache")" 'a direct link keeps its sites'
	assert_false 'a hidden link takes no sites' test -s "$(lists_cache_file https://lists.example.com/hidden.txt)"
)
pass 'locked rules: sites only from direct links'

# Rows are plain: @tags after the first word are dropped, rows with ports or a
# protocol are invalid (a regexp keeps its ;), include: rows are kept unused.
printf '%s proxy\n' "$url" >"$RULES_FILE"
cat >"$tmpdir/body" <<'L'
tagged.example @cn
full:tag2.example @ads @cn # comment
domain:tag3.example @cn#comment
regexp:^a@b;c$ @cn
1.2.3.4 @cn
5.6.7.8;443
9.9.9.9;;udp
;53
q.example;443
full:q2.example;;tcp
include:other-list @cn
L
assert_eq changed "$(lists_update_remote 1 "$url")" 'a tagged list is stored'
assert_eq "$(printf '%s\n' 1.2.3.4 domain:tagged.example full:tag2.example domain:tag3.example 'regexp:^a@b;c$' include:other-list)" \
	"$(cat "$cache")" 'tags dropped, qualified rows invalid, include kept'
lists_resolve dst "$tmpdir/v4" "$tmpdir/v6" 2>"$tmpdir/err"
assert_eq '1.2.3.4' "$(cat "$tmpdir/v4")" 'include rows never reach nft'
assert_eq '' "$(cat "$tmpdir/err")" 'include rows are no invalid-entry warning'
rm -f "$flag"
printf 'tagged.example\ninclude:changed\n' >"$tmpdir/body"
lists_update_remote 1 "$url" >/dev/null
assert_true 'a changed include row rebuilds the config (warning)' test -f "$flag"
before="$(cat "$cache")"
printf 'include:a\ninclude:b @cn\n' >"$tmpdir/body"
assert_false 'a list of include rows alone fails' lists_update_remote 1 "$url" >/dev/null 2>&1
assert_eq "$before" "$(cat "$cache")" 'a list of include rows alone keeps the cache'
pass 'plain rows, tags and include'

# A regexp the core rejects fails the list like an error page; the core runs
# only when regexp rows are new.
printf 'tagged.example\nregexp:^a[0-9]+\\.example$\n' >"$tmpdir/body"
: >"$tmpdir/core-calls"
assert_eq changed "$(lists_update_remote 1 "$url")" 'a list with a valid regexp is stored'
assert_eq 1 "$(grep -c -- '-test' "$tmpdir/core-calls")" 'new regexp rows are checked by the core'
printf 'other.example\nregexp:^a[0-9]+\\.example$\n' >"$tmpdir/body"
assert_eq changed "$(lists_update_remote 1 "$url")" 'the list changes'
printf 'other.example\n' >"$tmpdir/body"
assert_eq changed "$(lists_update_remote 1 "$url")" 'the regexp goes'
assert_eq 1 "$(grep -c -- '-test' "$tmpdir/core-calls")" 'unchanged regexp rows and lists without them are not checked'
if [ "$XRAY_TEST_BIN" != true ]; then
	before="$(cat "$cache")"
	printf 'new.example\nregexp:(broken\n' >"$tmpdir/body"
	if lists_update_remote 1 "$url" >/dev/null 2>"$tmpdir/err"; then fail 'a broken regexp must fail the list'; fi
	assert_file_contains "$tmpdir/err" 'Remote list not used, the core does not accept a regexp in it: lists.example.com [E:lists_regexp|1|1|lists.example.com]' 'the failure names the list'
	assert_file_contains "$tmpdir/err" 'Failed to update 1 of 1 remote lists' 'the list counts as failed'
	assert_eq "$before" "$(cat "$cache")" 'a broken regexp keeps the previous copy'
	assert_false 'the check config is removed' compgen -G "$PKG_TMP_DIR/list-regexp.*"
fi
mv "$XRAY_BIN" "$tmpdir/xray.off"
# A core killed by the OOM killer does not reject the regexp.
printf '#!/bin/sh\nkill -9 $$\n' >"$XRAY_BIN"
chmod +x "$XRAY_BIN"
printf 'new.example\nregexp:^b$\n' >"$tmpdir/body"
if lists_update_remote 1 "$url" >/dev/null 2>"$tmpdir/err"; then fail 'a killed check must fail the list'; fi
assert_file_contains "$tmpdir/err" 'Remote list not used, not enough memory to check its regexp rows: lists.example.com [E:lists_unread|1|1|lists.example.com]' 'a killed check blames memory'
rm "$XRAY_BIN"
printf 'new.example\nregexp:^b$\n' >"$tmpdir/body"
if lists_update_remote 1 "$url" >/dev/null 2>"$tmpdir/err"; then fail 'regexp rows need the core'; fi
assert_file_contains "$tmpdir/err" 'Remote list not used, the core is missing to check its regexp rows: lists.example.com [E:lists_core_missing|1|1|lists.example.com]' 'a missing core refuses regexp rows'
printf 'new.example\n' >"$tmpdir/body"
assert_eq changed "$(lists_update_remote 1 "$url")" 'a list without regexp rows needs no core'
mv "$tmpdir/xray.off" "$XRAY_BIN"
pass 'regexp rows checked by the core'

# The cache holds every valid site row in file order: no row is dropped because
# another one covers or repeats it.
rm -f "$flag"
cat >"$tmpdir/body" <<'L'
www.example.com
full:example.com
example.com
domain:example.com
full:solo.example.net
full:solo.example.net
keyword:example
keyword:example
regexp:^a\.example$
regexp:^a\.example$
include:other
include:other
L
assert_eq changed "$(lists_update_remote 1 "$url")" 'a list with repeated rows is stored'
assert_eq "$(printf '%s\n' domain:www.example.com full:example.com domain:example.com domain:example.com \
	full:solo.example.net full:solo.example.net keyword:example keyword:example 'regexp:^a\.example$' 'regexp:^a\.example$' \
	include:other include:other)" "$(cat "$cache")" 'every valid row kept in file order, repeats included'
pass 'site rows kept as written'

# At most RULES_SITES_LIMIT site rows (as many as xray-config.uc reads) and
# one more; include: rows are kept for the warning.
limit=$RULES_SITES_LIMIT
{
	seq 0 $((limit + 4)) | sed 's/.*/s&.example/'
	printf 'include:late\n'
} >"$tmpdir/body"
assert_eq changed "$(lists_update_remote 1 "$url")" 'a long list is stored'
assert_eq $((limit + 2)) "$(wc -l <"$cache")" 'site rows capped at RULES_SITES_LIMIT + 1, plus include'
assert_eq "domain:s$limit.example" "$(sed -n "$((limit + 1))p" "$cache")" 'the last row kept is in file order'
assert_eq include:late "$(tail -n 1 "$cache")" 'include rows past the cap are kept'
pass 'site rows capped at download'

# A failed site step keeps the previous copy and fails the list.
before="$(cat "$cache")"
printf 'other.example\n' >"$tmpdir/body"
(
	lists_site_rows() { return 1; }
	if lists_update_remote 1 "$url" >/dev/null 2>"$tmpdir/err"; then fail 'a failed site step must fail the list'; fi
)
assert_file_contains "$tmpdir/err" 'Remote list not used, its sites could not be read: lists.example.com [E:lists_unread|1|1|lists.example.com]' 'the failure names the list'
assert_file_contains "$tmpdir/err" 'Failed to update 1 of 1 remote lists' 'the list counts as failed'
assert_eq "$before" "$(cat "$cache")" 'a failed site step keeps the previous copy'
pass 'a failed site step keeps the cache'
