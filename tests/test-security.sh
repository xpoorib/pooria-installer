#!/bin/sh
# tests/test-security.sh — verification, archive-safety and fail-closed tests.
. "$(dirname "$0")/lib.sh"

t_begin "security: checksums, manifests, unsafe archives"

DIST="$T_TMP/dist"
mkdir -p "$DIST"
make_stub_toolchain "$DIST" 0.1.0 stable
cp "$REPO_ROOT/pooriaup" "$REPO_ROOT/install.sh" "$DIST/"
PORT=$(start_dist_server "$DIST") || { _fail "dist server start"; t_end; exit 1; }
trap 'stop_dist_server' EXIT
BASE="http://$PORT"

# --- 1. tampered toolchain asset must be refused (exit 4) -------------------
TAMPER="$T_TMP/tamper"
cp -r "$DIST" "$TAMPER"
_tamper_os=$(uname -s | tr 'A-Z' 'a-z' | sed 's/^darwin$/macos/')
case "$(uname -m)" in
  x86_64|amd64) _tamper_arch=x86_64 ;;
  aarch64|arm64) _tamper_arch=aarch64 ;;
  *) _tamper_arch=$(uname -m) ;;
esac
printf 'X' | dd of="$TAMPER/pooria-0.1.0-$_tamper_os-$_tamper_arch.tar.gz" \
  bs=1 seek=64 conv=notrunc 2>/dev/null
fresh_test_home
run_pooriaup install --dist-base "$TAMPER"
assert_rc "tampered asset refused with exit 4" 4 "$RC"
assert_contains "tamper error names the hash mismatch" "$OUT" "SHA-256 mismatch"
assert_no_file "tampered version not installed" "$POORIA_HOME/versions/0.1.0"

# --- 2. manifest SHA-256 pin mismatch must be refused -----------------------
fresh_test_home
run_pooriaup install --dist-base "$DIST"   # installs cleanly first
assert_rc "baseline install ok" 0 "$RC"
# now corrupt the pin and force a reinstall
OUT=$(POORIA_MANIFEST_SHA256=$(printf 'a%.0s' $(seq 1 64)) \
      sh "$REPO_ROOT/pooriaup" install 0.1.0 --reinstall --dist-base "$DIST" 2>&1); RC=$?
assert_rc "manifest pin mismatch exits 4" 4 "$RC"
assert_contains "pin mismatch message" "$OUT" "manifest checksum pin mismatch"

# --- 3. no checksum source at all → fail closed ----------------------------
NOSUM="$T_TMP/nosum"
mkdir -p "$NOSUM"
OS=$(uname -s | tr 'A-Z' 'a-z' | sed 's/^darwin$/macos/')
_arch=$(uname -m)
case $_arch in
  x86_64|amd64) ARCH=x86_64 ;;
  aarch64|arm64) ARCH=aarch64 ;;
  *) ARCH=$_arch ;;
esac
cp "$DIST/pooria-0.1.0-$OS-$ARCH.tar.gz" "$NOSUM/"
printf '0.1.0\n' > "$NOSUM/channel-stable.txt"
printf '0.1.0\n' > "$NOSUM/versions.txt"
fresh_test_home
run_pooriaup install --dist-base "$NOSUM"
assert_rc "missing checksum refused (exit 4)" 4 "$RC"
assert_contains "missing checksum message" "$OUT" "Refusing to install unverified artifacts"

# --- 4. unsafe archives are rejected before extraction ----------------------
fresh_test_home
BAD="$T_TMP/bad"
mkdir -p "$BAD"
# path-traversal member
python3 - "$BAD/pooria-0.1.0-$OS-$ARCH.tar.gz" <<'PYEOF'
import sys, tarfile, io
with tarfile.open(sys.argv[1], "w:gz") as tf:
    for name, payload in [("../escape.txt", b"pwn\n"),
                          ("pooria-x/../../etc-passwd", b"pwn\n")]:
        ti = tarfile.TarInfo(name); ti.size = len(payload)
        tf.addfile(ti, io.BytesIO(payload))
PYEOF
( cd "$BAD" && sha256sum "pooria-0.1.0-$OS-$ARCH.tar.gz" > "pooria-0.1.0-$OS-$ARCH.tar.gz.sha256" )
printf '0.1.0\n' > "$BAD/channel-stable.txt"
printf '0.1.0\n' > "$BAD/versions.txt"
run_pooriaup install --dist-base "$BAD"
assert_rc "traversal archive refused (exit 4)" 4 "$RC"
assert_contains "traversal rejection message" "$OUT" "unsafe archive"
assert_no_file "no escaped file was written" "$HOME/escape.txt"
assert_no_file "nothing installed" "$POORIA_HOME/versions/0.1.0"

# absolute-path member
python3 - "$BAD/pooria-0.1.0-$OS-$ARCH.tar.gz" <<'PYEOF'
import sys, tarfile, io
with tarfile.open(sys.argv[1], "w:gz") as tf:
    ti = tarfile.TarInfo("/tmp/pooria-abs-pwn"); ti.size = 4
    tf.addfile(ti, io.BytesIO(b"pwn\n"))
PYEOF
( cd "$BAD" && sha256sum "pooria-0.1.0-$OS-$ARCH.tar.gz" > "pooria-0.1.0-$OS-$ARCH.tar.gz.sha256" )
run_pooriaup install --dist-base "$BAD"
assert_rc "absolute-path archive refused (exit 4)" 4 "$RC"
assert_no_file "absolute path not written" "/tmp/pooria-abs-pwn"

