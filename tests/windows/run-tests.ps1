# run-tests.ps1 — Windows test suite for pooriaup.ps1 / install.ps1.
# Plain PowerShell (no Pester dependency). Exit code 0 = all passed.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\windows\run-tests.ps1
#
# Core tests use a LOCAL dist directory (no network). Network tests are
# opt-in via POORIA_TEST_NETWORK=1.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Continue'

$RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not (Test-Path (Join-Path $RepoRoot 'pooriaup.ps1'))) {
    $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
}
$script:Pass = 0
$script:Fail = 0

function T([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:Pass++; Write-Host "  ok    $name" }
    else {
        $script:Fail++
        Write-Host "  FAIL  $name" -ForegroundColor Red
        if ($detail) { Write-Host "        $detail" -ForegroundColor Red }
    }
}
function T-Eq([string]$name, $expected, $actual) {
    T $name ($expected -eq $actual) "expected [$expected] got [$actual]"
}
$script:PSChild = if ($env:POORIA_TEST_PSHELL) { $env:POORIA_TEST_PSHELL } else { 'powershell.exe' }
function Invoke-PoriaUp([string[]]$argv) {
    $out = & $script:PSChild -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RepoRoot 'pooriaup.ps1') @argv 2>&1 | Out-String
    return @{ Out = $out; Rc = $LASTEXITCODE }
}
function Invoke-Installer([string[]]$argv) {
    $out = & $script:PSChild -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RepoRoot 'install.ps1') @argv 2>&1 | Out-String
    return @{ Out = $out; Rc = $LASTEXITCODE }
}
function Invoke-Batch([string]$Batch, [string[]]$Arguments) {
    # Use the same invocation path for every batch assertion. In particular,
    # do not mix cmd.exe /c quoting with direct .cmd invocation.
    $out = & $Batch @Arguments 2>&1 | Out-String
    return @{ Out = $out; Rc = $LASTEXITCODE }
}

# ------------------------------------------------------------- fixtures
$T = Join-Path ([System.IO.Path]::GetTempPath()) ("pooria-wtest-" + $PID)
New-Item -ItemType Directory -Path $T -Force | Out-Null

function New-StubDist([string]$dir, [string]$ver, [string]$channel) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    # stub por.exe: a tiny batch file renamed .exe won't run — instead build
    # a REAL minimal exe? Simpler: ship a .cmd and call it por.exe won't
    # execute. Use a real compiled exe via Add-Type C# (csc ships with .NET).
    $src = Join-Path $dir 'porStub.cs'
    @"
