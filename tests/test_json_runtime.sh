#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/testlib.sh"
# Runtime JSON must work without jq; jq remains an independent test oracle.
assert_true 'runtime and installer do not invoke jq' absent -rnE '(^|[^[:alnum:]_-])jq ' "$ROOT_DIR/rootfs/usr/lib/xraywrt" "$ROOT_DIR/rootfs/usr/bin/xraywrt" "$ROOT_DIR/rootfs/usr/bin/xraywrt-read" "$ROOT_DIR/install.sh"
pass 'JSON runtime: no jq call'
assert_file_not_contains "$ROOT_DIR/Makefile" '+jq' 'package still depends on jq'
assert_file_contains "$ROOT_DIR/Makefile" '+ucode ' 'package requires ucode'
assert_file_contains "$ROOT_DIR/Makefile" '+ucode-mod-fs' 'package requires the fs module'
pass 'JSON runtime: ucode and fs replace the jq dependency'
