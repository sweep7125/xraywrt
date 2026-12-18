#!/usr/bin/env bash

set -euo pipefail
source "$(dirname "$0")/testlib.sh"

tmpdir="$(make_temp_dir)"
trap 'rm -rf "$tmpdir"' EXIT
file="$tmpdir/log"
assert_false 'absence assertion must reject a missing file' bash -c '
	source "$1"
	assert_file_not_contains "$2" needle "unexpected needle"
' bash "$ROOT_DIR/tests/testlib.sh" "$file" 2>"$tmpdir/error"
assert_file_contains "$tmpdir/error" 'unexpected needle' 'failure identifies the assertion'
: >"$file"
assert_file_not_contains "$file" needle 'an empty log proves absence'
pass 'assert_file_not_contains requires an existing file'