# multi-top-level-dir archive
python3 - "$BAD/pooria-0.1.0-$OS-$ARCH.tar.gz" <<'PYEOF'
import sys, tarfile, io
with tarfile.open(sys.argv[1], "w:gz") as tf:
    for d in ("alpha", "beta"):
        ti = tarfile.TarInfo(d + "/f"); ti.size = 1
        tf.addfile(ti, io.BytesIO(b"x"))
PYEOF
( cd "$BAD" && sha256sum "pooria-0.1.0-$OS-$ARCH.tar.gz" > "pooria-0.1.0-$OS-$ARCH.tar.gz.sha256" )
run_pooriaup install --dist-base "$BAD"
assert_rc "multi-top archive refused (exit 4)" 4 "$RC"
assert_contains "multi-top message" "$OUT" "exactly one top-level directory"

# --- 5. manifest/os-arch mismatch is fatal ---------------------------------
fresh_test_home
MISM="$T_TMP/mismatch"
cp -r "$DIST" "$MISM"
if [ "$ARCH" = "aarch64" ]; then _wrong_arch=x86_64; else _wrong_arch=aarch64; fi
sed -i.bak "s/^arch=.*/arch=$_wrong_arch/" "$MISM/pooria-0.1.0-$OS-$ARCH.manifest" 2>/dev/null || \
  sed -i '' "s/^arch=.*/arch=$_wrong_arch/" "$MISM/pooria-0.1.0-$OS-$ARCH.manifest"
run_pooriaup install --dist-base "$MISM"
assert_rc "manifest arch mismatch exits 4" 4 "$RC"
assert_contains "arch mismatch message" "$OUT" "does not match host"

# --- 6. .sha256 sidecar and manifest disagree → refuse ----------------------
fresh_test_home
DIS="$T_TMP/disagree"
cp -r "$DIST" "$DIS"
printf '%064d  pooria-0.1.0-%s-%s.tar.gz\n' 0 "$OS" "$ARCH" > \
  "$DIS/pooria-0.1.0-$OS-$ARCH.tar.gz.sha256"
run_pooriaup install --dist-base "$DIS"
assert_rc "disagreeing checksums refused (exit 4)" 4 "$RC"
assert_contains "disagreement message" "$OUT" "checksum sources disagree"

# --- 7. a corrupt archive with a valid checksum must not be extracted ------
CORRUPT="$T_TMP/corrupt"
mkdir -p "$CORRUPT"
printf 'this is not a tar archive\n' > "$CORRUPT/pooria-0.1.0-$OS-$ARCH.tar.gz"
( cd "$CORRUPT" && sha256sum "pooria-0.1.0-$OS-$ARCH.tar.gz" > "pooria-0.1.0-$OS-$ARCH.tar.gz.sha256" )
printf '0.1.0\n' > "$CORRUPT/channel-stable.txt"
printf '0.1.0\n' > "$CORRUPT/versions.txt"
fresh_test_home
run_pooriaup install --dist-base "$CORRUPT"
assert_rc "corrupt archive refused (exit 4)" 4 "$RC"
assert_contains "corrupt archive diagnostic" "$OUT" "cannot read archive"
assert_no_file "corrupt archive not installed" "$POORIA_HOME/versions/0.1.0"

# --- 8. an interrupted/empty download leaves no partial artifact -----------
EMPTY="$T_TMP/empty"
mkdir -p "$EMPTY"
: > "$EMPTY/pooria-0.1.0-$OS-$ARCH.tar.gz"
( cd "$EMPTY" && sha256sum "pooria-0.1.0-$OS-$ARCH.tar.gz" > "pooria-0.1.0-$OS-$ARCH.tar.gz.sha256" )
printf '0.1.0\n' > "$EMPTY/channel-stable.txt"
printf '0.1.0\n' > "$EMPTY/versions.txt"
fresh_test_home
run_pooriaup install --dist-base "$EMPTY"
assert_rc "empty download refused (exit 3)" 3 "$RC"
assert_contains "empty download diagnostic" "$OUT" "download failed"
_partials=$(find "$POORIA_HOME/staging" -type f -name '*.part.*' 2>/dev/null | wc -l | tr -d ' ')
assert_eq "empty download leaves no partial files" "0" "$_partials"

# --- 9. archive symlinks are rejected even with a valid checksum -----------
LINK="$T_TMP/link"
mkdir -p "$LINK"
python3 - "$LINK/pooria-0.1.0-$OS-$ARCH.tar.gz" <<'PYEOF'
import sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as tf:
    ti = tarfile.TarInfo("pooria-0.1.0/por")
    ti.type = tarfile.SYMTYPE
    ti.linkname = "/tmp/pooria-escape"
    tf.addfile(ti)
PYEOF
( cd "$LINK" && sha256sum "pooria-0.1.0-$OS-$ARCH.tar.gz" > "pooria-0.1.0-$OS-$ARCH.tar.gz.sha256" )
printf '0.1.0\n' > "$LINK/channel-stable.txt"
printf '0.1.0\n' > "$LINK/versions.txt"
fresh_test_home
run_pooriaup install --dist-base "$LINK"
assert_rc "symlink archive refused (exit 4)" 4 "$RC"
assert_contains "symlink archive diagnostic" "$OUT" "unsafe archive"
assert_no_file "symlink archive not installed" "$POORIA_HOME/versions/0.1.0"

t_end