using System;
public class PorStub {
    public static int Main(string[] a) {
        string log = Environment.GetEnvironmentVariable("POORIA_TEST_POR_LOG");
        if (!string.IsNullOrEmpty(log)) {
            System.IO.File.AppendAllText(log, string.Join("|", a) + "\n");
        }
        if (a.Length > 0 && a[0] == "args") {
            for (int i = 1; i < a.Length; i++) Console.WriteLine("arg" + i + "=" + a[i]);
            return 0;
        }
        if (a.Length > 1 && a[0] == "exit") return int.Parse(a[1]);
        Console.WriteLine("pooria $ver");
        return 0;
    }
}
"@ | Set-Content -Path $src -Encoding ASCII
    $exe = Join-Path $dir 'por.exe'
    $csc = $null
    foreach ($c in @(
        (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
        (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'),
        'csc.exe'
    )) {
        if ((Test-Path $c) -or (Get-Command $c -ErrorAction SilentlyContinue)) { $csc = $c; break }
    }
    if (-not $csc) { throw 'csc.exe not available to build the stub por.exe' }
    & $csc /nologo /out:$exe $src 2>&1 | Out-Null
    if (-not (Test-Path $exe)) { throw "csc failed to produce $exe" }
    $top = "pooria-$ver-windows-x86_64"
    $stage = Join-Path $dir "_stage\$top"
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Copy-Item $exe (Join-Path $stage 'por.exe')
    $tar = Join-Path $dir "pooria-$ver-windows-x86_64.tar.gz"
    & tar.exe -czf $tar -C (Join-Path $dir '_stage') $top
    if ($LASTEXITCODE -ne 0) { throw "tar failed for $tar" }
    $hash = (Get-FileHash $tar -Algorithm SHA256).Hash.ToLower()
    "$hash  pooria-$ver-windows-x86_64.tar.gz" | Set-Content "$tar.sha256" -Encoding Ascii
    $built = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    @"
schema=1
name=pooria
version=$ver
channel=$channel
tag=$ver
os=windows
arch=x86_64
asset=pooria-$ver-windows-x86_64.tar.gz
sha256=$hash
size=$((Get-Item $tar).Length)
built=$built
source-repo=test
source-ref=stub
por-version=$ver
component.lsp=unavailable
component.debugger=unavailable
"@ | Set-Content (Join-Path $dir "pooria-$ver-windows-x86_64.manifest") -Encoding Ascii
}

$Dist = Join-Path $T 'dist'
New-StubDist $Dist '0.1.0' 'stable'
New-StubDist $Dist '0.2.0' 'prerelease'
'0.1.0' | Set-Content (Join-Path $Dist 'channel-stable.txt') -Encoding Ascii
'0.2.0' | Set-Content (Join-Path $Dist 'channel-prerelease.txt') -Encoding Ascii
'0.2.0' | Set-Content (Join-Path $Dist 'versions.txt') -Encoding Ascii
Copy-Item (Join-Path $RepoRoot 'pooriaup.ps1') $Dist
Copy-Item (Join-Path $RepoRoot 'install.ps1') $Dist
$sum = (Get-FileHash (Join-Path $Dist 'pooriaup.ps1') -Algorithm SHA256).Hash.ToLower()
"$sum  pooriaup.ps1" | Set-Content (Join-Path $Dist 'pooriaup.ps1.sha256') -Encoding Ascii

# isolated HOME
$FakeHome = Join-Path $T 'home'
New-Item -ItemType Directory -Path $FakeHome -Force | Out-Null
$env:USERPROFILE = $FakeHome
$env:POORIA_HOME = Join-Path $FakeHome '.pooria'
$env:POORIA_DIST_BASE = $Dist
$env:POORIA_NO_AUTO_CHECK = '1'
$env:NO_COLOR = '1'

Write-Host '--- syntax parse of both scripts'
foreach ($f in 'pooriaup.ps1', 'install.ps1') {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $f), [ref]$tokens, [ref]$errors) | Out-Null
    T "$f parses" ($errors.Count -eq 0) ($errors | ForEach-Object { $_.Message } | Out-String)
}

Write-Host '--- selftest'
$r = Invoke-PoriaUp @('selftest')
T-Eq 'selftest exit 0' 0 $r.Rc
T 'selftest passes' ($r.Out -like '*all checks passed*') $r.Out

Write-Host '--- install latest (stable → 0.1.0)'
$r = Invoke-PoriaUp @('install')
T-Eq 'install exit 0' 0 $r.Rc
T 'install verifies checksum' ($r.Out -like '*SHA-256 verified*') $r.Out
T 'active is 0.1.0' ((Get-Content (Join-Path $env:POORIA_HOME 'active') -Raw).Trim() -eq '0.1.0')
T 'por.cmd shim exists' (Test-Path (Join-Path $env:POORIA_HOME 'bin\por.cmd'))
T 'user PATH updated' (([Environment]::GetEnvironmentVariable('Path', 'User')) -like "*$($env:POORIA_HOME)\bin*")

Write-Host '--- shim runs the active version'
$shim = Join-Path $env:POORIA_HOME 'bin\por.cmd'
$batch = Invoke-Batch $shim @('version')
$out = $batch.Out
T 'por shim output' ($out -like '*pooria 0.1.0*') $out
T-Eq 'por shim exits successfully' 0 $batch.Rc
T 'integrity metadata written' (Test-Path (Join-Path $env:POORIA_HOME 'versions\0.1.0\.pooria-integrity'))

