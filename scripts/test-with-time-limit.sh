#!/usr/bin/env bash
# Runs the given `swift test` command for `make test` when TEST_TIME_LIMIT (in seconds) is set,
# as in CI. When the tests run longer than that, prints the thread stacks of the test process
# and stops it, so a frozen run shows what it is stuck on. Building does not count.
set -uo pipefail

"$@" &
command_pid=$!

is_part_of_command() {
    local pid=$1
    while [ "${pid:-0}" -gt 1 ]; do
        [ "$pid" -eq "$command_pid" ] && return 0
        pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
    done
    return 1
}

test_process() {
    local pid
    for pid in $(pgrep -f swiftpm-testing-helper); do
        is_part_of_command "$pid" && echo "$pid" && return
    done
}

save_state() {
    local pid=$1 file=$2
    {
        echo "Process $pid: $(ps -o comm= -p "$pid")"
        lsof -a -p "$pid" -d 0-2
    } >"$file"
    sample "$pid" 3 -file "$file.stacks" >/dev/null 2>&1 ||
        sudo -n sample "$pid" 3 -file "$file.stacks" >/dev/null 2>>"$file"
    cat "$file.stacks" >>"$file"
}

stop_frozen_run() {
    local tests=$1 runner reports
    runner=$(ps -o ppid= -p "$tests" | tr -d ' ')
    reports=$(mktemp -d)
    save_state "$tests" "$reports/tests"
    save_state "$runner" "$reports/runner"
    kill -KILL "$tests" "$runner"
    wait "$command_pid"
    printf '\n::group::Thread stacks of the tests\n'
    cat "$reports/tests"
    printf '::endgroup::\n::group::Thread stacks of swift test\n'
    cat "$reports/runner"
    printf '::endgroup::\n::error::The tests were still running after %ss. Their thread stacks are printed above.\n' "$TEST_TIME_LIMIT"
}

seconds=0
while kill -0 "$command_pid" 2>/dev/null; do
    sleep 1
    pid=$(test_process)
    [ -n "$pid" ] || continue
    seconds=$((seconds + 1))
    if [ "$seconds" -ge "$TEST_TIME_LIMIT" ]; then
        stop_frozen_run "$pid"
        exit 1
    fi
done
wait "$command_pid"
