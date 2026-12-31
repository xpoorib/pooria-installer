#!/bin/sh
# tests/test-install.sh — install.sh bootstrap: online, offline, idempotent
# PATH handling, uninstall (with and without a working pooriaup).
. "$(dirname "$0")/lib.sh"

t_begin "install.sh bootstrap"

DIST="$T_TMP/dist"
mkdir -p "$DIST"
make_stub_toolchain "$DIST" 0.1.0 stable
cp "$REPO_ROOT/pooriaup" "$REPO_ROOT/install.sh" "$DIST/"
( cd "$DIST" && sha256sum pooriaup > pooriaup.sha256 )
PORT=$(start_dist_server "$DIST") || { _fail "dist server start"; t_end; exit 1; }
trap 'stop_dist_server' EXIT
BASE="http://$PORT"

OS=$(uname -s | tr 'A-Z' 'a-z' | sed 's/^darwin$/macos/')
_arch=$(uname -m)
case $_arch in
  x86_64|amd64) ARCH=x86_64 ;;
  aarch64|arm64) ARCH=aarch64 ;;
  *) ARCH=$_arch ;;
esac

# --- 1. full online install -------------------------------------------------
fresh_test_home
OUT=$(HOME="$HOME" POORIA_MANAGER_URL="$DIST/pooriaup" POORIA_DIST_BASE="$BASE" \
      sh "$REPO_ROOT/install.sh" 2>&1); RC=$?
assert_rc "online install exits 0" 0 "$RC"
assert_contains "manager checksum verified" "$OUT" "pooriaup script SHA-256 verified"
assert_contains "toolchain checksum verified" "$OUT" "SHA-256 verified"
assert_file "pooriaup persisted in bin" "$POORIA_HOME/bin/pooriaup"
assert_file "por shim present" "$POORIA_HOME/bin/por"
assert_grep "PATH block written" "$HOME/.profile" '# >>> pooriaup >>>'
OUT=$("$POORIA_HOME/bin/por" version 2>&1)
assert_contains "por runs after install" "$OUT" "pooria 0.1.0"
OUT=$(sh "$POORIA_HOME/bin/pooriaup" version 2>&1)
assert_contains "pooriaup available after install" "$OUT" "pooriaup 0.1.0"

# --- 2. re-run is idempotent (PATH block stays single) ----------------------
OUT=$(HOME="$HOME" POORIA_MANAGER_URL="$DIST/pooriaup" POORIA_DIST_BASE="$BASE" \
      sh "$REPO_ROOT/install.sh" 2>&1); RC=$?
assert_rc "re-run exits 0" 0 "$RC"
_n=$(grep -c '>>> pooriaup >>>' "$HOME/.profile")
assert_eq "single PATH block after re-run" "1" "$_n"

# --- 3. --dry-run changes nothing ------------------------------------------
fresh_test_home
run_install --dry-run --dist-base "$BASE" --manager-url "$DIST/pooriaup"
assert_rc "dry-run exits 0" 0 "$RC"
assert_contains "dry-run announces" "$OUT" "[dry-run]"
assert_no_file "dry-run created no home" "$POORIA_HOME"

# --- 4. offline bundle install --------------------------------------------
BUNDLE="$T_TMP/pooria-0.1.0-offline-$OS-$ARCH.tar.gz"
sh "$REPO_ROOT/dist/make-offline-bundle.sh" --dist "$DIST" --version 0.1.0 \
   --os "$OS" --arch "$ARCH" --out "$BUNDLE" >/dev/null || { _fail "bundle build"; t_end; exit 1; }
assert_file "bundle exists" "$BUNDLE"
assert_file "bundle checksum exists" "$BUNDLE.sha256"

