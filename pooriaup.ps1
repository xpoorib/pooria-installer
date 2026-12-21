# pooriaup.ps1 — official POORIA toolchain installer and version manager
# for Windows. Twin of the POSIX `pooriaup` script: identical commands,
# flags, on-disk layout, settings and manifest format, so a POORIA_HOME
# can be inspected from either implementation.
#
# Requires: Windows PowerShell 5.1+ (or PowerShell 7+), tar.exe
# (in-box since Windows 10 1803) and either curl.exe (also in-box since
# 1803) or Invoke-WebRequest. No administrator rights are required.
#
# Exit codes mirror the POSIX implementation:
#   0 ok · 1 generic · 2 usage · 3 network · 4 verification ·
#   5 unsupported platform · 6 lock busy · 7 not installed · 8 build failure
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File pooriaup.ps1 install
#   powershell -ExecutionPolicy Bypass -File pooriaup.ps1 use 0.1.0
#   pooriaup install            (after install.sh/install.ps1 put the
#                                pooriaup.cmd launcher on PATH)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PooriaUpVersion = '0.1.0'
$SupportedPlatforms = @('windows-x86_64')

# ----------------------------------------------------------------- config
$PoriaHome = if ($env:POORIA_HOME) { $env:POORIA_HOME } else { Join-Path $env:USERPROFILE '.pooria' }
$SourceRepo = if ($env:POORIA_SOURCE_REPO) { $env:POORIA_SOURCE_REPO } else { 'xpoorib/pooria-language' }
$MirrorRepo = if ($env:POORIA_MIRROR_REPO) { $env:POORIA_MIRROR_REPO } else { 'xpoorib/pooria-installer' }
$GitHubApi = if ($env:POORIA_GITHUB_API) { $env:POORIA_GITHUB_API } else { 'https://api.github.com' }
$GitHub = if ($env:POORIA_GITHUB) { $env:POORIA_GITHUB } else { 'https://github.com' }
$CodeLoad = if ($env:POORIA_Codeload) { $env:POORIA_Codeload } else { 'https://codeload.github.com' }
$DistBase = $env:POORIA_DIST_BASE
$Offline = $env:POORIA_OFFLINE
$ManifestPin = $env:POORIA_MANIFEST_SHA256
$NoAutoCheck = [bool]$env:POORIA_NO_AUTO_CHECK
$FromSourceEnv = [bool]$env:POORIA_FROM_SOURCE
$NoBuildEnv = [bool]$env:POORIA_NO_BUILD
$IndexTtlSeconds = 300
$CheckIntervalSeconds = 86400

$script:Locked = $false
$script:StepN = 0
$script:StepTotal = 0
$script:Quiet = $false
$script:VerboseOn = $false

# --------------------------------------------------------------- messaging
function Write-Info([string]$m) { if (-not $script:Quiet) { Write-Host "==> $m" -ForegroundColor Cyan } }
function Write-Ok([string]$m)   { if (-not $script:Quiet) { Write-Host " ok $m" -ForegroundColor Green } }
function Write-Step([string]$m) { if (-not $script:Quiet) { $script:StepN++; Write-Host "==> [$($script:StepN)/$($script:StepTotal)] $m" -ForegroundColor Cyan } }
function Write-WarnM([string]$m){ Write-Warning "pooriaup: $m" }
function Write-ErrM([string]$m) { [Console]::Error.WriteLine("error: pooriaup: $m") }
function Exit-With([int]$code, [string]$m) { Write-ErrM $m; exit $code }
function Begin-Steps([int]$n) { $script:StepTotal = $n; $script:StepN = 0 }
function Test-HasCmd([string]$name) { return [bool](Get-Command $name -ErrorAction SilentlyContinue) }

# ---------------------------------------------------------------- platform
function Get-HostArch {
    $a = $env:PROCESSOR_ARCHITECTURE
    if (-not $a) { return 'unknown' }
    if (-not $a -and $env:PROCESSOR_ARCHITEW6432) { $a = $env:PROCESSOR_ARCHITEW6432 }
    switch -Regex ($a) {
        '^(AMD64|x86_64)$' { return 'x86_64' }
        '^(ARM64|aarch64)$' { return 'aarch64' }
        default { return 'unknown' }
    }
}
function Get-HostOs { return 'windows' }

function Assert-SupportedPlatform {
    if ($env:OS -ne 'Windows_NT') {
        Exit-With 5 'pooriaup.ps1 runs on Windows only. On Linux/macOS use the pooriaup shell script.'
    }
    $arch = Get-HostArch
    if ($arch -ne 'x86_64') {
        Exit-With 5 "no POORIA build for windows-$arch yet. Supported platforms: $($SupportedPlatforms -join ', ') (prebuilt) — or install a build toolchain and use --from-source."
    }
}

# ------------------------------------------------------------- home layout
function Initialize-Home {
    foreach ($d in 'bin', 'versions', 'cache', 'staging', 'log', 'components', 'history') {
        $p = Join-Path $PoriaHome $d
        if (-not (Test-Path $p)) {
            try { New-Item -ItemType Directory -Path $p -Force | Out-Null }
            catch { Exit-With 1 "cannot create $PoriaHome ($($_.Exception.Message))" }
        }
    }
}
function Get-SettingsPath { Join-Path $PoriaHome 'settings.conf' }
function Get-Setting([string]$key, [string]$default) {
    $f = Get-SettingsPath
    if (Test-Path $f) {
        $line = Get-Content $f | Where-Object { $_ -like "$key=*" } | Select-Object -Last 1
        if ($line) { return $line.Substring($key.Length + 1) }
    }
    return $default
}
function Set-Setting([string]$key, [string]$value) {
    $f = Get-SettingsPath
    $out = @()
    if (Test-Path $f) { $out = @(Get-Content $f | Where-Object { $_ -notlike "$key=*" }) }
    $out += "$key=$value"
    Set-Content -Path $f -Value $out -Encoding Ascii
}
function Get-Active {
    $f = Join-Path $PoriaHome 'active'
    if (Test-Path $f) { return (Get-Content $f -Raw).Trim() }
    return ''
}
function Set-Active([string]$ver) {
    $tmp = Join-Path $PoriaHome "active.tmp.$PID"
    Set-Content -Path $tmp -Value $ver -Encoding Ascii -NoNewline
    Move-Item -Force -Path $tmp -Destination (Join-Path $PoriaHome 'active')
}
function Get-VersionDir([string]$ver) { Join-Path (Join-Path $PoriaHome 'versions') $ver }
function Test-Installed([string]$ver) {
    $d = Get-VersionDir $ver
    return (Test-Path $d) -and (Test-Path (Join-Path $d '.pooria-release'))
}
function Push-History([string]$ver) {
    $h = Join-Path (Join-Path $PoriaHome 'history') 'active.log'
    if (-not (Test-Path (Split-Path $h))) { New-Item -ItemType Directory -Path (Split-Path $h) -Force | Out-Null }
    $old = @()
    if (Test-Path $h) { $old = @(Get-Content $h | Where-Object { $_ -ne $ver -and $_ -ne '' }) }
    $new = $old + $ver
    if ($new.Count -gt 50) { $new = $new[($new.Count - 50)..($new.Count - 1)] }
    Set-Content -Path $h -Value $new -Encoding Ascii
}
function Get-PreviousActive {
    $h = Join-Path (Join-Path $PoriaHome 'history') 'active.log'
    if (-not (Test-Path $h)) { return '' }
    $cur = Get-Active
    $prev = ''
    foreach ($line in Get-Content $h) {
        if ($line -and $line -ne $cur) { $prev = $line }
    }
    return $prev
}

# ------------------------------------------------------------------- locks
function Lock-Acquire {
    $lock = Join-Path $PoriaHome 'lock'
    $tries = 0
    while ($true) {
        try {
            New-Item -ItemType Directory -Path $lock -ErrorAction Stop | Out-Null
            Set-Content -Path (Join-Path $lock 'pid') -Value "$PID" -Encoding Ascii
            $script:Locked = $true
            return
        } catch {
            $pidFile = Join-Path $lock 'pid'
            $ownerPid = $null
            if (Test-Path $pidFile) { $ownerPid = (Get-Content $pidFile -Raw -ErrorAction SilentlyContinue).Trim() }
            $alive = $false
            if ($ownerPid) {
                try { $p = [System.Diagnostics.Process]::GetProcessId([int]$ownerPid); $alive = $true } catch { $alive = $false }
            }
            if ($alive) { Exit-With 6 "another pooriaup operation is running (pid $ownerPid). Retry when it finishes." }
            Write-WarnM "recovering from an interrupted operation (stale lock$(if ($ownerPid) { " from pid $ownerPid" }))"
            try { Remove-Item -Recurse -Force $lock -ErrorAction Stop } catch { }
            $tries++
            if ($tries -gt 3) { Exit-With 6 "cannot acquire lock at $lock — remove it manually if no other pooriaup is running." }
        }
    }
}
function Lock-Release {
    if ($script:Locked) {
        $lock = Join-Path $PoriaHome 'lock'
        if (Test-Path $lock) { Remove-Item -Recurse -Force $lock -ErrorAction SilentlyContinue }
        $script:Locked = $false
    }
}
function Clear-StagingLeftovers {
    $staging = Join-Path $PoriaHome 'staging'
    if (-not (Test-Path $staging)) { return }
    Get-ChildItem -Path $staging -Force | ForEach-Object {
        Write-WarnM "removing interrupted install leftover: $($_.FullName)"
        Remove-Item -Recurse -Force $_.FullName -ErrorAction SilentlyContinue
    }
}

