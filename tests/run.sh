#!/bin/sh
# tests/run.sh — run the full POORIA installer test suite.
#
#   sh tests/run.sh              # core suite (offline, fast)
#   POORIA_TEST_NETWORK=1 sh tests/run.sh   # + live GitHub/source-build tests
#
# The core suite needs: sh, tar, curl or wget, a SHA-256 tool, python3
# (for unsafe-archive fixtures) and python3 http.server (local dist server).
# It never touches the real network.
set -u

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

FAILED=""
RAN=0

run_one() {
  _name=$1; _script=$2
  RAN=$((RAN + 1))
  printf '\n############################################################\n'
  printf '# %s\n' "$_name"
  printf '############################################################\n'
  if sh "$_script"; then
    printf '# %s: PASS\n' "$_name"
  else
    printf '# %s: FAIL\n' "$_name"
    FAILED="$FAILED $_name"
  fi
}

# prerequisite checks
for _tool in tar; do
  command -v "$_tool" >/dev/null 2>&1 || { echo "tests: missing required tool: $_tool" >&2; exit 1; }
done
command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || {
  echo "tests: need curl or wget" >&2; exit 1
}
command -v python3 >/dev/null 2>&1 || echo "tests: warning: python3 not found — unsafe-archive fixtures will be skipped" >&2

# 0. built-in selftest
run_one "pooriaup selftest" "$ROOT/tests/only-selftest.sh"

# 1. core features
run_one "core features" "$ROOT/tests/test-pooriaup.sh"

# 2. security
run_one "security" "$ROOT/tests/test-security.sh"

# 3. recovery
run_one "recovery" "$ROOT/tests/test-recovery.sh"

# 4. installer bootstrap
run_one "install.sh" "$ROOT/tests/test-install.sh"

# 5. live network tests (opt-in: GitHub API + real source build)
if [ "${POORIA_TEST_NETWORK:-0}" = 1 ]; then
  run_one "live network (GitHub + source build)" "$ROOT/tests/test-network.sh"
fi

printf '\n############################################################\n'
if [ -n "$FAILED" ]; then
  printf '# RESULT: FAILED:%s\n' "$FAILED"
  printf '############################################################\n'
  exit 1
fi
printf '# RESULT: all %d suites passed\n' "$RAN"
printf '############################################################\n'
exit 0