# A bundle without its own checksum must not be extracted, even though the
# inner toolchain has a checksum.
NOSUM_BUNDLE="$T_TMP/pooria-0.1.0-offline-$OS-$ARCH-no-sum.tar.gz"
cp "$BUNDLE" "$NOSUM_BUNDLE"
fresh_test_home
OUT=$(HOME="$HOME" POORIA_MANAGER_URL= sh "$REPO_ROOT/install.sh" --offline "$NOSUM_BUNDLE" 2>&1); RC=$?
assert_rc "offline bundle without checksum refused" 1 "$RC"
assert_contains "offline missing checksum diagnostic" "$OUT" "no checksum sidecar"
assert_no_file "unverified offline bundle created no home" "$POORIA_HOME"

# An archive with multiple roots must not be resolved by picking the first
# directory; both the outer checksum and the layout are required.
BAD_LAYOUT="$T_TMP/ambiguous-offline.tar.gz"
mkdir -p "$T_TMP/bad-layout/one" "$T_TMP/bad-layout/two"
printf 'one\n' > "$T_TMP/bad-layout/one/file"
printf 'two\n' > "$T_TMP/bad-layout/two/file"
tar -czf "$BAD_LAYOUT" -C "$T_TMP/bad-layout" one two
( cd "$T_TMP" && sha256sum "$(basename "$BAD_LAYOUT")" > "$(basename "$BAD_LAYOUT").sha256" )
fresh_test_home
OUT=$(HOME="$HOME" POORIA_MANAGER_URL= sh "$REPO_ROOT/install.sh" --offline "$BAD_LAYOUT" 2>&1); RC=$?
assert_rc "ambiguous offline layout refused" 1 "$RC"
assert_contains "ambiguous layout diagnostic" "$OUT" "exactly one top-level directory"
assert_no_file "ambiguous offline bundle created no home" "$POORIA_HOME"

fresh_test_home
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --offline "$BUNDLE" 2>&1); RC=$?
assert_rc "offline install exits 0" 0 "$RC"
assert_contains "offline install verified script" "$OUT" "pooriaup script SHA-256 verified"
OUT=$("$POORIA_HOME/bin/por" version 2>&1)
assert_contains "offline por runs" "$OUT" "pooria 0.1.0"

# offline update-check must not hit the network (no dist base configured)
run_pooriaup list
assert_rc "offline list exits 0" 0 "$RC"

# --- 5. uninstall with working pooriaup (--purge removes home) -------------
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --uninstall --purge 2>&1); RC=$?
assert_rc "uninstall --purge exits 0" 0 "$RC"
assert_no_file "home removed" "$POORIA_HOME"
if [ -f "$HOME/.profile" ]; then
  if grep -q '>>> pooriaup >>>' "$HOME/.profile"; then
    _fail "PATH block removed" "marker still present"
  else
    _pass "PATH block removed"
  fi
else
  _pass "PATH block removed (no .profile)"
fi

# --- 5b. uninstall without --purge keeps settings, removes versions --------
fresh_test_home
OUT=$(HOME="$HOME" POORIA_MANAGER_URL="$DIST/pooriaup" POORIA_DIST_BASE="$BASE" \
      sh "$REPO_ROOT/install.sh" 2>&1); RC=$?
assert_rc "setup for non-purge uninstall" 0 "$RC"
printf 'stale\n' > "$POORIA_HOME/bin/stale-shim"
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --uninstall 2>&1); RC=$?
assert_rc "uninstall without --purge exits 0" 0 "$RC"
assert_no_file "versions removed" "$POORIA_HOME/versions/0.1.0"
assert_file "settings kept without --purge" "$POORIA_HOME/settings.conf"
assert_file "pooriaup manager kept without --purge" "$POORIA_HOME/bin/pooriaup"
assert_no_file "successful manager uninstall removes stale shims" "$POORIA_HOME/bin/stale-shim"

# --- 5c. an unverified persisted manager is never executed -----------------
fresh_test_home
OUT=$(HOME="$HOME" POORIA_MANAGER_URL="$DIST/pooriaup" POORIA_DIST_BASE="$BASE" \
      sh "$REPO_ROOT/install.sh" 2>&1); RC=$?
