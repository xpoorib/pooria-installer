#!/bin/sh
# tests/test-pooriaup.sh — core pooriaup feature tests against a local
# dist server (no external network, no compilation).
. "$(dirname "$0")/lib.sh"

t_begin "pooriaup core features"

DIST="$T_TMP/dist"
mkdir -p "$DIST"
make_stub_toolchain "$DIST" 0.1.0 stable
make_stub_toolchain "$DIST" 0.2.0 prerelease
# both channels available: stable points at 0.1.0, prerelease at 0.2.0
printf '0.1.0\n' > "$DIST/channel-stable.txt"
printf '0.2.0\n' > "$DIST/channel-prerelease.txt"
printf '0.2.0\n0.1.0\n' > "$DIST/versions.txt"
# copy the manager + installer scripts into the dist (as releases do)
cp "$REPO_ROOT/pooriaup" "$REPO_ROOT/install.sh" "$DIST/"
( cd "$DIST" && sha256sum pooriaup install.sh > scripts.sha256 && \
  sha256sum pooriaup > pooriaup.sha256 && sha256sum install.sh > install.sh.sha256 )

PORT=$(start_dist_server "$DIST") || { _fail "dist server start"; t_end; exit 1; }
trap 'stop_dist_server' EXIT
BASE="http://$PORT"

fresh_test_home
export POORIA_DIST_BASE="$BASE"

# --- install latest stable -------------------------------------------------
run_pooriaup install
assert_rc "install exits 0" 0 "$RC"
assert_contains "install shows progress steps" "$OUT" "[1/6] Resolving"
assert_contains "install verifies checksum" "$OUT" "SHA-256 verified"
assert_file "active file written" "$POORIA_HOME/active"
assert_eq "active is 0.1.0" "0.1.0" "$(cat "$POORIA_HOME/active")"
assert_file "por shim exists" "$POORIA_HOME/bin/por"
assert_file "release metadata exists" "$POORIA_HOME/versions/0.1.0/.pooria-release"
assert_file "manifest copied" "$POORIA_HOME/versions/0.1.0/.manifest"
assert_file "PATH block in .profile" "$HOME/.profile"
assert_grep "PATH block marker" "$HOME/.profile" '# >>> pooriaup >>>'

# --- shim runs the active version -----------------------------------------
OUT=$("$POORIA_HOME/bin/por" version 2>&1); RC=$?
assert_rc "por shim runs" 0 "$RC"
assert_contains "por shim prints version" "$OUT" "pooria 0.1.0"

# Tool arguments and statuses cross the shim without manager-option parsing.
OUT=$("$POORIA_HOME/bin/por" args 'alpha beta' --literal 2>&1); RC=$?
assert_rc "por shim forwards arguments" 0 "$RC"
assert_contains "por shim preserves spaced argument" "$OUT" "arg=alpha beta"
assert_contains "por shim preserves option-like argument" "$OUT" "arg=--literal"
_POR_LOG="$T_TMP/por-calls.log"
: > "$_POR_LOG"
OUT=$(POORIA_TEST_POR_LOG="$_POR_LOG" "$POORIA_HOME/bin/por" exit 23 2>&1); RC=$?
assert_rc "por shim forwards tool exit status" 23 "$RC"
_calls=$(awk 'END { print NR+0 }' "$_POR_LOG")
assert_eq "por shim executes verified tool once" "1" "$_calls"

# --- already installed is a no-op -----------------------------------------
run_pooriaup install 0.1.0
assert_rc "reinstall exits 0" 0 "$RC"
assert_contains "already installed message" "$OUT" "already installed"

# A repeated install repairs a missing shim without duplicating PATH blocks.
rm -f "$POORIA_HOME/bin/por"
run_pooriaup install 0.1.0
assert_rc "repeated install repairs shim" 0 "$RC"
assert_file "shim restored by repeated install" "$POORIA_HOME/bin/por"

# --- second version + list --------------------------------------------------
run_pooriaup install 0.2.0 --channel prerelease
assert_rc "second install exits 0" 0 "$RC"
run_pooriaup list
assert_rc "list exits 0" 0 "$RC"
assert_contains "list shows both versions" "$OUT" "0.1.0"
assert_contains "list shows 0.2.0" "$OUT" "0.2.0"
assert_contains "list marks active" "$OUT" "* 0.2.0"

