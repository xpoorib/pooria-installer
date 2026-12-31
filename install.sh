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
#      Releases, or a repository copy with its own checksum)
#   3. requires a valid manager SHA-256 sidecar and refuses unverified code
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
: "${POORIA_SOURCE_SHA256:=}"
: "${POORIA_DOWNLOAD_TIMEOUT:=600}"

die()  { printf 'install.sh: error: %s\n' "$*" >&2; exit 1; }
die_c(){ _dc=$1; shift; printf 'install.sh: error: %s\n' "$*" >&2; exit "$_dc"; }
info() { printf '==> %s\n' "$*"; }
ok()   { printf ' ok %s\n' "$*"; }
warn() { printf 'warning: install.sh: %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

is_hex_sha256() {
  case "$1" in
    ''|*[!0-9a-fA-F]*) return 1 ;;
  esac
  [ "${#1}" -eq 64 ]
}

sha256_of() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'
  elif have shasum;   then shasum -a 256 "$1" | awk '{print $1}'
  elif have openssl;  then openssl dgst -sha256 "$1" | awk '{print $NF}'
  else return 1
  fi
}

# Verify a manager and its sidecar without executing either file. The error is
# printed so callers can warn and fall back to direct cleanup. In particular,
# a symlink is not accepted as a regular manager or checksum file.
verify_manager() {
  _vm_mgr=$1
  _vm_sum=$2
  if [ -L "$_vm_mgr" ] || [ ! -f "$_vm_mgr" ]; then
    printf '%s\n' "manager script is missing or is a symlink: $_vm_mgr"
    return 1
  fi
  if [ ! -s "$_vm_mgr" ]; then
    printf '%s\n' "manager script is empty: $_vm_mgr"
    return 1
  fi
  _vm_parent=$(dirname "$_vm_mgr")
  if [ ! -d "$_vm_parent" ] || [ -L "$_vm_parent" ]; then
    printf '%s\n' "manager directory is missing or is a symlink: $_vm_parent"
    return 1
  fi
  if [ -L "$_vm_sum" ] || [ ! -f "$_vm_sum" ]; then
    printf '%s\n' "no SHA-256 checksum published for pooriaup — refusing to execute unverified code"
    return 1
  fi
  _vm_fields=$(awk 'NF { print NF; exit }' "$_vm_sum")
  _vm_lines=$(awk 'NF { n++ } END { print n+0 }' "$_vm_sum")
  if [ "$_vm_lines" -ne 1 ] || { [ "$_vm_fields" != 1 ] && [ "$_vm_fields" != 2 ]; }; then
    printf '%s\n' 'invalid pooriaup.sha256 sidecar: expected one checksum line'
    return 1
  fi
  _vm_want=$(awk 'NF {print $1; exit}' "$_vm_sum")
  _vm_file=$(awk 'NF {print $2; exit}' "$_vm_sum")
  case "$_vm_file" in
    ''|pooriaup|\*pooriaup) ;;
    *) printf '%s\n' "pooriaup.sha256 names '$_vm_file' instead of pooriaup"; return 1 ;;
  esac
  if ! is_hex_sha256 "$_vm_want"; then
    printf '%s\n' 'invalid SHA-256 in pooriaup.sha256'
    return 1
  fi
  _vm_got=$(sha256_of "$_vm_mgr") || {
    printf '%s\n' 'no SHA-256 tool available to verify the manager'
    return 1
  }
  if [ "$_vm_got" != "$(printf '%s' "$_vm_want" | tr 'A-F' 'a-f')" ]; then
    printf '%s\n' "pooriaup script checksum mismatch (expected $_vm_want, got $_vm_got) — refusing to run it"
    return 1
  fi
  return 0
}