assert_rc "setup for unverified-manager uninstall" 0 "$RC"
_marker="$T_TMP/unverified-manager-ran"
printf '#!/bin/sh\nprintf ran > "%s"\n' "$_marker" > "$POORIA_HOME/bin/pooriaup"
chmod 0755 "$POORIA_HOME/bin/pooriaup"
printf '%064d  pooriaup\n' 0 > "$POORIA_HOME/bin/pooriaup.sha256"
printf 'stale\n' > "$POORIA_HOME/bin/stale-shim"
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --uninstall 2>&1); RC=$?
assert_rc "unverified manager falls back to cleanup" 0 "$RC"
assert_no_file "unverified manager was not executed" "$_marker"
assert_file "unverified manager retained for recovery" "$POORIA_HOME/bin/pooriaup"
assert_no_file "fallback removes stale shims" "$POORIA_HOME/bin/stale-shim"
assert_contains "unverified manager warning" "$OUT" "not verified"

# A linked bin directory must not make an external manager executable.
fresh_test_home
mkdir -p "$POORIA_HOME" "$T_TMP/external-bin"
_marker="$T_TMP/linked-manager-ran"
printf '#!/bin/sh\nprintf ran > "%s"\n' "$_marker" > "$T_TMP/external-bin/pooriaup"
chmod 0755 "$T_TMP/external-bin/pooriaup"
( cd "$T_TMP/external-bin" && sha256sum pooriaup > pooriaup.sha256 )
ln -s "$T_TMP/external-bin" "$POORIA_HOME/bin"
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --uninstall 2>&1); RC=$?
assert_rc "linked manager directory falls back to cleanup" 0 "$RC"
assert_no_file "linked manager was not executed" "$_marker"
assert_file "linked external manager was not removed" "$T_TMP/external-bin/pooriaup"
assert_contains "linked manager directory warning" "$OUT" "manager directory"

# --- 6. uninstall works even when pooriaup is broken -----------------------
fresh_test_home
OUT=$(HOME="$HOME" POORIA_MANAGER_URL="$DIST/pooriaup" POORIA_DIST_BASE="$BASE" \
      sh "$REPO_ROOT/install.sh" 2>&1); RC=$?
assert_rc "setup for broken-uninstall test" 0 "$RC"
rm -f "$POORIA_HOME/bin/pooriaup"          # break the manager
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --uninstall --purge 2>&1); RC=$?
assert_rc "uninstall without pooriaup exits 0" 0 "$RC"
assert_no_file "home removed anyway" "$POORIA_HOME"

# --- 7. bad platform message (simulate Windows) ----------------------------
STUB="$T_TMP/stubbin"
mkdir -p "$STUB"
printf '#!/bin/sh\ncase "$1" in -s) echo MINGW64_NT-10.0;; *) exec /bin/uname "$@";; esac\n' > "$STUB/uname"
chmod +x "$STUB/uname"
OUT=$(PATH="$STUB:$PATH" sh "$REPO_ROOT/install.sh" 2>&1); RC=$?
assert_rc "windows host exits 1" 1 "$RC"
assert_contains "points at install.ps1" "$OUT" "install.ps1"

# --- 8. incomplete PATH blocks are never used as rewrite input -------------
fresh_test_home
_original='before
# >>> pooriaup >>>
after'
printf '%s\n' "$_original" > "$HOME/.profile"
OUT=$(HOME="$HOME" sh "$REPO_ROOT/install.sh" --uninstall 2>&1); RC=$?
assert_rc "incomplete PATH block is reported" 1 "$RC"
assert_eq "incomplete PATH block preserved" "$_original" "$(cat "$HOME/.profile")"

# --- 9. unknown option ------------------------------------------------------
run_install --bogus
assert_rc "unknown option exits 1" 1 "$RC"

t_end