# -------------------------------------------------------------------- misc
function Get-Epoch {
    return [int]([DateTime]::UtcNow - [DateTime]::SpecifyKind([DateTime]::Parse('1970-01-01'), [DateTimeKind]::Utc)).TotalSeconds
}
function Get-Sha256([string]$file) { (Get-FileHash -Path $file -Algorithm SHA256).Hash.ToLower() }

function Invoke-Download([string]$url, [string]$dest) {
    if ($url -match '^(file://)') { Copy-Item $url.Substring(7) $dest -Force; return }
    if ($url -notmatch '^https?://') {
        if (Test-Path $url) { Copy-Item $url $dest -Force; return }
        throw "local file not found: $url"
    }
    if (Test-HasCmd curl.exe) {
        & curl.exe -fL --retry 3 --retry-delay 1 --connect-timeout 10 -sS -A "pooriaup/$PooriaUpVersion" -o $dest $url
        if ($LASTEXITCODE -ne 0) { throw "download failed (curl exit $LASTEXITCODE): $url" }
    } else {
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -UserAgent "pooriaup/$PooriaUpVersion"
    }
}
function Get-UrlText([string]$url) {
    if ($url -match '^https?://') {
        if (Test-HasCmd curl.exe) {
            $out = & curl.exe -fsSL --connect-timeout 10 --max-time 60 -A "pooriaup/$PooriaUpVersion" $url 2>$null
            if ($LASTEXITCODE -ne 0) { throw "fetch failed: $url" }
            return ($out -join "`n")
        }
        return (Invoke-WebRequest -Uri $url -UseBasicParsing -UserAgent "pooriaup/$PooriaUpVersion").Content
    }
    if ($url -match '^file://') { return Get-Content $url.Substring(7) -Raw }
    if (Test-Path $url) { return (Get-Content $url -Raw) }
    throw "not found: $url"
}
function Test-UrlExists([string]$url) {
    if ($url -notmatch '^https?://') { return (Test-Path $url) }
    if (Test-HasCmd curl.exe) {
        & curl.exe -fsIL --connect-timeout 10 --max-time 30 -o NUL $url 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    try { Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing | Out-Null; return $true } catch { return $false }
}

# ----------------------------------------------------------------- semver
function Get-SemverParts([string]$v) {
    $v = $v.TrimStart('v')
    $pre = ''
    if ($v -match '-') { $idx = $v.IndexOf('-'); $pre = $v.Substring($idx + 1); $v = $v.Substring(0, $idx) }
    $v = ($v -split '\+')[0]
    $parts = $v -split '\.'
    foreach ($p in $parts) { if ($p -notmatch '^\d+$') { return $null } }
    $major = [int]$parts[0]
    $minor = if ($parts.Count -gt 1 -and $parts[1]) { [int]$parts[1] } else { 0 }
    $patch = if ($parts.Count -gt 2 -and $parts[2]) { [int]$parts[2] } else { 0 }
    return @{ Major = $major; Minor = $minor; Patch = $patch; Pre = $pre }
}
function Test-Semver([string]$v) { return $null -ne (Get-SemverParts $v) }
function Test-SemverGt([string]$a, [string]$b) {
    $pa = Get-SemverParts $a; if (-not $pa) { return $false }
    $pb = Get-SemverParts $b; if (-not $pb) { return $false }
    if ($pa.Major -ne $pb.Major) { return $pa.Major -gt $pb.Major }
    if ($pa.Minor -ne $pb.Minor) { return $pa.Minor -gt $pb.Minor }
    if ($pa.Patch -ne $pb.Patch) { return $pa.Patch -gt $pb.Patch }
    if (-not $pa.Pre -and $pb.Pre) { return $true }
    if ($pa.Pre -and -not $pb.Pre) { return $false }
    if (-not $pa.Pre) { return $false }
    if ($pa.Pre -eq $pb.Pre) { return $false }
    # byte-order compare of prerelease identifiers (matches the POSIX build)
    return ([string]::CompareOrdinal($pa.Pre, $pb.Pre) -gt 0)
}
function Normalize-Version([string]$v) {
    if ($v -match '^v\d' -and (Test-Semver $v.Substring(1))) { return $v.Substring(1) }
    return $v
}
function Get-AssetName([string]$ver, [string]$os, [string]$arch) { "pooria-$ver-$os-$arch.tar.gz" }
function Get-ManifestName([string]$ver, [string]$os, [string]$arch) { "pooria-$ver-$os-$arch.manifest" }

# --------------------------------------------------------------- manifest
function Get-ManifestValue([string]$file, [string]$key, [string]$default) {
    if (-not (Test-Path $file)) { return $default }
    $line = Get-Content $file | Where-Object { $_ -like "$key=*" } | Select-Object -Last 1
    if ($line) { return $line.Substring($key.Length + 1) }
    return $default
}

# --------------------------------------------------------------- downloads / release index
function Get-ReleaseIndex([string]$repo) {
    # returns array of @{tag; prerelease; assets=@(...)}
    $slug = $repo -replace '/', '_'
    $idxFile = Join-Path (Join-Path $PoriaHome 'cache') "releases-$slug.json"
    $tsFile = Join-Path (Join-Path $PoriaHome 'cache') "releases-$slug.ts"
    $now = Get-Epoch
    $raw = $null
    if ((Test-Path $idxFile) -and (Test-Path $tsFile)) {
        $old = 0
        try { $old = [int](Get-Content $tsFile -Raw).Trim() } catch { }
        if (($now - $old) -lt $IndexTtlSeconds) {
            try { return (Get-Content $idxFile -Raw | ConvertFrom-Json) } catch { }
        }
    }
    try {
        $url = "$GitHubApi/repos/$repo/releases?per_page=100"
        if ($env:GITHUB_TOKEN) {
            $raw = & curl.exe -fsSL --connect-timeout 10 --max-time 60 -H "Accept: application/vnd.github+json" -H "Authorization: Bearer $($env:GITHUB_TOKEN)" -A "pooriaup/$PooriaUpVersion" $url
        } else {
            $raw = & curl.exe -fsSL --connect-timeout 10 --max-time 60 -H "Accept: application/vnd.github+json" -A "pooriaup/$PooriaUpVersion" $url
        }
        if ($LASTEXITCODE -ne 0) { throw "api error" }
        $text = ($raw -join "`n")
    } catch {
        if (Test-Path $idxFile) { Write-WarnM 'GitHub API unreachable — using cached release index'; try { return (Get-Content $idxFile -Raw | ConvertFrom-Json) } catch { } }
        return $null
    }
    Set-Content -Path $idxFile -Value $text -Encoding UTF8
    Set-Content -Path $tsFile -Value "$now" -Encoding Ascii
    try { return ($text | ConvertFrom-Json) } catch { return $null }
}

function Find-ReleaseByTag([string]$tag) {
    foreach ($repo in @($SourceRepo, $MirrorRepo)) {
        $rel = Get-ReleaseIndex $repo
        if (-not $rel) { continue }
        $hit = @($rel | Where-Object { $_.tag_name -eq $tag }) | Select-Object -First 1
        if ($hit) { return @{ Repo = $repo; Tag = $hit.tag_name; Prerelease = [bool]$hit.prerelease; Assets = @($hit.assets | ForEach-Object { $_.name }) } }
    }
    return $null
}
function Get-LatestReleaseForChannel([string]$channel, [string]$os, [string]$arch, [bool]$needAsset) {
    $best = $null
    $bestKey = $null
    foreach ($repo in @($MirrorRepo, $SourceRepo)) {
        $rel = Get-ReleaseIndex $repo
        if (-not $rel) { continue }
        foreach ($r in $rel) {
            $tag = $r.tag_name
            if (-not (Test-Semver $tag)) { continue }
            $isPre = [bool]$r.prerelease -or ($tag -match '-[^0-9]')
            if ($channel -eq 'stable' -and $isPre) { continue }
            if ($needAsset) {
                $asset = Get-AssetName ($tag.TrimStart('v')) $os $arch
                $names = @($r.assets | ForEach-Object { $_.name })
                if ($names -notcontains $asset) { continue }
            }
            if (-not $best -or (Test-SemverGt ($tag.TrimStart('v')) ($best.Tag.TrimStart('v')))) {
                $best = @{ Repo = $repo; Tag = $tag; Prerelease = [bool]$r.prerelease; Assets = @($r.assets | ForEach-Object { $_.name }) }
            }
        }
    }
    return $best
}
function Get-LatestVersion([string]$channel, [string]$os, [string]$arch) {
    $base = Get-DistBase
    if ($base) {
        $t = $null
        try { $t = Get-UrlText "$base/channel-$channel.txt" } catch { $t = $null }
        if (-not $t) { try { $t = Get-UrlText "$base/versions.txt" } catch { $t = $null } }
        if ($t) { $v = ($t -split "`n")[0].Trim(); if ($v) { return $v } }
    }
    $rel = Get-LatestReleaseForChannel $channel $os $arch $true
    if ($rel) { return $rel.Tag.TrimStart('v') }
    return $null
}

# ------------------------------------------------------------ dist base
$script:DistBaseMemo = $null
function Get-DistBase {
    if ($script:DistBaseMemo) { return $script:DistBaseMemo }
    $result = ''
    if ($Offline) {
        $ob = $Offline
        if ($ob -match '\.tar\.gz$|\.tgz$') {
            $x = Join-Path (Join-Path $PoriaHome 'staging') "offline-$PID"
            New-Item -ItemType Directory -Path $x -Force | Out-Null
            & tar.exe -xzf $ob -C $x 2>$null
            if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot extract offline bundle: $ob" }
            if ((Test-Path (Join-Path $x 'channel-stable.txt')) -or (Test-Path (Join-Path $x 'versions.txt'))) {
                $result = $x
            } else {
                $sub = Get-ChildItem -Path $x -Directory | Select-Object -First 1
                if (-not $sub) { Exit-With 4 "offline bundle has no content: $ob" }
                $result = $sub.FullName
            }
        } else {
            if (-not (Test-Path $ob)) { Exit-With 4 "offline path does not exist: $ob" }
            $result = $ob
        }
    } elseif ($DistBase) {
        $result = $DistBase
        if ($result -match '^file://') { $result = $result.Substring(7) }
    }
    $script:DistBaseMemo = $result
    return $result
}
function Test-DistIsLocal([string]$base) { return ($base -and $base -notmatch '^https?://') }
function Get-DistText([string]$base, [string]$rel) {
    if (-not $base) { return $null }
    try { return Get-UrlText "$base/$rel" } catch { return $null }
}

# ---------------------------------------------------------- archive safety
function Test-ArchiveMemberPath([string]$p) {
    # returns $true when the path is safe to extract
    if (-not $p -or $p -eq '/' -or $p -eq '\') { return $false }
    if ($p -match '^[\\/]' -or $p -match '^[A-Za-z]:') { return $false }
    $norm = $p -replace '\\', '/'
    foreach ($seg in ($norm -split '/')) {
        if ($seg -eq '..') { return $false }
    }
    return $true
}
function Get-ValidatedArchiveTop([string]$archive) {
    $list = & tar.exe -tzf $archive 2>$null
    if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot read archive $archive (corrupt?)" }
    $names = @($list | Where-Object { $_ -ne '' })
    if ($names.Count -eq 0) { Exit-With 4 "archive $archive is empty" }
    foreach ($n in $names) {
        if (-not (Test-ArchiveMemberPath $n)) {
            Exit-With 4 "unsafe archive $archive rejected (absolute path or '..' member: $n)"
        }
    }
    $tops = @($names | ForEach-Object { (($_ -replace '\\', '/') -split '/')[0] } | Where-Object { $_ -ne '.' } | Sort-Object -Unique)
    if ($tops.Count -ne 1) {
        Exit-With 4 "archive $archive must contain exactly one top-level directory (found: $($tops -join ' '))"
    }
    return $tops[0]
}
function Expand-Validated([string]$archive, [string]$dest, [string]$top) {
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    & tar.exe -xzf $archive -C $dest 2>$null
    if ($LASTEXITCODE -ne 0) { Remove-Item -Recurse -Force $dest -ErrorAction SilentlyContinue; Exit-With 4 "extraction failed for $archive" }
    if (-not (Test-Path (Join-Path $dest $top))) { Remove-Item -Recurse -Force $dest -ErrorAction SilentlyContinue; Exit-With 4 "archive layout unexpected (missing $top/)" }
}

# ------------------------------------------------------------- verification
function Assert-Sha256([string]$file, [string]$want, [string]$ctx) {
    if (-not $want) { Exit-With 4 "internal: no expected SHA-256 for $ctx" }
    $got = Get-Sha256 $file
    $want = $want.ToLower()
    if ($got -ne $want) {
        Write-ErrM "SHA-256 mismatch for $ctx"
        Write-ErrM "  expected: $want"
        Write-ErrM "  actual:   $got"
        Write-ErrM 'the download is corrupt or tampered with — not installing it.'
        Remove-Item $file -Force -ErrorAction SilentlyContinue
        exit 4
    }
    Write-Ok "SHA-256 verified ($($got.Substring(0,12))…) $ctx"
}
function Test-VerifyArtifact([string]$file, [string]$mf, [string]$asset) {
    $ctx = Split-Path $file -Leaf
    $mfHash = ''
    if ($mf -and (Test-Path $mf)) {
        if ($ManifestPin) {
            $mh = Get-Sha256 $mf
            if ($mh -ne $ManifestPin.ToLower()) {
                Exit-With 4 "manifest checksum pin mismatch for $(Split-Path $mf -Leaf) (expected $($ManifestPin.ToLower()), got $mh)"
            }
            Write-Ok 'manifest matches pinned SHA-256'
        }
        $mfHash = Get-ManifestValue $mf 'sha256' ''
    }
    $sideHash = ''
    if (Test-Path "$file.sha256") {
        $sideHash = ((Get-Content "$file.sha256" -Raw) -split '\s+')[0]
    }
    if (-not $mfHash -and -not $sideHash) {
        Exit-With 4 "no checksum available for $ctx (missing .sha256 and manifest sha256). Refusing to install unverified artifacts. See docs/RELEASES.md."
    }
    if ($mfHash -and $sideHash -and ($mfHash.ToLower() -ne $sideHash.ToLower())) {
        Exit-With 4 "checksum sources disagree for $ctx (manifest says $mfHash, .sha256 says $sideHash)"
    }
    if ($mfHash) { Assert-Sha256 $file $mfHash "$ctx (manifest)" }
    else { Assert-Sha256 $file $sideHash "$ctx (.sha256)" }
}

# ---------------------------------------------------------------- shims
function Write-Shims {
    $bin = Join-Path $PoriaHome 'bin'
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
    $porCmd = @(
        '@echo off',
        'setlocal',
        'set "PH=%POORIA_HOME%"',
        'if not defined PH set "PH=%USERPROFILE%\.pooria"',
        'if not exist "%PH%\active" (echo pooriaup: no active POORIA version. Run: pooriaup install 1>&2 & exit /b 127)',
        'set /p PV=<"%PH%\active"',
        'set "EXE=%PH%\versions\%PV%\por.exe"',
        'if not exist "%EXE%" (echo pooriaup: active version ''%PV%'' is missing or broken. Run: pooriaup doctor 1>&2 & exit /b 127)',
        '"%EXE%" %*'
    ) -join "`r`n"
    Set-Content -Path (Join-Path $bin 'por.cmd') -Value $porCmd -Encoding Ascii

    $launcher = @(
        '@echo off',
        'setlocal',
        'set "SCRIPT=%~dp0pooriaup.ps1"',
        'where pwsh >nul 2>nul && (pwsh -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %* & exit /b %ERRORLEVEL%)',
        'powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*'
    ) -join "`r`n"
    Set-Content -Path (Join-Path $bin 'pooriaup.cmd') -Value $launcher -Encoding Ascii

    # component shims
    $compRoot = Join-Path $PoriaHome 'components'
    if (Test-Path $compRoot) {
        foreach ($cdir in Get-ChildItem -Path $compRoot -Directory -ErrorAction SilentlyContinue) {
            foreach ($cb in Get-ChildItem -Path $cdir.FullName -File -ErrorAction SilentlyContinue) {
                if ($cb.Extension -in @('.ps1', '.cmd', '.bat', '.txt', '.md', '.json')) { continue }
                $shim = "@echo off`r`n`"%$($cb.FullName)%`" %*"
                Set-Content -Path (Join-Path $bin $cb.Name) -Value $shim -Encoding Ascii
            }
        }
    }
}

# ------------------------------------------------------------------- PATH
function Get-UserPath {
    [Environment]::GetEnvironmentVariable('Path', 'User')
}
function Add-UserPath([string]$dir) {
    $cur = Get-UserPath
    if (-not $cur) { $cur = '' }
    $parts = @($cur -split ';' | Where-Object { $_ -ne '' })
    if ($parts -contains $dir) { return $false }
    $new = (@($parts + $dir) -join ';')
    [Environment]::SetEnvironmentVariable('Path', $new, 'User')
    $env:Path = "$env:Path;$dir"
    return $true
}
function Remove-UserPath([string]$dir) {
    $cur = Get-UserPath
    if (-not $cur) { return }
    $parts = @($cur -split ';' | Where-Object { $_ -ne '' -and $_ -ne $dir })
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
}
function Test-PathHasHomeBin {
    $bin = Join-Path $PoriaHome 'bin'
    $entries = @(($env:Path -split ';') + ((Get-UserPath) -split ';'))
    return ($entries -contains $bin)
}

# --------------------------------------------------------- source builds
function Invoke-SourceBuild([string]$ref, [string]$stage) {
    $makeCmd = 'make'
    if (-not (Test-HasCmd make)) {
        if (Test-HasCmd mingw32-make) { $makeCmd = 'mingw32-make' }
        else { Exit-With 8 'building from source requires make and a C compiler (install MSYS2 UCRT64 and put its bin on PATH).' }
    }
    if (-not ((Test-HasCmd gcc) -or (Test-HasCmd clang) -or (Test-HasCmd cc))) {
        Exit-With 8 'building from source requires a C compiler (gcc/clang from MSYS2 UCRT64).'
    }
    $sha = $null
    try {
        $txt = Get-UrlText "$GitHubApi/repos/$SourceRepo/commits/$ref"
        if ($txt -match '"sha"\s*:\s*"([0-9a-f]{40})"') { $sha = $Matches[1] }
    } catch { }
    if ($sha) { $url = "$CodeLoad/$SourceRepo/tar.gz/$sha" } else {
        $url = "$CodeLoad/$SourceRepo/tar.gz/refs/heads/$ref"
        Write-WarnM "could not resolve '$ref' to a commit — building from the moving ref"
    }
    Write-Info "downloading source: $SourceRepo@$(if ($sha) { $sha } else { $ref })"
    $srcTar = Join-Path $stage '.src.tar.gz'
    Invoke-Download $url $srcTar
    $srcRoot = Join-Path $stage '.src'
    New-Item -ItemType Directory -Path $srcRoot -Force | Out-Null
    & tar.exe -xzf $srcTar -C $srcRoot 2>$null
    if ($LASTEXITCODE -ne 0) { Exit-With 4 'source archive extraction failed' }
    Remove-Item $srcTar -Force
    $srcDir = (Get-ChildItem -Path $srcRoot -Directory | Select-Object -First 1).FullName
    if (-not $srcDir) { Exit-With 4 'source archive layout unexpected' }
    $buildLog = Join-Path $stage 'build.log'
    Push-Location $srcDir
    try {
        & $makeCmd *> $buildLog
        $makeRc = $LASTEXITCODE
    } finally { Pop-Location }
    if ($makeRc -ne 0) {
        Write-ErrM 'source build failed — last lines of the build log:'
        Get-Content $buildLog -Tail 20 | ForEach-Object { [Console]::Error.WriteLine($_) }
        exit 8
    }
    if (-not (Test-Path (Join-Path $srcDir 'por.exe'))) { Exit-With 8 'build finished but ./por.exe was not produced' }
    $top = "pooria-src-windows-$(Get-HostArch)"
    $topDir = Join-Path $stage $top
    New-Item -ItemType Directory -Path $topDir -Force | Out-Null
    Copy-Item (Join-Path $srcDir 'por.exe') $topDir
    foreach ($item in 'README.md', 'LICENSE', 'lib', 'examples', 'docs') {
        $p = Join-Path $srcDir $item
        if (Test-Path $p) { Copy-Item $p $topDir -Recurse -ErrorAction SilentlyContinue }
    }
    @(
        "source-repo=$SourceRepo",
        "source-ref=$ref",
        "source-sha=$(if ($sha) { $sha } else { 'unknown' })"
    ) | Set-Content (Join-Path $topDir '.pooria-source') -Encoding Ascii
    Remove-Item -Recurse -Force $srcRoot -ErrorAction SilentlyContinue
    return $top
}

function Get-ToolchainVersion([string]$dir) {
    $exe = Join-Path $dir 'por.exe'
    if (-not (Test-Path $exe)) { return $null }
    try {
        $out = & $exe version 2>&1 | Select-Object -First 1
        if ($out -match '(\d+\.\d+(\.\d+)?)') { return $Matches[1] }
    } catch { }
    return $null
}
function Test-ToolchainHealth([string]$dir) {
    $exe = Join-Path $dir 'por.exe'
    if (-not (Test-Path $exe)) { Write-ErrM "health check failed: no executable 'por.exe' in $dir"; return $false }
    try {
        & $exe version 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-ErrM "health check failed: 'por version' did not run in $dir"; return $false }
        return $true
    } catch { Write-ErrM "health check failed: 'por version' did not run in $dir"; return $false }
}

# ---------------------------------------------------------------- resolve
$script:ResMode = ''; $script:ResVersion = ''; $script:ResTag = ''; $script:ResRepo = ''
$script:ResAssetUrl = ''; $script:ResManifestUrl = ''; $script:ResRef = ''

function Resolve-InstallSpec([string]$want, [string]$channel, [string]$os, [string]$arch, [bool]$fromSource, [string]$ref) {
    $script:ResMode = ''; $script:ResVersion = ''; $script:ResTag = ''; $script:ResRepo = ''
    $script:ResAssetUrl = ''; $script:ResManifestUrl = ''; $script:ResRef = ''

    if ($fromSource -or $FromSourceEnv) {
        $script:ResMode = 'source'; $script:ResRef = if ($ref) { $ref } else { 'main' }; $script:ResVersion = 'src'
        return
    }

    $base = Get-DistBase
    if ($base) {
        if ($want -eq 'latest') {
            $cv = Get-DistText $base "channel-$channel.txt"
            if ($cv) { $want = ($cv -split "`n")[0].Trim() }
            if (-not $want) {
                $vv = Get-DistText $base 'versions.txt'
                if ($vv) { $want = ($vv -split "`n")[0].Trim() }
            }
            if (-not $want) { Exit-With 3 "dist base $base has no channel-$channel.txt / versions.txt" }
        }
        $want = Normalize-Version $want
        $asset = Get-AssetName $want $os $arch
        $mf = Get-ManifestName $want $os $arch
        if (Test-DistIsLocal $base) {
            if (-not (Test-Path (Join-Path $base $asset))) {
                Exit-With 5 "no asset '$asset' in dist directory $base (platform $os-$arch)"
            }
        } else {
            if (-not (Test-UrlExists "$base/$asset")) {
                Exit-With 5 "no asset '$asset' in dist base $base (platform $os-$arch)"
            }
        }
        $script:ResMode = 'mirror'; $script:ResVersion = $want; $script:ResTag = $want
        $script:ResAssetUrl = "$base/$asset"; $script:ResManifestUrl = "$base/$mf"
        return
    }

    if ($want -and $want -ne 'latest') {
        $want = Normalize-Version $want
        $found = $null
        foreach ($cand in @($want, "v$want")) {
            $found = Find-ReleaseByTag $cand
            if ($found) { break }
        }
        if ($found) {
            $asset = Get-AssetName $want $os $arch
            if ($found.Assets -contains $asset) {
                $script:ResMode = 'release'; $script:ResVersion = $want; $script:ResTag = $found.Tag; $script:ResRepo = $found.Repo
                $script:ResAssetUrl = "$GitHub/$($found.Repo)/releases/download/$($found.Tag)/$asset"
                $script:ResManifestUrl = "$GitHub/$($found.Repo)/releases/download/$($found.Tag)/$(Get-ManifestName $want $os $arch)"
                return
            }
            if ($NoBuildEnv) { Exit-With 5 "release $($found.Tag) has no prebuilt asset for $os-$arch (and source builds are disabled)" }
            Write-WarnM "release $($found.Tag) has no prebuilt asset for $os-$arch — falling back to a source build"
            $script:ResMode = 'source'; $script:ResRef = $found.Tag; $script:ResVersion = 'src'
            return
        }
        if (-not $NoBuildEnv) {
            Write-WarnM "no GitHub release found for version $want — falling back to a source build at ref '$want'"
            $script:ResMode = 'source'; $script:ResRef = $want; $script:ResVersion = 'src'
            return
        }
        Exit-With 7 "version $want is not published as a release (and source builds are disabled)"
    }

    $latest = Get-LatestReleaseForChannel $channel $os $arch $true
    if ($latest) {
        $script:ResMode = 'release'; $script:ResTag = $latest.Tag; $script:ResRepo = $latest.Repo
        $script:ResVersion = $latest.Tag.TrimStart('v')
        $script:ResAssetUrl = "$GitHub/$($latest.Repo)/releases/download/$($latest.Tag)/$(Get-AssetName $script:ResVersion $os $arch)"
        $script:ResManifestUrl = "$GitHub/$($latest.Repo)/releases/download/$($latest.Tag)/$(Get-ManifestName $script:ResVersion $os $arch)"
        return
    }

    if ($NoBuildEnv) { Exit-With 5 "no prebuilt $channel release for $os-$arch (source builds disabled with --no-build)" }
    Write-Info "no prebuilt $channel toolchain release found for $os-$arch — will build from source"
    $script:ResMode = 'source'
    $rel = Get-LatestReleaseForChannel $channel $os $arch $false
    $script:ResRef = if ($rel) { $rel.Tag } else { 'main' }
    $script:ResVersion = 'src'
}

# ---------------------------------------------------------------- install
function Invoke-Install([string]$want, [string]$channel, [string]$os, [string]$arch,
                        [bool]$fromSource, [string]$ref, [bool]$reinstall,
                        [bool]$modifyPath, [string]$components) {
    Initialize-Home
    Lock-Acquire
    Clear-StagingLeftovers

    Begin-Steps 6
    Write-Step "Resolving POORIA ($channel) for $os-$arch"
    Resolve-InstallSpec $want $channel $os $arch $fromSource $ref

    $final = $script:ResVersion
    if ($script:ResMode -eq 'source') { $final = '' }

    if ($final -and (Test-Installed $final) -and -not $reinstall) {
        Write-Ok "POORIA $final is already installed"
        if (-not (Get-Active)) {
            Set-Active $final; Push-History $final; Write-Shims
            if ($modifyPath) { [void](Add-UserPath (Join-Path $PoriaHome 'bin')) }
            Write-Ok "activated $final"
        }
        Set-Setting 'channel' $channel
        Set-Content (Join-Path (Join-Path $PoriaHome 'cache') 'channel') $channel -Encoding Ascii
        if ($components) { Install-Components $components $final $channel }
        Lock-Release
        return
    }

    $stage = Join-Path (Join-Path $PoriaHome 'staging') "inst.$PID"
    if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
    New-Item -ItemType Directory -Path $stage -Force | Out-Null

    $stageTop = $null
    if ($script:ResMode -eq 'source') {
        Write-Step "Building POORIA from source (ref $(if ($ref) { $ref } else { $script:ResRef }))"
        $useRef = if ($ref) { $ref } else { $script:ResRef }
        $topName = Invoke-SourceBuild $useRef $stage
        $stageTop = Join-Path $stage $topName
        $pv = Get-ToolchainVersion $stageTop
        if (-not $pv) { $pv = '0.0.0' }
        $srcSha = Get-ManifestValue (Join-Path $stageTop '.pooria-source') 'source-sha' 'unknown'
        if ($srcSha -and $srcSha -ne 'unknown') {
            $final = "$pv+src.$($srcSha.Substring(0, [Math]::Min(7, $srcSha.Length)))"
        } else {
            $clean = ($useRef -replace '[^A-Za-z0-9]', '')
            $final = "$pv+src.$($clean.Substring(0, [Math]::Min(7, $clean.Length)))"
        }
        if ((Test-Installed $final) -and -not $reinstall) {
            Write-Ok "POORIA $final already installed"
            Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
            Lock-Release
            return
        }
    } else {
        $asset = Split-Path $script:ResAssetUrl -Leaf
        Write-Step "Downloading $asset"
        try { Invoke-Download $script:ResAssetUrl (Join-Path $stage $asset) }
        catch { Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue; Lock-Release; Exit-With 3 "download failed: $($script:ResAssetUrl) ($($_.Exception.Message))" }

        Write-Step 'Verifying SHA-256 checksum'
        $mf = $null
        $mfPath = Join-Path $stage (Split-Path $script:ResManifestUrl -Leaf)
        try { Invoke-Download $script:ResManifestUrl $mfPath; if (Test-Path $mfPath) { $mf = $mfPath } } catch { }
        if (-not (Test-Path (Join-Path $stage "$asset.sha256"))) {
            try { Invoke-Download "$($script:ResAssetUrl).sha256" (Join-Path $stage "$asset.sha256") } catch { }
        }
        Test-VerifyArtifact (Join-Path $stage $asset) $mf $asset
        if ($mf) {
            $mOS = Get-ManifestValue $mf 'os' ''
            $mArch = Get-ManifestValue $mf 'arch' ''
            if ($mOS -and $mOS -ne $os) { Exit-With 4 "manifest os '$mOS' does not match host $os" }
            if ($mArch -and $mArch -ne $arch) { Exit-With 4 "manifest arch '$mArch' does not match host $arch" }
        }

        Write-Step 'Extracting (archive paths validated)'
        $assetPath = Join-Path $stage $asset
        $top = Get-ValidatedArchiveTop $assetPath
        $xDir = Join-Path $stage 'x'
        Expand-Validated $assetPath $xDir $top
        $stageTop = Join-Path $xDir $top

        $meta = @(
            "version=$($script:ResVersion)",
            "tag=$($script:ResTag)",
            "repo=$($script:ResRepo)",
            "os=$os",
            "arch=$arch",
            "channel=$channel",
            "installed-at=$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
        )
        if ($mf) { $meta += "manifest-sha256=$(Get-Sha256 $mf)" }
        Set-Content (Join-Path $stageTop '.pooria-release') -Value $meta -Encoding Ascii
        if ($mf) { Copy-Item $mf (Join-Path $stageTop '.manifest') -Force }
    }

    Write-Step 'Health check'
    if (-not (Test-ToolchainHealth $stageTop)) {
        Write-ErrM 'installation aborted — the staged toolchain failed its health check'
        Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
        Lock-Release
        exit 8
    }

    $dest = Get-VersionDir $final
    if (Test-Path $dest) {
        if (-not $reinstall) { Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue; Lock-Release; Exit-With 1 "version $final already exists (use --reinstall)" }
        Remove-Item -Recurse -Force $dest
    }
    try {
        New-Item -ItemType Directory -Path (Split-Path $dest) -Force | Out-Null
        Move-Item -Path $stageTop -Destination $dest
    } catch {
        Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue; Lock-Release
        Exit-With 1 "cannot move toolchain into $dest ($($_.Exception.Message))"
    }
    if ($script:ResMode -eq 'source') {
        $meta = @(
            "version=$final",
            "source-repo=$SourceRepo",
            "source-ref=$(if ($ref) { $ref } else { $script:ResRef })",
            "source-sha=$(Get-ManifestValue (Join-Path $dest '.pooria-source') 'source-sha' 'unknown')",
            "os=$os", "arch=$arch", "channel=$channel",
            "installed-at=$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))",
            'built-from-source=1'
        )
        Set-Content (Join-Path $dest '.pooria-release') -Value $meta -Encoding Ascii
    }
    Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue

    Write-Step "Activating $final and configuring PATH"
    Set-Active $final
    Push-History $final
    Write-Shims
    if ($modifyPath) { [void](Add-UserPath (Join-Path $PoriaHome 'bin')) }
    Set-Setting 'channel' $channel
    Set-Content (Join-Path (Join-Path $PoriaHome 'cache') 'channel') $channel -Encoding Ascii
    Write-Ok "POORIA $final installed → $dest"
    if (-not (Test-PathHasHomeBin)) {
        Write-WarnM "$((Join-Path $PoriaHome 'bin')) was added to the USER PATH — open a new terminal for it to take effect."
    }
    if ($components) { Install-Components $components $final $channel }
    Lock-Release
}

# ---------------------------------------------------------------- update
function Invoke-Update([string[]]$rest) {
    $want = 'latest'; $check = $false; $channel = Get-Setting 'channel' 'stable'
    $modifyPath = $true; $components = ''
    for ($i = 0; $i -lt $rest.Count; $i++) {
        $a = $rest[$i]
        if ($a -match '^--?check$') { $check = $true }
        elseif ($a -match '^--?channel$') { $channel = $rest[++$i] }
        elseif ($a -match '^--?channel=') { $channel = ($a -split '=', 2)[1] }
        elseif ($a -match '^--?no-modify-path$') { $modifyPath = $false }
        elseif ($a -match '^--?components$') { $components = $rest[++$i] }
        elseif ($a -match '^--?components=') { $components = ($a -split '=', 2)[1] }
        elseif ($a -match '^-') { Exit-With 2 "update: unknown option $a" }
        else { $want = $a }
    }
    $os = Get-HostOs; $arch = Get-HostArch
    Assert-SupportedPlatform
    Initialize-Home
    $active = Get-Active

    if ($check) {
        $latest = Get-LatestVersion $channel $os $arch
        if ($latest -and ($latest -ne $active)) {
            Write-Host "update available: $latest (channel $channel)"
            return
        }
        Write-Host "up to date (active: $(if ($active) { $active } else { 'none' }), channel: $channel)"
        return
    }

    if (-not $active) {
        Write-Info "no active version — installing latest $channel"
        Invoke-Install $want $channel $os $arch $false '' $false $modifyPath $components
        return
    }
    if ($want -eq 'latest') {
        $target = Get-LatestVersion $channel $os $arch
        if (-not $target) { Write-WarnM 'could not determine the latest version (network?) — trying anyway'; $target = 'latest' }
        if ($target -eq $active) {
            Write-Ok "already up to date: $active ($channel)"
            $pend = Get-Setting 'components.pending' ''
            if ($pend) { Install-Components $pend $active $channel }
            return
        }
        $want = $target
    }
    Invoke-Install $want $channel $os $arch $false '' $false $modifyPath $components
}

function Invoke-AutoCheck {
    if ($NoAutoCheck) { return }
    if ((Get-Setting 'auto-check' 'true') -ne 'true') { return }
    $chCache = Join-Path (Join-Path $PoriaHome 'cache') 'channel'
    if (-not (Test-Path $chCache)) { return }
    $last = 0
    try { $last = [int](Get-Setting 'last-check' '0') } catch { }
    $now = Get-Epoch
    if (($now - $last) -lt $CheckIntervalSeconds) { return }
    Set-Setting 'last-check' "$now"
    $channel = Get-Setting 'channel' 'stable'
    $latest = $null
    try { $latest = Get-LatestVersion $channel (Get-HostOs) (Get-HostArch) } catch { $latest = $null }
    if (-not $latest) { return }
    Set-Setting "latest-$channel" $latest
    $active = Get-Active
    if ($active -and $latest -ne $active) {
        [Console]::Error.WriteLine("updates available: POORIA $active → $latest (run: pooriaup update)")
    }
}

# ---------------------------------------------------------------- list
function Invoke-List {
    Initialize-Home
    $os = Get-HostOs; $arch = Get-HostArch
    $channel = Get-Setting 'channel' 'stable'
    Write-Host "POORIA versions ($os-$arch), channel ${channel}:"
    $active = Get-Active
    $any = $false
    $vroot = Join-Path $PoriaHome 'versions'
    if (Test-Path $vroot) {
        foreach ($d in Get-ChildItem -Path $vroot -Directory -ErrorAction SilentlyContinue) {
            $any = $true
            $mark = if ($d.Name -eq $active) { '* ' } else { '  ' }
            $extra = ''
            $relFile = Join-Path $d.FullName '.pooria-release'
            if ((Test-Path $relFile) -and (Get-ManifestValue $relFile 'built-from-source' '')) { $extra = ' (source build)' }
            Write-Host "  $mark$($d.Name)$extra"
        }
    }
    if (-not $any) { Write-Host '  (none — run: pooriaup install)' }
    Write-Host "active: $(if ($active) { $active } else { '(none)' })"

    $compRoot = Join-Path $PoriaHome 'components'
    if (Test-Path $compRoot) {
        $names = @(Get-ChildItem $compRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
        if ($names.Count) { Write-Host "components: $($names -join ' ')" }
    }

    $latest = Get-LatestVersion $channel $os $arch
    if ($latest) {
        Write-Host "latest $channel`: $latest"
        if ($active -and $latest -ne $active) { Write-Host '  → run: pooriaup update' }
    }
    Invoke-AutoCheck
}

# ---------------------------------------------------------------- use / rollback
function Invoke-Use([string]$target) {
    if (-not $target) { Exit-With 2 'usage: pooriaup use <version>' }
    $target = Normalize-Version $target
    Initialize-Home
    if (-not (Test-Installed $target)) { Exit-With 7 "version $target is not installed (see: pooriaup list)" }
    Set-Active $target
    Push-History $target
    Write-Shims
    if (-not (Test-ToolchainHealth (Get-VersionDir $target))) {
        Write-WarnM "health check reported a problem for $target — run: pooriaup doctor"
    }
    Write-Ok "now using POORIA $target"
}
function Invoke-Rollback {
    Initialize-Home
    $active = Get-Active
    if (-not $active) { Exit-With 7 'no active version to roll back from' }
    $prev = Get-PreviousActive
    if (-not $prev) { Exit-With 7 'no previous version recorded — nothing to roll back to' }
    if (-not (Test-Installed $prev)) { Exit-With 7 "previous version $prev is no longer installed (uninstalled?)" }
    Invoke-Use $prev
    Write-Ok "rolled back: $active → $prev"
}

# -------------------------------------------------------------- uninstall
function Remove-Version([string]$ver) {
    $d = Get-VersionDir $ver
    if (Test-Path $d) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue }
}
function Get-NewestInstalled {
    $best = ''
    $vroot = Join-Path $PoriaHome 'versions'
    if (Test-Path $vroot) {
        foreach ($d in Get-ChildItem $vroot -Directory -ErrorAction SilentlyContinue) {
            if (-not $best -or (Test-SemverGt $d.Name $best)) { $best = $d.Name }
        }
    }
    return $best
}
function Invoke-Purge {
    Remove-UserPath (Join-Path $PoriaHome 'bin')
    Lock-Acquire
    foreach ($d in 'versions', 'bin', 'staging', 'cache', 'components', 'history', 'log') {
        $p = Join-Path $PoriaHome $d
        if (Test-Path $p) { Remove-Item -Recurse -Force $p -ErrorAction SilentlyContinue }
    }
    foreach ($f in 'settings.conf', 'active') {
        $p = Join-Path $PoriaHome $f
        if (Test-Path $p) { Remove-Item -Force $p -ErrorAction SilentlyContinue }
    }
    Lock-Release
    Write-Ok "POORIA fully removed from $PoriaHome (PATH entries cleaned)"
}
function Invoke-Uninstall([string[]]$rest) {
    $target = ''; $all = $false; $purge = $false
    foreach ($a in $rest) {
        if ($a -match '^--?all$') { $all = $true }
        elseif ($a -match '^--?purge$') { $purge = $true }
        elseif ($a -match '^--?force$') { }
        elseif ($a -match '^-') { Exit-With 2 "uninstall: unknown option $a" }
        else { $target = $a }
    }
    Initialize-Home
    if ($purge -and -not $target -and -not $all) { Invoke-Purge; return }
    Lock-Acquire
    if ($all) {
        $vroot = Join-Path $PoriaHome 'versions'
        if (Test-Path $vroot) {
            foreach ($d in Get-ChildItem $vroot -Directory) { Remove-Version $d.Name }
        }
        $activeFile = Join-Path $PoriaHome 'active'
        if (Test-Path $activeFile) { Remove-Item $activeFile -Force }
        if ($purge) { Lock-Release; Invoke-Purge; return }
        Remove-UserPath (Join-Path $PoriaHome 'bin')
        Write-Ok 'all POORIA versions removed (pooriaup itself kept — use --purge for a full cleanup)'
        Lock-Release
        return
    }
    if (-not $target) { Lock-Release; Exit-With 2 'usage: pooriaup uninstall <version>|--all [--purge]' }
    $target = Normalize-Version $target
    if (-not (Test-Installed $target)) { Lock-Release; Exit-With 7 "version $target is not installed" }
    Remove-Version $target
    $active = Get-Active
    if ($active -eq $target) {
        $next = Get-NewestInstalled
        if ($next) { Set-Active $next; Write-Shims; Write-Ok "active version removed — switched to $next" }
        else {
            $activeFile = Join-Path $PoriaHome 'active'
            if (Test-Path $activeFile) { Remove-Item $activeFile -Force }
            Write-WarnM 'no versions left — POORIA is no longer active (reinstall with: pooriaup install)'
        }
    }
    Write-Ok "uninstalled $target"
    Lock-Release
}

# ------------------------------------------------------------- components
function Install-Components([string]$csv, [string]$ver, [string]$channel) {
    if (-not $csv) { return }
    $os = Get-HostOs; $arch = Get-HostArch
    $mf = Join-Path (Get-VersionDir $ver) '.manifest'
    if (-not (Test-Path $mf)) {
        $base = Get-DistBase
        $mfPath = Join-Path (Get-VersionDir $ver) '.manifest'
        if ($base) {
            $t = Get-DistText $base (Get-ManifestName $ver $os $arch)
            if ($t) { Set-Content $mfPath $t -Encoding UTF8 } else { $mf = '' }
        } else {
            $repo = Get-ManifestValue (Join-Path (Get-VersionDir $ver) '.pooria-release') 'repo' $MirrorRepo
            $tag = Get-ManifestValue (Join-Path (Get-VersionDir $ver) '.pooria-release') 'tag' $ver
            try {
                Invoke-Download "$GitHub/$repo/releases/download/$tag/$(Get-ManifestName $ver $os $arch)" $mfPath
                $mf = $mfPath
            } catch { $mf = '' }
        }
    }
    $pend = @((Get-Setting 'components.pending' '') -split ',' | Where-Object { $_ })
    foreach ($c in ($csv -split ',' | Where-Object { $_ })) {
        $state = Get-ManifestValue $mf "component.$c" ''
        if ($state -eq 'available') {
            $asset = Get-ManifestValue $mf "component.$c.asset" ''
            $hash = Get-ManifestValue $mf "component.$c.sha256" ''
            Write-Info "installing component '$c'"
            $stage = Join-Path (Join-Path $PoriaHome 'staging') "comp.$PID"
            if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
            New-Item -ItemType Directory -Path $stage -Force | Out-Null
            $ok = $false
            try {
                $base = Get-DistBase
                if ($base) { Invoke-Download "$base/$asset" (Join-Path $stage $asset); $ok = $true }
                else {
                    $repo = Get-ManifestValue (Join-Path (Get-VersionDir $ver) '.pooria-release') 'repo' $MirrorRepo
                    $tag = Get-ManifestValue (Join-Path (Get-VersionDir $ver) '.pooria-release') 'tag' $ver
                    Invoke-Download "$GitHub/$repo/releases/download/$tag/$asset" (Join-Path $stage $asset)
                    $ok = $true
                }
            } catch { $ok = $false }
            if (-not $ok) { Write-WarnM "could not download component '$c' ($asset)"; Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue; continue }
            if (-not $hash) { Write-WarnM "component '$c' has no checksum in the manifest — skipping (fail closed)"; Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue; continue }
            Assert-Sha256 (Join-Path $stage $asset) $hash "component $c"
            $assetPath = Join-Path $stage $asset
            $top = Get-ValidatedArchiveTop $assetPath
            Expand-Validated $assetPath (Join-Path $stage 'x') $top
            $dest = Join-Path (Join-Path $PoriaHome 'components') $c
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            Get-ChildItem (Join-Path (Join-Path $stage 'x') $top) | ForEach-Object { Move-Item $_.FullName $dest -Force }
            Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
            Write-Ok "component '$c' installed"
            $pend = @($pend | Where-Object { $_ -ne $c })
        } else {
            Write-WarnM "component '$c' is not available for POORIA $ver yet (planned — see $SourceRepo ROADMAP.md). Recorded as pending; a future update installs it automatically once published."
            $pend += $c
        }
    }
    $pend = @($pend | Sort-Object -Unique)
    Set-Setting 'components.pending' ($pend -join ',')
    Write-Shims
}
function Invoke-Component([string[]]$rest) {
    $sub = if ($rest.Count -gt 0) { $rest[0] } else { 'list' }
    Initialize-Home
    switch ($sub) {
        'list' {
            $active = Get-Active
            Write-Host "components for active version ${active}:"
            $mf = if ($active) { Join-Path (Get-VersionDir $active) '.manifest' } else { '' }
            if ($mf -and (Test-Path $mf)) {
                Get-Content $mf | Where-Object { $_ -match '^component\.([A-Za-z0-9_-]+)=available$' } | ForEach-Object {
                    Write-Host "  available: $(($_ -split '=', 2)[1] -replace '.*component\.', '')"
                }
            }
            $pend = Get-Setting 'components.pending' ''
            if ($pend) { Write-Host "  pending:   $pend" }
            $compRoot = Join-Path $PoriaHome 'components'
            if (Test-Path $compRoot) {
                Get-ChildItem $compRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  installed: $($_.Name)" }
            }
            Write-Host '  (known optional components: lsp, debugger — availability is declared per release)'
        }
        'install' {
            $n = if ($rest.Count -gt 1) { $rest[1] } else { '' }
            if (-not $n) { Exit-With 2 'usage: pooriaup component install <name>' }
            $active = Get-Active
            if (-not $active) { Exit-With 7 'no active version — run: pooriaup install' }
            Lock-Acquire
            Install-Components $n $active (Get-Setting 'channel' 'stable')
            Lock-Release
        }
        'uninstall' {
            $n = if ($rest.Count -gt 1) { $rest[1] } else { '' }
            if (-not $n) { Exit-With 2 'usage: pooriaup component uninstall <name>' }
            $dest = Join-Path (Join-Path $PoriaHome 'components') $n
            if (-not (Test-Path $dest)) { Exit-With 7 "component '$n' is not installed" }
            Lock-Acquire
            Remove-Item -Recurse -Force $dest
            $bin = Join-Path $PoriaHome 'bin'
            if (Test-Path $bin) {
                Get-ChildItem $bin -File | ForEach-Object {
                    if ((Get-Content $_.FullName -Raw -ErrorAction SilentlyContinue) -like "*components\$n\*") {
                        Remove-Item $_.FullName -Force
                    }
                }
            }
            Write-Shims
            Lock-Release
            Write-Ok "component '$n' uninstalled"
        }
        default { Exit-With 2 "unknown component subcommand: $sub (list|install|uninstall)" }
    }
}

# ---------------------------------------------------------------- doctor
function Invoke-Doctor([string[]]$rest) {
    $fix = ($rest -contains '--fix')
    $os = Get-HostOs; $arch = Get-HostArch
    $fails = 0; $warns = 0
    Write-Host "pooriaup doctor — checking $os-$arch"

    function Write-DoctorCheck([string]$level, [string]$msg, [string]$hint = '') {
        switch ($level) {
            'ok' { Write-Host "  OK    $msg" -ForegroundColor Green }
            'warn' {
                Write-Host "  WARN  $msg" -ForegroundColor Yellow
                if ($hint) { Write-Host "        → $hint" }
                $script:DocWarns++
            }
            'fail' {
                Write-Host "  FAIL  $msg" -ForegroundColor Red
                if ($hint) { Write-Host "        → $hint" }
                $script:DocFails++
            }
            'info' { Write-Host "           $msg" }
        }
    }
    $script:DocFails = 0; $script:DocWarns = 0

    if ($arch -eq 'x86_64') { Write-DoctorCheck ok "platform $os-$arch is supported" }
    else { Write-DoctorCheck fail "platform $os-$arch is not supported" "supported: $($SupportedPlatforms -join ', ')" }

    if (Test-Path $PoriaHome) { Write-DoctorCheck ok "POORIA_HOME exists ($PoriaHome)" }
    else { Write-DoctorCheck fail "POORIA_HOME missing ($PoriaHome)" 'run: pooriaup install' }
    foreach ($d in 'bin', 'versions', 'staging', 'cache') {
        $p = Join-Path $PoriaHome $d
        if (Test-Path $p) { Write-DoctorCheck ok "directory $d/ present" }
        elseif ($fix) { New-Item -ItemType Directory -Path $p -Force | Out-Null; Write-DoctorCheck ok "directory $d/ recreated" }
        else { Write-DoctorCheck fail "directory $d/ missing" 'run: pooriaup doctor --fix' }
    }

    $lock = Join-Path $PoriaHome 'lock'
    if (Test-Path $lock) {
        $ownerPid = $null
        $pidFile = Join-Path $lock 'pid'
        if (Test-Path $pidFile) { try { $ownerPid = (Get-Content $pidFile -Raw).Trim() } catch { } }
        $alive = $false
        if ($ownerPid) { try { $null = [System.Diagnostics.Process]::GetProcessId([int]$ownerPid); $alive = $true } catch { } }
        if ($alive) { Write-DoctorCheck info "an operation is currently running (pid $ownerPid)" }
        elseif ($fix) { Remove-Item -Recurse -Force $lock; Write-DoctorCheck ok 'stale lock removed' }
        else { Write-DoctorCheck warn 'stale lock from an interrupted operation' 'run: pooriaup doctor --fix' }
    }
    $staging = Join-Path $PoriaHome 'staging'
    $left = @(Get-ChildItem $staging -Force -ErrorAction SilentlyContinue)
    if ($left.Count -gt 0) {
        if ($fix) { Clear-StagingLeftovers; Write-DoctorCheck ok "cleared $($left.Count) interrupted-install leftover(s)" }
        else { Write-DoctorCheck warn "$($left.Count) interrupted-install leftover(s) in staging/" 'run: pooriaup doctor --fix' }
    } else { Write-DoctorCheck ok 'no interrupted installs pending' }

    $active = Get-Active
    if (-not $active) { Write-DoctorCheck warn 'no active version' 'run: pooriaup install' }
    elseif (-not (Test-Installed $active)) { Write-DoctorCheck fail "active version '$active' is missing from versions/" 'run: pooriaup install (or: pooriaup use <other>)' }
    else {
        Write-DoctorCheck ok "active version: $active"
        if (Test-ToolchainHealth (Get-VersionDir $active)) { Write-DoctorCheck ok "'por version' runs" }
        else { Write-DoctorCheck fail "'por version' does not run for $active" "reinstall: pooriaup install $active --reinstall" }
    }

    $porShim = Join-Path (Join-Path $PoriaHome 'bin') 'por.cmd'
    if (Test-Path $porShim) { Write-DoctorCheck ok 'shim bin/por.cmd present'; if ($fix) { Write-Shims } }
    elseif ($fix) { Write-Shims; Write-DoctorCheck ok 'shims regenerated' }
    else { Write-DoctorCheck fail 'shim bin/por.cmd missing' 'run: pooriaup doctor --fix' }

    if (Test-PathHasHomeBin) { Write-DoctorCheck ok "$((Join-Path $PoriaHome 'bin')) is on PATH" }
    elseif ($fix) { [void](Add-UserPath (Join-Path $PoriaHome 'bin')); Write-DoctorCheck ok 'PATH configured' }
    else { Write-DoctorCheck warn "$((Join-Path $PoriaHome 'bin')) not on PATH" 'run: pooriaup doctor --fix (then open a new terminal)' }

    if ((Test-HasCmd tar.exe) -or (Test-HasCmd tar)) { Write-DoctorCheck ok 'tar present' } else { Write-DoctorCheck fail 'tar not found' 'Windows 10 1803+ includes tar.exe' }
    if ((Test-HasCmd curl.exe) -or (Test-HasCmd Invoke-WebRequest)) { Write-DoctorCheck ok 'downloader present' } else { Write-DoctorCheck fail 'no downloader available' }
    Write-DoctorCheck ok 'SHA-256 tool present (Get-FileHash)'
    if (((Test-HasCmd make) -or (Test-HasCmd mingw32-make)) -and ((Test-HasCmd gcc) -or (Test-HasCmd clang))) { Write-DoctorCheck info 'C toolchain available (source builds possible)' }
    else { Write-DoctorCheck info 'no C toolchain (prebuilt releases will still work)' }

    $settingsFile = Get-SettingsPath
    if (Test-Path $settingsFile) {
        $bad = @(Get-Content $settingsFile | Where-Object { $_ -notmatch '^[A-Za-z0-9_.-]+=' -and $_ -ne '' })
        if ($bad.Count -eq 0) { Write-DoctorCheck ok 'settings.conf readable' }
        elseif ($fix) { Remove-Item $settingsFile -Force; Write-DoctorCheck ok 'corrupt settings.conf removed' }
        else { Write-DoctorCheck warn 'settings.conf looks corrupt' 'run: pooriaup doctor --fix' }
    } else { Write-DoctorCheck info 'no settings.conf yet (defaults in use)' }

    $pend = Get-Setting 'components.pending' ''
    if ($pend) { Write-DoctorCheck info "components pending publication: $pend" }

    Write-Host ''
    if ($script:DocFails -gt 0) {
        Write-Host "$($script:DocFails) check(s) failed, $($script:DocWarns) warning(s).$(if (-not $fix) { ' Run: pooriaup doctor --fix' })"
        return 1
    }
    if ($script:DocWarns -gt 0) {
        Write-Host "All critical checks passed ($($script:DocWarns) warning(s)).$(if (-not $fix) { ' Run: pooriaup doctor --fix to clear them' })"
        return 0
    }
    Write-Host 'All checks passed.'
    return 0
}

# --------------------------------------------------------------- selftest
function Invoke-Selftest {
    $fails = 0
    function T([string]$name, [string]$expected, [string]$actual) {
        if ($expected -eq $actual) { Write-Host "  ok    $name" }
        else { Write-Host "  FAIL  $name (expected $expected, got $actual)"; $script:StFails++ }
    }
    $script:StFails = 0
    Write-Host "pooriaup $PooriaUpVersion selftest"
    T 'semver order 1.2.3 > 1.2.2' 'True' "$(Test-SemverGt '1.2.3' '1.2.2')"
    T 'semver order 1.10.0 > 1.9.9' 'True' "$(Test-SemverGt '1.10.0' '1.9.9')"
    T 'prerelease < release' 'True' "$(Test-SemverGt '1.0.0' '1.0.0-rc.1')"
    T 'rc.2 > rc.1' 'True' "$(Test-SemverGt '1.0.0-rc.2' '1.0.0-rc.1')"
    T 'v-prefix parses' 'True' "$(Test-Semver 'v0.1.0')"
    T 'normalize v0.1.0' '0.1.0' (Normalize-Version 'v0.1.0')
    T 'asset naming' 'pooria-0.1.0-windows-x86_64.tar.gz' (Get-AssetName '0.1.0' 'windows' 'x86_64')
    T 'safe path accepted' 'True' "$(Test-ArchiveMemberPath 'pooria-0.1.0/file por.exe')"
    T 'traversal rejected' 'False' "$(Test-ArchiveMemberPath '../escape.txt')"
    T 'nested traversal rejected' 'False' "$(Test-ArchiveMemberPath 'a/../../etc/passwd')"
    T 'absolute path rejected' 'False' "$(Test-ArchiveMemberPath '/etc/passwd')"
    T 'drive path rejected' 'False' "$(Test-ArchiveMemberPath 'C:\Windows\system32\evil')"
    T 'backslash traversal rejected' 'False' "$(Test-ArchiveMemberPath '..\evil')"
    if ($script:StFails -gt 0) { Write-Host "selftest: $($script:StFails) failure(s)"; return 1 }
    Write-Host 'selftest: all checks passed'
    return 0
}

# ------------------------------------------------------------------- help
function Show-Help {
    @'
pooriaup — POORIA toolchain installer and version manager (Windows)

USAGE
  pooriaup <command> [options]          (via the pooriaup.cmd launcher)
  powershell -ExecutionPolicy Bypass -File pooriaup.ps1 <command> [options]

COMMANDS
  install [version]     Install a POORIA toolchain (default: latest for channel)
  update  [version]     Update the active toolchain;  update --check to only check
  list                  List installed versions and the latest available
  use <version>         Switch the active version (keeps other versions)
  rollback              Switch back to the previously active version
  uninstall <version>   Remove a version (--all, --purge)
  doctor [--fix]        Run installation health checks (repair with --fix)
  component <sub>       list | install <name> | uninstall <name>
  selftest              Built-in integrity checks
  version | help

OPTIONS
  --channel <stable|prerelease>   Release channel (default: stable)
  --dist-base <url|dir>           Static mirror instead of GitHub Releases
  --offline <file|dir>            Offline bundle or extracted directory
  --from-source                   Build from source (needs MSYS2 UCRT64)
  --no-build                      Never build from source
  --ref <tag|branch|sha>          Source ref for --from-source
  --reinstall                     Replace an installed version
  --no-modify-path                Do not touch the user PATH
  --components <a,b>              Optional components (lsp, debugger)
  -v / -q / -h                    Verbose / quiet / help

ENVIRONMENT
  POORIA_HOME, POORIA_DIST_BASE, POORIA_MANIFEST_SHA256, GITHUB_TOKEN
'@
}

# ------------------------------------------------------------------ main
function Main([string[]]$argv) {
    if ($argv.Count -eq 0) { Show-Help; exit 2 }
    $cmd = $argv[0]
    $rest = @()
    if ($argv.Count -gt 1) { $rest = @($argv[1..($argv.Count - 1)]) }

    $ch = ''; $chGiven = $false; $dist = ''; $offline = ''
    $fs = $false; $nb = $false; $ref = ''; $re = $false
    $mp = $true; $comps = ''; $purge = $false; $positional = @()

    for ($i = 0; $i -lt $rest.Count; $i++) {
        $a = $rest[$i]
        if ($a -match '^--?channel=') { $ch = ($a -split '=', 2)[1]; $chGiven = $true }
        elseif ($a -match '^--?channel$') { $ch = $rest[++$i]; $chGiven = $true }
        elseif ($a -match '^--?dist-base=') { $dist = ($a -split '=', 2)[1] }
        elseif ($a -match '^--?dist-base$') { $dist = $rest[++$i] }
        elseif ($a -match '^--?offline=') { $offline = ($a -split '=', 2)[1] }
        elseif ($a -match '^--?offline$') { $offline = $rest[++$i] }
        elseif ($a -match '^--?ref=') { $ref = ($a -split '=', 2)[1] }
        elseif ($a -match '^--?ref$') { $ref = $rest[++$i] }
        elseif ($a -match '^--?components=') { $comps = ($a -split '=', 2)[1] }
        elseif ($a -match '^--?components$') { $comps = $rest[++$i] }
        elseif ($a -match '^--?from-source$') { $fs = $true }
        elseif ($a -match '^--?no-build$') { $nb = $true }
        elseif ($a -match '^--?reinstall$') { $re = $true }
        elseif ($a -match '^--?no-modify-path$') { $mp = $false }
        elseif ($a -match '^--?purge$') { $purge = $true }
        elseif ($a -match '^--?(fix|check|all|force)$') { } # consumed by the sub-command
        elseif ($a -match '^--?(v|verbose)$') { $script:VerboseOn = $true }
        elseif ($a -match '^--?(q|quiet)$') { $script:Quiet = $true }
        elseif ($a -match '^--?(y|yes)$') { }
        elseif ($a -match '^--?(h|help)$') { Show-Help; exit 0 }
        elseif ($a -eq '--version') { Write-Host "pooriaup $PooriaUpVersion"; exit 0 }
        elseif ($a -match '^-') { Exit-With 2 "unknown option: $a (see: pooriaup help)" }
        else { $positional += $a }
    }

    if ($dist) { $script:DistBase = $dist; $script:DistBaseMemo = $null }
    if ($offline) { $script:Offline = $offline; $script:DistBaseMemo = $null }
    if ($fs) { $script:FromSourceEnv = $true }
    if ($nb) { $script:NoBuildEnv = $true }
    if (-not $chGiven) { $ch = Get-Setting 'channel' 'stable' }

    switch ($cmd) {
        'install' {
            Assert-SupportedPlatform
            $want = if ($positional.Count -gt 0) { $positional[0] } else { 'latest' }
            Invoke-Install $want $ch (Get-HostOs) (Get-HostArch) $fs $ref $re $mp $comps
        }
        'update' {
            $u = @($positional)
            if ($rest -match '^--?check$') { $u += '--check' }
            if ($chGiven) { $u += @('--channel', $ch) }
            if ($comps) { $u += @('--components', $comps) }
            Invoke-Update $u
        }
        'list' { Invoke-List }
        'ls' { Invoke-List }
        'use' {
            if ($positional.Count -eq 0) { Exit-With 2 'usage: pooriaup use <version>' }
            Invoke-Use $positional[0]
        }
        'rollback' { Invoke-Rollback }
        'uninstall' {
            $u = @($positional)
            foreach ($f in $rest) { if ($f -match '^--?(all|purge|force)$') { $u += $f } }
            Invoke-Uninstall $u
        }
        'doctor' {
            $d = @()
            foreach ($f in $rest) { if ($f -match '^--?fix$') { $d += '--fix' } }
            $code = Invoke-Doctor $d
            exit $code
        }
        'component' { Invoke-Component $positional }
        'selftest' { $code = Invoke-Selftest; exit $code }
        'version' { Write-Host "pooriaup $PooriaUpVersion" }
        'help' { Show-Help }
        default { Write-ErrM "unknown command: $cmd"; Show-Help; exit 2 }
    }
    exit 0
}

try {
    Main -argv $args
} catch {
    $pos = ''
    try { $pos = " [$($_.InvocationInfo.ScriptLineNumber):$($_.InvocationInfo.OffsetInLine)]" } catch { }
    Write-ErrM "$($_.Exception.Message)$pos"
    exit 1
} finally {
    Lock-Release
}
