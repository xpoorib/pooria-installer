#!/bin/sh
# tests/lib.sh — tiny POSIX test harness shared by the test scripts.
# Usage: . "$(dirname "$0")/lib.sh"  then use t_run / assert_* helpers.

T_PASS=0
T_FAIL=0
T_NAME="${T_NAME:-unnamed test}"
T_TMP=""

# macOS/BSD compatibility: tests use sha256sum; macOS ships shasum/openssl.
# A shell function is inherited by the test scripts' subshells.
if ! command -v sha256sum >/dev/null 2>&1; then
  if command -v shasum >/dev/null 2>&1; then
    sha256sum() { shasum -a 256 "$@"; }
  elif command -v openssl >/dev/null 2>&1; then
    sha256sum() {
      for _f in "$@"; do
        printf '%s  %s\n' "$(openssl dgst -sha256 "$_f" | awk '{print $NF}')" "$_f"
      done
    }
  fi
fi

t_begin() {
  T_NAME=$1
  T_TMP=$(mktemp -d "${TMPDIR:-/tmp}/pooria-test.XXXXXX")
  export T_TMP
  printf '\n--- %s\n' "$T_NAME"
}

t_end() {
  [ -n "$T_TMP" ] && rm -rf "$T_TMP"
  if [ "$T_FAIL" -gt 0 ]; then
    printf '=== %s: %d passed, %d FAILED\n' "$T_NAME" "$T_PASS" "$T_FAIL"
    return 1
  fi
  printf '=== %s: %d passed\n' "$T_NAME" "$T_PASS"
  return 0
}

_pass() { T_PASS=$((T_PASS + 1)); printf '  ok    %s\n' "$1"; }
_fail() { T_FAIL=$((T_FAIL + 1)); printf '  FAIL  %s\n' "$1" >&2; [ $# -gt 1 ] && printf '        %s\n' "$2" >&2; }

# assert_eq NAME EXPECTED ACTUAL
assert_eq() {
  if [ "$2" = "$3" ]; then _pass "$1"; else _fail "$1" "expected [$2] got [$3]"; fi
}

# assert_rc NAME EXPECTED_RC ACTUAL_RC
assert_rc() { assert_eq "$1" "$2" "$3"; }

# assert_contains NAME HAYSTACK NEEDLE
assert_contains() {
  case "$2" in
    *"$3"*) _pass "$1" ;;
    *) _fail "$1" "expected output to contain [$3], got: $2" ;;
  esac
}

# assert_not_contains NAME HAYSTACK NEEDLE
assert_not_contains() {
  case "$2" in
    *"$3"*) _fail "$1" "expected output NOT to contain [$3]" ;;
    *) _pass "$1" ;;
  esac
}

# assert_file NAME PATH
assert_file() {
  if [ -e "$2" ]; then _pass "$1"; else _fail "$1" "missing file: $2"; fi
}

# assert_no_file NAME PATH
assert_no_file() {
  if [ -e "$2" ]; then _fail "$1" "file should not exist: $2"; else _pass "$1"; fi
}

# assert_grep NAME PATH PATTERN
assert_grep() {
  if grep -qE "$3" "$2" 2>/dev/null; then _pass "$1"; else _fail "$1" "pattern [$3] not found in $2"; fi
}

# ------------------------------------------------------------- fixtures
REPO_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
export REPO_ROOT

# make_stub_toolchain OUTDIR VERSION [CHANNEL]
# Creates a *stub* toolchain artifact set (no compilation needed): the `por`
# binary is a shell script that prints a version — perfect for exercising
# the whole install pipeline quickly and offline.
make_stub_toolchain() {
  _mo_out=$1; _mo_ver=$2; _mo_ch=${3:-stable}
  _mo_bindir="$T_TMP/stub-bin-$_mo_ver"
  mkdir -p "$_mo_bindir" "$_mo_out"
  _mo_os=$(uname -s | tr 'A-Z' 'a-z' | sed 's/^linux$/linux/;s/^darwin$/macos/')
  case "$(uname -m)" in
    x86_64|amd64)  _mo_arch=x86_64 ;;
    aarch64|arm64) _mo_arch=aarch64 ;;
    *)             _mo_arch=$(uname -m) ;;
  esac
  cat > "$_mo_bindir/por" <<STUB
