#!/bin/sh
# install.sh — official POORIA installer for Linux and macOS.
#
#   curl -sSf https://raw.githubusercontent.com/xpoorib/pooria-installer/main/install.sh | sh
#   curl -sSf .../install.sh | sh -s -- --channel prerelease
#   sh install.sh --offline ./pooria-0.1.0-offline-linux-x86_64.tar.gz
#   sh install.sh --uninstall
#
# What it does:
#   1. detects OS/architecture (fails clearly on unsupported platforms)
#   2. obtains the pooriaup version manager (offline bundle, mirror, GitHub
#      Releases, or the repository copy — in that order)
#   3. verifies the manager's SHA-256 when the release publishes one
#   4. hands off to `pooriaup install` (checksummed, path-validated,
#      atomic, health-checked — see pooriaup and docs/)
#   5. configures PATH (user-level only, never requires sudo/admin)
#
# POSIX sh; no root privileges are requested unless you point --prefix at a
# system directory that is not writable by you.
set -eu

INSTALLER_VERSION="0.1.0"
: "${POORIA_HOME:=$HOME/.pooria}"
: "${POORIA_DIST_BASE:=}"
: "${POORIA_MANAGER_URL:=}"

die() { printf 'install.sh: error: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }
ok()   { printf ' ok %s\n' "$*"; }
warn() { printf 'warning: install.sh: %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
POORIA installer (Linux/macOS)

USAGE
  sh install.sh [options]
  curl -sSf <URL>/install.sh | sh -s -- [options]

OPTIONS
  --version <X|latest>     Toolchain version (default: latest stable)
  --channel <stable|prerelease>   Release channel
  --dist-base <url|dir>    Static mirror instead of GitHub Releases
  --offline <file|dir>     Offline bundle (no network required)
  --ref <tag|branch|sha>   Source ref (with --from-source)
  --from-source            Build the toolchain from source
  --no-build               Never build from source
  --components <a,b>       Optional components (lsp, debugger)
  --prefix <dir>           Install root (default: ~/.pooria)
  --manager-url <url>      Where to fetch the pooriaup script from
  --no-modify-path         Do not touch shell startup files
  --dry-run                Show what would be done, change nothing
  --uninstall              Remove POORIA and clean PATH entries
  --purge                  (with --uninstall) also remove all data
  -h, --help               Show help

ENVIRONMENT
  POORIA_HOME, POORIA_DIST_BASE, POORIA_MANAGER_URL, POORIA_MANIFEST_SHA256
EOF
}

# ------------------------------------------------------------------ options
OPT_VERSION=""; OPT_CHANNEL=""; OPT_DIST=""; OPT_OFFLINE=""
OPT_REF=""; OPT_FS=0; OPT_NB=0; OPT_COMPS=""; OPT_PREFIX=""
OPT_MANAGER=""; OPT_MP=1; OPT_DRY=0; OPT_UNINSTALL=0; OPT_PURGE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --version)        OPT_VERSION=$2; shift 2 ;;
    --version=*)      OPT_VERSION=${1#*=}; shift ;;
    --channel)        OPT_CHANNEL=$2; shift 2 ;;
    --channel=*)      OPT_CHANNEL=${1#*=}; shift ;;
    --dist-base)      OPT_DIST=$2; shift 2 ;;
    --dist-base=*)    OPT_DIST=${1#*=}; shift ;;
    --offline)        OPT_OFFLINE=$2; shift 2 ;;
    --offline=*)      OPT_OFFLINE=${1#*=}; shift ;;
    --ref)            OPT_REF=$2; shift 2 ;;
    --ref=*)          OPT_REF=${1#*=}; shift ;;
    --components)     OPT_COMPS=$2; shift 2 ;;
    --components=*)   OPT_COMPS=${1#*=}; shift ;;
    --prefix)         OPT_PREFIX=$2; shift 2 ;;
    --prefix=*)       OPT_PREFIX=${1#*=}; shift ;;
    --manager-url)    OPT_MANAGER=$2; shift 2 ;;
    --manager-url=*)  OPT_MANAGER=${1#*=}; shift ;;
    --from-source)    OPT_FS=1; shift ;;
    --no-build)       OPT_NB=1; shift ;;
    --no-modify-path) OPT_MP=0; shift ;;
    --dry-run)        OPT_DRY=1; shift ;;
    --uninstall)      OPT_UNINSTALL=1; shift ;;
    --purge)          OPT_PURGE=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown option: $1 (see: sh install.sh --help)" ;;
  esac
done

[ -n "$OPT_PREFIX" ] && POORIA_HOME=$OPT_PREFIX
[ -n "$OPT_DIST" ] && POORIA_DIST_BASE=$OPT_DIST
[ -n "$OPT_OFFLINE" ] && POORIA_OFFLINE=$OPT_OFFLINE
export POORIA_HOME POORIA_DIST_BASE POORIA_OFFLINE="${POORIA_OFFLINE:-}"

