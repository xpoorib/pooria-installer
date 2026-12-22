#!/bin/sh
# build-toolchain.sh — fetch POORIA source at a ref, build `por` with make,
# and package it with package-toolchain.sh.
#
# Usage:
#   dist/build-toolchain.sh [--ref <tag|branch|sha>] [--version <ver>]
#        [--channel stable|prerelease] [--out dist/] [--repo owner/name]
#
# Defaults: ref=main, version resolved from `por version` after the build,
# repo=xpoorib/pooria-language. Requires: curl, tar, make, a C compiler.
set -eu

REF="main"; VERSION=""; CHANNEL="stable"; OUT="dist"
REPO="${POORIA_SOURCE_REPO:-xpoorib/pooria-language}"
API="${POORIA_GITHUB_API:-https://api.github.com}"
CODELOAD="https://codeload.github.com"

die() { echo "build-toolchain: error: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --ref)     REF=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --channel) CHANNEL=$2; shift 2 ;;
    --out)     OUT=$2; shift 2 ;;
    --os)      PKG_OS=$2; shift 2 ;;
    --repo)    REPO=$2; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

have curl || die "curl is required"
MAKE_CMD=make
if ! have make; then
  # MSYS2's mingw make ships as mingw32-make.exe
  if have mingw32-make; then MAKE_CMD=mingw32-make
  else die "make is required"
  fi
fi
have tar  || die "tar is required"
if ! have cc && ! have gcc && ! have clang; then
  die "a C compiler (cc/gcc/clang) is required"
fi

# resolve the ref to an immutable commit sha when possible
SHA=""
if SHA_JSON=$(curl -fsSL --max-time 60 -H "Accept: application/vnd.github+json" \
    "$API/repos/$REPO/commits/$REF" 2>/dev/null); then
  SHA=$(printf '%s' "$SHA_JSON" | awk '/"sha": "/ { s=$0; sub(/^ *"sha": "/, "", s); sub(/".*$/, "", s); print s; exit }')
fi
if [ -n "$SHA" ]; then
  URL="$CODELOAD/$REPO/tar.gz/$SHA"
  echo "==> source: $REPO@$SHA"
else
  URL="$CODELOAD/$REPO/tar.gz/refs/heads/$REF"
  echo "==> source: $REPO@$REF (sha unresolved — building moving ref)"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pooria-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

curl -fsSL --retry 3 --max-time 300 -o "$WORK/src.tar.gz" "$URL" || die "source download failed: $URL"
mkdir -p "$WORK/src"
tar -xzf "$WORK/src.tar.gz" -C "$WORK/src"
SRC=$(find "$WORK/src" -mindepth 1 -maxdepth 1 -type d | head -n 1)
[ -n "$SRC" ] || die "source archive layout unexpected"

PY_CMD=python3
command -v python3 >/dev/null 2>&1 || PY_CMD=python
echo "==> building (make, PYTHON=$PY_CMD)"
( cd "$SRC" && "$MAKE_CMD" PYTHON="$PY_CMD" ) > "$WORK/build.log" 2>&1 || {
  echo "build-toolchain: build failed — tail of log:" >&2
  tail -n 30 "$WORK/build.log" >&2
  exit 1
}
POR_BIN="$SRC/por"
[ -f "$SRC/por.exe" ] && POR_BIN="$SRC/por.exe"
[ -f "$POR_BIN" ] || die "build produced no ./por[.exe]"

if [ -z "$VERSION" ]; then
  VERSION=$("$POR_BIN" version 2>/dev/null | head -n 1 | grep -Eo '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)
  [ -n "$VERSION" ] || die "could not determine por version — pass --version"
fi

if [ -z "${PKG_OS:-}" ]; then
  case "$(uname -s)" in
    Linux)                PKG_OS=linux ;;
    Darwin)               PKG_OS=macos ;;
    MINGW*|MSYS*|CYGWIN*) PKG_OS=windows ;;
    *)                    PKG_OS=unknown ;;
  esac
fi
case "$(uname -m)" in
  x86_64|amd64)  PKG_ARCH=x86_64 ;;
  aarch64|arm64) PKG_ARCH=aarch64 ;;
  *)             PKG_ARCH=$(uname -m) ;;
esac

mkdir -p "$OUT"
set -- \
  --binary "$POR_BIN" \
  --version "$VERSION" \
  --os "$PKG_OS" \
  --arch "$PKG_ARCH" \
  --out "$OUT" \
  --channel "$CHANNEL" \
  --source-repo "$REPO" \
  --source-ref "${SHA:-$REF}" \
  --por-version "$VERSION" \
  --extra "$SRC/README.md" \
  --extra "$SRC/lib"
if [ -d "$SRC/examples" ]; then
  set -- "$@" --extra "$SRC/examples"
fi
# Windows: pull in the MinGW/UCRT runtime DLLs por.exe links against so the
# archive is self-contained on machines without MSYS2 installed.
if [ "$PKG_OS" = "windows" ] && command -v objdump >/dev/null 2>&1; then
  for dll in $(objdump -p "$POR_BIN" | awk '/DLL Name:/ {print $3}'); do
    for p in "/ucrt64/bin/$dll" "/mingw64/bin/$dll"; do
      if [ -f "$p" ]; then
        set -- "$@" --extra "$p"
        echo "==> runtime dll: ${p##*/}"
        break
      fi
    done
  done
fi
sh "$(dirname "$0")/package-toolchain.sh" "$@"

echo "==> done: $OUT"
