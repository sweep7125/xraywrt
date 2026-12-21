#!/usr/bin/env bash
# Publish a signed app/core pair, never a partial manifest.
# shellcheck disable=SC2016 # jq expressions use $variables
set -euo pipefail
umask 077
fail() { echo "$*" >&2; exit 1; }
signer=usign
command -v usign >/dev/null || signer=signify
command -v "$signer" >/dev/null || fail 'Install usign or signify (Homebrew: signify-osx)'
fingerprint() { tail -1 "$1" | openssl base64 -d -A | od -An -v -tx1 | tr -d ' \n' | cut -c5-20; }
if [[ ${1:-} == keygen ]]; then
 [[ $# == 2 && -n $2 ]] || fail 'keygen <unused name>'
 secret=$2.sec
 unset CDPATH
 root=$(cd -P -- "$(dirname "$0")/.." && pwd)
 parent=$(cd -P -- "$(dirname -- "$secret")" && pwd)
 if [[ $parent == "$root" || $parent == "$root/"* ]] || git -C "$parent" rev-parse --git-dir >/dev/null 2>&1; then
  fail 'Keep the secret outside the git work tree; try keygen ~/xraywrt-main'
 fi
 [[ ! -e $secret && ! -L $secret ]] || fail "Secret already exists: $secret"
 keys=$root/rootfs/usr/share/xraywrt/keys
 tmp=$(mktemp -d "$parent/.keygen.XXXXXX")
 trap 'rm -rf "$tmp"' EXIT
 if [[ $signer == usign ]]; then
  usign -G -s "$tmp/key.sec" -p "$tmp/key.pub"
 else
  signify -G -n -s "$tmp/key.sec" -p "$tmp/key.pub"
 fi
 fp=$(fingerprint "$tmp/key.pub")
 [[ ${#fp} == 16 ]] || fail 'Invalid public key'
 [[ ! -e $keys/$fp && ! -L $keys/$fp ]] || fail "Public key already exists: $keys/$fp"
 ln "$tmp/key.sec" "$parent/${secret##*/}"
 mv "$tmp/key.pub" "$keys/$fp"
 echo "public key installed: $keys/$fp (commit it)"
 echo "secret key: $secret — store it safely, never commit"
 exit
fi
app='' core='' dir='' revoke='' key='' push=1 channel=''
while (($#)); do
 case $1 in
 --channel) channel=${2:?beta or stable}; shift 2 ;;
 app) app=${2:?app tag}; component=app; shift 2 ;;
 core) core=${2:?core version}; dir=${3:?APK directory}; component=core; shift 3 ;;
 --revoke) revoke=${2:?revoked version}; shift 2 ;;
 --key) key=${2:?secret key}; shift 2 ;;
 --no-push) push=0; shift ;;
 *) fail "Unknown argument: $1" ;;
 esac
done
usage='--channel beta|stable app <tag> | core <version> <dir> [--revoke version] [--key file] [--no-push]'
[[ $app || $core ]] || fail "$usage"
[[ $channel == beta || $channel == stable ]] || fail "$usage"
name=$channel-v1.json
# A stable publication also refreshes beta: a beta router never sees an older pair than stable.
files=("$name")
if [[ $channel == stable ]]; then files+=(beta-v1.json); fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/xraywrt-publish.XXXXXX")
wt=$tmp/updates
cleanup() {
 rm -f "$tmp/key.sec"
 if [[ -f $wt/.git ]]; then git worktree remove --force "$wt"; fi
 rm -rf "$tmp"
}
trap cleanup EXIT
cat <"${key:-/dev/stdin}" >"$tmp/key.sec"
[[ -s $tmp/key.sec ]] || fail 'Missing signing key'
base=''
for ref in refs/heads/updates refs/remotes/origin/updates; do
 if git rev-parse --verify --quiet "$ref" >/dev/null; then base=$ref; break; fi
done
first=1
if [[ $base ]] && git cat-file -e "$base:$name" 2>/dev/null; then first=0; fi
if (( first )) && [[ ! ( $app && $core ) ]]; then fail "First $channel publication requires both app <tag> core <version> <dir>"; fi
if (( ! push )); then
 mkdir "$wt"
 for f in "${files[@]}"; do
  if [[ $base ]] && git cat-file -e "$base:$f" 2>/dev/null; then git show "$base:$f" >"$wt/$f"; fi
 done
elif [[ $base == refs/heads/updates ]]; then
 git worktree add "$wt" updates
elif [[ $base ]]; then
 git worktree add -b updates "$wt" origin/updates
else
 git worktree add --detach "$wt"
 git -C "$wt" switch --orphan updates