# ---------------------------------------------------------------- platform
os=$(uname -s 2>/dev/null || echo unknown)
case "$os" in
  Linux)  HOST_OS=linux ;;
  Darwin) HOST_OS=macos ;;
  CYGWIN*|MINGW*|MSYS*) die "Windows detected — use install.ps1 (or the graphical installer) instead of install.sh." ;;
  *)      die "unsupported operating system: $os (supported: Linux, macOS)" ;;
esac
arch=$(uname -m 2>/dev/null || echo unknown)
case "$arch" in
  x86_64|amd64)  HOST_ARCH=x86_64 ;;
  aarch64|arm64) HOST_ARCH=aarch64 ;;
  *) die "unsupported CPU architecture: $arch — supported platforms: linux-x86_64, linux-aarch64, macos-x86_64, macos-aarch64 (windows-x86_64 via install.ps1)." ;;
esac

# ------------------------------------------------------------- uninstall path
strip_path_blocks() {
  for _f in "$HOME/.profile" "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.bash_profile" "$HOME/.config/fish/config.fish"; do
    [ -f "$_f" ] || continue
    grep -q '# >>> pooriaup >>>' "$_f" 2>/dev/null || continue
    _t="$_f.tmp.$$"
    awk '/^# >>> pooriaup >>>$/ { skip = 1; next }
         /^# <<< pooriaup <<<$/{ skip = 0; next }
         !skip { print }' "$_f" > "$_t" && mv -f "$_t" "$_f"
    info "removed PATH block from $_f"
  done
}

if [ "$OPT_UNINSTALL" -eq 1 ]; then
  info "uninstalling POORIA from $POORIA_HOME"
  if [ -x "$POORIA_HOME/bin/pooriaup" ] || [ -f "$POORIA_HOME/bin/pooriaup" ]; then
    if [ "$OPT_DRY" -eq 1 ]; then
      info "[dry-run] would run: pooriaup uninstall --all --purge"
    else
      sh "$POORIA_HOME/bin/pooriaup" uninstall --all --purge || warn "pooriaup reported problems during uninstall — falling back to direct cleanup"
    fi
  fi
  if [ "$OPT_DRY" -eq 1 ]; then
    info "[dry-run] would remove $POORIA_HOME and PATH blocks"
    exit 0
  fi
  # direct cleanup (works even when pooriaup itself is broken/missing)
  strip_path_blocks
  if [ -d "$POORIA_HOME" ]; then
    rm -rf "$POORIA_HOME" || die "could not remove $POORIA_HOME"
    ok "removed $POORIA_HOME"
  else
    ok "nothing installed at $POORIA_HOME"
  fi
  ok "POORIA uninstalled. Open a new shell (or . ~/.profile) to refresh PATH."
  exit 0
fi

# ------------------------------------------------------- manager acquisition
sha256_of() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'
  elif have shasum;   then shasum -a 256 "$1" | awk '{print $1}'
  elif have openssl;  then openssl dgst -sha256 "$1" | awk '{print $NF}'
  else return 1
  fi
}

fetch_to() { # url dest
  case "$1" in
    file://*) cp "${1#file://}" "$2" && return 0 ;;
    http://*|https://*) : ;;
    *) [ -f "$1" ] || return 1; cp "$1" "$2" && return 0 ;;
  esac
  if have curl; then
    curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 -o "$2" "$1"
  elif have wget; then
    wget -q -T 120 -O "$2" "$1"
  else
    die "need curl or wget to download files"
  fi
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pooria-install.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