# POORIA_HOME is deleted on --uninstall --purge: refuse unsafe roots.
assert_safe_home() {
  _h=$POORIA_HOME
  case "$_h" in
    ''|/*) : ;;
    *) die "POORIA_HOME must be an absolute path (got: '$_h')" ;;
  esac
  case "$_h" in
    *"/../"*|*"/.."|*"/./"*|*"/.")
      die "POORIA_HOME must not contain '.' or '..' path segments: '$_h'" ;;
  esac
  case "$_h" in
    *[![:print:]]*) die "POORIA_HOME contains non-printable characters" ;;
    *"'"*|*'"'*|*'$'*|*'`'*|*'\\'*|*'*'*|*'?'*|*'['*|*']'*)
      die "POORIA_HOME contains shell metacharacters — choose a plain absolute path" ;;
  esac
  while [ "$_h" != "/" ] && [ "${_h%/}" != "$_h" ]; do _h=${_h%/}; done
  [ -n "$_h" ] || _h=/
  _home=${HOME%/}
  for _bad in / "$_home" /bin /sbin /usr /usr/bin /usr/sbin /usr/local /usr/local/bin \
              /etc /lib /lib64 /var /boot /dev /proc /sys /opt; do
    [ "$_h" = "$_bad" ] && \
      die "refusing to use '$POORIA_HOME' as POORIA_HOME: it is a system or home directory that must not be modified or deleted. Use a dedicated subdirectory such as \$HOME/.pooria."
  done
  if [ -L "$POORIA_HOME" ]; then
    die "refusing symlink POORIA_HOME '$POORIA_HOME'; choose a real directory so cleanup cannot affect another location"
  fi
  if [ -e "$POORIA_HOME" ]; then
    [ -d "$POORIA_HOME" ] || die "POORIA_HOME exists but is not a directory: $POORIA_HOME"
  fi
}

# Validate tarball member paths (no absolute paths, '..', symlinks or special
# files) before extracting an offline bundle or any downloaded archive.
validate_tar_members() {
  _vt_arc=$1
  _vt_list=$(mktemp "${TMPDIR:-/tmp}/pooria-bundle.XXXXXX") || die "mktemp failed"
  if ! tar -tzf "$_vt_arc" > "$_vt_list" 2>/dev/null || [ ! -s "$_vt_list" ]; then
    rm -f "$_vt_list"
    die "cannot read archive $_vt_arc (corrupt or truncated?)"
  fi
  if tar -tvzf "$_vt_arc" 2>/dev/null | grep -qE '^[lhbcps]'; then
    rm -f "$_vt_list"
    die "unsafe archive $_vt_arc rejected (contains symlinks or special files)"
  fi
  if ! awk '
    { p = $0
      if (p == "" || substr(p,1,1) == "/") { print "unsafe path: " p > "/dev/stderr"; bad = 1; exit }
      n = split(p, a, "/")
      for (i = 1; i <= n; i++) if (a[i] == "..") { print "traversal: " p > "/dev/stderr"; bad = 1; exit }
    }
    END { exit bad }
  ' "$_vt_list"; then
    rm -f "$_vt_list"
    die "unsafe archive $_vt_arc rejected (absolute path or '..' member) — refusing to extract"
  fi
  # Offline bundles have one top-level directory. Reject ambiguous layouts
  # instead of silently choosing the first directory during extraction.
  _vt_tops=$(awk '{
    p = $0
    while (substr(p, 1, 2) == "./") p = substr(p, 3)
    if (p != "") { n = split(p, parts, "/"); print parts[1] }
  }' "$_vt_list" | sort -u)
  _vt_top_count=$(printf '%s\n' "$_vt_tops" | grep -c . || true)
  if [ "$_vt_top_count" -ne 1 ]; then
    rm -f "$_vt_list"
    die "unsafe archive $_vt_arc rejected (expected exactly one top-level directory)"
  fi
  VALIDATED_TAR_TOP=$(printf '%s\n' "$_vt_tops" | head -n 1)
  rm -f "$_vt_list"
}

strip_complete_path_blocks() {
  _sb_f=$1
  [ -f "$_sb_f" ] || return 0
  grep -qF '# >>> pooriaup >>>' "$_sb_f" 2>/dev/null || return 0
  _sb_tmp="$_sb_f.tmp.$$"
  # Never overwrite a file with filtered output when a marker pair is
  # incomplete: the original settings must remain byte-for-byte untouched.
  if ! awk '
    /^# >>> pooriaup >>>$/ {
      if (skip) { bad = 1; exit 1 }
      skip = 1; next
    }
    /^# <<< pooriaup <<<$/ {
      if (skip) { skip = 0; next }
      print; next
    }
    !skip { print }
    END { if (skip) bad = 1; exit bad }
  ' "$_sb_f" > "$_sb_tmp" 2>/dev/null; then
    rm -f "$_sb_tmp"
    warn "incomplete or nested PATH block in $_sb_f left untouched"
    return 1
  fi
  if cat "$_sb_tmp" > "$_sb_f" 2>/dev/null; then
    rm -f "$_sb_tmp"
    info "removed PATH block from $_sb_f"
    return 0
  fi
  rm -f "$_sb_tmp"
  warn "cannot rewrite $_sb_f (permission denied?) — existing settings left untouched"
  return 1
}

rc_files_all() {
  printf '%s\n' "$HOME/.profile" "$HOME/.bashrc" "$HOME/.bash_profile" \
                "$HOME/.zshrc" "$HOME/.kshrc" "$HOME/.config/fish/config.fish"
}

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
  POORIA_SOURCE_SHA256   Required SHA-256 for a remote codeload source archive
  POORIA_DOWNLOAD_TIMEOUT Download ceiling in seconds (default: 600)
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
export POORIA_SOURCE_SHA256 POORIA_DOWNLOAD_TIMEOUT
case "$POORIA_DOWNLOAD_TIMEOUT" in
  ''|*[!0-9]*|0) die "POORIA_DOWNLOAD_TIMEOUT must be a positive integer number of seconds" ;;
esac
if [ -n "$POORIA_SOURCE_SHA256" ] && ! is_hex_sha256 "$POORIA_SOURCE_SHA256"; then
  die "POORIA_SOURCE_SHA256 must be a 64-character hexadecimal digest"
fi
assert_safe_home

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
  _sp_failed=0
  for _f in "$HOME/.profile" "$HOME/.bashrc" "$HOME/.bash_profile" \
            "$HOME/.zshrc" "$HOME/.kshrc" "$HOME/.config/fish/config.fish"; do
    [ -f "$_f" ] || continue
    if ! strip_complete_path_blocks "$_f"; then _sp_failed=1; fi
  done
  return "$_sp_failed"
}

remove_uninstall_path() {
  _rup=$1
  if [ -L "$_rup" ]; then
    rm -f "$_rup" || die "could not remove link $_rup"
  elif [ -e "$_rup" ]; then
    rm -rf "$_rup" || die "could not remove $_rup (permission denied?)"
  fi
}

clean_uninstall_bin() {
  _cub_bin=$1
  if [ -L "$_cub_bin" ] || { [ -e "$_cub_bin" ] && [ ! -d "$_cub_bin" ]; }; then
    # Do not traverse a link or a file masquerading as the managed bin dir.
    rm -f "$_cub_bin" || die "could not remove unsafe bin path $_cub_bin"
    return 0
  fi
  [ -d "$_cub_bin" ] || return 0
  for _uf in "$_cub_bin"/*; do
    [ -e "$_uf" ] || [ -L "$_uf" ] || continue
    case "${_uf##*/}" in
      pooriaup|pooriaup.sha256)
        # Keep regular files for recovery, even when their checksum is bad.
        # They are executed only after verify_manager succeeds above.
        if [ -L "$_uf" ] || [ ! -f "$_uf" ]; then
          rm -rf "$_uf" || die "could not remove unsafe manager path $_uf"
        fi
        ;;
      *)
        rm -rf "$_uf" || die "could not remove stale shim $_uf"
        ;;
    esac
  done
}