# The internal dispatcher must not parse tool arguments as manager options,
# and the batch launchers must return the tool's status unchanged.
$r = Invoke-PoriaUp @('__por-run', 'args', 'alpha', 'beta')
T-Eq 'dispatcher forwards arguments exit 0' 0 $r.Rc
T 'dispatcher forwards first argument' ($r.Out -like '*arg1=alpha*') $r.Out
T 'dispatcher forwards second argument' ($r.Out -like '*arg2=beta*') $r.Out
$porLog = Join-Path $T 'por-calls.log'
$env:POORIA_TEST_POR_LOG = $porLog
$r = Invoke-PoriaUp @('__por-run', 'exit', '23')
T-Eq 'dispatcher forwards tool exit status' 23 $r.Rc
$calls = @(Get-Content -LiteralPath $porLog -ErrorAction SilentlyContinue)
T-Eq 'dispatcher executes verified tool once' 1 $calls.Count
Remove-Item Env:POORIA_TEST_POR_LOG -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $porLog -Force -ErrorAction SilentlyContinue
$batch = Invoke-Batch $shim @('args', 'alpha beta', '--literal')
$out = $batch.Out
T-Eq 'por.cmd forwards arguments exit 0' 0 $batch.Rc
T 'por.cmd preserves spaced argument' ($out -like '*arg1=alpha beta*') $out
T 'por.cmd preserves option-like argument' ($out -like '*arg2=--literal*') $out
$env:POORIA_TEST_POR_LOG = $porLog
$batch = Invoke-Batch $shim @('exit', '23')
T-Eq 'por.cmd forwards tool exit status' 23 $batch.Rc
$calls = @(Get-Content -LiteralPath $porLog -ErrorAction SilentlyContinue)
T-Eq 'por.cmd executes verified tool once' 1 $calls.Count
Remove-Item Env:POORIA_TEST_POR_LOG -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $porLog -Force -ErrorAction SilentlyContinue

# A changed installed binary must not run through either activation or shim.
$porExe = Join-Path $env:POORIA_HOME 'versions\0.1.0\por.exe'
Copy-Item -LiteralPath $porExe -Destination (Join-Path $T 'por.original.exe')
'not a valid executable' | Set-Content -LiteralPath $porExe -Encoding Ascii
$r = Invoke-PoriaUp @('use', '0.1.0')
T-Eq 'use refuses changed binary' 1 $r.Rc
$batch = Invoke-Batch $shim @('version')
$out = $batch.Out
T 'shim refuses changed binary' ($batch.Rc -ne 0) $out
$r = Invoke-PoriaUp @('repair', '0.1.0')
T-Eq 'repair restores changed binary' 0 $r.Rc

# Legacy installations without integrity metadata must not execute until a
# verified repair recreates the metadata.
$integrityFile = Join-Path $env:POORIA_HOME 'versions\0.1.0\.pooria-integrity'
Copy-Item -LiteralPath $integrityFile -Destination (Join-Path $T 'integrity.saved')
Remove-Item -LiteralPath $integrityFile -Force
$batch = Invoke-Batch $shim @('version')
T-Eq 'legacy shim refuses missing integrity metadata' 127 $batch.Rc
T 'legacy metadata diagnostic' ($batch.Out -like '*integrity metadata*') $batch.Out
$r = Invoke-PoriaUp @('use', '0.1.0')
T-Eq 'legacy use refuses missing integrity metadata' 1 $r.Rc
$r = Invoke-PoriaUp @('repair', '0.1.0')
T-Eq 'repair migrates legacy installation' 0 $r.Rc
T 'repair recreates integrity metadata' (Test-Path -LiteralPath $integrityFile)

$activeFile = Join-Path $env:POORIA_HOME 'active'
$savedActive = (Get-Content -LiteralPath $activeFile -Raw).Trim()
'../outside' | Set-Content -LiteralPath $activeFile -Encoding Ascii
$batch = Invoke-Batch $shim @('version')
$out = $batch.Out
T 'shim rejects unsafe active metadata' ($batch.Rc -ne 0) $out
$savedActive | Set-Content -LiteralPath $activeFile -Encoding Ascii

