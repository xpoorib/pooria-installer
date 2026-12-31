# Windows guide

Windows support targets **x64 only** (`windows-x86_64`), because that is
where compatible POORIA builds exist (upstream builds and tests under
MSYS2 UCRT64; MSVC is unsupported upstream). The installers detect other
architectures and refuse clearly instead of half-installing.

Three equivalent ways in:

## 1. Graphical installer (recommended for desktops)

1. Download `POORIA-Setup-<version>-windows-x64.exe` from
   [Releases](https://github.com/xpoorib/pooria-installer/releases/latest).
2. Run it. **No administrator/UAC prompt** — everything is per-user:
   * payload: `%LOCALAPPDATA%\POORIA\installer\payload` (the offline bundle);
   * toolchain + manager: `%USERPROFILE%\.pooria`;
   * PATH: `%USERPROFILE%\.pooria\bin` appended to the **user** PATH
     (HKCU registry, broadcast to new terminals).
3. Tick *Run installation health checks* if you want `pooriaup doctor`
   output before the finish page.
4. Open a **new** terminal: `por version`, `pooriaup list`.

The setup bundles the offline payload, so it also works with no network.
Its *Add/Remove Programs* entry runs `install.ps1 -Uninstall -Purge` first
(removes the toolchain, the manager and the PATH entry), then deletes the
payload folder.

Source: [`windows/gui/POORIA-Setup.iss`](../windows/gui/POORIA-Setup.iss),
compiled by `release.yml` with Inno Setup 6.

## 2. PowerShell CLI installer

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

Useful variants:

```powershell
install.ps1 -Channel prerelease
install.ps1 -Version 0.1.0
install.ps1 -Offline .\pooria-0.1.0-offline-windows-x86_64.tar.gz
install.ps1 -FromSource            # needs MSYS2 UCRT64 on PATH
install.ps1 -NoModifyPath
install.ps1 -DryRun
install.ps1 -Uninstall [-Purge]
```

`--channel` style flags work too. `install.ps1` verifies the manager
script's SHA-256 before running it (fails closed on mismatch).

## 3. Version manager only

```powershell
Invoke-WebRequest -Uri https://github.com/xpoorib/pooria-installer/releases/latest/download/pooriaup.ps1 -OutFile pooriaup.ps1
powershell -ExecutionPolicy Bypass -File pooriaup.ps1 install
```

## Everyday commands

Same as POSIX — see [CLI.md](CLI.md). Windows specifics:

| Thing | Behaviour on Windows |
|---|---|
| Shims | `por.cmd` + `pooriaup.cmd` in `%POORIA_HOME%\bin`; `por.cmd` re-reads the `active` file every run, so switching versions affects new processes immediately |
| PATH | user registry PATH only — never `HKLM`, never admin |
| Extraction | `tar.exe` (inbox since Windows 10 1803) after strict member-path validation |
| Downloads | `curl.exe` (inbox since Win10 1803) with `Invoke-WebRequest` fallback |
| Source builds | MSYS2 UCRT64 (`pacman -S mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-make python`); the built archive includes the required runtime DLLs |
| Shells | works from cmd.exe, Windows PowerShell 5.1 and PowerShell 7 |

## Version parity

`pooriaup.ps1` is a line-for-line functional twin of the POSIX
`pooriaup`: same commands, flags, exit codes (0–8, 127, 130/143),
manifest/checksum rules, archive validation, lock/staging recovery,
rollback history and component handling. `tests/windows/run-tests.ps1`
covers install → use → rollback → update-check → doctor → security
refusals → uninstall on a real Windows runner (see [TESTING.md](TESTING.md)).

## Known Windows gaps (honest list)

* The PowerShell scripts and the Inno Setup GUI are **executed only on CI
  Windows runners** — they cannot run in the Linux authoring sandbox, so
  every Windows claim here is validated by CI, not by local runs.
* The GUI has been compiled by CI but not manually clicked through on a
  physical Windows desktop; treat first-run UI polish as untested.
* Windows Defender / SmartScreen may warn about unsigned installers —
  releases are not code-signed (no certificate budget). Checksums in the
  release notes are the trust anchor.
* ARM64 Windows is deliberately **not** offered (no compatible POORIA
  build).
