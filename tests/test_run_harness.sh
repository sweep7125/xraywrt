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

(
	printf 'sleep 1\n' >"$tmpdir/slow.sh"
	run_timed_test "$tmpdir/slow.sh" >"$tmpdir/timing"
	assert_true 'timing measures elapsed seconds' grep -Eq '^time slow\.sh [1-9][0-9]*s$' "$tmpdir/timing"
)
pass 'run_timed_test measures elapsed time'

(
	mkdir -p "$tmpdir/suite/tests"
	printf 'exit 1\n' >"$tmpdir/suite/tests/test_parallel.sh"
	printf 'exit 1\n' >"$tmpdir/suite/tests/test_serial.sh"
	ROOT_DIR="$tmpdir/suite"
	serial_tests=(test_serial)
	rc=0
	TEST_JOBS=2 run_shell_tests >"$tmpdir/suite.out" 2>&1 || rc=$?
	assert_eq 1 "$rc" 'a failing test fails the run'
	assert_file_contains "$tmpdir/suite.out" 'FAILED: test_parallel.sh' 'parallel failure is named'
	assert_file_contains "$tmpdir/suite.out" 'FAILED: test_serial.sh' 'serial test runs and is named after a parallel failure'
)
pass 'serial tests run after a parallel failure'

(
	printf 'exit 0\n' >"$tmpdir/suite/tests/test_parallel.sh"
	ROOT_DIR="$tmpdir/suite"
	serial_tests=(test_serial)
	rc=0
	TEST_JOBS=2 run_shell_tests >"$tmpdir/suite.out" 2>&1 || rc=$?
	assert_eq 1 "$rc" 'a failing serial test alone fails the run'
	assert_file_not_contains "$tmpdir/suite.out" 'FAILED: test_parallel.sh' 'the parallel test passed'
)
pass 'a serial failure alone fails the run'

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