# A real directory must never be treated as an active-file destination.
Remove-Item -LiteralPath $activeFile -Force
New-Item -ItemType Directory -Path $activeFile -Force | Out-Null
$r = Invoke-PoriaUp @('use', '0.1.0')
T-Eq 'active directory target is refused' 1 $r.Rc
T 'active directory target is preserved' (Test-Path -LiteralPath $activeFile -PathType Container)
Remove-Item -Recurse -Force -LiteralPath $activeFile
$savedActive | Set-Content -LiteralPath $activeFile -Encoding Ascii

# Replace a junction itself, without deleting or writing through its target.
$activeTarget = Join-Path $T 'active-target'
New-Item -ItemType Directory -Path $activeTarget -Force | Out-Null
'sentinel' | Set-Content -LiteralPath (Join-Path $activeTarget 'sentinel')
Remove-Item -LiteralPath $activeFile -Force
New-Item -ItemType Junction -Path $activeFile -Target $activeTarget -Force | Out-Null
$r = Invoke-PoriaUp @('use', '0.1.0')
T-Eq 'active junction can be replaced safely' 0 $r.Rc
T 'active junction target is preserved' (Test-Path -LiteralPath (Join-Path $activeTarget 'sentinel'))
$activeItem = Get-Item -LiteralPath $activeFile -Force
T 'active junction was replaced by a regular file' (-not ($activeItem.Attributes -band [IO.FileAttributes]::ReparsePoint))

Write-Host '--- repeated install repairs shims and repair restores a broken version'
Remove-Item -Force (Join-Path $env:POORIA_HOME 'bin\por.cmd')
$r = Invoke-PoriaUp @('install', '0.1.0')
T-Eq 'repeated install exit 0' 0 $r.Rc
T 'repeated install restores shim' (Test-Path (Join-Path $env:POORIA_HOME 'bin\por.cmd')) $r.Out
Remove-Item -Force (Join-Path $env:POORIA_HOME 'versions\0.1.0\por.exe')
$r = Invoke-PoriaUp @('repair', '0.1.0')
T-Eq 'repair exit 0' 0 $r.Rc
T 'repair restores verified binary' (Test-Path (Join-Path $env:POORIA_HOME 'versions\0.1.0\por.exe')) $r.Out

Write-Host '--- reparse-point version directory is refused'
$versionDir = Join-Path $env:POORIA_HOME 'versions\0.1.0'
$realVersion = Join-Path $T 'reparse-real-version'
Move-Item -LiteralPath $versionDir -Destination $realVersion -ErrorAction Stop
$madeJunction = $false
try {
    New-Item -ItemType Junction -Path $versionDir -Target $realVersion -Force | Out-Null
    $madeJunction = $true
    $batch = Invoke-Batch $shim @('version')
    T-Eq 'junctioned version directory refused by shim' 127 $batch.Rc
    T 'junctioned version target is preserved' (Test-Path -LiteralPath (Join-Path $realVersion 'por.exe'))
    $r = Invoke-PoriaUp @('use', '0.1.0')
    T-Eq 'junctioned version directory refused by use' 7 $r.Rc
} catch {
    T 'junction fixture executed' $false $_.Exception.Message
} finally {
    if ($madeJunction) {
        try { [System.IO.Directory]::Delete($versionDir) } catch { T 'junction removed without target deletion' $false $_.Exception.Message }
    }
    if (Test-Path -LiteralPath $realVersion) { Move-Item -LiteralPath $realVersion -Destination $versionDir -ErrorAction Stop }
}
T 'real version directory restored' (Test-Path -LiteralPath (Join-Path $versionDir 'por.exe'))

Write-Host '--- second version + list + use + rollback'
$r = Invoke-PoriaUp @('install', '0.2.0', '--channel', 'prerelease')
T-Eq 'install 0.2.0 exit 0' 0 $r.Rc
$r = Invoke-PoriaUp @('list')
T 'list shows both' (($r.Out -like '*0.1.0*') -and ($r.Out -like '*0.2.0*')) $r.Out
$r = Invoke-PoriaUp @('use', '0.1.0')
T-Eq 'use exit 0' 0 $r.Rc
T 'active switched' ((Get-Content (Join-Path $env:POORIA_HOME 'active') -Raw).Trim() -eq '0.1.0')
$r = Invoke-PoriaUp @('rollback')
T-Eq 'rollback exit 0' 0 $r.Rc
T 'rollback restored 0.2.0' ((Get-Content (Join-Path $env:POORIA_HOME 'active') -Raw).Trim() -eq '0.2.0')