# --- use switches the active version --------------------------------------
run_pooriaup use 0.1.0
assert_rc "use exits 0" 0 "$RC"
assert_eq "active switched" "0.1.0" "$(cat "$POORIA_HOME/active")"
OUT=$("$POORIA_HOME/bin/por" version 2>&1)
assert_contains "shim follows switch" "$OUT" "pooria 0.1.0"

# --- rollback --------------------------------------------------------------
run_pooriaup rollback
assert_rc "rollback exits 0" 0 "$RC"
assert_eq "rollback restored 0.2.0" "0.2.0" "$(cat "$POORIA_HOME/active")"

# --- use of a missing version fails clearly --------------------------------
run_pooriaup use 9.9.9
assert_rc "use missing version exits 7" 7 "$RC"
assert_contains "use missing version message" "$OUT" "not installed"

# --- update --check --------------------------------------------------------
run_pooriaup update --check
assert_rc "update --check exits 0" 0 "$RC"
case "$OUT" in
  *"update available"*|*"up to date"*) _pass "update --check reports status" ;;
  *) _fail "update --check reports status" "got: $OUT" ;;
esac

# --- PATH idempotency ------------------------------------------------------
_blocks=$(grep -c '>>> pooriaup >>>' "$HOME/.profile")
run_pooriaup install --reinstall 0.1.0 --channel stable
_blocks2=$(grep -c '>>> pooriaup >>>' "$HOME/.profile")
assert_eq "PATH block stays single after reinstall" "$_blocks" "$_blocks2"

# --- no-modify-path --------------------------------------------------------
fresh_test_home
export POORIA_DIST_BASE="$BASE"
run_pooriaup install --no-modify-path
assert_rc "install --no-modify-path exits 0" 0 "$RC"
assert_no_file ".profile untouched" "$HOME/.profile"

# --- uninstall single version auto-switches --------------------------------
run_pooriaup install 0.1.0 --channel stable
run_pooriaup install 0.2.0 --channel prerelease
run_pooriaup uninstall 0.1.0
assert_rc "uninstall exits 0" 0 "$RC"
assert_no_file "0.1.0 removed" "$POORIA_HOME/versions/0.1.0"
assert_eq "active moved to remaining version" "0.2.0" "$(cat "$POORIA_HOME/active")"

# --- uninstall --all -------------------------------------------------------
run_pooriaup uninstall --all
assert_rc "uninstall --all exits 0" 0 "$RC"
assert_no_file "all versions gone" "$POORIA_HOME/versions/0.1.0"
assert_no_file "active cleared" "$POORIA_HOME/active"
if [ -f "$HOME/.profile" ] && grep -q '>>> pooriaup >>>' "$HOME/.profile"; then
  _fail "PATH block removed" "marker still in .profile"
else
  _pass "PATH block removed"
fi

# --- component: unavailable → pending --------------------------------------
fresh_test_home
export POORIA_DIST_BASE="$BASE"
run_pooriaup install
run_pooriaup component install lsp
assert_rc "component install exits 0" 0 "$RC"
assert_contains "pending component warning" "$OUT" "not available"
assert_grep "pending recorded in settings" "$POORIA_HOME/settings.conf" 'components\.pending=lsp'
run_pooriaup component list
assert_contains "component list shows pending" "$OUT" "pending:   lsp"

# --- doctor on a healthy install -------------------------------------------
run_pooriaup doctor
assert_rc "doctor exits 0" 0 "$RC"
assert_contains "doctor all checks passed" "$OUT" "checks passed"

# --- selftest --------------------------------------------------------------
run_pooriaup selftest
assert_rc "selftest exits 0" 0 "$RC"

# --- unsupported platform (fake uname) -------------------------------------
STUB="$T_TMP/stubbin"
mkdir -p "$STUB"
printf '#!/bin/sh\ncase "$1" in -m) echo sparc;; *) exec /bin/uname "$@";; esac\n' > "$STUB/uname"
chmod +x "$STUB/uname"
OUT=$(PATH="$STUB:$PATH" sh "$REPO_ROOT/pooriaup" install 2>&1); RC=$?
assert_rc "unsupported arch exits 5" 5 "$RC"
assert_contains "unsupported arch message" "$OUT" "unsupported or unrecognized architecture"

# --- unknown command / usage ----------------------------------------------
run_pooriaup frobnicate
assert_rc "unknown command exits 2" 2 "$RC"
run_pooriaup
assert_rc "no args exits 2" 2 "$RC"

t_end
