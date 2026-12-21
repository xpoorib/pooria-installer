# Troubleshooting

Quick triage: run `pooriaup doctor` first — it names the problem and
`doctor --fix` repairs anything that is safe to repair. Exit codes are
documented in [CLI.md](CLI.md).

## Installation

### `curl: (6) Could not resolve host` / download fails (exit 3)

* Network/DNS/proxy problem. Corporate proxies: set `HTTPS_PROXY` before
  running the installer — both `curl` and `Invoke-WebRequest` honour it.
* Air-gapped? Use an [offline bundle](OFFLINE.md) — no network needed.
* No `curl`/`wget` at all: `sudo apt-get install curl` (or use the
  offline bundle).

### `SHA-256 mismatch` / `checksum sources disagree` (exit 4)

The download is corrupt or tampered with — **nothing was installed**.
Re-run; if it persists:

1. compare the printed hashes against the release page;
2. for mirrors, re-sync your mirror's `.sha256` + `.manifest` files with
   the archives;
3. supply-chain audit mode: `POORIA_MANIFEST_SHA256=<hex> pooriaup install …`
   pins the expected manifest hash.

### `Refusing to install unverified artifacts` (exit 4)

A `.sha256` sidecar or manifest `sha256` is missing. Never bypass this —
re-fetch from the official release, or rebuild your mirror with
`dist/package-toolchain.sh` which always writes both.

### `unsafe archive … rejected` (exit 4)

The archive contains absolute paths, `..` members or multiple top-level
directories. This is the extractor working as designed; the artifact is
not from a trusted build. Report it and use another release.

### `unsupported … platform` / `no POORIA build for …` (exit 5)

Your OS/arch is outside the supported matrix (see README). Supported:
linux-x86_64, linux-aarch64, macos-x86_64, macos-aarch64,
windows-x86_64. Options on other hosts: build from source
(`pooriaup install --from-source`, needs `make` + C compiler) if you are
willing to run an untested target.

### `another pooriaup operation is running` (exit 6)

A previous run crashed while holding the lock. If `ps -p $(cat
$POORIA_HOME/lock/pid)` shows nothing, run:

```sh
pooriaup doctor --fix      # reaps stale locks
```

or remove `$POORIA_HOME/lock` manually.

### `version … is not published` (exit 7)

You pinned a version that does not exist on the channel. Check
`pooriaup list` (latest available) or the Releases page. Pre-releases
need `--channel prerelease`.

### Source build fails (exit 8)

* POSIX: install build tools — `sudo apt-get install build-essential`
  (Debian/Ubuntu) or `xcode-select --install` (macOS).
* Windows: install [MSYS2](https://www.msys2.org), then in the MSYS2
  shell: `pacman -S mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-make python`
  and make sure `C:\msys64\ucrt64\bin` is on PATH.
* Or drop `--from-source` and install a prebuilt release instead.

### The installer says a SHA-256 tool is missing (exit 1)

Install `coreutils` (`sha256sum`) or `openssl`. The installer refuses to
work without the ability to verify checksums — by design.

## PATH & terminals

### `por: command not found` after install

Open a **new** terminal — PATH changes do not affect already-open shells.
Then check:

```sh
pooriaup doctor            # includes a PATH check
echo "$PATH" | grep -o "$HOME/.pooria/bin"    # POSIX
```

```powershell
[Environment]::GetEnvironmentVariable('Path','User') -like "*pooria*"
```

Still missing? `pooriaup doctor --fix` re-adds it, or re-run the
installer with the same options (everything is idempotent).

### I used `--no-modify-path` and now nothing is found

Add the bin directory yourself:

```sh
echo 'export PATH="$HOME/.pooria/bin:$PATH"' >> ~/.bashrc   # or .zshrc; fish: ...
```

```powershell
# Windows: Settings → "Edit environment variables" → User PATH → add
# %USERPROFILE%\.pooria\bin
```

### Two `pooriaup` copies fighting (POSIX)

If both the profile block and your own `PATH` line exist, the first one
wins. The block is marked (`# >>> pooriaup >>>`) and idempotent — remove
your manual line, or remove the block with `install.sh --uninstall` and
choose one way.

## Version management

### `use` picked the wrong version / shims stale

Shims resolve `active` on every run; a stale shell may cache an old
`por` path. Open a new terminal or re-run `pooriaup use <ver>`.

### `rollback` says nothing to roll back to

Only versions *activated in this POORIA home* are in
`history/active.log` (kept: 50 entries). A fresh install has no history —
`pooriaup use <other-version>` instead.

### Update says `up to date` but I expected a newer release

* Auto update-check runs at most once per 24 h (`pooriaup list`);
  `pooriaup update --check` always queries.
* GitHub API rate limits (60 req/h unauthenticated): export
  `GITHUB_TOKEN` (any read-only token) or wait an hour; the release
  index is cached 300 s either way.
* Your channel may be `stable` while the release is a pre-release —
  `pooriaup install --channel prerelease`.

### I want to pin the update-check off

```sh
export POORIA_NO_AUTO_CHECK=1
```

## Recovery from interrupted installs

* Ctrl-C / crash mid-install: `active` never points at a partial
  version. Re-run `pooriaup install` — leftover `staging/` is rebuilt.
* `doctor --fix` clears abandoned `staging/` and stale locks.
* Half-downloaded cache entries are re-verified (hash) before use; a
  corrupt cache entry fails closed and is re-downloaded on retry.

## Uninstall leaves something behind

```sh
sh install.sh --uninstall --purge       # POSIX: removes home + PATH block
```

```powershell
install.ps1 -Uninstall -Purge          # Windows: home + registry PATH
```

`--purge`/`-Purge` deletes `$POORIA_HOME` entirely (settings, cache,
history). Without it, versions are removed but settings/cache remain.
PATH blocks are always stripped from every profile the installer touched.
If a shell still shows `pooriaup`, open a new terminal.

## Getting help

1. `pooriaup doctor --fix` and read its output;
2. run the test suite (see [TESTING.md](TESTING.md)) — if it is green on
   your machine, the core paths work;
3. open an issue on `xpoorib/pooria-installer` with the doctor output,
   your OS/arch and the exact command.
