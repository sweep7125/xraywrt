#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
tmpdir=$(make_temp_dir)
trap 'rm -rf "$tmpdir"' EXIT
mkdir "$tmpdir/repo"
cd -P "$tmpdir/repo"
keys=rootfs/usr/share/xraywrt/keys
mkdir -p "$keys" apks bin tmp
# Run the workflow's own guard against empty and populated release trees.
guard=$(sed -n '/name: Require update keys/{n;s/^ *run: //p;}' "$ROOT_DIR/.github/workflows/release.yml")
[[ -n $guard ]] || fail 'missing release key guard'
mkdir tools
cp "$ROOT_DIR/tools/"{publish,check-update-keys}.sh tools/
assert_false 'no production keys' bash -c "$guard"
if ! command -v usign >/dev/null && ! command -v signify >/dev/null; then
 echo 'skip - publisher requires usign or signify'
 exit 0
fi
export TMPDIR="$PWD/tmp" PATH="$PWD/bin:$PATH"
git init -q -b main
git config user.name test
git config user.email test@example.test
git init -q --bare origin.git
git remote add origin "$PWD/origin.git"
cat >bin/gh <<'SH'
#!/bin/bash
set -eu
# Core releases live in releases/<tag>/.
rel=releases/$3
case $2 in
 download)
  if [[ $5 == sweep7125/xraywrt ]]; then
   v=${3#v}
   for pkg in luci-app-xraywrt luci-i18n-xraywrt-ru; do echo "$pkg $3" >"$7/$pkg-${v%-rc*}-r1.apk"; done
  else
   mkdir -p "$7"; cp "$rel"/$9 "$7/"
  fi ;;
 view) [[ -d $rel ]] || exit 1; if (($# > 5)); then ls "$rel"; fi ;;
 create) shift 9; if [[ $1 == --prerelease ]]; then echo "$rel" >>prereleases; shift; fi; mkdir -p "$rel"; cp "$@" "$rel/"; echo upload >>uploads ;;
 upload) shift 6; cp "$@" "$rel/"; echo upload >>uploads ;;
 *) exit 2 ;;
