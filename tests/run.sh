#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

ash_shell_files=(
	"$ROOT_DIR/tests/router/network-guest.sh"
	"$ROOT_DIR/install.sh"
	"$ROOT_DIR/rootfs/usr/bin/xraywrt"
	"$ROOT_DIR/rootfs/usr/bin/xraywrt-read"
	"$ROOT_DIR"/rootfs/usr/lib/xraywrt/*.sh
	"$ROOT_DIR/rootfs/etc/init.d/xraywrt"
	"$ROOT_DIR/rootfs/etc/hotplug.d/iface/90-xraywrt"
)

bash_shell_files=(
	"$ROOT_DIR/tests/router/run-network.sh"
	"$ROOT_DIR"/tests/*.sh
	"$ROOT_DIR"/tools/*.sh
)

js_syntax_files=(
	"$ROOT_DIR"/rootfs/www/luci-static/resources/view/xraywrt/*.js
	"$ROOT_DIR"/rootfs/www/luci-static/resources/xraywrt/*.js
)

# Run alone, after the parallel batch (TEST_JOBS > 1): timing assertions,
# fixed ports 53 and 18947, and the shared /etc/init.d/cron stub.
serial_tests=(
	test_geodata_lock test_service_startup_race test_runtime_lock
	test_rules_dns_order test_rules_ip_sniffing test_settings
)

check_js_syntax() {
	node - "$@" <<'NODE'
const fs = require('fs');

for (const file of process.argv.slice(2)) {
	try {
		new Function(fs.readFileSync(file, 'utf8'));
	} catch (err) {
		err.message = `${file}: ${err.message}`;
		throw err;
	}
}
NODE
}

run_timed_test() {
	local start=$SECONDS rc=0
	bash "$1" || rc=$?
	printf 'time %s %ss\n' "${1##*/}" "$((SECONDS - start))"
	return "$rc"
}

# TEST_JOBS=N (N > 1) runs the shell tests N at a time, output grouped per file.
run_shell_tests() {
	local jobs="${TEST_JOBS:-1}" test_script name log_dir failed=0
	local -a parallel=() serial=()

	if [[ ! "$jobs" =~ ^[0-9]+$ ]] || ((jobs < 1)); then
		printf 'TEST_JOBS must be a positive integer: %s\n' "$jobs" >&2
		return 2
	fi
	if ((jobs == 1)); then
		for test_script in "$ROOT_DIR"/tests/test_*.sh; do
			run_timed_test "$test_script"
		done
		return
	fi

	for test_script in "$ROOT_DIR"/tests/test_*.sh; do
		name="${test_script##*/}"
		if [[ " ${serial_tests[*]/%/.sh} " == *" $name "* ]]; then
			serial+=("$test_script")
		else
			parallel+=("$test_script")
		fi
	done
	log_dir="$(mktemp -d)"
	export TEST_LOG_DIR="$log_dir"
	export -f run_timed_test
	printf '%s\0' "${parallel[@]}" | xargs -0 -n1 -P "$jobs" bash -c \
		'run_timed_test "$0" >"$TEST_LOG_DIR/${0##*/}.log" 2>&1 || : >"$TEST_LOG_DIR/${0##*/}.fail"'
	for test_script in "${parallel[@]}"; do
		name="${test_script##*/}"
		printf '==> %s\n' "$name"
		cat "$log_dir/$name.log"
		[[ ! -e "$log_dir/$name.fail" ]] || { printf 'FAILED: %s\n' "$name"; failed=1; }
	done
	rm -rf "$log_dir"
	for test_script in "${serial[@]}"; do
		run_timed_test "$test_script" || { printf 'FAILED: %s\n' "${test_script##*/}"; failed=1; }
	done
	return "$failed"
}

run_all_tests() {
	local shell_file

	printf '==> shell syntax\n'
	for shell_file in "${ash_shell_files[@]}"; do
		sh -n "$shell_file"
	done
	for shell_file in "${bash_shell_files[@]}"; do
		bash -n "$shell_file"
	done
	printf 'ok - shell syntax\n'

	printf '==> ucode syntax\n'
	ucode -c -o /dev/null "$ROOT_DIR/rootfs/usr/bin/xraywrt-json"
	printf 'ok - ucode syntax\n'

	printf '==> shell lint\n'
	if command -v shellcheck >/dev/null 2>&1; then
		shellcheck -s ash -e SC1091,SC2034 "${ash_shell_files[@]}"
		shellcheck -s bash -e SC1091,SC2016,SC2034,SC2329 "${bash_shell_files[@]}"
		printf 'ok - shell lint\n'
	else
		printf 'skip - shell lint (shellcheck missing)\n'
	fi

	printf '==> js syntax\n'
	if command -v node >/dev/null 2>&1; then
		check_js_syntax "${js_syntax_files[@]}"
		printf 'ok - js syntax\n'
	else
		printf 'skip - js syntax (node missing)\n'
	fi

	printf '==> shell tests\n'
	run_shell_tests

	printf 'all tests passed\n'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	run_all_tests "$@"
fi