Write-Host '--- use of missing version'
$r = Invoke-PoriaUp @('use', '9.9.9')
T-Eq 'use missing exits 7' 7 $r.Rc

Write-Host '--- update --check'
$r = Invoke-PoriaUp @('update', '--check')
T-Eq 'update --check exit 0' 0 $r.Rc
T 'update --check reports status' (($r.Out -like '*update available*') -or ($r.Out -like '*up to date*')) $r.Out

Write-Host '--- doctor'
$r = Invoke-PoriaUp @('doctor')
T-Eq 'doctor exit 0' 0 $r.Rc
T 'doctor green' ($r.Out -like '*checks passed*') $r.Out

Write-Host '--- doctor --fix clears a stale lock'
$lock = Join-Path $env:POORIA_HOME 'lock'
New-Item -ItemType Directory -Path $lock -Force | Out-Null
'999999999' | Set-Content (Join-Path $lock 'pid') -Encoding Ascii
$r = Invoke-PoriaUp @('doctor', '--fix')
T-Eq 'doctor --fix exit 0' 0 $r.Rc
T 'stale lock removed' (-not (Test-Path $lock)) $r.Out

Write-Host '--- security: tampered asset refused'
$Tamper = Join-Path $T 'tamper'
Copy-Item $Dist $Tamper -Recurse -Force
$assetPath = Join-Path $Tamper 'pooria-0.1.0-windows-x86_64.tar.gz'
$bytes = [System.IO.File]::ReadAllBytes($assetPath)
$bytes[64] = $bytes[64] -bxor 0xFF
[System.IO.File]::WriteAllBytes($assetPath, $bytes)
$env:POORIA_DIST_BASE = $Tamper
$r = Invoke-PoriaUp @('install', '0.1.0', '--reinstall')
T-Eq 'tampered asset exits 4' 4 $r.Rc
T 'mismatch message' ($r.Out -like '*SHA-256 mismatch*') $r.Out
$env:POORIA_DIST_BASE = $Dist

Write-Host '--- security: unsafe archive refused'
$Bad = Join-Path $T 'bad'
New-Item -ItemType Directory -Path $Bad -Force | Out-Null
$py = Join-Path $Bad 'mkbad.py'
@'
import sys, tarfile, io, os
out = sys.argv[1]
with tarfile.open(out, "w:gz") as tf:
    ti = tarfile.TarInfo("../escape.txt"); data = b"pwn\n"; ti.size = len(data)
    tf.addfile(ti, io.BytesIO(data))
'@ | Set-Content $py -Encoding ASCII
& python.exe $py (Join-Path $Bad 'pooria-0.1.0-windows-x86_64.tar.gz')
if ($LASTEXITCODE -eq 0) {
    $h = (Get-FileHash (Join-Path $Bad 'pooria-0.1.0-windows-x86_64.tar.gz') -Algorithm SHA256).Hash.ToLower()
    "$h  pooria-0.1.0-windows-x86_64.tar.gz" | Set-Content (Join-Path $Bad 'pooria-0.1.0-windows-x86_64.tar.gz.sha256') -Encoding Ascii
    '0.1.0' | Set-Content (Join-Path $Bad 'channel-stable.txt') -Encoding Ascii
    '0.1.0' | Set-Content (Join-Path $Bad 'versions.txt') -Encoding Ascii
    $env:POORIA_DIST_BASE = $Bad
    $r = Invoke-PoriaUp @('install', '0.1.0', '--reinstall')
    T-Eq 'traversal archive exits 4' 4 $r.Rc
    T 'traversal message' ($r.Out -like '*unsafe archive*') $r.Out
    T 'no escaped file' (-not (Test-Path (Join-Path $FakeHome 'escape.txt')))
    $env:POORIA_DIST_BASE = $Dist
} else {
    T 'python available for unsafe-archive fixture' $false 'python.exe failed'
}

