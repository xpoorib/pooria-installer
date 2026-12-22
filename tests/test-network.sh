#!/bin/sh
# tests/test-network.sh — LIVE tests against api.github.com and codeload.
# Opt-in via POORIA_TEST_NETWORK=1 (requires outbound network).
. "$(dirname "$0")/lib.sh"

t_begin "live network: GitHub API + source build"

# --- 1. release index parses the real GitHub API ---------------------------
fresh_test_home
unset POORIA_DIST_BASE POORIA_OFFLINE 2>/dev/null || true
run_pooriaup install --no-build
# rc 5 = clean "no prebuilt assets yet" (today's upstream state); rc 0 =
# upstream has started publishing prebuilt assets and the install succeeded.
# Anything else = a real regression.
case "$RC" in
  0|5) _pass "API resolution completes (rc=$RC)" ;;
  *)   _fail "API resolution completes" "rc=$RC out=$OUT" ;;
esac
assert_file "release index cached" "$POORIA_HOME/cache/releases-xpoorib_pooria-language.txt"
assert_grep "index contains a real release" "$POORIA_HOME/cache/releases-xpoorib_pooria-language.txt" 'packages-0.1.0'

# --- 2. real source build (codeload + make) --------------------------------
run_pooriaup install --from-source --ref main
assert_rc "source build install exits 0" 0 "$RC"
assert_contains "source build recorded" "$OUT" "Building POORIA from source"
_srcmeta=$(find "$POORIA_HOME/versions" -maxdepth 2 -name .pooria-release 2>/dev/null | head -n 1)
assert_file "source metadata present" "$_srcmeta"
OUT=$("$POORIA_HOME/bin/por" version 2>&1)
assert_contains "built por runs" "$OUT" "pooria"

# --- 3. doctor is green after a real build ---------------------------------
run_pooriaup doctor
assert_rc "doctor green" 0 "$RC"

t_end
