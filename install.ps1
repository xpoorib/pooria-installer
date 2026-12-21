# install.ps1 — official POORIA installer for Windows.
#
#   powershell -ExecutionPolicy Bypass -File install.ps1
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Channel prerelease
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Offline .\pooria-0.1.0-offline-windows-x86_64.tar.gz
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall
#
# What it does:
#   1. verifies the host is a supported Windows platform
#   2. obtains the pooriaup.ps1 version manager (offline bundle, mirror,
#      GitHub Releases, or the repository copy — in that order)
#   3. verifies the manager's SHA-256 when the release publishes one
#   4. hands off to `pooriaup.ps1 install` (checksummed, path-validated,
#      atomic, health-checked)
#   5. adds %POORIA_HOME%\bin to the USER PATH (no administrator rights)
#
# Both -Channel style and --channel style arguments are accepted.
# Windows PowerShell 5.1+ or PowerShell 7+.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$InstallerVersion = '0.1.0'
$PoriaHome = if ($env:POORIA_HOME) { $env:POORIA_HOME } else { Join-Path $env:USERPROFILE '.pooria' }
$DistBase = $env:POORIA_DIST_BASE
$Offline = $env:POORIA_OFFLINE
$ManagerUrl = $env:POORIA_MANAGER_URL

function Write-Info([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Ok([string]$m)   { Write-Host " ok $m" -ForegroundColor Green }
function Write-WarnM([string]$m){ Write-Warning "install.ps1: $m" }
function Write-ErrM([string]$m) { [Console]::Error.WriteLine("install.ps1: error: $m") }
function Exit-With([int]$code, [string]$m) { Write-ErrM $m; exit $code }
function Test-HasCmd([string]$name) { return [bool](Get-Command $name -ErrorAction SilentlyContinue) }

function Show-Help {
    @'
POORIA installer (Windows)

USAGE
  powershell -ExecutionPolicy Bypass -File install.ps1 [options]

OPTIONS
  -Version <X|latest>          Toolchain version (default: latest stable)
  -Channel <stable|prerelease> Release channel
  -DistBase <url|dir>          Static mirror instead of GitHub Releases
  -Offline <file|dir>          Offline bundle (no network required)
  -Ref <tag|branch|sha>        Source ref (with -FromSource)
  -FromSource                  Build the toolchain from source (needs MSYS2)
  -NoBuild                     Never build from source
  -Components <a,b>            Optional components (lsp, debugger)
  -Prefix <dir>                Install root (default: %USERPROFILE%\.pooria)
  -ManagerUrl <url>            Where to fetch pooriaup.ps1 from
  -NoModifyPath                Do not touch the user PATH
  -DryRun                      Show what would be done, change nothing
  -Uninstall                   Remove POORIA and clean PATH entries
  -Purge                       (with -Uninstall) also remove all data
  -Help                        Show help

--channel style flags are accepted too.
'@
}

# ------------------------------------------------------------------ options
$opt = @{
    Version = ''; Channel = ''; Dist = ''; Offline = ''; Ref = ''
    Comps = ''; Prefix = ''; Manager = ''
    FS = $false; NB = $false; MP = $true; Dry = $false
    Uninstall = $false; Purge = $false
}

$argv = $args
for ($i = 0; $i -lt $argv.Count; $i++) {
    $a = $argv[$i]
    if ($a -match '^(--|-)(version)$') { $opt.Version = $argv[++$i] }
    elseif ($a -match '^--?version=') { $opt.Version = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?channel$') { $opt.Channel = $argv[++$i] }
    elseif ($a -match '^--?channel=') { $opt.Channel = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?dist-base$') { $opt.Dist = $argv[++$i] }
    elseif ($a -match '^--?dist-base=') { $opt.Dist = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?offline$') { $opt.Offline = $argv[++$i] }
    elseif ($a -match '^--?offline=') { $opt.Offline = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?ref$') { $opt.Ref = $argv[++$i] }
    elseif ($a -match '^--?ref=') { $opt.Ref = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?components$') { $opt.Comps = $argv[++$i] }
    elseif ($a -match '^--?components=') { $opt.Comps = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?prefix$') { $opt.Prefix = $argv[++$i] }
    elseif ($a -match '^--?prefix=') { $opt.Prefix = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?manager-url$') { $opt.Manager = $argv[++$i] }
    elseif ($a -match '^--?manager-url=') { $opt.Manager = ($a -split '=', 2)[1] }
    elseif ($a -match '^--?from-source$') { $opt.FS = $true }
    elseif ($a -match '^--?no-build$') { $opt.NB = $true }
    elseif ($a -match '^--?no-modify-path$') { $opt.MP = $false }
    elseif ($a -match '^--?dry-run$') { $opt.Dry = $true }
    elseif ($a -match '^--?uninstall$') { $opt.Uninstall = $true }
    elseif ($a -match '^--?purge$') { $opt.Purge = $true }
    elseif ($a -match '^--?(h|help)$') { Show-Help; exit 0 }
    else { Write-ErrM "unknown option: $a (see: install.ps1 -Help)"; exit 1 }
}

if ($opt.Prefix) { $PoriaHome = $opt.Prefix }
if ($opt.Dist) { $DistBase = $opt.Dist }
if ($opt.Offline) { $Offline = $opt.Offline }
if ($opt.Manager) { $ManagerUrl = $opt.Manager }

# ---------------------------------------------------------------- platform
if ($env:OS -ne 'Windows_NT') {
    Exit-With 1 'this is the Windows installer — on Linux/macOS run install.sh instead.'
}
$arch = $env:PROCESSOR_ARCHITECTURE
if (-not $arch -and $env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
if ($arch -notin @('AMD64', 'x86_64')) {
    Exit-With 1 "unsupported CPU architecture: $arch — the supported platform is windows-x86_64."
}

# ------------------------------------------------------------- helpers
function Get-Sha256([string]$file) { (Get-FileHash -Path $file -Algorithm SHA256).Hash.ToLower() }

function Invoke-Download([string]$url, [string]$dest) {
    if ($url -match '^file://') { Copy-Item $url.Substring(7) $dest -Force; return }
    if ($url -notmatch '^https?://') {
        if (Test-Path $url) { Copy-Item $url $dest -Force; return }
        throw "local file not found: $url"
    }
    if (Test-HasCmd curl.exe) {
        & curl.exe -fL --retry 3 --retry-delay 1 --connect-timeout 10 -sS -o $dest $url
        if ($LASTEXITCODE -ne 0) { throw "download failed (curl exit $LASTEXITCODE): $url" }
    } else {
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
    }
}

function Remove-PathMarkerBlocks {
    foreach ($f in @(
        (Join-Path $env:USERPROFILE '.profile'),
        (Join-Path $env:USERPROFILE 'Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1'),
        (Join-Path $env:USERPROFILE 'Documents\PowerShell\Microsoft.PowerShell_profile.ps1')
    )) {
        if (-not (Test-Path $f)) { continue }
        $content = Get-Content $f -Raw -ErrorAction SilentlyContinue
        if ($content -and $content -like '*# >>> pooriaup >>>*') {
            $new = [regex]::Replace($content, '(?s)\s*# >>> pooriaup >>>.*?# <<< pooriaup <<<\s*', "`n")
            Set-Content -Path $f -Value $new -Encoding UTF8
            Write-Info "removed PATH block from $f"
        }
    }
}

function Remove-UserPathEntry([string]$dir) {
    $cur = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (-not $cur) { return }
    $parts = @($cur -split ';' | Where-Object { $_ -ne '' -and $_ -ne $dir })
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
}

# ------------------------------------------------------- uninstall path
if ($opt.Uninstall) {
    Write-Info "uninstalling POORIA from $PoriaHome"
    if ($opt.Dry) { Write-Info '[dry-run] would remove the install and PATH entries'; exit 0 }
    $ps1 = Join-Path (Join-Path $PoriaHome 'bin') 'pooriaup.ps1'
    if (Test-Path $ps1) {
        try {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $ps1 uninstall --all --purge
        } catch { Write-WarnM 'pooriaup reported problems during uninstall — falling back to direct cleanup' }
    }
    Remove-PathMarkerBlocks
    Remove-UserPathEntry (Join-Path $PoriaHome 'bin')
    if (Test-Path $PoriaHome) {
        try { Remove-Item -Recurse -Force $PoriaHome; Write-Ok "removed $PoriaHome" }
        catch { Exit-With 1 "could not remove $PoriaHome ($($_.Exception.Message))" }
    } else {
        Write-Ok "nothing installed at $PoriaHome"
    }
    Write-Ok 'POORIA uninstalled. Open a new terminal to refresh PATH.'
    exit 0
}

# ------------------------------------------------------- manager acquisition
$Work = Join-Path ([System.IO.Path]::GetTempPath()) "pooria-install-$PID"
New-Item -ItemType Directory -Path $Work -Force | Out-Null

function Obtain-Manager {
    if ($ManagerUrl) {
        Write-Info "downloading pooriaup from $ManagerUrl"
        Invoke-Download $ManagerUrl (Join-Path $Work 'pooriaup.ps1')
        try { Invoke-Download "$ManagerUrl.sha256" (Join-Path $Work 'pooriaup.ps1.sha256') } catch { }
        return
    }
    if ($Offline) {
        $ob = $Offline
        if ($ob -match '\.tar\.gz$|\.tgz$') {
            Write-Info "extracting offline bundle: $ob"
            $bundleDir = Join-Path $Work 'bundle'
            New-Item -ItemType Directory -Path $bundleDir -Force | Out-Null
            & tar.exe -xzf $ob -C $bundleDir 2>$null
            if ($LASTEXITCODE -ne 0) { Exit-With 1 "cannot extract $ob" }
            $sub = Get-ChildItem -Path $bundleDir -Directory | Select-Object -First 1
            $ob = if ($sub) { $sub.FullName } else { $bundleDir }
        }
        $src = Join-Path $ob 'pooriaup.ps1'
        if (-not (Test-Path $src)) { Exit-With 1 "offline bundle does not contain pooriaup.ps1: $ob" }
        Copy-Item $src (Join-Path $Work 'pooriaup.ps1')
        if (Test-Path "$src.sha256") { Copy-Item "$src.sha256" (Join-Path $Work 'pooriaup.ps1.sha256') }
        return
    }
    if ($DistBase) {
        Write-Info "downloading pooriaup from dist base $DistBase"
        Invoke-Download "$DistBase/pooriaup.ps1" (Join-Path $Work 'pooriaup.ps1')
        try { Invoke-Download "$DistBase/pooriaup.ps1.sha256" (Join-Path $Work 'pooriaup.ps1.sha256') } catch { }
        return
    }
    $rel = 'https://github.com/xpoorib/pooria-installer/releases/latest/download'
    Write-Info 'downloading pooriaup from GitHub Releases (latest stable)'
    try {
        Invoke-Download "$rel/pooriaup.ps1" (Join-Path $Work 'pooriaup.ps1')
        try { Invoke-Download "$rel/pooriaup.ps1.sha256" (Join-Path $Work 'pooriaup.ps1.sha256') } catch { }
        return
    } catch { }
    Write-WarnM 'no release asset yet — falling back to the repository copy of pooriaup.ps1'
    $raw = 'https://raw.githubusercontent.com/xpoorib/pooria-installer/main/pooriaup.ps1'
    try { Invoke-Download $raw (Join-Path $Work 'pooriaup.ps1') }
    catch { Exit-With 1 'could not download pooriaup.ps1 (tried GitHub Releases and raw.githubusercontent.com)' }
}

try { Obtain-Manager } catch { Exit-With 1 $_.Exception.Message }

# verify the manager script when a checksum is available
$mgr = Join-Path $Work 'pooriaup.ps1'
$mgrSum = Join-Path $Work 'pooriaup.ps1.sha256'
if (-not (Test-Path $mgr) -or (Get-Item $mgr).Length -eq 0) { Exit-With 1 'downloaded pooriaup.ps1 is empty' }
if (Test-Path $mgrSum) {
    $want = ((Get-Content $mgrSum -Raw) -split '\s+')[0].Trim().ToLower()
    $got = Get-Sha256 $mgr
    if ($got -ne $want) { Exit-With 1 "pooriaup.ps1 checksum mismatch (expected $want, got $got) — refusing to run it" }
    Write-Ok 'pooriaup.ps1 script SHA-256 verified'
} else {
    Write-WarnM 'no checksum published for the pooriaup.ps1 script — relying on HTTPS transport security only'
}

if ($opt.Dry) {
    Write-Info '[dry-run] would run: pooriaup.ps1 install ...'
    Write-Info "[dry-run] would install the manager to $PoriaHome\bin"
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
    exit 0
}

# --------------------------------------------------------------- run install
$psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mgr, 'install')
if ($opt.Version) { $psArgs += $opt.Version }
if ($opt.Channel) { $psArgs += @('--channel', $opt.Channel) }
if ($opt.Ref) { $psArgs += @('--ref', $opt.Ref) }
if ($opt.Comps) { $psArgs += @('--components', $opt.Comps) }
if ($opt.FS) { $psArgs += '--from-source' }
if ($opt.NB) { $psArgs += '--no-build' }
if (-not $opt.MP) { $psArgs += '--no-modify-path' }
if ($Offline) { $psArgs += @('--offline', $Offline) }
if ($DistBase) { $psArgs += @('--dist-base', $DistBase) }

Write-Info "POORIA installer $InstallerVersion — windows-x64 → $PoriaHome"
$psExe = if (Test-HasCmd pwsh.exe) { 'pwsh.exe' } else { 'powershell.exe' }
& $psExe @psArgs
$rc = $LASTEXITCODE
if ($rc -ne 0) {
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
    exit $rc
}

# persist the manager itself inside POORIA_HOME\bin
$binDir = Join-Path $PoriaHome 'bin'
New-Item -ItemType Directory -Path $binDir -Force | Out-Null
Copy-Item $mgr (Join-Path $binDir 'pooriaup.ps1') -Force
if (Test-Path $mgrSum) { Copy-Item $mgrSum (Join-Path $binDir 'pooriaup.ps1.sha256') -Force }
$launcher = @(
    '@echo off',
    'setlocal',
    'set "SCRIPT=%~dp0pooriaup.ps1"',
    'where pwsh >nul 2>nul && (pwsh -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %* & exit /b %ERRORLEVEL%)',
    'powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*'
) -join "`r`n"
Set-Content -Path (Join-Path $binDir 'pooriaup.cmd') -Value $launcher -Encoding Ascii
Write-Ok "pooriaup installed → $binDir\pooriaup.cmd"
Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue

# ----------------------------------------------------------------- summary
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not $userPath -or ($userPath -split ';') -notcontains $binDir) {
    Write-WarnM "$binDir is not in the USER PATH yet — open a new terminal for it to take effect."
}
Write-Ok 'POORIA is ready. Try:  por version  ·  pooriaup list  ·  pooriaup doctor'