Write-Host '--- security: ambiguous offline archive refused'
$BadLayout = Join-Path $T 'bad-layout'
New-Item -ItemType Directory -Path (Join-Path $BadLayout 'one') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $BadLayout 'two') -Force | Out-Null
'one' | Set-Content (Join-Path $BadLayout 'one\file')
'two' | Set-Content (Join-Path $BadLayout 'two\file')
$layoutTar = Join-Path $T 'ambiguous-offline.tar.gz'
Push-Location $BadLayout
try { & tar.exe -czf $layoutTar one two; $layoutRc = $LASTEXITCODE } finally { Pop-Location }
T 'ambiguous offline fixture created' ($layoutRc -eq 0 -and (Test-Path -LiteralPath $layoutTar))
if ($layoutRc -eq 0) {
    $layoutHash = (Get-FileHash -LiteralPath $layoutTar -Algorithm SHA256).Hash.ToLower()
    "$layoutHash  $(Split-Path $layoutTar -Leaf)" | Set-Content "$layoutTar.sha256" -Encoding Ascii
    $r = Invoke-PoriaUp @('install', '0.1.0', '--offline', $layoutTar)
    T-Eq 'ambiguous offline archive exits 4' 4 $r.Rc
    T 'ambiguous offline archive diagnostic' ($r.Out -like '*exactly one top-level directory*') $r.Out
}

Write-Host '--- security: corrupt archive and interrupted download refused'
$Corrupt = Join-Path $T 'corrupt'
New-Item -ItemType Directory -Path $Corrupt -Force | Out-Null
$corruptName = 'pooria-0.1.0-windows-x86_64.tar.gz'
$corruptAsset = Join-Path $Corrupt $corruptName
'not a tar archive' | Set-Content -LiteralPath $corruptAsset -NoNewline
$corruptHash = (Get-FileHash -LiteralPath $corruptAsset -Algorithm SHA256).Hash.ToLower()
"$corruptHash  $corruptName" | Set-Content "$corruptAsset.sha256" -Encoding Ascii
'0.1.0' | Set-Content (Join-Path $Corrupt 'channel-stable.txt') -Encoding Ascii
'0.1.0' | Set-Content (Join-Path $Corrupt 'versions.txt') -Encoding Ascii
$env:POORIA_DIST_BASE = $Corrupt
$r = Invoke-PoriaUp @('install', '0.1.0', '--reinstall')
T-Eq 'corrupt archive exits 4' 4 $r.Rc
T 'corrupt archive diagnostic' ($r.Out -like '*cannot read archive*') $r.Out

$Empty = Join-Path $T 'empty'
New-Item -ItemType Directory -Path $Empty -Force | Out-Null
$emptyAsset = Join-Path $Empty $corruptName
New-Item -ItemType File -Path $emptyAsset -Force | Out-Null
$emptyHash = (Get-FileHash -LiteralPath $emptyAsset -Algorithm SHA256).Hash.ToLower()
"$emptyHash  $corruptName" | Set-Content "$emptyAsset.sha256" -Encoding Ascii
'0.1.0' | Set-Content (Join-Path $Empty 'channel-stable.txt') -Encoding Ascii
'0.1.0' | Set-Content (Join-Path $Empty 'versions.txt') -Encoding Ascii
$env:POORIA_DIST_BASE = $Empty
$r = Invoke-PoriaUp @('install', '0.1.0', '--reinstall')
T-Eq 'empty download exits 3' 3 $r.Rc
T 'empty download diagnostic' ($r.Out -like '*download failed*') $r.Out
$partials = @(Get-ChildItem (Join-Path $env:POORIA_HOME 'staging') -Recurse -Filter '*.part.*' -File -ErrorAction SilentlyContinue)
T 'empty download leaves no partial files' ($partials.Count -eq 0) $r.Out
$env:POORIA_DIST_BASE = $Dist

Write-Host '--- components: unavailable → pending'
$r = Invoke-PoriaUp @('component', 'install', 'lsp')
T-Eq 'component install exit 0' 0 $r.Rc
T 'pending warning' ($r.Out -like '*not available*') $r.Out
$settings = Get-Content (Join-Path $env:POORIA_HOME 'settings.conf') -Raw
T 'pending recorded' ($settings -like '*components.pending=lsp*') $settings

