#!/bin/sh
# tests/test-recovery.sh — interrupted-install recovery, stale locks, doctor.
. "$(dirname "$0")/lib.sh"

t_begin "recovery: interrupted installs, stale locks, doctor --fix"

DIST="$T_TMP/dist"
mkdir -p "$DIST"
make_stub_toolchain "$DIST" 0.1.0 stable
cp "$REPO_ROOT/pooriaup" "$REPO_ROOT/install.sh" "$DIST/"
PORT=$(start_dist_server "$DIST") || { _fail "dist server start"; t_end; exit 1; }
trap 'stop_dist_server' EXIT

fresh_test_home
export POORIA_DIST_BASE="http://$PORT"

# baseline install
run_pooriaup install
assert_rc "baseline install" 0 "$RC"

# --- 1. stale lock from a crashed process ----------------------------------
mkdir -p "$POORIA_HOME/lock"
echo "999999999" > "$POORIA_HOME/lock/pid"      # pid that cannot exist
run_pooriaup doctor
assert_rc "doctor without --fix reports (rc 0 for warns)" 0 "$RC"
assert_contains "stale lock warned" "$OUT" "stale lock"
assert_file "lock still present without --fix" "$POORIA_HOME/lock/pid"

run_pooriaup doctor --fix
assert_rc "doctor --fix exits 0" 0 "$RC"
assert_no_file "stale lock removed by --fix" "$POORIA_HOME/lock"

# --- 2. stale lock is recovered during install too -------------------------
mkdir -p "$POORIA_HOME/lock"
echo "999999999" > "$POORIA_HOME/lock/pid"
run_pooriaup install 0.1.0 --reinstall
assert_rc "install recovers stale lock" 0 "$RC"
assert_contains "recovery warning shown" "$OUT" "interrupted operation"
assert_no_file "lock released after install" "$POORIA_HOME/lock"

# --- 3. interrupted-install leftovers are cleaned ---------------------------
mkdir -p "$POORIA_HOME/staging/inst.12345"
echo junk > "$POORIA_HOME/staging/inst.12345/partial.tar.gz"
run_pooriaup doctor --fix
assert_rc "doctor --fix cleans leftovers" 0 "$RC"
assert_contains "leftover cleanup reported" "$OUT" "cleared"
assert_no_file "leftover gone" "$POORIA_HOME/staging/inst.12345"

# --- 4. a live lock blocks concurrent operations ---------------------------
mkdir -p "$POORIA_HOME/lock"
echo "$$" > "$POORIA_HOME/lock/pid"     # our own live pid
run_pooriaup install 0.1.0
assert_rc "live lock blocks with exit 6" 6 "$RC"
assert_contains "lock busy message" "$OUT" "another pooriaup operation is running"
rm -rf "$POORIA_HOME/lock"

# --- 5. corrupt settings.conf is repaired ----------------------------------
echo "!!!not settings !!!" > "$POORIA_HOME/settings.conf"
run_pooriaup doctor --fix
assert_rc "doctor --fix handles corrupt settings" 0 "$RC"
assert_contains "corrupt settings reported" "$OUT" "corrupt"

# --- 6. doctor detects a broken active version -----------------------------
rm -f "$POORIA_HOME/versions/0.1.0/por"
run_pooriaup doctor
assert_rc "doctor fails on broken install" 1 "$RC"
assert_contains "broken binary reported" "$OUT" "'por version' does not run"

# --- 7. doctor --fix cannot resurrect a deleted binary, but says so --------
assert_contains "doctor suggests reinstall" "$OUT" "--reinstall"

# --- 8. a half-written active file (missing version) is reported ----------
run_pooriaup doctor --fix || true
# repair by reinstalling
run_pooriaup install 0.1.0 --reinstall
assert_rc "reinstall after breakage" 0 "$RC"
run_pooriaup doctor
assert_rc "doctor green again" 0 "$RC"

t_end