fi
file=$wt/$name
if (( first )); then printf '{"schema":1,"published":0}\n' >"$file"; fi
for f in "${files[@]}"; do cp "$wt/$f" "$tmp/$f.before" 2>/dev/null || : >"$tmp/$f.before"; done
change() { jq -e "$@" "$file" >"$tmp/json" || fail 'Invalid manifest'; mv "$tmp/json" "$file"; }
now=$(date +%s)
change --argjson now "$now" --arg channel "$channel" '
 select(.schema == 1 and (.published|type)=="number" and .published < $now) | .published=$now | .channel=$channel'
asset() {
 local sha
 sha=$(openssl dgst -sha256 -r "$3" | awk '{print $1}')
 if [[ $1 == core ]]; then printf '%s  %s\n' "$sha" "${3##*/}" >>"$tmp/SHA256SUMS-core"; fi
 change --arg name "$1" --arg id "$2" --arg sha "$sha" --arg url "$4/${3##*/}" '.[$name].assets[$id]={urls:[$url],sha256:$sha}'
}
if [[ $app ]]; then
 if [[ $channel == beta ]]; then
  [[ $app =~ ^v[0-9]+\.[0-9]+\.[0-9]+-rc[0-9]+$ ]] || fail 'Expected beta app tag vX.Y.Z-rcN'
 else
  [[ $app =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Expected stable app tag vX.Y.Z'
 fi
 # Packages are named by PKG_VERSION: an rc tag builds X.Y.Z-rN.
 version=${app#v}; version=${version%-rc*}
 gh release download "$app" -R sweep7125/xraywrt -D "$tmp" -p "*-$version-r*.apk"
 set -- "$tmp"/luci-app-xraywrt-*.apk
 [[ $# == 1 && -f $1 ]] || fail 'Expected one versioned app APK'
 version=${1##*/luci-app-xraywrt-}; version=${version%.apk}
 change --arg v "$version" '.app={version:$v,revoked:(.app.revoked // []),assets:{}}'
 for pkg in luci-app-xraywrt luci-i18n-xraywrt-ru; do
  asset app "$pkg" "$tmp/$pkg-$version.apk" "https://github.com/sweep7125/xraywrt/releases/download/$app"
 done
fi
if [[ $core ]]; then
 [[ $core =~ ^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$ ]] || fail 'Expected core version X.Y.Z-rN'
 tag=v${core%-r*}
 change --arg v "$core" '.core={version:$v,revoked:(.core.revoked // []),assets:{}}'
 apks=("$dir"/xraywrt-core_"$core"_*.apk)
 for apk in "${apks[@]}"; do
  arch=${apk##*/xraywrt-core_"$core"_}; arch=${arch%.apk}
  [[ -f $apk && $arch =~ ^[A-Za-z0-9_-]+$ ]] || fail 'Invalid or missing core APK'
  asset core "$arch" "$apk" "https://github.com/sweep7125/xraywrt-core/releases/download/$tag"
 done
fi
if [[ $revoke ]]; then change --arg name "$component" --arg v "$revoke" '.[$name].revoked |= (. + [$v] | unique)'; fi
# A beta router leaves beta when this number grows (update.sh): the stable publication current now.
if [[ $channel == beta ]]; then
 stable=0
 if [[ $base ]] && git cat-file -e "$base:stable-v1.json" 2>/dev/null; then stable=$(git show "$base:stable-v1.json" | jq -e .published) || fail 'Invalid stable manifest'; fi
 change --argjson stable "$stable" '.stable=$stable'
fi
if [[ $channel == stable ]]; then
 beta=$wt/beta-v1.json
 if [[ -s $beta ]]; then
  jq -e --argjson now "$now" '.published < $now' "$beta" >/dev/null || fail 'Invalid beta manifest'
  for c in app core; do
   old=$(jq -r ".$c.version" "$beta") new=$(jq -r ".$c.version" "$file")
   [[ $(printf '%s\n' "$old" "$new" | sort -V | tail -1) == "$new" ]] || fail "Stable $c $new would lower beta $old"
  done
 else
  echo '{}' >"$beta"
 fi
 # Beta keeps its own revocations: stable never un-revokes a bad beta.
 jq --slurpfile b "$beta" '.channel="beta" | .stable=.published |
  reduce ("app","core") as $c (.; .[$c].revoked = ((.[$c].revoked + ($b[0][$c].revoked // [])) - [.[$c].version] | unique))' "$file" >"$tmp/json"
 mv "$tmp/json" "$beta"
fi
mkdir "$tmp/keys"
git archive HEAD:rootfs/usr/share/xraywrt/keys | tar -x -C "$tmp/keys"
"$(dirname "$0")/check-update-keys.sh" "$tmp/keys"
for f in "${files[@]}"; do
 jq -e --arg channel "${f%-v1.json}" '
 def version: test("^[0-9]+\\.[0-9]+\\.[0-9]+-r[0-9]+$");
 .channel == $channel and ($channel == "stable" or (.stable|type=="number" and . >= 0)) and (.core.assets | keys == ["aarch64_cortex-a53","aarch64_cortex-a72","aarch64_cortex-a76","aarch64_generic"]) and
 .app.assets["luci-app-xraywrt"] and .app.assets["luci-i18n-xraywrt-ru"] and
 all(.app,.core; .version as $v | ($v|version) and (.revoked|type=="array") and all(.revoked[]; version and .!=$v) and
 (.assets|type=="object" and length>0) and all(.assets[]; (.sha256|test("^[a-f0-9]{64}$")) and
 (.urls|type=="array" and length>0) and all(.urls[]; test("^https://[^/?#\\s]+/([^?#\\s]*/)?[A-Za-z0-9._+-]+\\.apk$"))))' "$wt/$f" >/dev/null ||
  fail "Invalid manifest $f"
 (( $(wc -c <"$wt/$f") <= 65536 )) || fail 'Manifest exceeds 64 KiB'
 "$signer" -S -m "$wt/$f" -x "$wt/$f.sig" -s "$tmp/key.sec"
 pub=$tmp/keys/$(fingerprint "$wt/$f.sig")
 if [[ ! -s $pub ]] || ! "$signer" -V -m "$wt/$f" -x "$wt/$f.sig" -p "$pub"; then
  fail 'Signature not verified by a shipped key'
 fi
done
if (( ! push )); then
 preview=$(mktemp -d "${TMPDIR:-/tmp}/xraywrt-preview.XXXXXX")
 for f in "${files[@]}"; do
  diff -u "$tmp/$f.before" "$wt/$f" || [[ $? == 1 ]]
  mv "$wt/$f" "$wt/$f.sig" "$preview/"
  printf 'Manifest: %s/%s\nSignature: %s/%s.sig\n' "$preview" "$f" "$preview" "$f"
 done
 exit 0
fi
if [[ $core ]]; then
 repo=sweep7125/xraywrt-core
 # A revocation can select an already-published package: never overwrite it.
 # A new revision (-r2) of the same core version adds its packages to the release.
 if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
  names=$(gh release view "$tag" -R "$repo" --json assets -q '.assets[].name')
  mkdir "$tmp/existing"
  upload=()
  for apk in "${apks[@]}"; do
   if grep -qxF "${apk##*/}" <<<"$names"; then
    gh release download "$tag" -R "$repo" -D "$tmp/existing" -p "${apk##*/}"
    cmp "$apk" "$tmp/existing/${apk##*/}" || fail "Existing release does not match $apk"
   else
    upload+=("$apk")
   fi
  done
  if grep -qxF SHA256SUMS-core <<<"$names"; then gh release download "$tag" -R "$repo" -D "$tmp/existing" -p SHA256SUMS-core; fi
  touch "$tmp/existing/SHA256SUMS-core"
  # Every local package now matches or is uploaded: its line replaces any published one,
  # which also repairs a re-run after a publish that failed before the checksums upload.
  mkdir "$tmp/sums"
  { awk 'NR == FNR { own[$2]; next } !($2 in own)' "$tmp/SHA256SUMS-core" "$tmp/existing/SHA256SUMS-core"
    cat "$tmp/SHA256SUMS-core"; } >"$tmp/sums/SHA256SUMS-core"
  if ((${#upload[@]})) || ! cmp -s <(sort "$tmp/sums/SHA256SUMS-core") <(sort "$tmp/existing/SHA256SUMS-core"); then
   gh release upload "$tag" -R "$repo" --clobber ${upload[@]+"${upload[@]}"} "$tmp/sums/SHA256SUMS-core"
  fi
 else
  # A beta core is a pre-release: app 0.1.10 installs the core repo's releases/latest
  # and cannot parse the version line of a newer core.
  prerelease=()
  if [[ $channel == beta ]]; then prerelease=(--prerelease); fi
  gh release create "$tag" -R "$repo" --title "$tag" --notes "XrayWRT core $core" ${prerelease[@]+"${prerelease[@]}"} "${apks[@]}" "$tmp/SHA256SUMS-core"
 fi
fi
for f in "${files[@]}"; do git -C "$wt" add "$f" "$f.sig"; done
git -C "$wt" commit -m "Publish signed $channel pair: $(jq -r '.app.version + " / " + .core.version' "$file")"
git -C "$wt" push origin updates