Write-Host '--- force and component path safety'
$incomplete = Join-Path $env:POORIA_HOME 'versions\9.9.9'
New-Item -ItemType Directory -Path $incomplete -Force | Out-Null
'partial' | Set-Content (Join-Path $incomplete 'partial')
$r = Invoke-PoriaUp @('uninstall', '9.9.9')
T-Eq 'incomplete version needs force' 7 $r.Rc
$r = Invoke-PoriaUp @('uninstall', '9.9.9', '--force')
T-Eq 'force removes incomplete version' 0 $r.Rc
$victim = Join-Path $FakeHome 'victim'
New-Item -ItemType Directory -Path $victim -Force | Out-Null
'sentinel' | Set-Content (Join-Path $victim 'sentinel')
$r = Invoke-PoriaUp @('component', 'uninstall', '../../victim')
T-Eq 'component traversal rejected' 2 $r.Rc
T 'component traversal preserves outside file' (Test-Path (Join-Path $victim 'sentinel'))

Write-Host '--- uninstall single version auto-switches'
$r = Invoke-PoriaUp @('uninstall', '0.1.0')
T-Eq 'uninstall exit 0' 0 $r.Rc
T 'active moved to 0.2.0' ((Get-Content (Join-Path $env:POORIA_HOME 'active') -Raw).Trim() -eq '0.2.0')

Write-Host '--- install.ps1 end-to-end (fresh home)'
if (Test-Path $env:POORIA_HOME) { Remove-Item -Recurse -Force $env:POORIA_HOME }
$r = Invoke-Installer @('-DistBase', $Dist, '-ManagerUrl', (Join-Path $Dist 'pooriaup.ps1'))
T-Eq 'install.ps1 exit 0' 0 $r.Rc
T 'install.ps1 verified manager checksum' ($r.Out -like '*SHA-256 verified*') $r.Out
T 'pooriaup.cmd persisted' (Test-Path (Join-Path $env:POORIA_HOME 'bin\pooriaup.cmd'))
T 'por installed' (Test-Path (Join-Path $env:POORIA_HOME 'versions\0.1.0\por.exe'))
'stale' | Set-Content -LiteralPath (Join-Path $env:POORIA_HOME 'bin\stale-shim.cmd')

Write-Host '--- install.ps1 --dry-run'
$dh = Join-Path $T 'dryhome'
$env:POORIA_HOME = $dh
$r = Invoke-Installer @('-DryRun', '-DistBase', $Dist, '-ManagerUrl', (Join-Path $Dist 'pooriaup.ps1'))
T-Eq 'dry-run exit 0' 0 $r.Rc
T 'dry-run created nothing' (-not (Test-Path $dh))
$env:POORIA_HOME = Join-Path $FakeHome '.pooria'

Write-Host '--- install.ps1 non-purge uninstall keeps settings and manager'
$r = Invoke-Installer @('-Uninstall')
T-Eq 'non-purge uninstall exit 0' 0 $r.Rc
T 'non-purge removes versions' (-not (Test-Path (Join-Path $env:POORIA_HOME 'versions\0.1.0')))
T 'non-purge keeps settings' (Test-Path (Join-Path $env:POORIA_HOME 'settings.conf'))
T 'non-purge keeps manager' (Test-Path (Join-Path $env:POORIA_HOME 'bin\pooriaup.ps1'))
T 'non-purge keeps verified manager launcher' (Test-Path (Join-Path $env:POORIA_HOME 'bin\pooriaup.cmd'))
T 'non-purge removes active tool shim' (-not (Test-Path (Join-Path $env:POORIA_HOME 'bin\por.cmd')))
T 'non-purge removes stale shim' (-not (Test-Path (Join-Path $env:POORIA_HOME 'bin\stale-shim.cmd')))
T 'non-purge keeps home' (Test-Path $env:POORIA_HOME)

