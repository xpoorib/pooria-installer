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

# --- 9. installed binaries are checked before later execution -------------
assert_file "integrity metadata written" "$POORIA_HOME/versions/0.1.0/.pooria-integrity"
cp "$POORIA_HOME/versions/0.1.0/por" "$T_TMP/por.original"
printf '#!/bin/sh\necho tampered\n' > "$POORIA_HOME/versions/0.1.0/por"
chmod 0755 "$POORIA_HOME/versions/0.1.0/por"
run_pooriaup use 0.1.0
assert_rc "use refuses a changed binary" 1 "$RC"
assert_contains "use reports broken binary" "$OUT" "cannot activate broken version"
OUT=$("$POORIA_HOME/bin/por" version 2>&1); RC=$?
assert_rc "shim refuses a changed binary" 127 "$RC"
assert_contains "shim reports checksum mismatch" "$OUT" "checksum mismatch"
run_pooriaup repair 0.1.0
assert_rc "repair restores changed binary" 0 "$RC"
OUT=$("$POORIA_HOME/bin/por" version 2>&1)
assert_contains "repaired binary runs" "$OUT" "pooria 0.1.0"

printf '../outside\n' > "$POORIA_HOME/active"
OUT=$("$POORIA_HOME/bin/por" version 2>&1); RC=$?
assert_rc "shim rejects unsafe active metadata" 127 "$RC"
assert_contains "unsafe active metadata diagnostic" "$OUT" "unsafe active version"
printf '0.1.0\n' > "$POORIA_HOME/active"

# Legacy installations without integrity metadata are not executed until a
# verified repair recreates the metadata.
mv "$POORIA_HOME/versions/0.1.0/.pooria-integrity" "$T_TMP/integrity.saved"
OUT=$("$POORIA_HOME/bin/por" version 2>&1); RC=$?
assert_rc "legacy shim refuses missing integrity metadata" 127 "$RC"
assert_contains "legacy metadata diagnostic" "$OUT" "missing por integrity metadata"
run_pooriaup use 0.1.0
assert_rc "legacy use refuses missing integrity metadata" 1 "$RC"
run_pooriaup repair 0.1.0
assert_rc "repair migrates legacy installation" 0 "$RC"
assert_file "repair recreates integrity metadata" "$POORIA_HOME/versions/0.1.0/.pooria-integrity"

# Active and integrity metadata must be regular files, not links.
mv "$POORIA_HOME/active" "$T_TMP/active.saved"
ln -s "$T_TMP/active.saved" "$POORIA_HOME/active"
OUT=$("$POORIA_HOME/bin/por" version 2>&1); RC=$?
assert_rc "shim rejects active symlink" 127 "$RC"
rm -f "$POORIA_HOME/active"
mv "$T_TMP/active.saved" "$POORIA_HOME/active"
mv "$POORIA_HOME/versions/0.1.0/.pooria-integrity" "$T_TMP/integrity.real"
ln -s "$T_TMP/integrity.real" "$POORIA_HOME/versions/0.1.0/.pooria-integrity"
OUT=$("$POORIA_HOME/bin/por" version 2>&1); RC=$?
assert_rc "shim rejects integrity symlink" 127 "$RC"
run_pooriaup use 0.1.0
assert_rc "use rejects integrity symlink" 1 "$RC"
run_pooriaup repair 0.1.0
assert_rc "repair replaces linked integrity metadata" 0 "$RC"
assert_file "linked integrity metadata replaced" "$POORIA_HOME/versions/0.1.0/.pooria-integrity"

# Active replacement must not treat a directory as a container or follow a
# symlink to another file.
mv "$POORIA_HOME/active" "$T_TMP/active.saved"
mkdir "$POORIA_HOME/active"
run_pooriaup use 0.1.0
assert_rc "active directory target is refused" 1 "$RC"
assert_file "active directory target is preserved" "$POORIA_HOME/active"
rm -rf "$POORIA_HOME/lock"
rm -rf "$POORIA_HOME/active"
mv "$T_TMP/active.saved" "$POORIA_HOME/active"
mv "$POORIA_HOME/active" "$T_TMP/active-target"
ln -s "$T_TMP/active-target" "$POORIA_HOME/active"
run_pooriaup use 0.1.0
assert_rc "active symlink can be replaced safely" 0 "$RC"
assert_eq "active symlink itself was replaced" "0" "$([ -L "$POORIA_HOME/active" ] && echo 1 || echo 0)"
assert_eq "active symlink target was not modified" "0.1.0" "$(cat "$T_TMP/active-target")"

# --- 10. a failed replacement restores the previous installation ----------
MV_REAL=$(command -v mv)
MV_STUB="$T_TMP/mv-stub"
mkdir -p "$MV_STUB"
cat > "$MV_STUB/mv" <<EOF
#!/bin/sh
last=""; prev=""
for arg in "\$@"; do prev=\$last; last=\$arg; done
case "\$last" in
  "$POORIA_HOME/versions/0.1.0")
    case "\$prev" in */staging/inst.*) exit 1 ;; esac
    ;;
esac
exec "$MV_REAL" "\$@"
EOF
chmod 0755 "$MV_STUB/mv"
OUT=$(PATH="$MV_STUB:$PATH" POORIA_HOME="$POORIA_HOME" sh "$REPO_ROOT/pooriaup" install 0.1.0 --reinstall 2>&1); RC=$?
assert_rc "failed replacement exits nonzero" 1 "$RC"
OUT=$("$POORIA_HOME/bin/por" version 2>&1)
assert_contains "failed replacement preserves old binary" "$OUT" "pooria 0.1.0"
_backups=$(find "$POORIA_HOME/versions" -maxdepth 1 -name '0.1.0.previous.*' | wc -l | tr -d ' ')
assert_eq "failed replacement leaves no backup" "0" "$_backups"

# --- 11. force is limited to incomplete-directory recovery ----------------
mkdir -p "$POORIA_HOME/versions/9.9.9"
printf 'incomplete\n' > "$POORIA_HOME/versions/9.9.9/partial"
run_pooriaup uninstall 9.9.9
assert_rc "incomplete version needs force" 7 "$RC"
assert_file "incomplete version retained without force" "$POORIA_HOME/versions/9.9.9/partial"
run_pooriaup uninstall 9.9.9 --force
assert_rc "force removes incomplete version" 0 "$RC"
assert_no_file "incomplete version removed with force" "$POORIA_HOME/versions/9.9.9"
mkdir -p "$FAKE_HOME/victim"
printf 'keep\n' > "$FAKE_HOME/victim/sentinel"
run_pooriaup component uninstall ../../victim
assert_rc "component traversal is rejected" 2 "$RC"
assert_file "component traversal cannot delete outside" "$FAKE_HOME/victim/sentinel"

# --- 12. an unwritable install parent fails before downloading --------------
fresh_test_home
mkdir -p "$FAKE_HOME/blocked"
chmod 500 "$FAKE_HOME/blocked"
if [ "$(id -u)" -eq 0 ]; then
  _pass "permission denial test skipped for root"
else
  POORIA_HOME="$FAKE_HOME/blocked/.pooria"
  export POORIA_HOME
  run_pooriaup install --dist-base "$DIST"
  assert_rc "unwritable install parent exits 1" 1 "$RC"
  assert_contains "permission diagnostic" "$OUT" "permission denied"
  assert_no_file "no toolchain installed in unwritable parent" "$POORIA_HOME/versions/0.1.0"
fi
chmod 700 "$FAKE_HOME/blocked"

t_end
