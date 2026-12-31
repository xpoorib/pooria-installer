# Testing

## Running the suites

### POSIX (Linux / macOS)

```sh
sh -n pooriaup install.sh dist/*.sh tests/*.sh    # syntax gate
sh tests/run.sh                                   # offline suite (no network)
POORIA_TEST_NETWORK=1 sh tests/run.sh             # + live GitHub API suite
```

Requirements: POSIX `sh`, `python3` (fixtures + local dist server),
`curl`, `tar`, a SHA-256 tool. Nothing is downloaded from the internet
unless `POORIA_TEST_NETWORK=1`.

### Windows

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\windows\run-tests.ps1
```

Requirements: Windows PowerShell 5.1 (or PowerShell 7), `tar.exe`,
`python.exe`, `csc.exe` (builds a stub `por.exe` fixture). Uses a local
dist directory — no network. Set `POORIA_TEST_NETWORK=1` to add a live
GitHub API resolution check.

The Windows suite has **not** been executed in this Linux authoring sandbox.
Tree-sitter or other text parsing is not PowerShell or Windows runtime
validation; run this suite on Windows CI before claiming Windows support for
these changes.

### CI

`.github/workflows/ci.yml` on every push/PR:

| Job | Runner | What |
|---|---|---|
| test-linux | ubuntu-latest **and** ubuntu-24.04-arm (matrix) | syntax + offline suite + network suite on both arches |
| test-macos | macos-15-intel (x86_64) | syntax + offline suite (arm64 macOS pool is unreliable — see known gaps) |
| test-windows | windows-latest × {powershell, pwsh} | full Windows suite under 5.1 and 7 |
| shellcheck | ubuntu-latest | advisory style gate (`continue-on-error`) |

### Release pipeline (`.github/workflows/release.yml`)

Triggered by pushing a `v*` tag. Builds all five toolchains + the Inno
GUI installer, publishes the GitHub Release, then runs **post-publish
smoke tests against the release that was just published**:

| Job | What it proves |
|---|---|
| verify-posix | the documented bootstrap one-liner (`releases/latest/download/install.sh`) installs the published release end-to-end (download → SHA-256 → extract → health check → `por version` → `doctor`/`list`), **and** the offline bundle installs with no network. Served `install.sh`/`pooriaup` bytes are asserted identical to the repo source (catches EOL corruption or stale assets). |
| verify-windows | `install.ps1` from `releases/latest/download` runs the full lifecycle on a real runner: install → `por version` → `doctor` → `-Uninstall`. |

These jobs must be rerun for every installer change. Historical release runs
do not validate the current working-tree changes; no current Windows, macOS,
network, or GUI execution is claimed in this sandbox. Note: `macos-aarch64`
occasionally hits hosted-runner capacity and the run must be re-triggered
(`gh run rerun <id> --failed`) — that is infrastructure, not code.

## Coverage map

**POSIX suite** (`tests/`, 5 offline suites + 1 network suite):

| Suite | What it proves |
|---|---|
| selftest | semver ordering, v-prefix, normalize, asset naming, safe/unsafe archive rules |
| core | install → list → use → rollback → update --check → uninstall → PATH idempotency; channels (stable/prerelease); `--reinstall`; dist-mirror and `file://` bases; progress output |
| security | tampered archive → exit 4; missing checksum → exit 4; sidecar/manifest disagreement; `..`/absolute/multi-top archives rejected **before** extraction; os/arch manifest mismatch; `POORIA_MANIFEST_SHA256` pin |
| recovery | stale lock reaped; abandoned `staging/` cleaned; interrupted-install rerun; `doctor --fix`; lock contention (exit 6); legacy/missing integrity metadata; active and integrity symlink refusal; safe active-file replacement |
| install.sh | online bootstrap (manager checksum verified, PATH block idempotent), `--offline` bundle, `--uninstall` (with and without manager present), unverified/linked manager fallback, stale-shim cleanup, `--dry-run`, Windows-host refusal hint |
| network *(opt-in)* | live GitHub API release index, JSON parser on pretty+compact responses, real source build via codeload (`0.1.0+src.<sha7>`), rc 0 or 5 for asset-less releases |

