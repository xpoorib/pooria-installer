# Offline packages

For air-gapped machines, reproducible deploys or "sneakernet" installs,
every release ships a **self-contained offline bundle** per platform:

```
pooria-<version>-offline-<os>-<arch>.tar.gz     (+ .sha256)
```

## What's inside

```
pooria-<version>-offline-<os>-<arch>/
├── pooria-<version>-<os>-<arch>.tar.gz     toolchain archive
├── pooria-<version>-<os>-<arch>.tar.gz.sha256
├── pooria-<version>-<os>-<arch>.manifest
├── channel-stable.txt / channel-prerelease.txt / versions.txt   (pinned to the bundle)
├── pooriaup + pooriaup.sha256               POSIX version manager
├── install.sh  + install.sh.sha256         POSIX installer
├── pooriaup.ps1                             Windows version manager
├── install.ps1                              Windows installer
├── scripts.sha256                           combined script checksums
└── README-OFFLINE.txt                       these instructions
```

Channel files are **pinned to what the bundle actually contains** — an
offline install can never chase a version that isn't in the package.

## Installing from a bundle

Linux / macOS:

```sh
tar -xzf pooria-0.1.0-offline-linux-x86_64.tar.gz
cd pooria-0.1.0-offline-linux-x86_64
sh install.sh
```

Windows (CLI):

```powershell
tar -xzf pooria-0.1.0-offline-windows-x86_64.tar.gz   # tar.exe ships with Win10 1803+
cd pooria-0.1.0-offline-windows-x86_64
powershell -ExecutionPolicy Bypass -File install.ps1
```

Windows (graphical): the `POORIA-Setup-…exe` **is** an offline installer —
its payload is exactly this bundle.

Advanced (bundle left packed, or pointing at a directory):

```sh
POORIA_OFFLINE=$(pwd)/pooria-0.1.0-offline-linux-x86_64 \
  sh install.sh --offline $(pwd)/pooria-0.1.0-offline-linux-x86_64.tar.gz
```

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1 -Offline .\pooria-0.1.0-offline-windows-x86_64.tar.gz
```

Both accept a `.tar.gz` **or** an already-extracted directory.

## Verifying a bundle before trusting it

```sh
sha256sum -c pooria-0.1.0-offline-linux-x86_64.tar.gz.sha256
```

Inside the bundle, every installable file has its own sidecar; `install.sh`
/ `install.ps1` verify what they use, and `pooriaup` verifies the toolchain
archive + manifest before extraction. A modified payload fails with
exit 4 — nothing is installed.

## Building a bundle yourself

```sh
# 1. have a dist directory with toolchain artifacts for ONE platform:
#    pooria-<v>-<os>-<arch>.tar.gz(.sha256|.manifest)
#    plus the bootstrap scripts:
cp pooriaup install.sh pooriaup.ps1 install.ps1 dist/

# 2. assemble
sh dist/make-offline-bundle.sh \
    --dist dist --version 0.1.0 \
    --os linux --arch x86_64 \
    --out dist/pooria-0.1.0-offline-linux-x86_64.tar.gz
```

The release workflow does exactly this for every platform as part of
`release.yml` (see [RELEASES.md](RELEASES.md)).

### Fully local bundles (no GitHub at all)

```sh
# build the toolchain from a local source checkout
sh dist/build-toolchain.sh --ref <sha-or-tag> --version 0.1.0 --out dist
# …then the bundle as above. install.sh/pooriaup will use --offline and
# never contact the network.
```
