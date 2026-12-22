#!/bin/sh
# tests/only-selftest.sh — wrapper so run.sh can invoke the built-in selftest.
. "$(dirname "$0")/lib.sh"
t_begin "pooriaup selftest"
run_pooriaup selftest
assert_rc "selftest exits 0" 0 "$RC"
assert_contains "selftest passes" "$OUT" "all checks passed"
t_end