esac
SH
printf '#!/bin/sh\necho "$NOW"\n' >bin/date
chmod +x bin/*
export NOW=100
publish=$PWD/tools/publish.sh
assert_false 'secret inside checkout' "$publish" keygen main
ln -s repo/bin ../inside
assert_false 'symlink into checkout' "$publish" keygen ../inside/main
ln -s "$PWD/leak" ../link.sec
assert_false 'dangling secret symlink' "$publish" keygen ../link
[[ ! -e main.sec && ! -e bin/main.sec && ! -e leak ]] || fail 'secret written in checkout'
for name in main backup wrong; do
 if [[ $name == main ]]; then
  output=$(cd .. && "$publish" keygen "$name")
  assert_eq "secret key: main.sec — store it safely, never commit" "${output##*$'\n'}" "secret storage warning"
 else
  output=$("$publish" keygen "../$name")
 fi
 path=$(printf '%s\n' "$output" | sed -n 's/^public key installed: \(.*\) (commit it)$/\1/p')
 [[ $path == "$PWD/$keys/"* && -s $path && -s ../$name.sec ]] || fail 'key installation'
 case $name in
 main) main=$path ;;
 backup) backup=$path; mv "$backup" backup.pub ;;
 wrong) wrong=$path; mv "$wrong" wrong.pub ;;
 esac
done
assert_false 'secret already exists' "$publish" keygen ../main
pass 'keygen installs public keys and keeps secrets outside the checkout'
git add "$main"
git commit -qm 'Ship only primary key'
assert_false 'missing backup' bash -c "$guard"
echo key >"$backup"
assert_false 'malformed backup' bash -c "$guard"
cp backup.pub "$wrong"
rm "$backup"
assert_false 'wrong fingerprint' bash -c "$guard"
rm "$wrong"
# Re-labeling the primary key with a new ID does not create a backup.
head -1 "$main" >"$backup"
{
 # No early-exit reader: openssl ignores SIGPIPE and fails its last flush.
 tail -1 backup.pub | openssl base64 -d -A >tmp/backup.bin
 head -c 10 tmp/backup.bin
 tail -1 "$main" | openssl base64 -d -A | tail -c 32
} | openssl base64 >>"$backup"
assert_false 'duplicate key material' bash -c "$guard"
cp backup.pub "$backup"
bash -c "$guard"
pass 'release requires primary and backup public keys under their fingerprints'
pair=(--channel stable app v1.0.0 core 2.0.0-r1 apks)
for arch in aarch64_generic aarch64_cortex-a53 aarch64_cortex-a72 aarch64_cortex-a76; do echo "$arch" >"apks/xraywrt-core_2.0.0-r1_$arch.apk"; done
assert_false 'uncommitted backup' "$publish" "${pair[@]}" --key ../main.sec --no-push
git add "$backup"
git commit -qm 'Ship backup key'
mv apks/*a76.apk .
assert_false 'incomplete core' "$publish" "${pair[@]}" --key ../main.sec --no-push
mv ./*a76.apk apks/
touch apks/xraywrt-core_2.0.0-r1_x86_64.apk
assert_false 'VM core' "$publish" "${pair[@]}" --key ../main.sec --no-push
rm apks/*x86_64.apk
cp wrong.pub "$wrong"
assert_false 'untracked signing key' "$publish" "${pair[@]}" --key ../wrong.sec
assert_false 'no upload on rejection' test -e uploads
"$publish" "${pair[@]}" --key ../main.sec --no-push >preview
assert_false 'preview never creates branch' git show-ref --verify --quiet refs/heads/updates
assert_false 'preview never uploads' test -e uploads
file=$(sed -n 's/^Manifest: \(.*stable-v1.json\)$/\1/p' preview)
[[ -s $file && -s $file.sig ]] || fail 'missing preview files'
assert_eq beta "$(jq -r .channel "$(sed -n 's/^Manifest: \(.*beta-v1.json\)$/\1/p' preview)")" 'stable preview also shows beta'
# The first real publication is beta, with no stable-v1.json: both components, a pre-release core.
beta=(--channel beta app v1.0.0-rc1 core 2.0.0-r1 apks --key ../main.sec)
assert_false 'channel required' "$publish" "${beta[@]:2}" --no-push
assert_false 'unknown channel' "$publish" --channel rc "${beta[@]:2}" --no-push
assert_false 'beta needs an rc tag' "$publish" --channel beta app v1.0.0 core 2.0.0-r1 apks --key ../main.sec --no-push
assert_false 'stable refuses an rc tag' "$publish" --channel stable app v1.0.0-rc1 core 2.0.0-r1 apks --key ../main.sec --no-push
NOW=99 "$publish" "${beta[@]}" --no-push >preview
assert_eq beta-v1.json "$(sed -n 's/^Manifest: .*\///p' preview)" 'beta preview is beta only'
assert_false 'beta preview never uploads' test -e uploads
NOW=99 "$publish" "${beta[@]}"
assert_eq 'beta-v1.json
beta-v1.json.sig' "$(git --git-dir=origin.git ls-tree --name-only updates)" 'first beta publication writes only beta'
git --git-dir=origin.git show updates:beta-v1.json | jq -e '.channel=="beta" and .published==99 and .stable==0 and .app.version=="1.0.0-r1" and (.app.assets["luci-app-xraywrt"].urls[0]|endswith("/v1.0.0-rc1/luci-app-xraywrt-1.0.0-r1.apk"))' >/dev/null ||
 fail 'beta manifest names the rc release and the PKG_VERSION package'
assert_eq releases/v2.0.0 "$(cat prereleases)" 'a new beta core release is a pre-release'
assert_false 'second channel needs both components' "$publish" --channel stable app v1.0.0 --key ../main.sec --no-push
"$publish" "${pair[@]}" --key ../main.sec
assert_eq releases/v2.0.0 "$(cat prereleases)" 'the existing core release is reused'
# beta_stable: the "stable" field of the published beta manifest (update.sh ends beta when it grows).
beta_stable() { git --git-dir=origin.git show updates:beta-v1.json | jq .stable; }
assert_eq 100 "$(beta_stable)" 'stable publication: beta names it'
before=$(git rev-parse updates)
assert_false 'equal timestamp' "$publish" --channel stable app v1.0.1 --key ../main.sec
export NOW=101
assert_false 'revoked target' "$publish" --channel stable app v1.0.1 --revoke 1.0.1-r1 --key ../main.sec
"$publish" --channel stable app v1.0.1 --key ../backup.sec --no-push
assert_eq "$before" "$(git rev-parse updates)" 'preview leaves existing branch unchanged'
assert_eq "$before" "$(git --git-dir=origin.git rev-parse updates)" 'preview leaves remote unchanged'
"$publish" --channel stable app v1.0.2 --revoke 1.0.0-r1 <../backup.sec
git --git-dir=origin.git show updates:stable-v1.json | jq -e '.published==101 and .app.revoked==["1.0.0-r1"] and .core.version=="2.0.0-r1" and (has("stable")|not)'
assert_eq 101 "$(beta_stable)" 'stable publication with a revocation: beta names it'
assert_eq 1 "$(git worktree list | grep -c .)" 'worktrees cleaned'
[[ -z $(find tmp -name key.sec) ]] || fail 'temporary secret leaked'
pass 'publisher validates pair, key and timestamp, isolates previews and cleans up'

# A packaging fix (-r2) joins the existing v2.0.0 release; republishing uploads nothing.
export NOW=102
for arch in aarch64_generic aarch64_cortex-a53 aarch64_cortex-a72 aarch64_cortex-a76; do echo "$arch r2" >"apks/xraywrt-core_2.0.0-r2_$arch.apk"; done
"$publish" --channel stable core 2.0.0-r2 apks --key ../main.sec
assert_eq 9 "$(find releases/v2.0.0 -type f | wc -l)" 'r2 packages added to the existing release'
assert_eq 8 "$(grep -c xraywrt-core_2.0.0-r releases/v2.0.0/SHA256SUMS-core)" 'checksums of both revisions'
assert_eq 102 "$(beta_stable)" 'core-only stable publication: beta names it'
(cd apks && sha256sum -c ../releases/v2.0.0/SHA256SUMS-core >/dev/null) || fail 'merged checksums verify'
# A re-run after a partly failed publish: one r2 line is missing, another is stale.
sed -i -e '/r2_aarch64_cortex-a53/d' -e '/r2_aarch64_generic/s/^./0/' releases/v2.0.0/SHA256SUMS-core
export NOW=103
rm uploads
"$publish" --channel stable core 2.0.0-r2 apks --key ../main.sec
assert_true 're-run uploads repaired checksums' test -e uploads
assert_eq 8 "$(wc -l <releases/v2.0.0/SHA256SUMS-core)" 'one line per package'
(cd apks && sha256sum -c ../releases/v2.0.0/SHA256SUMS-core >/dev/null) || fail 'repaired checksums verify'
export NOW=104
rm uploads
"$publish" --channel stable core 2.0.0-r2 apks --revoke 2.0.0-r1 --key ../main.sec
assert_false 'republish uploads nothing' test -e uploads
assert_eq 104 "$(beta_stable)" 'core revocation: beta names it'
export NOW=105
echo changed >apks/xraywrt-core_2.0.0-r2_aarch64_generic.apk
assert_false 'changed package' "$publish" --channel stable core 2.0.0-r2 apks --key ../main.sec
assert_false 'changed package never uploaded' test -e uploads
pass 'core revision is added to the existing release and never overwrites a package'

# Stable refreshes beta: same pair, beta's own revocations kept; never lower than beta.
export NOW=106
"$publish" --channel beta app v1.1.0-rc1 --revoke 1.0.9-r1 --key ../main.sec
assert_eq 104 "$(beta_stable)" 'beta publication names the current stable one'
export NOW=107
rm -f uploads
before=$(git --git-dir=origin.git rev-parse updates)
assert_false 'stable lowering the beta app' "$publish" --channel stable app v1.0.3 --key ../main.sec
assert_eq "$before" "$(git --git-dir=origin.git rev-parse updates)" 'refused stable changes nothing'
export NOW=108
"$publish" --channel stable app v1.1.0 --key ../main.sec
for f in stable beta; do git --git-dir=origin.git show "updates:$f-v1.json" >"$f.json"; git --git-dir=origin.git show "updates:$f-v1.json.sig" >"$f.json.sig"; done
signify -V -q -p "$main" -m beta.json -x beta.json.sig || fail 'beta signature'
assert_eq '"stable"
["1.0.0-r1"]
"beta"
["1.0.0-r1","1.0.9-r1"]' "$(jq -c '.channel, .app.revoked' stable.json beta.json)" 'beta keeps its revocations'
assert_eq "$(jq -S 'del(.channel, .app.revoked)' stable.json)" "$(jq -S 'del(.channel, .app.revoked, .stable)' beta.json)" 'beta is the stable pair'
assert_eq 108 "$(jq .stable beta.json)" 'beta names the new stable publication'
assert_eq 1 "$(git --git-dir=origin.git rev-list --count updates^..updates -- beta-v1.json stable-v1.json)" 'one commit'
assert_eq 2 "$(git --git-dir=origin.git show --name-only --format= updates | grep -c 'v1.json$')" 'both manifests in that commit'
# A new stable core release is a full release.
export NOW=109
for arch in aarch64_generic aarch64_cortex-a53 aarch64_cortex-a72 aarch64_cortex-a76; do echo "$arch 2.1" >"apks/xraywrt-core_2.1.0-r1_$arch.apk"; done
"$publish" --channel stable core 2.1.0-r1 apks --key ../main.sec
assert_true 'stable core release created' test -d releases/v2.1.0
assert_eq releases/v2.0.0 "$(cat prereleases)" 'stable core release is no pre-release'
pass 'beta and stable channels: tags, first publication, beta refresh, pre-release core'
