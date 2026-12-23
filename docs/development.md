# XrayWRT development

[English README](../README.md) · [Русский](../README.ru.md) · [User guide](user-guide.md)

## Build

Linux and macOS builds use Docker and the OpenWrt 25.12.6 SDK. The app packages
are architecture-independent; the core is a separate package. Only OpenWrt
25.12 (apk) is supported.

```sh
./tools/build-sdk.sh build
./tools/build-sdk.sh help
```

The SDK archive is checksum-verified and cached in `.sdk/`. The case-sensitive
SDK tree uses the Docker volume `xraywrt-sdk-25.12.6`. Built app and Russian
translation APKs go to `dist/`. See `Makefile` for dependencies and hooks.
Runtime JSON uses `ucode` and `ucode-mod-fs`; jq is a test/build tool, not a
runtime dependency.

## Tests and standards

Run tests in the test container, from the repository root:

```sh
docker build -t xraywrt-test:local -f Dockerfile.test .
docker run --rm --cap-add NET_ADMIN -v "$PWD:/workspace" -w /workspace xraywrt-test:local bash tests/<file>.sh
docker run --rm --cap-add NET_ADMIN -v "$PWD:/workspace" -w /workspace xraywrt-test:local bash tests/run.sh
```

`tests/run.sh` runs the full suite and does not select files from arguments.
Follow `tests/testlib.sh` and nearby tests. Add a failing regression test before
changing behavior, then verify red and green. Report actual test results.

Shell targets BusyBox ash, not host bash. LuCI user strings are English with
Russian entries in `po/ru/xraywrt.po`. CSS is layout-only. Build new UI from
standard LuCI components and theme classes (`form.Map`, `ui.*`, `cbi-*`,
`alert-message`); add no new custom CSS rules or `mw-*` classes unless no
standard equivalent exists. Keep steady-state flash writes and resource costs
minimal.

For isolated VM tests and their prerequisites, see [the router harness](../tests/router/README.md).
Do not point VM tests at a real router without explicit approval.

## Backend layout

`rootfs/usr/bin/xraywrt` dispatches to the shell modules under
`rootfs/usr/lib/xraywrt/`. The CLI loads `constants.sh` and `helpers.sh` first.
When adding a dependency to a read command, check its module set in
`helpers.sh` and both module lists in `tests/test_cli_modules.sh`.

Lock file descriptors: 6 = `net-refresh.flock`, 7 = `core.flock`,
8 = `jobs/state.flock` (also the subshell probe in `lock_busy`),
9 = runtime lock. Close inherited lock fds when launching background children
that are not meant to hold them. The runtime lock is reentrant: callers must
hold it for functions marked as requiring it, while entry points such as
`lists_apply` and `subscription_use` take it for their own critical sections.

BusyBox ash locals are visible to called functions. Check the caller-local
contracts on `xray_config_prepare`, `lists_remote_fail`, `core_spawn` and
`wait_for_ready` before moving those calls.

Use `err_code` for errors LuCI translates by code; plain `err` text is shown
as-is.

## Releases

The public app repository is `sweep7125/xraywrt`; core packages are published
in `sweep7125/xraywrt-core`. The core builder remains private.
`PKG_VERSION` and `PKG_RELEASE` are defined in `Makefile`. Every beta gets its
own version number (0.2.1, 0.2.2 …): rc1 and rc2 of one `PKG_VERSION` build the
same package version, so a router that has rc1 never installs rc2. Update the
matching changelog section.

There are two update channels. A beta is the tag `v<PKG_VERSION>-rc1` (from any
branch, a GitHub pre-release) published with `tools/publish.sh --channel beta`.
Then push the tagged commit to the branch `beta`, whose `install.sh` is the beta
install command of the README: `git push origin v<PKG_VERSION>-rc1^{commit}:refs/heads/beta`
(add `-f` when the previous beta is not its ancestor). `main` keeps the stable installer.
Promotion to stable: merge to main (main gets the new installer with the merge), set the next version number, tag the final
`v<PKG_VERSION>` and publish it with `--channel stable`. A stable publication also
refreshes `beta-v1.json`, so beta routers never fall behind stable.
Every `beta-v1.json` carries `"stable"`, the `published` of the stable manifest
current when it was signed (0 before the first one). A beta router records it in
UCI `xraywrt.settings.beta_since` at its first beta check; when a later manifest
names a greater one, it removes both options and continues that check on stable.

Release actions require explicit approval to tag, push and publish:

1. Review changes and test results. A tag must match `v<PKG_VERSION>` or
   `v<PKG_VERSION>-rc<N>` with numeric N. A final release tag must point to a
   commit on main. An RC is a pre-release and is not selected by latest.
