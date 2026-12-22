#!/usr/bin/env bash

set -euo pipefail
source "$(dirname "$0")/testlib.sh"
load_modules constants.sh helpers.sh

assert_eq "$PKG_STATE_DIR/jobs" "$JOBS_DIR" 'jobs use volatile package state'
for module in $XRAYWRT_MODULES; do
 assert_true "$module exists" test -f "$XRAYWRT_LIB_DIR/$module"
done
for name in CORE_TMP_DIR CORE_ASSET_MAX_BYTES; do
 assert_true "$name defined" test -n "${!name}"
done
pass "runtime modules"