**Windows suite** (`tests/windows/run-tests.ps1`):

| Area | What it proves |
|---|---|
| syntax | both PowerShell scripts parse cleanly |
| selftest | built-in integrity checks under 5.1 |
| install | full install from local dist, checksum verified, shims written, user PATH updated, `por.cmd` executes the active version once with arguments and exit status preserved |
| integrity | legacy missing metadata refusal/repair; changed binary refusal; active directory refusal; active/version-directory junction handling |
| versions | second version install, `list`, `use`, `rollback`, `use` of missing version → exit 7 |
| update | `update --check` reports status, exit 0 |
| doctor | green run; `--fix` removes a stale lock |
| security | tampered archive → exit 4; traversal tar → exit 4 + nothing escaped |
| components | unavailable component → pending marker, exit 0 |
| uninstall | single-version uninstall auto-switches `active`; non-purge uninstall keeps settings/verified manager but removes stale shims; unverified persisted manager is not executed; `-Uninstall -Purge` removes home |
| install.ps1 | end-to-end bootstrap (manager checksum, payload persisted), `-DryRun` creates nothing |
| platform | arm-host guard (asserted only when CI runs on arm) |
| network *(opt-in)* | live GitHub API index cached |

## What is intentionally NOT tested (known gaps)

Be honest with yourself and your users — this is the list:

1. **Local execution of PowerShell/Inno on the authoring machine** — the
   development sandbox has no Windows and no PowerShell; every
   `pooriaup.ps1` / `install.ps1` / `.iss` claim is validated **only on
   GitHub-hosted Windows runners** via CI, not by local runs.
2. **GUI click-through** — `POORIA-Setup.exe` is compiled by CI, but no
   human has clicked through the wizard on a physical desktop. First-run
   UX, SmartScreen warnings and uninstall-via-Add/Remove-Programs are
   untested end-to-end.
3. **Code signing** — installers and scripts are unsigned (no
   certificate); SmartScreen/Defender reputation warnings are expected
   and documented.
4. **macOS arm64 run-testing** — the POSIX test suite runs on
   `macos-15-intel` (x86_64); arm64 macOS runners are capacity-unreliable
   on the hosted pool, so arm64 macOS is **build-tested only** (release
   pipeline) while arm64 *Linux* runs the full suite.
5. **Real LSP/debugger components** — the POORIA language does not ship
   them yet; only the "unavailable → pending" plumbing is tested. The
   first release that publishes a component must add a fixture for the
   available path.
6. **Distro package managers** (apt/brew/winget) — not provided; nothing
   to test.
7. **Windows ARM64 / 32-bit / non-glibc Linux (Alpine/musl)** —
   deliberately unsupported (no compatible POORIA builds); installers
   must *refuse* — that refusal path is tested on POSIX, the Windows
   arm guard is asserted when CI runs on arm.
8. **Extremely large toolchain archives / slow links** — progress
   reporting is tested with small fixtures only.
9. **GITHUB_TOKEN-authenticated rate limits** — the network suite runs
   unauthenticated; token path is exercised only if you export one.
10. **Byte-for-byte reproducible builds** — manifests record the source
    commit; archive bytes include a build timestamp, so bit-reproducibility
    is not claimed or tested.

## Writing new tests

* POSIX: add assertions to an existing suite or a new `tests/test-*.sh`
  that sources `tests/lib.sh` (`t_begin`/`t_end`, `assert_*`,
  `run_pooriaup`, `make_stub_toolchain`, `start_dist_server`) and is
  picked up by `tests/run.sh`.
* Windows: extend `tests/windows/run-tests.ps1` with the `T`/`T-Eq`
  helpers — keep it Pester-free so both 5.1 and 7 run it unchanged.
* Never let a test hit the network unless it is inside the
  `POORIA_TEST_NETWORK=1` guard.