2. Push the approved tag. For example, after separate final approval:
   ```sh
   git tag vX && git push origin vX
   ```
   Replace X with `PKG_VERSION`. A tag push triggers the workflow; it is not just
   a build check. `workflow_dispatch` runs tests, builds and inspects without
   publishing.
3. A tag push waits up to 15 minutes for a passing `test` run on the exact
   tagged commit from a branch push (`main` for stable releases). It does not
   rerun the suite. GitHub then builds and inspects the app APKs and publishes
   them with `SHA256SUMS`. The workflow does not build the core.
4. Publish the signed pair as described below. Retain old releases for rollback.

### Signed updates

Each channel has its manifest on the `updates` branch: `stable-v1.json` and
`beta-v1.json`, each with its `.sig`. The router reads `beta-v1.json` only when
UCI `xraywrt.settings.update_channel` is `beta` (set by the installer's
`XRAYWRT_CHANNEL=beta` or by **Get beta versions** on the Advanced page); the signed `"channel"` field must match the file it asked
for. A future schema 2 gets new file names, so the v1 files can be frozen
at a bridge release that schema-1 routers still install.

Use `git`, Bash, `gh`, `jq`, OpenSSL, and `usign` or `signify` (Homebrew:
`signify-osx`). To generate independent primary and backup keys, run
`tools/publish.sh keygen ~/xraywrt-main` and `tools/publish.sh keygen ~/xraywrt-backup`.
Each command installs the public key in `rootfs/usr/share/xraywrt/keys/<fingerprint>`
in the script’s checkout. Commit **only** the public keys before building.
The secret is written to `<name>.sec` (a bare name uses the current directory).
Keygen refuses secret paths inside a Git work tree. Never commit secrets; store
them separately and securely and keep the backup offline. The installer upgrades 0.1.10 to 0.3.1:
the app first, then the new app installs core 0.30.0 or newer. Keep normal APKs and SHA256SUMS available.

Publication verifies against keys committed in `HEAD`, not local edits.
Run from a trusted checkout with `origin` pointing to the app repository. Fetch
and fast-forward the local `updates` branch before each release, then switch back to the release checkout.
Leave `updates` free for the publisher’s temporary worktree. Inspect the
previous pair and the approved release assets. `--channel beta|stable` is required:
beta takes only `vX.Y.Z-rcN` app tags, stable only `vX.Y.Z`. The first publication
of a channel (its file absent on `updates`) passes `app <tag> core <version> <dir>`
together. For example:

```sh
# First beta publication (add --no-push to preview first)
bw get notes xraywrt-sign | tools/publish.sh --channel beta app v0.2.1-rc1 core 0.30.0-r1 /path/to/production-apks
# Next beta, then its promotion to stable under the next version number
bw get notes xraywrt-sign | tools/publish.sh --channel beta app v0.2.4-rc1 --no-push
bw get notes xraywrt-sign | tools/publish.sh --channel stable app v0.3.1 core 0.30.0-r2 /path/to/production-apks --no-push
```

A stable publication writes `stable-v1.json` and `beta-v1.json` (the same pair,
beta keeping its own revoked versions) in one commit. It fails before changing
anything when it would lower the app or core version of the current beta.

`--no-push` prints the diff and paths to temporary preview files without
committing, uploading or pushing. Without it the tool uploads `xraywrt-core_<version>_<arch>.apk`
to `sweep7125/xraywrt-core` (tag `vX.Y.Z`) and pushes the signed branch. A core
release created for a beta is a GitHub pre-release: app 0.1.10 installs the core
repository's latest release and cannot read the version line of a newer core, so a
0.1.10 router must keep seeing the core it can run. An existing release is reused as it is.
Keep `v0.30.0` a pre-release: the 0.1.10 installer updates the core first and stops when it cannot run it.
A core release created for stable is a full one. The mirror link in both READMEs names the tag being released. Supply
only production architectures. New releases include `SHA256SUMS-core` for manual
installs. A packaging fix of the same core (`X.Y.Z-r2`, built with
`tools/build-sdk.sh core <binary> X.Y.Z-r2 …`) adds its APKs and checksum lines to the
existing `vX.Y.Z` release. Release APKs already present must match the local copies. App mode reads versioned APKs from the tagged app release. Run with
`--revoke X.Y.Z-rN` to add a bad version to that component's list while offering
a known-good version. Verify the signed manifest and assets after publication.
Never publish two different pairs in the same second. Publish an app compatible
with **both** cores before a breaking core change. Migrations must preserve data
the previous app needs. Custom installer URLs do not change a manifest. For source tests only, `XRAYWRT_RELEASE_REPO` and `XRAYWRT_UPDATE_BRANCH`
select a different manifest location; shipped entrypoints clear these overrides.
