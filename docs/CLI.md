# `pooriaup` — command reference

The version manager exists in two identical implementations:

| Platform | Script | Invoked as |
|---|---|---|
| Linux, macOS | `pooriaup` (POSIX sh) | `pooriaup` (or `sh pooriaup`) |
| Windows | `pooriaup.ps1` (PowerShell 5.1+) | `pooriaup` via the `pooriaup.cmd` shim |

Both share the same commands, flags, exit codes, layout and security
model. Anything documented here works on both unless marked.

## Commands

```
pooriaup install [version]      Install a toolchain (default: latest for channel)
pooriaup update  [version]      Update the active toolchain (default: latest)
pooriaup update --check         Only check whether an update is available
pooriaup list                   Installed versions + latest available (+ auto update-check)
pooriaup use <version>          Switch the active version (others stay installed)
pooriaup rollback               Switch back to the previously active version
pooriaup uninstall <version>    Remove one version   (--all removes every version,
                               --purge removes the whole POORIA home)
pooriaup doctor [--fix]         Health checks; --fix repairs what is safe to repair
pooriaup component <sub>        list | install <name> | uninstall <name>
                               (lsp, debugger — currently honest "unavailable")
pooriaup selftest               Built-in integrity checks (semver, asset naming,
                               archive path validation)
pooriaup version                pooriaup's own version
pooriaup help                   This help
```

`ls` is accepted as an alias for `list`.

## Options

| Flag | Applies to | Meaning |
|---|---|---|
| `--channel stable\|prerelease` | install, update, list | release channel (default `stable`) |
| `--dist-base <url\|dir>` | install, update | static mirror instead of GitHub Releases |
| `--offline <file\|dir>` | install, update | offline bundle / extracted dist dir (no network) |
| `--from-source` | install, update | build from source instead of downloading |
| `--no-build` | install, update | never build from source (fail if no assets) |
| `--ref <tag\|branch\|sha>` | install, update | source ref for `--from-source` |
| `--reinstall` | install | replace an already-installed version |
| `--components <a,b>` | install, update | request optional components |
| `--no-modify-path` | install | do not touch profiles / user PATH |
| `--force` | uninstall | override safety checks (e.g. uninstall active) |
| `--purge` | uninstall | remove the entire POORIA home |
| `--all` | uninstall | remove all installed versions |
| `-v, --verbose` / `-q, --quiet` | any | output verbosity |
| `-h, --help` | any | help |

PowerShell users may write `-channel`/`-Channel` style too; the installer
(`install.ps1`) accepts both.

## Exit codes

Identical on both implementations — scripts and CI rely on them:

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | general error (permissions, unexpected failure, missing SHA-256 tool) |
| 2 | usage error (unknown command/flag) |
| 3 | network / source unavailable (no curl/wget, download failed, dist base incomplete) |
| 4 | **verification failed** — checksum mismatch, missing checksum, manifest disagreement, unsafe archive path, os/arch mismatch |
| 5 | unsupported platform, or no prebuilt asset exists for this platform (and source builds disabled/unavailable) |
| 6 | another `pooriaup` operation holds the lock |
| 7 | requested version is not published (and source builds disabled) |
| 8 | source build failed (missing `make`/compiler, build error) |
| 127 | shim: no active version (Windows `por.cmd`) |
| 130 / 143 | interrupted (SIGINT / SIGTERM) — lock released, staging rolled back |

## Resolution order

For `install` / `update` (and the "latest available" line of `list`):

1. **Offline** (`--offline` / `POORIA_OFFLINE`) — bundle or dist directory,
   never touches the network.
2. **Dist mirror** (`--dist-base` / `POORIA_DIST_BASE`) — static files:
   `channel-<channel>.txt` (or `versions.txt`) → `<asset>.sha256` +
   `<asset>.manifest` → the archive itself.
3. **GitHub Releases** (`xpoorib/pooria-installer`, or
   `POORIA_MIRROR_REPO`) — release index cached for 300 s
   (`POORIA_INDEX_TTL`), assets + checksums + manifests.
4. **Source build** (unless `--no-build`) — resolve ref → commit SHA via
   the GitHub API, fetch from codeload, `make`, install as
   `<version>+src.<sha7>`.

Channels map to release *prerelease* flags and `channel=…` in the
manifests; `channel-stable.txt` / `channel-prerelease.txt` / `versions.txt`
pointers are what a mirror serves for fast "what's latest" lookups.

## Update checking

* `pooriaup list` performs a **silent** update check at most once every
  24 h (`POORIA_CHECK_INTERVAL` seconds; `POORIA_NO_AUTO_CHECK=1`
  disables). It never blocks: a failed check is ignored.
* `pooriaup update --check` always checks and prints the result
  (`update available …` / `up to date`), exit 0 either way.
* `pooriaup update` downloads and activates the newest version for the
  configured channel, keeping the old one for `rollback`.

## Rollback & history

Every activation appends `<timestamp> <version>` to
`$POORIA_HOME/history/active.log` (last 50 kept). `rollback` switches to
the previous entry — the toolchain archives of old versions are never
deleted by `update`, so rollback is always possible until you
`uninstall` that version.

## Health checks (`doctor`)

Checks include: POORIA home writable, lock state, shims present and
matching, `active` version installed and its `por` executable runs, PATH
contains the bin directory, cached release index fresh, staging leftovers,
pending components, SHA-256 tool availability.

`doctor --fix` additionally: reaps stale locks, removes abandoned
`staging/` directories, regenerates missing shims, re-adds the PATH entry.

## Components

The POORIA language currently ships **no separate LSP or debugger
package** (both are roadmap items). `component list` reports them as
`unavailable`; `component install lsp` exits cleanly with a clear message
and records a *pending* marker in `settings.conf`, so a future release
that publishes a component can honour it automatically. Components are
never downloaded without a checksum — fail closed.

## Auto-repair & recovery

* Stale locks (dead PID) are detected and reaped automatically.
* An interrupted install leaves only `staging/` debris; the next run
  (or `doctor --fix`) cleans it. `active` never points at a partial
  version — activation happens by atomic rename after verification and
  health check.
* Ctrl-C / SIGTERM traps release the lock (exit 130/143).

## Environment variables

| Variable | Purpose |
|---|---|
| `POORIA_HOME` | install root (default `~/.pooria` / `%USERPROFILE%\.pooria`) |
| `POORIA_DIST_BASE` | static mirror URL or directory |
| `POORIA_OFFLINE` | offline bundle path |
| `POORIA_SOURCE_REPO` | source repo (default `xpoorib/pooria-language`) |
| `POORIA_MIRROR_REPO` | prebuilt mirror repo (default `xpoorib/pooria-installer`) |
| `POORIA_MANIFEST_SHA256` | pin the expected manifest SHA-256 (supply-chain audit) |
| `POORIA_NO_AUTO_CHECK` | disable the 24 h auto update-check |
| `POORIA_CHECK_INTERVAL` | auto check interval in seconds (default 86400) |
| `POORIA_INDEX_TTL` | GitHub release index cache TTL (default 300 s) |
| `GITHUB_TOKEN` | optional GitHub API token (raises rate limits) |
| `NO_COLOR` | disable colour output |
