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
2. Sidecar and manifest hashes must agree.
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
