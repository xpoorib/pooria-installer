# Releases — artifacts, manifests, channels

Everything is produced by `.github/workflows/release.yml` on GitHub-hosted
runners and published to **GitHub Releases**. There is no other
distribution channel and no paid infrastructure.

## Triggering a release

```sh
git tag v0.1.0
git push origin v0.1.0
```

or run the *Release* workflow manually from the Actions tab
(`workflow_dispatch`: `version` + `source_ref` inputs).

## What a release contains

| Asset | Produced by | Purpose |
|---|---|---|
| `pooria-<v>-<os>-<arch>.tar.gz` | `dist/build-toolchain.sh` + `dist/package-toolchain.sh` | toolchain archive — exactly one top-level dir `pooria-<v>-<os>-<arch>/` |
| `…tar.gz.sha256` | same | `sha256sum`-format checksum (verified by installers) |
| `pooria-<v>-<os>-<arch>.manifest` | same | key=value release manifest (below) |
| `pooria-<v>-offline-<os>-<arch>.tar.gz` (+`.sha256`) | `dist/make-offline-bundle.sh` | self-contained offline install (see [OFFLINE.md](OFFLINE.md)) |
| `POORIA-Setup-<v>-windows-x64.exe` | Inno Setup (`windows/gui/POORIA-Setup.iss`) | graphical Windows installer (per-user, offline payload) |
| `pooriaup`, `pooriaup.sha256` | repo copy + hash | bootstrap: POSIX version manager |
| `install.sh`, `install.sh.sha256` | repo copy + hash | bootstrap: POSIX installer |
| `pooriaup.ps1`, `pooriaup.ps1.sha256` | repo copy + hash | bootstrap: Windows version manager |
| `install.ps1`, `install.ps1.sha256` | repo copy + hash | bootstrap: Windows installer |
| `versions.txt`, `channel-stable.txt`, `channel-prerelease.txt` | publish job | "what is latest" pointers across **all** platforms |

Platforms built per release: `linux-x86_64`, `linux-aarch64`,
`macos-x86_64`, `macos-aarch64`, `windows-x86_64` — only these, because
only these have compatible POORIA builds (upstream CI targets Ubuntu and
MSYS2 Windows; macOS is built by us but marked experimental upstream).

## Manifest schema (`schema=1`)

```
schema=1
name=pooria
version=0.1.0                 # toolchain version (install version)
channel=stable                # stable | prerelease
tag=0.1.0                     # release tag
os=linux                      # linux | macos | windows
arch=x86_64                   # x86_64 | aarch64
asset=pooria-0.1.0-linux-x86_64.tar.gz
sha256=<hex>                  # hash of the asset
size=<bytes>
built=<ISO-8601 UTC>
source-repo=xpoorib/pooria-language
source-ref=<commit-sha>       # exact source commit the binary was built from
por-version=0.1.0
component.lsp=unavailable
component.debugger=unavailable
```

Optional per-component lines when a component *is* published:

```
component.<name>=available
component.<name>.asset=<file>
component.<name>.sha256=<hex>
```

Installers enforce: `asset`, `sha256`, `size`, `os`, `arch` against the
host and against the `.sha256` sidecar. Any disagreement is fatal
(exit 4).

## Integrity rules (what installers enforce)

1. **Never install an unverified artifact** — no `.sha256` and no manifest
   `sha256` ⇒ refuse (exit 4).
2. At least one checksum source is required; when both sidecar and manifest
   hashes are present, they must agree.
3. `POORIA_MANIFEST_SHA256=<hex>` pins the manifest itself (audit mode).
4. Archive path validation *before* extraction: absolute paths, `..`,
   empty/root members, symlinks and multiple top-level directories are
   rejected (exit 4).
5. Extracted layout must be `pooria-<v>-<os>-<arch>/` exactly.
6. Activation is atomic (staging → rename → `active`), so a crash can
   never expose a partial install as active.

## Channels

* A release's channel comes from its **git tag**: plain semver
  (`v0.1.0`) → `stable`; pre-release tags (`v0.2.0-rc.1`) → `prerelease`.
* The publish job writes the cross-platform pointers:

  | File | Content |
  |---|---|
  | `versions.txt` | highest version of any channel |
  | `channel-stable.txt` | highest `stable` version |
  | `channel-prerelease.txt` | highest version overall |

* Mirrors (`--dist-base`) serve these files; the GitHub path uses the
  release list instead (cached 300 s).

## Source of truth for builds

Each release builds `xpoorib/pooria-language` at `source_ref`
(default `main`), resolves it to a **commit SHA** through the GitHub API
and records it in the manifest and the archive's `.pooria-release`
metadata. Rebuilding the same release with the same `source_ref` + same
SHA reproduces the same source tree (the tarball itself carries a build
timestamp, so byte-identical archives are not guaranteed).

Windows builds run under **MSYS2 UCRT64** — the only Windows environment
upstream supports (MSVC is explicitly unsupported upstream) — and include
the MinGW runtime DLLs the binary links against, so the archive runs on
plain Windows without MSYS2 installed.

## Re-running / repairing a release

The publish job is idempotent: if the tag's release already exists, assets
are re-uploaded with `--clobber`. Fix-forward by pushing a new tag —
released assets are treated as immutable by consumers' caches.

## Post-publish verification

Two smoke-test jobs run after every publish and install from the release
that was just created, exactly the way a user would:

* **verify-posix** — downloads `install.sh` from
  `releases/latest/download`, asserts its bytes (and the `pooriaup`
  bytes) are identical to the repo source, runs the full bootstrap
  install into a scratch home, then repeats the install from the
  published **offline bundle** with no network. Fails the release if
  `por`/shim/health-check is broken.
* **verify-windows** — downloads `install.ps1` from
  `releases/latest/download`, runs install → `por version` →
  `doctor` → `-Uninstall` on a real Windows runner.

## Text-asset normalization (CRLF)

Windows build jobs may produce CRLF copies of the shell scripts when
their artifacts are merged at publish time — and dash/bash reject a
CRLF `set -eu` (`Illegal option -`). The publish job therefore normalizes
every merged text asset (`*.sh`, `pooriaup`, `*.ps1`) to LF, regenerates
their SHA-256 sidecars to match the final bytes, and hard-fails if a CR
survives. `.gitattributes` additionally forces `*.sh` / `pooriaup` to LF
at checkout on every platform. The verify jobs assert served bytes equal
repo bytes, so this class of corruption cannot ship silently.