if [ "$OPT_UNINSTALL" -eq 1 ]; then
  info "uninstalling POORIA from $POORIA_HOME"
  _un_args="uninstall --all"
  [ "$OPT_PURGE" -eq 1 ] && _un_args="$_un_args --purge"
  [ "$OPT_MP" -eq 0 ] && _un_args="$_un_args --no-modify-path"
  if [ "$OPT_DRY" -eq 1 ]; then
    info "[dry-run] would run: pooriaup $_un_args"
    [ "$OPT_PURGE" -eq 1 ] && info "[dry-run] would remove $POORIA_HOME" || \
      info "[dry-run] would remove installed versions and PATH blocks (settings kept)"
    exit 0
  fi
  _un_rc=1
  if [ -e "$POORIA_HOME/bin/pooriaup" ] || [ -L "$POORIA_HOME/bin/pooriaup" ]; then
    if _manager_error=$(verify_manager "$POORIA_HOME/bin/pooriaup" "$POORIA_HOME/bin/pooriaup.sha256"); then
      if sh "$POORIA_HOME/bin/pooriaup" $_un_args; then
        _un_rc=0
      else
        _un_rc=$?
        warn "pooriaup exited $_un_rc — completing direct cleanup"
      fi
    else
      warn "persisted manager is not verified ($_manager_error) — using direct cleanup"
    fi
  else
    warn "pooriaup manager is missing — using direct cleanup"
  fi

  # Always reconcile the managed tree, including after a successful manager
  # uninstall. The manager keeps bin/ for non-purge uninstall but does not
  # remove every generated shim; direct cleanup must not leave stale launchers.
  if [ "$OPT_PURGE" -eq 1 ]; then
    if [ -d "$POORIA_HOME" ]; then
      rm -rf "$POORIA_HOME" || die "could not remove $POORIA_HOME (permission denied?)"
      ok "removed $POORIA_HOME"
    else
      ok "nothing installed at $POORIA_HOME"
    fi
  else
    # Non-purge uninstall keeps settings.conf and regular manager files for
    # recovery. An unverified manager is retained but never executed.
    for _ud in versions staging cache components history log; do
      remove_uninstall_path "$POORIA_HOME/$_ud"
    done
    rm -f "$POORIA_HOME/active" || die "could not clear $POORIA_HOME/active"
    clean_uninstall_bin "$POORIA_HOME/bin"
  fi

  _path_cleanup_failed=0
  if [ "$OPT_MP" -eq 1 ]; then
    if ! strip_path_blocks; then
      _path_cleanup_failed=1
      warn "some PATH blocks could not be removed; edit the listed startup files manually"
    fi
  fi
  [ "$_path_cleanup_failed" -eq 0 ] || die "POORIA data was removed, but PATH cleanup was incomplete"
  ok "POORIA uninstalled. Open a new shell (or . ~/.profile) to refresh PATH."
  exit 0