obtain_manager() {
  # 1) explicit URL
  if [ -n "$OPT_MANAGER" ] || [ -n "$POORIA_MANAGER_URL" ]; then
    _url=${OPT_MANAGER:-$POORIA_MANAGER_URL}
    info "downloading pooriaup from $_url"
    fetch_to "$_url" "$WORK/pooriaup" || die "could not download pooriaup from $_url"
    fetch_to "$_url.sha256" "$WORK/pooriaup.sha256" 2>/dev/null || true
    return 0
  fi
  # 2) offline bundle
  if [ -n "${POORIA_OFFLINE:-}" ]; then
    _ob=$POORIA_OFFLINE
    case "$_ob" in
      *.tar.gz|*.tgz)
        info "extracting offline bundle: $_ob"
        mkdir -p "$WORK/bundle"
        tar -xzf "$_ob" -C "$WORK/bundle" || die "cannot extract $_ob"
        _ob=$(find "$WORK/bundle" -mindepth 1 -maxdepth 1 -type d | head -n 1)
        [ -n "$_ob" ] || _ob=$WORK/bundle
        ;;
    esac
    [ -f "$_ob/pooriaup" ] || die "offline bundle does not contain a pooriaup script: $_ob"
    cp "$_ob/pooriaup" "$WORK/pooriaup"
    [ -f "$_ob/pooriaup.sha256" ] && cp "$_ob/pooriaup.sha256" "$WORK/pooriaup.sha256"
    return 0
  fi
  # 3) static dist base
  if [ -n "$POORIA_DIST_BASE" ]; then
    info "downloading pooriaup from dist base $POORIA_DIST_BASE"
    fetch_to "$POORIA_DIST_BASE/pooriaup" "$WORK/pooriaup" || die "dist base has no pooriaup script: $POORIA_DIST_BASE"
    fetch_to "$POORIA_DIST_BASE/pooriaup.sha256" "$WORK/pooriaup.sha256" 2>/dev/null || true
    return 0
  fi
  # 4) latest stable release asset (no API needed — GitHub redirects)
  _rel="https://github.com/xpoorib/pooria-installer/releases/latest/download"
  info "downloading pooriaup from GitHub Releases (latest stable)"
  if fetch_to "$_rel/pooriaup" "$WORK/pooriaup" 2>/dev/null; then
    fetch_to "$_rel/pooriaup.sha256" "$WORK/pooriaup.sha256" 2>/dev/null || true
    return 0
  fi
  # 5) repository copy (always present; verify when a release checksum exists)
  _raw="https://raw.githubusercontent.com/xpoorib/pooria-installer/main/pooriaup"
  warn "no release asset yet — falling back to the repository copy of pooriaup"
  fetch_to "$_raw" "$WORK/pooriaup" || die "could not download pooriaup (tried GitHub Releases and raw.githubusercontent.com)"
}

obtain_manager

# verify the manager script when a checksum is available
if [ -f "$WORK/pooriaup.sha256" ]; then
  _want=$(awk '{print $1; exit}' "$WORK/pooriaup.sha256")
  _got=$(sha256_of "$WORK/pooriaup") || die "no SHA-256 tool available to verify the installer"
  if [ "$_got" != "$_want" ]; then
    die "pooriaup script checksum mismatch (expected $_want, got $_got) — refusing to run it"
  fi
  ok "pooriaup script SHA-256 verified"
else
  warn "no checksum published for the pooriaup script — relying on HTTPS transport security only"
fi
[ -s "$WORK/pooriaup" ] || die "downloaded pooriaup script is empty"
chmod +x "$WORK/pooriaup" 2>/dev/null || true

# --------------------------------------------------------------- run install
set -- install
[ -n "$OPT_VERSION" ] && set -- "$@" "$OPT_VERSION"
[ -n "$OPT_CHANNEL" ] && set -- "$@" --channel "$OPT_CHANNEL"
[ -n "$OPT_REF" ] && set -- "$@" --ref "$OPT_REF"
[ -n "$OPT_COMPS" ] && set -- "$@" --components "$OPT_COMPS"
[ "$OPT_FS" -eq 1 ] && set -- "$@" --from-source
[ "$OPT_NB" -eq 1 ] && set -- "$@" --no-build
[ "$OPT_MP" -eq 0 ] && set -- "$@" --no-modify-path
[ -n "${POORIA_OFFLINE:-}" ] && set -- "$@" --offline "$POORIA_OFFLINE"
[ -n "$POORIA_DIST_BASE" ] && set -- "$@" --dist-base "$POORIA_DIST_BASE"

if [ "$OPT_DRY" -eq 1 ]; then
  info "[dry-run] would run: pooriaup $*"
  info "[dry-run] would install the pooriaup script to $POORIA_HOME/bin/pooriaup"
  exit 0
fi

info "POORIA installer $INSTALLER_VERSION — $HOST_OS-$HOST_ARCH → $POORIA_HOME"
if ! sh "$WORK/pooriaup" "$@"; then
  _rc=$?
  die "pooriaup install failed (exit $_rc) — see messages above"
fi

# persist the manager itself inside POORIA_HOME/bin
mkdir -p "$POORIA_HOME/bin"
cp "$WORK/pooriaup" "$POORIA_HOME/bin/pooriaup"
chmod 0755 "$POORIA_HOME/bin/pooriaup"
[ -f "$WORK/pooriaup.sha256" ] && cp "$WORK/pooriaup.sha256" "$POORIA_HOME/bin/pooriaup.sha256"
ok "pooriaup installed → $POORIA_HOME/bin/pooriaup"

# ----------------------------------------------------------------- summary
printf '\n'
case ":$PATH:" in
  *":$POORIA_HOME/bin:"*) : ;;
  *)
    warn "$POORIA_HOME/bin is not on PATH in this shell yet."
    info "start a new shell, or run:  . \$HOME/.profile"
    ;;
esac
ok "POORIA is ready. Try:  por version  ·  pooriaup list  ·  pooriaup doctor"
