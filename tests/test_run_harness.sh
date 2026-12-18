#!/usr/bin/env bash

set -euo pipefail

# shellcheck disable=SC1091
source "$(dirname "$0")/testlib.sh"
source "$ROOT_DIR/tests/run.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT

(
	printf 'exit 7\n' >"$tmpdir/failing.sh"
	rc=0
	run_timed_test "$tmpdir/failing.sh" >"$tmpdir/timing" || rc=$?
	assert_eq 7 "$rc" 'timing preserves the test exit code'
	assert_true 'timing names the failed test' grep -Eq '^time failing\.sh [0-9]+s$' "$tmpdir/timing"
)
pass 'run_timed_test reports duration and preserves failure'

if ! command -v node >/dev/null 2>&1; then
	pass "js syntax checker handles quoted paths (node missing)"
	exit 0
fi

quoted_dir="$tmpdir/path'with-quote"
mkdir -p "$quoted_dir"

quoted_js="$quoted_dir/sample.js"
printf '%s\n' 'const answer = 42;' >"$quoted_js"

check_js_syntax "$quoted_js"

pass "js syntax checker handles quoted paths"
