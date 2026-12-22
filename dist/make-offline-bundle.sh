#!/bin/sh
# make-offline-bundle.sh — assemble a self-contained offline install bundle.
#
# Usage:
#   dist/make-offline-bundle.sh --dist <dir-with-artifacts> --version <ver> \
#        --os <os> --arch <arch> --out <file.tar.gz>
#
# The bundle contains (everything needed with NO network access):
#   pooria-<ver>-<os>-<arch>.tar.gz (+ .sha256, .manifest)   toolchain
#   channel-stable.txt, channel-prerelease.txt, versions.txt  channel files
#   pooriaup, install.sh (POSIX manager + installer)
#   pooriaup.ps1, install.ps1 (Windows manager + installer)
#   pooriaup.sha256, install.sh.sha256                        checksums
#   README-OFFLINE.txt                                        instructions
#
# Install from the bundle on any matching machine:
#   tar -xzf pooria-<ver>-offline-<os>-<arch>.tar.gz && cd pooria-<ver>-offline-<os>-<arch>
#   sh install.sh            # Linux/macOS
#   powershell -File install.ps1   # Windows
set -eu

DIST=""; VERSION=""; OS=""; ARCH=""; OUT=""
die() { echo "make-offline-bundle: error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dist)    DIST=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --os)      OS=$2; shift 2 ;;
    --arch)    ARCH=$2; shift 2 ;;
    --out)     OUT=$2; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -n "$DIST" ]    || die "--dist is required"
[ -n "$VERSION" ] || die "--version is required"
[ -n "$OS" ]      || die "--os is required"
[ -n "$ARCH" ]    || die "--arch is required"
[ -n "$OUT" ]     || die "--out is required"

ASSET="pooria-$VERSION-$OS-$ARCH.tar.gz"
[ -f "$DIST/$ASSET" ] || die "toolchain asset not found: $DIST/$ASSET"
[ -f "$DIST/$ASSET.sha256" ] || die "missing checksum: $DIST/$ASSET.sha256"
[ -f "$DIST/pooria-$VERSION-$OS-$ARCH.manifest" ] || die "missing manifest for $VERSION"
[ -f "$DIST/pooriaup" ] || die "dist dir lacks the pooriaup script (run from a release staging dir)"
[ -f "$DIST/install.sh" ] || die "dist dir lacks install.sh"

REPO_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/pooria-offline.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT INT TERM
NAME="pooria-$VERSION-offline-$OS-$ARCH"
mkdir -p "$STAGE/$NAME"

cp "$DIST/$ASSET" "$DIST/$ASSET.sha256" "$DIST/pooria-$VERSION-$OS-$ARCH.manifest" "$STAGE/$NAME/"
# Pin the channel files to what this bundle actually contains — never copy
# dist channel files that may reference versions absent from the bundle.
MFILE="$DIST/pooria-$VERSION-$OS-$ARCH.manifest"
BUNDLE_CHANNEL=$(grep -E '^channel=' "$MFILE" 2>/dev/null | cut -d= -f2 || true)
[ -n "$BUNDLE_CHANNEL" ] || BUNDLE_CHANNEL=stable
printf '%s\n' "$VERSION" > "$STAGE/$NAME/versions.txt"
printf '%s\n' "$VERSION" > "$STAGE/$NAME/channel-$BUNDLE_CHANNEL.txt"
cp "$DIST/pooriaup" "$STAGE/$NAME/pooriaup"
chmod 0755 "$STAGE/$NAME/pooriaup"
cp "$REPO_ROOT/install.sh" "$STAGE/$NAME/install.sh"
chmod 0755 "$STAGE/$NAME/install.sh"
# Windows counterparts when present in the dist dir
for w in pooriaup.ps1 install.ps1; do
  if [ -f "$DIST/$w" ]; then cp "$DIST/$w" "$STAGE/$NAME/"; fi
done

# checksums for the bundle's own scripts (individual sidecars so
# install.sh's verification finds them, plus a combined list)
sha_line() { # file → "<hex>  <name>"
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"
  else printf '%s  %s\n' "$(openssl dgst -sha256 "$1" | awk '{print $NF}')" "$(basename "$1")"
  fi
}
(cd "$STAGE/$NAME" && sha_line pooriaup > pooriaup.sha256)
(cd "$STAGE/$NAME" && sha_line install.sh > install.sh.sha256)
(cd "$STAGE/$NAME" && { cat pooriaup.sha256 install.sh.sha256; } > scripts.sha256)

cat > "$STAGE/$NAME/README-OFFLINE.txt" <<EOF
POORIA offline install bundle — $VERSION ($OS-$ARCH)
=====================================================

This bundle installs POORIA with NO network access:

  Linux/macOS:  sh install.sh
  Windows:      powershell -ExecutionPolicy Bypass -File install.ps1

Or manually:

  Linux/macOS:
    POORIA_OFFLINE=\$(pwd) sh install.sh --offline \$(pwd)
  Windows:
    powershell -ExecutionPolicy Bypass -File install.ps1 -Offline \\$PWD

Checksums: pooria-$ASSET.sha256 (toolchain), scripts.sha256 (installer scripts).
Every file is verified before installation. Rebuild this bundle any time with
dist/make-offline-bundle.sh (see docs/OFFLINE.md).
EOF

mkdir -p "$(dirname "$OUT")"
tar -czf "$OUT" -C "$STAGE" "$NAME"
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$(dirname "$OUT")" && sha256sum "$(basename "$OUT")" > "$(basename "$OUT").sha256")
elif command -v shasum >/dev/null 2>&1; then
  (cd "$(dirname "$OUT")" && shasum -a 256 "$(basename "$OUT")" > "$(basename "$OUT").sha256")
fi
echo "offline bundle: $OUT"
[ -f "$OUT.sha256" ] && echo "checksum:       $OUT.sha256"
