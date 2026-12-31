# Installing POORIA

## Supported platforms

| OS | Arch | Notes |
|---|---|---|
| Linux | x86_64, aarch64 | glibc-based distros (Ubuntu is upstream's CI target) |
| macOS | arm64, x86_64 | built by our CI; upstream marks macOS *experimental* |
| Windows | x64 | MSYS2 UCRT64 build; installer works per-user without admin |
| Other | — | **refused** with a clear error; added only when compatible POORIA builds exist |

The installers detect OS and CPU themselves. On an unsupported host they
exit with code 1 and print the supported matrix — they never half-install.

## 1. Bootstrap installer (recommended)

### Linux / macOS

```sh
curl -fsSL https://github.com/xpoorib/pooria-installer/releases/latest/download/install.sh | sh
```

Flags (run `sh install.sh --help` for the authoritative list):

| Flag | Env | Meaning |
|---|---|---|
| `--version <X\|latest>` | | pin a toolchain version |
| `--channel stable\|prerelease` | | release channel |
| `--dist-base <url\|dir>` | `POORIA_DIST_BASE` | static mirror instead of GitHub |
| `--offline <file\|dir>` | `POORIA_OFFLINE` | install from an offline bundle, no network |
| `--manager-url <url>` | `POORIA_MANAGER_URL` | where to fetch `pooriaup` from |
| `--prefix <dir>` | `POORIA_HOME` | install root (default `~/.pooria`) |
| `--ref <tag\|branch\|sha>` | | source ref for `--from-source` |
| `--from-source` | | build the toolchain from source (needs `make` + C compiler) |
| `--no-build` | | never fall back to a source build |
| `--components <a,b>` | | request optional components (lsp, debugger) |
| `--no-modify-path` | | leave shell profiles and PATH alone |
| `--dry-run` | | print the plan, change nothing |
| `--uninstall` / `--purge` | | remove POORIA (`--purge` also drops all data) |

What `install.sh` does:

1. platform check (Windows users are pointed at `install.ps1`);
2. fetch `pooriaup` — manager URL → offline bundle → dist mirror →
   GitHub Releases → repository copy (only usable with its own checksum);
3. require a valid manager SHA-256 sidecar; a missing or mismatched sidecar
   fails closed instead of executing the manager;
4. hand off to `pooriaup install` (checksummed, path-validated, atomic,
   health-checked);
5. persist the manager to `$POORIA_HOME/bin/pooriaup`;
6. add an idempotent PATH block to `~/.profile`, `~/.bashrc`, `~/.zshrc`,
   `~/.bash_profile` and `~/.config/fish/config.fish` (whichever exist).

**No sudo.** Everything lives under `$POORIA_HOME` (default `~/.pooria`).

### Windows (CLI)

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

Same flag set in PowerShell style (`-Channel`, `-Offline`, `-DistBase`,
`-Version`, `-FromSource`, `-NoModifyPath`, `-DryRun`, `-Uninstall`,
`-Purge`) — `--channel` style also accepted. Manager acquisition order:
manager URL → offline bundle → dist mirror → GitHub Releases → repository
copy; either source must include a matching `pooriaup.ps1.sha256` sidecar,
otherwise installation is refused. The user `PATH` (HKCU, no admin) gets
`%POORIA_HOME%\bin` appended.

### Windows (graphical installer)

Run `POORIA-Setup-<version>-windows-x64.exe` from the release page:

* per-user (`PrivilegesRequired=lowest`) — **no UAC prompt**;
* bundles the **offline payload**, so it works with no network;
* runs the exact same `install.ps1` the CLI uses (same tests, same
  checksums, same atomicity);
* adds `%USERPROFILE%\.pooria\bin` to the user PATH;
* the uninstall entry re-runs `install.ps1 -Uninstall -Purge` first.

See [docs/WINDOWS.md](WINDOWS.md).

## 2. Version manager first (`pooriaup`)

If you only want the manager:

```sh
# Linux/macOS — bootstrap URL is always the latest stable release
curl -fsSL https://github.com/xpoorib/pooria-installer/releases/latest/download/pooriaup -o pooriaup
chmod +x pooriaup
./pooriaup install            # installs the latest stable toolchain
```

```powershell
# Windows
Invoke-WebRequest -Uri https://github.com/xpoorib/pooria-installer/releases/latest/download/pooriaup.ps1 -OutFile pooriaup.ps1
powershell -ExecutionPolicy Bypass -File pooriaup.ps1 install
```

## 3. Offline install

Build or download an offline bundle (see [docs/OFFLINE.md](OFFLINE.md)):

```sh
tar -xzf pooria-0.1.0-offline-linux-x86_64.tar.gz
cd pooria-0.1.0-offline-linux-x86_64
sh install.sh                                   # everything is inside
```

```powershell
tar -xzf pooria-0.1.0-offline-windows-x86_64.tar.gz
cd pooria-0.1.0-offline-windows-x86_64
powershell -ExecutionPolicy Bypass -File install.ps1
```

Every file in a bundle is checksummed; a modified bundle fails closed.

## 4. Build from source

`pooriaup` can compile POORIA itself when no prebuilt archive exists for
your platform:

```sh
pooriaup install --from-source            # codeload tarball + make
pooriaup install --from-source --ref v0.1.0
```

* POSIX: needs `make` and a C compiler (`gcc`/`clang`);
* Windows: needs **MSYS2 UCRT64** (`pacman -S mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-make python`);
* the resulting install is tagged `0.1.0+src.<sha7>` and records the
  exact source commit in `.pooria-release`;
* `--no-build` disables the fallback (used by air-gapped installs).

## Where things live

```
$POORIA_HOME/                     default: ~/.pooria  (%USERPROFILE%\.pooria)
├── versions/<ver>/               one directory per installed version
│   ├── por[.exe]                 the toolchain
│   └── .pooria-release           version/source metadata
├── active                        file containing the active version
├── bin/                          shims: por[.cmd], pooriaup[.cmd]
├── settings.conf                 channel, components, update-check state
├── cache/                        release index (TTL 300 s), downloads
├── staging/                      in-progress installs (auto-rolled back)
├── lock/                         single-writer lock (stale locks reaped)
└── history/active.log            last 50 activations (for rollback)
```

Override the root with `POORIA_HOME`.

## PATH behaviour

* **Windows**: `%POORIA_HOME%\bin` appended to the **user** registry PATH
  (`HKCU\Environment`) — never the machine PATH, never admin.
* **POSIX**: one marked, idempotent block appended to every existing shell
  profile (`bash`, `zsh`, `fish`):

  ```sh
  # >>> pooriaup >>>
  export PATH="$HOME/.pooria/bin:$PATH"
  # <<< pooriaup <<<
  ```

* `--no-modify-path` / `-NoModifyPath` skips all of it; add the directory
  yourself if you prefer.
* Uninstall removes exactly what was added.

## Verify your installation

```sh
por version              # toolchain answers
pooriaup doctor          # 10+ checks, exit 0 when healthy
pooriaup doctor --fix    # repairs locks, staging, shims, PATH
```
