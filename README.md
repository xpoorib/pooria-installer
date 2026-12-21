# POORIA Installer & Version Manager

Official installer and version manager for the
[POORIA](https://github.com/xpoorib/pooria-language) programming language
toolchain. One CLI (`pooriaup`), one bootstrap installer per OS, a graphical
Windows installer — all free, all built and published by GitHub Actions on
GitHub Releases. **No paid server, no external backend, no admin rights.**

## Quick start

### Linux / macOS

```sh
curl -fsSL https://github.com/xpoorib/pooria-installer/releases/latest/download/install.sh | sh
```

or with explicit options:

```sh
sh install.sh --channel prerelease        # prerelease channel
sh install.sh --version 0.1.0             # pin a version
sh install.sh --offline ./bundle.tar.gz   # no network at all
sh install.sh --uninstall                 # clean removal
sh install.sh --dry-run                   # show what would happen
```

### Windows (CLI)

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
powershell -ExecutionPolicy Bypass -File install.ps1 -Channel prerelease
powershell -ExecutionPolicy Bypass -File install.ps1 -Offline .\pooria-0.1.0-offline-windows-x86_64.tar.gz
powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall
```

### Windows (graphical)

Download `POORIA-Setup-<version>-windows-x64.exe` from the
[latest release](https://github.com/xpoorib/pooria-installer/releases/latest)
and run it. Per-user install — **no administrator prompt**.

### After installing

Open a **new** terminal:

```sh
por version          # toolchain works
pooriaup list        # installed versions
pooriaup doctor      # health checks
pooriaup help        # everything the manager can do
```

## What you get

| Capability | How |
|---|---|
| OS/arch detection | built into the installers; unsupported platforms exit with a clear message |
| Install from official releases | GitHub Releases assets, SHA-256 + manifest verified |
| Stable / prerelease channels | `pooriaup install --channel …`, `channel-*.txt` pointers |
| Version selection | `pooriaup install <ver>` / `pooriaup use <ver>` |
| Auto update-checking | silent check at most once / 24 h (`pooriaup list`) |
| Manual updates | `pooriaup update` / `pooriaup update --check` |
| Multiple installed versions | `$POORIA_HOME/versions/<ver>/` |
| Version switching | `pooriaup use <ver>` (atomic `active` pointer) |
| Rollback | `pooriaup rollback` (history in `$POORIA_HOME/history/active.log`) |
| Clean uninstall | `pooriaup uninstall` / `install.sh --uninstall` / `install.ps1 -Uninstall` |
| PATH configuration | idempotent: user PATH (registry on Windows) + shell profile block on POSIX |
| Health checks | `pooriaup doctor` (`--fix` repairs) |
| Optional components (LSP, debugger) | `pooriaup component …` — honest *unavailable* answers until the language ships them |
| Offline packages | `dist/make-offline-bundle.sh` → self-contained bundle per platform |
| Clear progress / errors | numbered steps, colourised when a TTY, exit codes documented below |
| Safe recovery | stale locks reaped, staging dirs rolled back, interrupted installs are re-runnable |

## Platforms

| Platform | Status |
|---|---|
| Linux x86_64 | supported — CI-built, test suite green |
| Linux aarch64 | supported — CI-built (GitHub arm64 runners) |
| macOS arm64 | supported — CI-built, POSIX suite runs on macOS |
| macOS x86_64 | supported — CI-built (`macos-15-intel` runner) |
| Windows x64 | supported — MSYS2 UCRT64 build + PowerShell installers + GUI |
| anything else | **not supported** — installers detect and refuse; only added when compatible POORIA builds exist |

## Repository layout

```
pooriaup              version manager (POSIX sh)      — Linux/macOS
pooriaup.ps1          version manager (PowerShell 5.1+) — Windows
install.sh            bootstrap installer (POSIX)
install.ps1           bootstrap installer (Windows)
windows/gui/          Inno Setup source for POORIA-Setup.exe
dist/                 release tooling (build/package/offline-bundle)
tests/                POSIX test suite (sh) + Windows suite (PowerShell)
.github/workflows/    ci.yml (tests) + release.yml (build & publish)
docs/                 full documentation
```

## Documentation

* [docs/INSTALL.md](docs/INSTALL.md) — every install path, PATH behaviour
* [docs/CLI.md](docs/CLI.md) — `pooriaup` command reference + exit codes
* [docs/RELEASES.md](docs/RELEASES.md) — release process, artifacts, manifest schema
* [docs/OFFLINE.md](docs/OFFLINE.md) — offline bundles
* [docs/WINDOWS.md](docs/WINDOWS.md) — Windows GUI + PowerShell specifics
* [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) — every known failure mode
* [docs/TESTING.md](docs/TESTING.md) — how to run the tests, coverage map, **known gaps**

## Development

```sh
sh -n pooriaup install.sh dist/*.sh tests/*.sh   # syntax gate
sh tests/run.sh                                  # full offline suite
POORIA_TEST_NETWORK=1 sh tests/run.sh            # + live GitHub API suite
```

Windows:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\windows\run-tests.ps1
```

CI runs the POSIX suite on Linux and macOS, and the Windows suite under
both Windows PowerShell 5.1 and PowerShell 7. Releases are published by
`release.yml` on every `v*` tag (or manually via *workflow dispatch*).

## Integrity model

* every toolchain archive ships a `.sha256` sidecar **and** a `.manifest`
  (version, channel, os/arch, size, source repo + pinned commit SHA);
* installers verify **both** before extraction — mismatch or absence of a
  checksum fails closed (exit 4);
* archive members are validated before extraction: absolute paths, `..`
  traversal, symlinks and multi-top-level archives are rejected;
* staging → activation is atomic; a crash mid-install never leaves a
  half-registered version as `active`.