#!/bin/sh
# POORIA stub toolchain (test fixture)
if [ -n "\${POORIA_TEST_POR_LOG:-}" ]; then
  printf 'call\\n' >> "\$POORIA_TEST_POR_LOG"
fi
case "\${1:-version}" in
  version|--version) echo "pooria $_mo_ver" ;;
  args)
    shift
    for _por_arg in "\$@"; do printf 'arg=%s\n' "\$_por_arg"; done
    ;;
  exit) exit "\${2:-0}" ;;
  *) echo "pooria $_mo_ver (stub)" ;;
esac
STUB
  chmod 0755 "$_mo_bindir/por"
  sh "$REPO_ROOT/dist/package-toolchain.sh" \
    --binary "$_mo_bindir/por" \
    --version "$_mo_ver" --os "$_mo_os" \
    --arch "$_mo_arch" \
    --out "$_mo_out" --channel "$_mo_ch" >/dev/null || {
      echo "make_stub_toolchain: package-toolchain FAILED (ver=$_mo_ver os=$_mo_os arch=$_mo_arch)" >&2
    }
  _mo_asset="pooria-$_mo_ver-$_mo_os-$_mo_arch.tar.gz"
  if [ ! -f "$_mo_out/$_mo_asset" ]; then
    echo "make_stub_toolchain: expected asset missing: $_mo_asset ; dist has: $(ls "$_mo_out" 2>/dev/null | tr '\n' ' ')" >&2
    _fail "stub asset $_mo_asset created"
  fi
  printf '%s\n' "$_mo_ver" > "$_mo_out/channel-$_mo_ch.txt"
  printf '%s\n' "$_mo_ver" > "$_mo_out/versions.txt"
}

# start_dist_server DIR → prints "host:port" (uses python3)
DIST_SERVER_PID=""
DIST_SERVER_ADDR=""
start_dist_server() {
  _sd_base=$(( ($(date +%s) % 15000) + 20000 + ($$ % 5000) ))
  _sd_try=0
  while [ $_sd_try -lt 30 ]; do
    _sd_port=$((_sd_base + _sd_try))
    ( cd "$1" && exec python3 -m http.server "$_sd_port" --bind 127.0.0.1 ) >/dev/null 2>&1 &
    DIST_SERVER_PID=$!
    # give it a moment; if the port was taken, python exits at once
    _sd_i=0
    while [ $_sd_i -lt 20 ]; do
      if ! kill -0 "$DIST_SERVER_PID" 2>/dev/null; then break; fi
      if have_curl_probe "$_sd_port"; then
        DIST_SERVER_ADDR="127.0.0.1:$_sd_port"
        printf '%s\n' "$DIST_SERVER_ADDR"
        return 0
      fi
      _sd_i=$((_sd_i + 1))
      sleep 0.1 2>/dev/null || sleep 1
    done
    kill "$DIST_SERVER_PID" 2>/dev/null || true
    wait "$DIST_SERVER_PID" 2>/dev/null || true
    DIST_SERVER_PID=""
    _sd_try=$((_sd_try + 1))
  done
  return 1
}

have_curl_probe() {
  curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:$1/" 2>/dev/null
}

stop_dist_server() {
  [ -n "$DIST_SERVER_PID" ] && kill "$DIST_SERVER_PID" 2>/dev/null || true
  DIST_SERVER_PID=""
}

# fresh_test_home → sets HOME + POORIA_HOME to a NEW empty sandbox
fresh_test_home() {
  [ -n "${FAKE_HOME:-}" ] && rm -rf "$FAKE_HOME"
  FAKE_HOME="$T_TMP/home.$$.$(date +%s%N 2>/dev/null || date +%s)"
  mkdir -p "$FAKE_HOME"
  export HOME="$FAKE_HOME"
  export POORIA_HOME="$FAKE_HOME/.pooria"
  export NO_COLOR=1
  export POORIA_NO_AUTO_CHECK=1
}

# run_pooriaup ARGS... → captures stdout+stderr in $OUT, rc in $RC
run_pooriaup() {
  OUT=$(sh "$REPO_ROOT/pooriaup" "$@" 2>&1)
  RC=$?
  export OUT RC
}

# run_install ARGS... (install.sh)
run_install() {
  OUT=$(sh "$REPO_ROOT/install.sh" "$@" 2>&1)
  RC=$?
  export OUT RC
}
