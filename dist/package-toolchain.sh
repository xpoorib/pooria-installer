#!/bin/sh
# package-toolchain.sh — build a POORIA release artifact set from a built
# `por` binary (or a pre-staged directory).
#
# Produces, in --out:
#   pooria-<ver>-<os>-<arch>.tar.gz          the toolchain archive
#   pooria-<ver>-<os>-<arch>.tar.gz.sha256   sha256sum-format checksum
#   pooria-<ver>-<os>-<arch>.manifest        key=value release manifest
#
# Usage:
#   dist/package-toolchain.sh --binary ./por --version 0.1.0 \
#        --os linux --arch x86_64 --out dist/ \
#        [--channel stable] [--tag 0.1.0] [--por-version 0.1.0] \
#        [--source-repo REPO] [--source-ref SHA] \
#        [--extra PATH]... [--component name=asset:sha256]...
#
# The archive contains exactly ONE top-level directory
# `pooria-<ver>-<os>-<arch>/` — pooriaup rejects anything else.
set -eu

BIN=""; VERSION=""; OS=""; ARCH=""; OUT="dist"
CHANNEL="stable"; TAG=""; POR_VERSION=""
SOURCE_REPO="xpoorib/pooria-language"; SOURCE_REF=""
EXTRAS=""; COMPONENTS=""

die() { echo "package-toolchain: error: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --binary)       BIN=$2; shift 2 ;;
    --version)      VERSION=$2; shift 2 ;;
    --os)           OS=$2; shift 2 ;;
    --arch)         ARCH=$2; shift 2 ;;
    --out)          OUT=$2; shift 2 ;;
    --channel)      CHANNEL=$2; shift 2 ;;
    --tag)          TAG=$2; shift 2 ;;
    --por-version)  POR_VERSION=$2; shift 2 ;;
    --source-repo)  SOURCE_REPO=$2; shift 2 ;;
    --source-ref)   SOURCE_REF=$2; shift 2 ;;
    --extra)        EXTRAS="$EXTRAS $2"; shift 2 ;;
    --component)    COMPONENTS="$COMPONENTS $2"; shift 2 ;;
    -h|--help)      sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -n "$VERSION" ] || die "--version is required"
[ -n "$OS" ]      || die "--os is required"
[ -n "$ARCH" ]    || die "--arch is required"
[ -n "$BIN" ]     || die "--binary is required"
[ -f "$BIN" ]     || die "binary not found: $BIN"
have tar || die "tar not required... tar is required"
if have sha256sum; then SHA_CMD="sha256sum"
elif have shasum;  then SHA_CMD="shasum -a 256"
elif have openssl; then SHA_CMD="openssl dgst -sha256"
else die "need sha256sum, shasum, or openssl"
fi

[ -n "$TAG" ] || TAG=$VERSION
[ -n "$POR_VERSION" ] || POR_VERSION=$VERSION

ASSET="pooria-$VERSION-$OS-$ARCH.tar.gz"
TOP="pooria-$VERSION-$OS-$ARCH"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/pooria-pkg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT INT TERM

mkdir -p "$STAGE/$TOP" "$OUT"
BIN_NAME=por
[ "$OS" = "windows" ] && BIN_NAME=por.exe
cp "$BIN" "$STAGE/$TOP/$BIN_NAME"
chmod 0755 "$STAGE/$TOP/$BIN_NAME"
for e in $EXTRAS; do
  [ -e "$e" ] || die "extra file not found: $e"
  cp -R "$e" "$STAGE/$TOP/"
done
# build metadata inside the archive
{
  printf 'version=%s\n' "$VERSION"
  printf 'os=%s\n' "$OS"
  printf 'arch=%s\n' "$ARCH"
  printf 'source-repo=%s\n' "$SOURCE_REPO"
  printf 'source-ref=%s\n' "${SOURCE_REF:-unknown}"
} > "$STAGE/$TOP/.pooria-release"

tar -czf "$OUT/$ASSET" -C "$STAGE" "$TOP"
ASSET_HASH=$($SHA_CMD "$OUT/$ASSET" | awk '{print $1}')
ASSET_SIZE=$(wc -c < "$OUT/$ASSET" | tr -d ' ')
printf '%s  %s\n' "$ASSET_HASH" "$ASSET" > "$OUT/$ASSET.sha256"

BUILT=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date)
{
  printf '# POORIA toolchain manifest — see docs/RELEASES.md\n'
  printf 'schema=1\n'
  printf 'name=pooria\n'
  printf 'version=%s\n' "$VERSION"
  printf 'channel=%s\n' "$CHANNEL"
  printf 'tag=%s\n' "$TAG"
  printf 'os=%s\n' "$OS"
  printf 'arch=%s\n' "$ARCH"
  printf 'asset=%s\n' "$ASSET"
  printf 'sha256=%s\n' "$ASSET_HASH"
  printf 'size=%s\n' "$ASSET_SIZE"
  printf 'built=%s\n' "$BUILT"
  printf 'source-repo=%s\n' "$SOURCE_REPO"
  printf 'source-ref=%s\n' "${SOURCE_REF:-unknown}"
  printf 'por-version=%s\n' "$POR_VERSION"
  # optional components: declared per release. Unavailable components are
  # declared explicitly so `pooriaup component` can give an honest answer.
  printf 'component.lsp=unavailable\n'
  printf 'component.debugger=unavailable\n'
  for c in $COMPONENTS; do
    name=${c%%=*}; rest=${c#*=}
    asset=${rest%%:*}; hash=${rest##*:}
    [ -n "$name" ] && [ -n "$asset" ] && [ -n "$hash" ] || \
      die "--component expects name=asset:sha256 (got: $c)"
    printf 'component.%s=available\n' "$name"
    printf 'component.%s.asset=%s\n' "$name" "$asset"
    printf 'component.%s.sha256=%s\n' "$name" "$hash"
  done
} > "$OUT/pooria-$VERSION-$OS-$ARCH.manifest"

echo "packaged:"
echo "  $OUT/$ASSET ($ASSET_SIZE bytes, sha256 $ASSET_HASH)"
echo "  $OUT/$ASSET.sha256"
echo "  $OUT/pooria-$VERSION-$OS-$ARCH.manifest"