fi

# A dry run must not fetch a manager, create WORK, or access the network.
if [ "$OPT_DRY" -eq 1 ]; then
  info "[dry-run] would install POORIA into $POORIA_HOME"
  info "[dry-run] would run the verified manager with: install ${OPT_VERSION:-latest}"
  [ -n "${POORIA_OFFLINE:-}" ] && info "[dry-run] offline source: $POORIA_OFFLINE"
  [ -n "$POORIA_DIST_BASE" ] && info "[dry-run] dist source: $POORIA_DIST_BASE"
  exit 0
fi

# ------------------------------------------------------- manager acquisition
fetch_to() { # url dest
  _f_part="$2.part.$$"
  rm -f "$_f_part"
  case "$1" in
    file://*) cp "${1#file://}" "$_f_part" 2>/dev/null && mv -f "$_f_part" "$2" && return 0 ;;
    http://*|https://*) : ;;
    *) [ -f "$1" ] || { rm -f "$_f_part"; return 1; }
       cp "$1" "$_f_part" 2>/dev/null && mv -f "$_f_part" "$2" && return 0 ;;
  esac
  _f_ok=0
  if have curl; then
    curl -fsSL --retry 3 --connect-timeout 10 --max-time "$POORIA_DOWNLOAD_TIMEOUT" -o "$_f_part" "$1" && _f_ok=1
  elif have wget; then
    wget -q -T "$POORIA_DOWNLOAD_TIMEOUT" -O "$_f_part" "$1" && _f_ok=1
  else
    rm -f "$_f_part"
    die "need curl or wget to download files"
  fi
  if [ "$_f_ok" -eq 1 ] && [ -s "$_f_part" ]; then
    mv -f "$_f_part" "$2" && return 0
  fi
  rm -f "$_f_part"
  return 1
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
        [ -f "$_ob" ] || die "offline bundle does not exist: $_ob"
        [ -f "$_ob.sha256" ] || die "offline bundle has no checksum sidecar ($_ob.sha256) — refusing to extract unverified content"
        _want=$(awk '{print $1; exit}' "$_ob.sha256")
        _side_file=$(awk 'NR==1 {print $2; exit}' "$_ob.sha256")
        if [ -n "$_side_file" ] && [ "$_side_file" != "$(basename "$_ob")" ] && \
           [ "$_side_file" != "*$(basename "$_ob")" ]; then
          die "offline bundle checksum sidecar names '$_side_file' instead of $(basename "$_ob")"
        fi
        _got=$(sha256_of "$_ob") || die "no SHA-256 tool available to verify the offline bundle"
        if ! is_hex_sha256 "$_want" || [ "$_got" != "$(printf '%s' "$_want" | tr 'A-F' 'a-f')" ]; then
          die "offline bundle checksum mismatch (expected $_want, got $_got) — refusing to extract it"
        fi
        ok "offline bundle SHA-256 verified"
        validate_tar_members "$_ob"
        info "extracting offline bundle: $_ob"
        mkdir -p "$WORK/bundle"
        tar -xzf "$_ob" -C "$WORK/bundle" || die "cannot extract $_ob"
        _ob="$WORK/bundle/$VALIDATED_TAR_TOP"
        [ -d "$_ob" ] || die "offline bundle layout is invalid: missing $VALIDATED_TAR_TOP/"
        ;;
    esac
    [ -f "$_ob/pooriaup" ] && [ ! -L "$_ob/pooriaup" ] || \
      die "offline bundle does not contain a regular pooriaup script: $_ob"
    cp "$_ob/pooriaup" "$WORK/pooriaup"
    if [ -f "$_ob/pooriaup.sha256" ]; then
      [ ! -L "$_ob/pooriaup.sha256" ] || die "offline manager checksum sidecar must not be a symlink"
      cp "$_ob/pooriaup.sha256" "$WORK/pooriaup.sha256"
    fi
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
  # 5) repository copy — no checksum is published here, so verification below
  #    will refuse to execute it (fail closed; use an official release instead).
  _raw="https://raw.githubusercontent.com/xpoorib/pooria-installer/main/pooriaup"
  warn "no verified release asset found — repository copy cannot be verified without a checksum"
  fetch_to "$_raw" "$WORK/pooriaup" || die "could not download pooriaup (tried GitHub Releases and raw.githubusercontent.com)"
}