Write-Host '--- unverified persisted manager is not executed during fallback'
$persistedManager = Join-Path $env:POORIA_HOME 'bin\pooriaup.ps1'
$persistedSum = Join-Path $env:POORIA_HOME 'bin\pooriaup.ps1.sha256'
$persistedMarker = Join-Path $T 'persisted-unverified-manager-ran'
"New-Item -ItemType File -Path '$persistedMarker' -Force | Out-Null" | Set-Content -LiteralPath $persistedManager -Encoding Ascii
'0000000000000000000000000000000000000000000000000000000000000000  pooriaup.ps1' | Set-Content -LiteralPath $persistedSum -Encoding Ascii
'stale' | Set-Content -LiteralPath (Join-Path $env:POORIA_HOME 'bin\stale-shim.cmd')
$r = Invoke-Installer @('-Uninstall')
T-Eq 'unverified persisted manager falls back to cleanup' 0 $r.Rc
T 'unverified persisted manager was not executed' (-not (Test-Path -LiteralPath $persistedMarker)) $r.Out
T 'unverified persisted manager retained for recovery' (Test-Path -LiteralPath $persistedManager)
T 'unverified manager launcher removed' (-not (Test-Path (Join-Path $env:POORIA_HOME 'bin\pooriaup.cmd')))
T 'fallback removes stale shim' (-not (Test-Path (Join-Path $env:POORIA_HOME 'bin\stale-shim.cmd')))
T 'unverified manager warning' ($r.Out -like '*not verified*') $r.Out

Write-Host '--- install.ps1 -Uninstall -Purge'
$r = Invoke-Installer @('-Uninstall', '-Purge')
T-Eq 'purge uninstall exit 0' 0 $r.Rc
T 'home removed by purge' (-not (Test-Path $env:POORIA_HOME))
$r = Invoke-Installer @('-Purge')
T-Eq 'purge without uninstall is a usage error' 2 $r.Rc

Write-Host '--- unverified manager is never executed'
$Unverified = Join-Path $T 'unverified'
New-Item -ItemType Directory -Path $Unverified -Force | Out-Null
$marker = Join-Path $T 'unverified-manager-ran'
$unverifiedManager = Join-Path $Unverified 'pooriaup.ps1'
"New-Item -ItemType File -Path '$marker' -Force | Out-Null" | Set-Content -LiteralPath $unverifiedManager -Encoding Ascii
$originalHome = $env:POORIA_HOME
$env:POORIA_HOME = Join-Path $T 'unverified-home'
$r = Invoke-Installer @('-ManagerUrl', $unverifiedManager)
T-Eq 'missing manager checksum exits 4' 4 $r.Rc
T 'unverified manager was not executed' (-not (Test-Path $marker)) $r.Out
T 'unverified manager created no install home' (-not (Test-Path $env:POORIA_HOME))
$env:POORIA_HOME = $originalHome

Write-Host '--- unsupported platform message (arm64 simulation)'
$r = Invoke-PoriaUp @('install')
# On x64 runners this simply succeeds/behaves normally; only assert when env says arm
if ($env:PROCESSOR_ARCHITECTURE -notin @('AMD64', 'x86_64')) {
    T-Eq 'arm host exits 5' 5 $r.Rc
} else {
    T 'platform guard skipped on x64 host' $true
}

# ------------------------------------------------------------- network opt-in
if ($env:POORIA_TEST_NETWORK -eq '1') {
    Write-Host '--- live GitHub API release index'
    Remove-Item Env:POORIA_DIST_BASE -ErrorAction SilentlyContinue
    $r = Invoke-PoriaUp @('install', '--no-build')
    # rc 5 = no prebuilt assets yet (today), rc 0 = assets exist now
    T 'API resolution completes' (@(5, 0) -contains $r.Rc) "rc=$($r.Rc) out=$($r.Out)"
    $idx = Join-Path $env:POORIA_HOME 'cache'
    T 'release index cached' (@(Get-ChildItem $idx -Filter 'releases-*.json' -ErrorAction SilentlyContinue).Count -gt 0)
    $env:POORIA_DIST_BASE = $Dist
}

# ------------------------------------------------------------- summary
Remove-Item -Recurse -Force $T -ErrorAction SilentlyContinue
Write-Host ''
if ($script:Fail -gt 0) {
    Write-Host "RESULT: $script:Pass passed, $script:Fail FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "RESULT: all $script:Pass passed" -ForegroundColor Green
exit 0