obtain_manager

# Fail closed: never execute a downloaded manager script without a valid
# SHA-256 sidecar. This includes the raw.githubusercontent.com fallback and
# any mirror that does not publish pooriaup.sha256.
if ! _manager_error=$(verify_manager "$WORK/pooriaup" "$WORK/pooriaup.sha256"); then
  die "$_manager_error. Recovery: use an official release or offline bundle (which ship pooriaup.sha256), or pass --manager-url <url> with a matching <url>.sha256."
fi
ok "pooriaup script SHA-256 verified"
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

info "POORIA installer $INSTALLER_VERSION — $HOST_OS-$HOST_ARCH → $POORIA_HOME"
if sh "$WORK/pooriaup" "$@"; then
  :
else
  _rc=$?
  die_c "$_rc" "pooriaup install failed (exit $_rc) — see messages above for the cause and recovery steps"
fi

# Persist the manager itself inside POORIA_HOME/bin. Stage both files in the
# same directory and rename them so an interrupted copy cannot leave a
# truncated manager or sidecar behind.
[ ! -L "$POORIA_HOME/bin" ] || die "refusing to persist the manager through symlink $POORIA_HOME/bin"
if [ -e "$POORIA_HOME/bin" ] && [ ! -d "$POORIA_HOME/bin" ]; then
  die "$POORIA_HOME/bin exists but is not a directory"
fi
mkdir -p "$POORIA_HOME/bin"
_persist_manager="$POORIA_HOME/bin/.pooriaup.tmp.$$"
_persist_sum="$POORIA_HOME/bin/.pooriaup.sha256.tmp.$$"
rm -f "$_persist_manager" "$_persist_sum"
_persist_ok=0
if cp "$WORK/pooriaup" "$_persist_manager" && chmod 0755 "$_persist_manager" && \
   cp "$WORK/pooriaup.sha256" "$_persist_sum" && \
   mv -f "$_persist_sum" "$POORIA_HOME/bin/pooriaup.sha256" && \
   mv -f "$_persist_manager" "$POORIA_HOME/bin/pooriaup"; then
  _persist_ok=1
fi
if [ "$_persist_ok" -ne 1 ]; then
  rm -f "$_persist_manager" "$_persist_sum"
  die "could not persist the verified pooriaup manager in $POORIA_HOME/bin"
fi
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
