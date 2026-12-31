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

# Environment flags are text on Windows. [bool]"0" and [bool]"false" are
# both true, so parse the explicit values instead of casting the string.
function Test-EnvTrue([string]$value) {
    if ($null -eq $value) { return $false }
    switch -Regex ($value.Trim().ToLowerInvariant()) {
        '^(1|true|yes|on)$' { return $true }
        default { return $false }
    }
}

$PooriaUpVersion = '0.1.0'
$SupportedPlatforms = @('windows-x86_64')

# ----------------------------------------------------------------- config
$defaultPoriaHome = Join-Path $env:USERPROFILE '.pooria'
if ($PSScriptRoot -and (Split-Path $PSScriptRoot -Leaf) -ieq 'bin') {
    # The persisted manager lives in <home>/bin. This keeps custom prefixes
    # working in a new terminal where POORIA_HOME was not exported.
    $defaultPoriaHome = Split-Path $PSScriptRoot -Parent
}
$PoriaHome = if ($env:POORIA_HOME) { $env:POORIA_HOME } else { $defaultPoriaHome }
$SourceRepo = if ($env:POORIA_SOURCE_REPO) { $env:POORIA_SOURCE_REPO } else { 'xpoorib/pooria-language' }
$MirrorRepo = if ($env:POORIA_MIRROR_REPO) { $env:POORIA_MIRROR_REPO } else { 'xpoorib/pooria-installer' }
$GitHubApi = if ($env:POORIA_GITHUB_API) { $env:POORIA_GITHUB_API } else { 'https://api.github.com' }
$GitHub = if ($env:POORIA_GITHUB) { $env:POORIA_GITHUB } else { 'https://github.com' }
$CodeLoad = if ($env:POORIA_CODELOAD) { $env:POORIA_CODELOAD } elseif ($env:POORIA_Codeload) { $env:POORIA_Codeload } else { 'https://codeload.github.com' }
$DistBase = $env:POORIA_DIST_BASE
$Offline = $env:POORIA_OFFLINE
$ManifestPin = $env:POORIA_MANIFEST_SHA256
$SourceSha256 = $env:POORIA_SOURCE_SHA256
$NoAutoCheck = Test-EnvTrue $env:POORIA_NO_AUTO_CHECK
$FromSourceEnv = Test-EnvTrue $env:POORIA_FROM_SOURCE
$NoBuildEnv = Test-EnvTrue $env:POORIA_NO_BUILD
$IndexTtlSeconds = 300
$CheckIntervalSeconds = 86400
$DownloadTimeoutSeconds = if ($env:POORIA_DOWNLOAD_TIMEOUT) { $env:POORIA_DOWNLOAD_TIMEOUT } else { 600 }
$MinGccMajor = 7
$MinClangMajor = 6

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
    # A 32-bit PowerShell on 64-bit Windows reports PROCESSOR_ARCHITECTURE=x86
    # and the real host architecture in PROCESSOR_ARCHITEW6432.
    $a = $env:PROCESSOR_ARCHITEW6432
    if (-not $a) { $a = $env:PROCESSOR_ARCHITECTURE }
    if (-not $a) { return 'unknown' }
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

# POORIA_HOME is deleted on uninstall --purge: refuse unsafe roots and links.
function Assert-SafeHome {
    $h = [string]$PoriaHome
    if ([string]::IsNullOrWhiteSpace($h) -or -not [System.IO.Path]::IsPathRooted($h)) {
        Exit-With 1 "POORIA_HOME must be an absolute path (got: '$h')"
    }
    if ($h -match '[\x00-\x1f<>|"\*\?]') {
        Exit-With 1 "POORIA_HOME contains unsupported characters: '$h'"
    }
    try { $full = [System.IO.Path]::GetFullPath($h).TrimEnd([char]92, [char]47) }
    catch { Exit-With 1 "POORIA_HOME is not a valid path: $h ($($_.Exception.Message))" }
    if ([string]::IsNullOrEmpty($full)) { $full = [System.IO.Path]::GetPathRoot($h) }

    $forbidden = @([System.IO.Path]::GetPathRoot($full))
    if ($env:USERPROFILE) { $forbidden += [System.IO.Path]::GetFullPath($env:USERPROFILE) }
    if ($env:SystemRoot) { $forbidden += $env:SystemRoot }
    if ($env:ProgramFiles) { $forbidden += $env:ProgramFiles }
    $forbidden += 'C:\Program Files', 'C:\Program Files (x86)'
    foreach ($bad in $forbidden) {
        if (-not $bad) { continue }
        $badFull = [System.IO.Path]::GetFullPath($bad).TrimEnd([char]92, [char]47)
        if ($full -ieq $badFull) {
            Exit-With 1 "refusing to use '$PoriaHome' as POORIA_HOME: it is a system or user profile directory that must not be modified or deleted. Use a dedicated subdirectory such as %USERPROFILE%\.pooria."
        }
    }
    if (Test-Path -LiteralPath $full) {
        $item = Get-Item -LiteralPath $full -Force
        if (-not $item.PSIsContainer) {
            Exit-With 1 "POORIA_HOME exists but is not a directory: $PoriaHome"
        }
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            Exit-With 1 "refusing to use symlink/junction POORIA_HOME '$PoriaHome'; choose a real directory so cleanup cannot affect another location."
        }
    }
    # Use the canonical path everywhere, including PATH entries and cleanup.
    $script:PoriaHome = $full
    $env:POORIA_HOME = $full
}

function Test-SafeVersion([string]$v) {
    return [bool]($v -and $v.Length -le 128 -and $v -match '^[A-Za-z0-9][A-Za-z0-9._+-]*$' -and $v -notmatch '\.\.')
}
function Assert-SafeVersion([string]$v) {
    if (-not (Test-SafeVersion $v)) {
        Exit-With 2 "invalid version '$v' — expected a version like 0.1.0 or 0.2.0-rc.1 (no slashes or '..')"
    }
}
function Test-SafeRepoSlug([string]$v) {
    return [bool]($v -and $v -match '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and $v -notmatch '\.\.')
}
function Test-SafeRef([string]$v) {
    return [bool]($v -and $v.Length -le 255 -and $v -notmatch '(^/|/$|//|\.\.)' -and $v -notmatch '[^A-Za-z0-9._/-]' -and $v -notmatch '(^|/)\.(/|$)')
}
function Test-SafeComponentName([string]$v) {
    return [bool]($v -and $v.Length -le 64 -and $v -match '^[A-Za-z0-9][A-Za-z0-9_-]*$')
}

function Assert-SafeChannel([string]$channel) {
    if ($channel -notin @('stable', 'prerelease')) {
        Exit-With 2 "invalid channel '$channel' — expected 'stable' or 'prerelease'"
    }
}
function Assert-SafeComponentName([string]$name) {
    if (-not (Test-SafeComponentName $name)) {
        Exit-With 2 "invalid component name '$name' — use letters, digits, '_' or '-' only"
    }
}
function Test-SafeAssetName([string]$name) {
    return [bool]($name -and $name.Length -le 255 -and $name -match '^[A-Za-z0-9][A-Za-z0-9._+-]*$' -and $name -notmatch '\.\.')
}
function Assert-SafeAssetName([string]$name) {
    if (-not (Test-SafeAssetName $name)) {
        Exit-With 4 "unsafe artifact name '$name' — refusing to download or extract it"
    }
}

function Test-IsSha256Hex([string]$s) {
    return ($s -match '^[0-9a-fA-F]{64}$')
}

# ------------------------------------------------------------- home layout
function Initialize-Home {
    Assert-SafeHome
    foreach ($d in 'bin', 'versions', 'cache', 'staging', 'log', 'components', 'history') {
        $p = Join-Path $PoriaHome $d
        if (Test-Path -LiteralPath $p) {
            $item = Get-Item -LiteralPath $p -Force -ErrorAction Stop
            if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Exit-With 1 "POORIA_HOME layout conflict or link: $p is not a real directory"
            }
        } else {
            try { New-Item -ItemType Directory -Path $p -Force -ErrorAction Stop | Out-Null }
            catch { Exit-With 1 "cannot create $p ($($_.Exception.Message)). Check permissions and choose a writable POORIA_HOME." }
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
    if (Test-Path -LiteralPath $f) {
        $item = Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        if ($null -eq $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Write-WarnM "ignoring unsafe active version metadata in $f; reinstall or repair POORIA"
            return ''
        }
        $value = ([string](Get-Content -LiteralPath $f -Raw)).Trim()
        if (-not (Test-SafeVersion $value)) {
            Write-WarnM "ignoring unsafe active version metadata in $f; reinstall or repair POORIA"
            return ''
        }
        return $value
    }
    return ''
}
function Set-Active([string]$ver) {
    Assert-SafeVersion $ver
    $tmp = Join-Path $PoriaHome "active.tmp.$PID"
    $dest = Join-Path $PoriaHome 'active'
    $tmpItem = Get-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if ($null -ne $tmpItem) {
        $tmpIsDirectory = $tmpItem.PSIsContainer -or [System.IO.Directory]::Exists($tmp)
        if ($tmpIsDirectory -and -not ($tmpItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "active metadata temporary path is a directory: $tmp"
        }
        if ($tmpItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($tmpIsDirectory) { [System.IO.Directory]::Delete($tmp) }
            else { [System.IO.File]::Delete($tmp) }
        } else {
            [System.IO.File]::Delete($tmp)
        }
    }
    $old = Get-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
    if ($null -ne $old) {
        $oldIsDirectory = $old.PSIsContainer -or [System.IO.Directory]::Exists($dest)
        if ($oldIsDirectory -and -not ($old.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "refusing to replace active metadata directory: $dest"
        }
        if ($old.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            # Remove only the link itself; never follow it to another file or tree.
            if ($oldIsDirectory) { [System.IO.Directory]::Delete($dest) }
            else { [System.IO.File]::Delete($dest) }
        }
    }
    Set-Content -LiteralPath $tmp -Value $ver -Encoding Ascii -NoNewline -ErrorAction Stop
    Move-Item -Force -LiteralPath $tmp -Destination $dest -ErrorAction Stop
}
function Get-VersionDir([string]$ver) {
    Assert-SafeVersion $ver
    return Join-Path (Join-Path $PoriaHome 'versions') $ver
}
function Test-Installed([string]$ver) {
    $d = Get-VersionDir $ver
    $meta = Join-Path $d '.pooria-release'
    if (-not (Test-Path -LiteralPath $d) -or -not (Test-Path -LiteralPath $meta -PathType Leaf)) { return $false }
    $dirItem = Get-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue
    $metaItem = Get-Item -LiteralPath $meta -Force -ErrorAction SilentlyContinue
    if ($null -eq $dirItem -or $null -eq $metaItem -or -not $dirItem.PSIsContainer -or $metaItem.PSIsContainer) { return $false }
    return -not (($dirItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($metaItem.Attributes -band [IO.FileAttributes]::ReparsePoint))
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
function Test-ProcessAlive([string]$value) {
    if ($value -notmatch '^\d+$') { return $false }
    try {
        $null = [System.Diagnostics.Process]::GetProcessById([int]$value)
        return $true
    } catch { return $false }
}
function Lock-Acquire {
    $lock = Join-Path $PoriaHome 'lock'
    $tries = 0
    while ($true) {
        try {
            New-Item -ItemType Directory -Path $lock -ErrorAction Stop | Out-Null
            Set-Content -Path (Join-Path $lock 'pid') -Value "$PID" -Encoding Ascii -ErrorAction Stop
            $script:Locked = $true
            return
        } catch {
            $pidFile = Join-Path $lock 'pid'
            $ownerPid = ''
            if (Test-Path -LiteralPath $pidFile) {
                try { $ownerPid = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction Stop).Trim() } catch { $ownerPid = '' }
            }
            if ($ownerPid -and (Test-ProcessAlive $ownerPid)) {
                Exit-With 6 "another pooriaup operation is running (pid $ownerPid). Retry when it finishes, or run: pooriaup doctor --fix"
            }
            # A newly-created lock may belong to a process between directory
            # creation and writing its pid. Never steal that active lock.
            if (-not $ownerPid -and (Test-Path -LiteralPath $lock)) {
                $age = [DateTime]::UtcNow - (Get-Item -LiteralPath $lock -Force).CreationTimeUtc
                if ($age.TotalSeconds -lt 5) {
                    Exit-With 6 "another pooriaup operation is initializing its lock at $lock. Retry in a few seconds."
                }
            }
            Write-WarnM "recovering from an interrupted operation (stale lock$(if ($ownerPid) { " from pid $ownerPid" }))"
            try { Remove-Item -Recurse -Force -LiteralPath $lock -ErrorAction Stop }
            catch { Exit-With 6 "cannot remove stale lock $lock ($($_.Exception.Message)). Check permissions or run: pooriaup doctor --fix" }
            $tries++
            if ($tries -gt 3) { Exit-With 6 "cannot acquire lock at $lock — remove it manually if no other pooriaup is running." }
        }
    }
}
function Lock-Release {
    if (-not $script:Locked) { return }
    $lock = Join-Path $PoriaHome 'lock'
    $pidFile = Join-Path $lock 'pid'
    if (Test-Path -LiteralPath $pidFile) {
        try {
            $ownerPid = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction Stop).Trim()
            if ($ownerPid -and $ownerPid -ne "$PID") {
                # Another operation owns this lock; do not delete it.
                $script:Locked = $false
                return
            }
        } catch { }
    }
    if (Test-Path -LiteralPath $lock) {
        try { Remove-Item -Recurse -Force -LiteralPath $lock -ErrorAction Stop }
        catch { Write-WarnM "could not release lock $lock ($($_.Exception.Message)); run: pooriaup doctor --fix" }
    }
    $script:Locked = $false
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
function Get-Sha256([string]$file) { (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower() }
function ConvertTo-LocalPath([string]$url) {
    if ($url -match '^file://') {
        try { return ([System.Uri]$url).LocalPath }
        catch { return $url.Substring(7) }
    }
    return $url
}

# Atomic download: publish $dest only after a complete, non-empty transfer.
function Invoke-Download([string]$url, [string]$dest) {
    $part = "$dest.part.$PID"
    if (Test-Path $part) { Remove-Item $part -Force -ErrorAction SilentlyContinue }
    $ok = $false
    try {
        if ($url -match '^file://') {
            $source = ConvertTo-LocalPath $url
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "local file not found: $source" }
            Copy-Item -LiteralPath $source $part -Force; $ok = $true
        } elseif ($url -notmatch '^https?://') {
            if (Test-Path -LiteralPath $url -PathType Leaf) { Copy-Item -LiteralPath $url $part -Force; $ok = $true }
            else { throw "local file not found: $url" }
        } elseif (Test-HasCmd curl.exe) {
            & curl.exe -fL --retry 3 --retry-delay 1 --connect-timeout 10 `
                --max-time $DownloadTimeoutSeconds --speed-limit 1024 --speed-time 60 `
                -sS -A "pooriaup/$PooriaUpVersion" -o $part $url
            if ($LASTEXITCODE -ne 0) { throw "download failed (curl exit $LASTEXITCODE): $url" }
            $ok = $true
        } else {
            Invoke-WebRequest -Uri $url -OutFile $part -UseBasicParsing -UserAgent "pooriaup/$PooriaUpVersion" -TimeoutSec $DownloadTimeoutSeconds
            $ok = $true
        }
        if (-not $ok -or -not (Test-Path -LiteralPath $part -PathType Leaf) -or ((Get-Item -LiteralPath $part).Length -eq 0)) {
            throw "download produced an empty or incomplete file: $url"
        }
        if (Test-Path -LiteralPath $dest -PathType Container) { throw "download destination is a directory: $dest" }
        Move-Item -Force -LiteralPath $part -Destination $dest
    } catch {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        throw
    }
}
function Get-UrlText([string]$url) {
    if ($url -match '^https?://') {
        if (Test-HasCmd curl.exe) {
            $out = & curl.exe -fsSL --connect-timeout 10 --max-time 60 -A "pooriaup/$PooriaUpVersion" $url 2>$null
            if ($LASTEXITCODE -ne 0) { throw "fetch failed: $url" }
            return ($out -join "`n")
        }
        return (Invoke-WebRequest -Uri $url -UseBasicParsing -UserAgent "pooriaup/$PooriaUpVersion" -TimeoutSec 60).Content
    }
    if ($url -match '^file://') { return Get-Content -LiteralPath (ConvertTo-LocalPath $url) -Raw }
    if (Test-Path -LiteralPath $url -PathType Leaf) { return (Get-Content -LiteralPath $url -Raw) }
    throw "not found: $url"
}
function Test-UrlExists([string]$url) {
    if ($url -notmatch '^https?://') { return (Test-Path -LiteralPath (ConvertTo-LocalPath $url) -PathType Leaf) }
    if (Test-HasCmd curl.exe) {
        & curl.exe -fsIL --connect-timeout 10 --max-time 30 -o NUL $url 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    try { Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing | Out-Null; return $true } catch { return $false }
}

# ----------------------------------------------------------------- semver
function Get-SemverParts([string]$v) {
    if ($v.StartsWith('v')) { $v = $v.Substring(1) }
    $pattern = '^(?<core>[0-9]+(?:\.[0-9]+){0,2})(?:-(?<pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+(?<build>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$'
    $match = [regex]::Match($v, $pattern)
    if (-not $match.Success) { return $null }
    try {
        $parts = $match.Groups['core'].Value -split '\.'
        $major = [int]$parts[0]
        $minor = if ($parts.Count -gt 1) { [int]$parts[1] } else { 0 }
        $patch = if ($parts.Count -gt 2) { [int]$parts[2] } else { 0 }
        return @{ Major = $major; Minor = $minor; Patch = $patch; Pre = $match.Groups['pre'].Value }
    } catch { return $null }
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
    if ($v -match '^v\d' -and (Test-Semver $v.Substring(1))) { $v = $v.Substring(1) }
    Assert-SafeVersion $v
    return $v
}
function Get-AssetName([string]$ver, [string]$os, [string]$arch) { "pooria-$ver-$os-$arch.tar.gz" }
function Get-ManifestName([string]$ver, [string]$os, [string]$arch) { "pooria-$ver-$os-$arch.manifest" }

# --------------------------------------------------------------- manifest
function Get-ManifestValue([string]$file, [string]$key, [string]$default) {
    if ([string]::IsNullOrEmpty($file) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) { return $default }
    $line = Get-Content -LiteralPath $file | Where-Object { $_ -like "$key=*" } | Select-Object -Last 1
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
        if (Test-HasCmd curl.exe) {
            $curlArgs = @('-fsSL', '--connect-timeout', '10', '--max-time', '60',
                          '-H', 'Accept: application/vnd.github+json',
                          '-A', "pooriaup/$PooriaUpVersion")
            if ($env:GITHUB_TOKEN) { $curlArgs += @('-H', "Authorization: Bearer $($env:GITHUB_TOKEN)") }
            $raw = & curl.exe @curlArgs $url
            if ($LASTEXITCODE -ne 0) { throw "api error" }
            $text = ($raw -join "`n")
        } else {
            $headers = @{ 'Accept' = 'application/vnd.github+json' }
            if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)" }
            $response = Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing `
                -UserAgent "pooriaup/$PooriaUpVersion" -TimeoutSec 60
            $text = $response.Content
        }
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
            $tag = [string]$r.tag_name
            if (-not (Test-Semver $tag) -or -not (Test-SafeVersion $tag)) { continue }
            $isPre = [bool]$r.prerelease -or ($tag -match '-')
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
        $ob = ConvertTo-LocalPath $Offline
        if ($ob -match '\.tar\.gz$|\.tgz$') {
            if (-not (Test-Path $ob -PathType Leaf)) { Exit-With 4 "offline bundle does not exist: $ob" }
            if (-not (Test-Path "$ob.sha256")) {
                Exit-With 4 "offline bundle has no checksum sidecar ($ob.sha256) — refusing to extract unverified content. Rebuild the bundle or provide its .sha256 file."
            }
            $sidecarLines = @(Get-Content -LiteralPath "$ob.sha256" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($sidecarLines.Count -ne 1) { Exit-With 4 'invalid offline bundle checksum sidecar: expected one checksum line' }
            $sideParts = @($sidecarLines[0].Trim() -split '\s+' | Where-Object { $_ })
            $want = ''
            $sideName = ''
            if ($sideParts.Count -gt 0) { $want = [string]$sideParts[0] }
            if ($sideParts.Count -gt 1) { $sideName = [string]$sideParts[1] }
            if ($sideName -and $sideName.TrimStart('*') -ne [IO.Path]::GetFileName($ob)) {
                Exit-With 4 "offline bundle checksum sidecar names '$sideName' instead of $([IO.Path]::GetFileName($ob))"
            }
            $got = Get-Sha256 $ob
            if (-not (Test-IsSha256Hex $want) -or $want.ToLower() -ne $got) {
                Exit-With 4 "offline bundle checksum mismatch (expected $want, got $got) — refusing to extract it"
            }
            Write-Ok 'offline bundle SHA-256 verified'
            $top = Get-ValidatedArchiveTop $ob
            $x = Join-Path (Join-Path $PoriaHome 'staging') "offline-$PID"
            if (Test-Path -LiteralPath $x) { Remove-Item -Recurse -Force -LiteralPath $x }
            New-Item -ItemType Directory -Path $x -Force | Out-Null
            & tar.exe -xzf $ob -C $x 2>$null
            if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot extract offline bundle: $ob" }
            $result = Join-Path $x $top
            if (-not (Test-Path -LiteralPath $result -PathType Container)) {
                Exit-With 4 "offline bundle layout is invalid: missing $top/"
            }
        } else {
            if (-not (Test-Path $ob)) { Exit-With 4 "offline path does not exist: $ob" }
            $result = $ob
        }
    } elseif ($DistBase) {
        $result = ConvertTo-LocalPath $DistBase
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
function Assert-ArchiveMembersSafe([string]$archive) {
    $list = & tar.exe -tzf $archive 2>$null
    if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot read archive $archive (corrupt or truncated?)" }
    $names = @($list | Where-Object { $_ -ne '' })
    if ($names.Count -eq 0) { Exit-With 4 "archive $archive is empty" }
    $verbose = & tar.exe -tvzf $archive 2>$null
    if ($verbose -match '(?m)^[lhbcps]') {
        Exit-With 4 "unsafe archive $archive rejected (contains symlinks or special file members)"
    }
    foreach ($n in $names) {
        if (-not (Test-ArchiveMemberPath $n)) {
            Exit-With 4 "unsafe archive $archive rejected (absolute path or '..' member: $n)"
        }
    }
    return $names
}
function Get-ValidatedArchiveTop([string]$archive) {
    $names = @(Assert-ArchiveMembersSafe $archive)
    $tops = @($names | ForEach-Object {
        $p = ($_.TrimEnd([char[]]@('/', '\')) -replace '\\', '/')
        while ($p.StartsWith('./')) { $p = $p.Substring(2) }
        if ($p) { ($p -split '/')[0] }
    } | Where-Object { $_ -and $_ -ne '.' -and $_ -ne '..' } | Sort-Object -Unique)
    if ($tops.Count -ne 1) {
        Exit-With 4 "archive $archive must contain exactly one top-level directory (found: $($tops -join ' '))"
    }
    return $tops[0]
}
function Expand-Validated([string]$archive, [string]$dest, [string]$top) {
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    & tar.exe -xzf $archive -C $dest 2>$null
    if ($LASTEXITCODE -ne 0) { Remove-Item -Recurse -Force $dest -ErrorAction SilentlyContinue; Exit-With 4 "extraction failed for $archive" }
    if (-not (Test-Path -LiteralPath (Join-Path $dest $top) -PathType Container)) {
        Remove-Item -Recurse -Force -LiteralPath $dest -ErrorAction SilentlyContinue
        Exit-With 4 "archive layout unexpected (missing top-level directory $top/)"
    }
}

# ------------------------------------------------------------- verification
function Assert-Sha256([string]$file, [string]$want, [string]$ctx) {
    if (-not $want) { Exit-With 4 "internal: no expected SHA-256 for $ctx" }
    if (-not (Test-IsSha256Hex $want)) { Exit-With 4 "invalid expected SHA-256 for $ctx — refusing to install unverified artifacts." }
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
    if ($ManifestPin) {
        if (-not $mf -or -not (Test-Path $mf)) {
            Exit-With 4 "manifest checksum pin is set (POORIA_MANIFEST_SHA256) but no manifest was downloaded for $ctx — refusing to install unverified artifacts."
        }
        $mh = Get-Sha256 $mf
        if ($mh -ne $ManifestPin.ToLower()) {
            Exit-With 4 "manifest checksum pin mismatch for $(Split-Path $mf -Leaf) (expected $($ManifestPin.ToLower()), got $mh)"
        }
        Write-Ok 'manifest matches pinned SHA-256'
    }
    if ($mf -and (Test-Path $mf)) {
        $mfHash = Get-ManifestValue $mf 'sha256' ''
        $mfAsset = Get-ManifestValue $mf 'asset' ''
        $mfSize = Get-ManifestValue $mf 'size' ''
        if ($mfAsset -and $mfAsset -ne $asset) {
            Exit-With 4 "manifest asset '$mfAsset' does not match downloaded '$asset' — refusing to install."
        }
        if ($mfSize) {
            if ($mfSize -notmatch '^\d+$') { Exit-With 4 "invalid manifest size '$mfSize' for $ctx" }
            $actualSize = (Get-Item $file).Length
            if ([long]$mfSize -ne [long]$actualSize) {
                Exit-With 4 "download size mismatch for $ctx (manifest says $mfSize bytes, got $actualSize) — the transfer was truncated or corrupted."
            }
        }
    }
    $sideHash = ''
    $sideParts = @()
    if (Test-Path "$file.sha256") {
        $sideParts = @(((Get-Content "$file.sha256" -Raw) -split '\s+' | Where-Object { $_ }))
        if ($sideParts.Count -gt 0) { $sideHash = $sideParts[0] }
        if ($sideParts.Count -gt 1 -and $sideParts[1] -ne $asset -and $sideParts[1] -ne "*$asset") {
            Exit-With 4 "checksum sidecar names '$($sideParts[1])' but '$asset' was downloaded — refusing to install."
        }
    }
    if (-not $mfHash -and -not $sideHash) {
        Exit-With 4 "no checksum available for $ctx (missing .sha256 and manifest sha256). Refusing to install unverified artifacts. See docs/RELEASES.md."
    }
    if ($mfHash -and -not (Test-IsSha256Hex $mfHash)) {
        Exit-With 4 "invalid manifest SHA-256 for $ctx — refusing to install unverified artifacts."
    }
    if ($sideHash -and -not (Test-IsSha256Hex $sideHash)) {
        Exit-With 4 "invalid .sha256 sidecar for $ctx — refusing to install unverified artifacts."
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
    # Resolve the manager relative to this shim. POORIA_HOME remains an
    # environment input, but is validated by the PowerShell manager before
    # any managed path is read; it is not interpolated into this command.
    $porCmd = @(
        '@echo off',
        'setlocal',
        '"%~dp0pooriaup.cmd" __por-run %*',
        'exit /b %ERRORLEVEL%'
    ) -join "`r`n"
    Set-Content -Path (Join-Path $bin 'por.cmd') -Value $porCmd -Encoding Ascii

    # Keep %ERRORLEVEL% expansion on a separate line. Expanding it inside a
    # parenthesized CMD block can capture the status before pwsh has run.
    $launcher = @(
        '@echo off',
        'setlocal',
        'set "SCRIPT=%~dp0pooriaup.ps1"',
        'where pwsh >nul 2>nul',
        'if errorlevel 1 goto windows_powershell',
        'pwsh -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*',
        'exit /b %ERRORLEVEL%',
        ':windows_powershell',
        'powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*',
        'exit /b %ERRORLEVEL%'
    ) -join "`r`n"
    Set-Content -Path (Join-Path $bin 'pooriaup.cmd') -Value $launcher -Encoding Ascii

    # component shims
    $compRoot = Join-Path $PoriaHome 'components'
    if (Test-Path $compRoot) {
        foreach ($cdir in Get-ChildItem -Path $compRoot -Directory -ErrorAction SilentlyContinue) {
            foreach ($cb in Get-ChildItem -Path $cdir.FullName -File -ErrorAction SilentlyContinue) {
                if ($cb.Extension -in @('.ps1', '.cmd', '.bat', '.txt', '.md', '.json')) { continue }
                $shim = "@echo off`r`n`"$($cb.FullName)`" %*"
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
    $normalized = $dir.TrimEnd([char]92, [char]47)
    foreach ($part in ($cur -split ';')) {
        if ($part.TrimEnd([char]92, [char]47) -ieq $normalized) { return $false }
    }
    # Append to the original string rather than rebuilding it, preserving
    # empty entries, whitespace, and unrelated user settings exactly.
    if ($cur.EndsWith(';')) { $new = "$cur$dir" } else { $new = "$cur;$dir" }
    if ($cur.Length -eq 0) { $new = $dir }
    [Environment]::SetEnvironmentVariable('Path', $new, 'User')
    if (-not (($env:Path -split ';') | Where-Object { $_.TrimEnd([char]92, [char]47) -ieq $normalized })) {
        $env:Path = "$env:Path;$dir"
    }
    return $true
}
function Remove-UserPath([string]$dir) {
    $cur = Get-UserPath
    if (-not $cur) { return }
    $normalized = $dir.TrimEnd([char]92, [char]47)
    $kept = @(); $removed = $false
    foreach ($part in ($cur -split ';')) {
        if ($part.TrimEnd([char]92, [char]47) -ieq $normalized) { $removed = $true }
        else { $kept += $part }
    }
    if ($removed) { [Environment]::SetEnvironmentVariable('Path', ($kept -join ';'), 'User') }
}
function Test-PathHasHomeBin {
    $bin = (Join-Path $PoriaHome 'bin').TrimEnd('\', '/')
    $processPath = if ($env:Path) { $env:Path } else { '' }
    $userPath = Get-UserPath
    if (-not $userPath) { $userPath = '' }
    $entries = @(($processPath -split ';') + ($userPath -split ';'))
    return [bool](@($entries | Where-Object { $_ -and ($_.TrimEnd([char]92, [char]47) -ieq $bin) }).Count -gt 0)
}

# --------------------------------------------------------- source builds
# pooria-language/Makefile builds with -std=c11 and runs
# `$(PYTHON) tools/embed.py`. Verify tool versions and C11 capability before
# invoking make; the probe is compile-only (never executed).
function Select-BuildTools {
    $makeCmd = ''
    if (Test-HasCmd make) { $makeCmd = (Get-Command make).Source }
    elseif (Test-HasCmd mingw32-make) { $makeCmd = (Get-Command mingw32-make).Source }
    else { Exit-With 8 'building from source requires make and a C compiler. Install MSYS2 UCRT64 (mingw-w64-ucrt-x86_64-gcc, mingw-w64-ucrt-x86_64-make, mingw-w64-ucrt-x86_64-python) and put C:\msys64\ucrt64\bin on PATH.' }

    $pyCmd = ''
    if ($env:PYTHON) {
        if (-not (Test-HasCmd $env:PYTHON)) { Exit-With 8 "PYTHON is set to '$env:PYTHON' but that command was not found (need Python 3 for tools/embed.py)." }
        $pyCmd = (Get-Command $env:PYTHON).Source
    } elseif (Test-HasCmd python3) { $pyCmd = (Get-Command python3).Source }
    elseif (Test-HasCmd python) { $pyCmd = (Get-Command python).Source }
    else { Exit-With 8 'building from source requires Python 3 (tools/embed.py generates src/stdlib_gen.c). Install MSYS2 UCRT64 Python and put it on PATH.' }
    $pyVer = & $pyCmd -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>$null
    if ($LASTEXITCODE -ne 0 -or "$pyVer" -notmatch '^3\.') {
        Exit-With 8 "found Python '$pyVer' at $pyCmd, but Python 3 is required to build POORIA."
    }

    $candidates = @()
    if ($env:CC) {
        if (-not (Test-HasCmd $env:CC)) { Exit-With 8 "CC is set to '$env:CC' but that compiler was not found." }
        $candidates += $env:CC
    } else { $candidates += @('gcc', 'cc', 'clang') }
    $ccCmd = ''; $ccDesc = ''; $reasons = ''
    foreach ($c in $candidates) {
        if (-not (Test-HasCmd $c)) { continue }
        $bin = (Get-Command $c).Source
        $verOut = ((& $bin --version 2>&1 | Select-Object -First 1) -join ' ')
        if ("$verOut" -notmatch '(\d+)\.(\d+)') {
            $reasons += "; $c`: could not parse compiler version ('$verOut')"
            continue
        }
        $major = [int]$Matches[1]; $minor = [int]$Matches[2]
        $min = 0; $name = 'C compiler'
        if ("$verOut" -match 'gcc|GCC|MinGW') { $min = $MinGccMajor; $name = 'GCC' }
        elseif ("$verOut" -match 'clang|Clang') { $min = $MinClangMajor; $name = 'Clang' }
        if ($major -lt $min) {
            $reasons += "; $name $major.$minor is too old (need >= $min.0 for C11 builds)"
            continue
        }
        $ccCmd = $bin; $ccDesc = "$name $major.$minor ($bin)"
        break
    }
    if (-not $ccCmd) {
        Exit-With 8 "no compatible C11 compiler found (need GCC >= $MinGccMajor or Clang >= $MinClangMajor).$reasons Install MSYS2 UCRT64: pacman -S mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-make mingw-w64-ucrt-x86_64-python"
    }

    $probe = Join-Path ([System.IO.Path]::GetTempPath()) "pooria-cc-$PID"
    Set-Content "$probe.c" '#include <stdint.h>
#include <stdatomic.h>
int pooria_probe(void) { return (int)sizeof(uint64_t); }' -Encoding Ascii
    & $ccCmd '-std=c11' -c "$probe.c" -o "$probe.o" 2>&1 | Out-Null
    $probeRc = $LASTEXITCODE
    Remove-Item "$probe.c", "$probe.o" -Force -ErrorAction SilentlyContinue
    if ($probeRc -ne 0) {
        Exit-With 8 "compiler '$ccDesc' cannot compile POORIA's C11 sources (stdint.h/stdatomic.h) — install a newer GCC/Clang from MSYS2 UCRT64 or set CC."
    }
    Write-Info "build tools: $ccDesc, Python $pyVer ($pyCmd), $makeCmd"
    return @{ Make = $makeCmd; Python = $pyCmd; CC = $ccCmd }
}

function Invoke-SourceBuild([string]$ref, [string]$stage) {
    if (-not (Test-SafeRef $ref)) { Exit-With 2 "unsafe source ref '$ref'" }
    if (-not (Test-SafeRepoSlug $SourceRepo)) { Exit-With 2 "unsafe source repository '$SourceRepo'" }
    if (-not $SourceSha256) {
        Exit-With 4 'remote source archive is not checksum-verified — set POORIA_SOURCE_SHA256 to its expected SHA-256, or use a prebuilt release with --no-build'
    }
    if (-not (Test-IsSha256Hex $SourceSha256)) {
        Exit-With 2 'POORIA_SOURCE_SHA256 must be a 64-character hexadecimal digest'
    }
    $tools = Select-BuildTools
    $makeCmd = $tools.Make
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
    Assert-Sha256 $srcTar $SourceSha256 "source archive $SourceRepo@$ref"
    $srcRoot = Join-Path $stage '.src'
    New-Item -ItemType Directory -Path $srcRoot -Force | Out-Null
    $srcTop = Get-ValidatedArchiveTop $srcTar
    & tar.exe -xzf $srcTar -C $srcRoot 2>$null
    if ($LASTEXITCODE -ne 0) { Exit-With 4 'source archive extraction failed' }
    Remove-Item $srcTar -Force
    $srcDir = Join-Path $srcRoot $srcTop
    if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) { Exit-With 4 'source archive layout unexpected' }
    $srcItem = Get-Item -LiteralPath $srcDir -Force
    if ($srcItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { Exit-With 4 'source archive top-level directory is a link' }
    if (-not (Test-Path (Join-Path $srcDir 'Makefile'))) { Exit-With 4 "downloaded source has no Makefile: $srcDir" }
    $buildLog = Join-Path $stage 'build.log'
    Push-Location $srcDir
    try {
        & $makeCmd "CC=$($tools.CC)" "PYTHON=$($tools.Python)" *> $buildLog
        $makeRc = $LASTEXITCODE
    } finally { Pop-Location }
    if ($makeRc -ne 0) {
        Write-ErrM 'source build failed — last lines of the build log:'
        Get-Content $buildLog -Tail 20 | ForEach-Object { [Console]::Error.WriteLine($_) }
        Write-ErrM 'recovery: install a compatible C11 toolchain, or use a prebuilt release with: pooriaup install --no-build'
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

function Write-ToolchainIntegrity([string]$dir) {
    $dirItem = Get-Item -LiteralPath $dir -Force -ErrorAction Stop
    if (-not $dirItem.PSIsContainer -or ($dirItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'toolchain directory must be a real directory, not a link'
    }
    $exe = Join-Path $dir 'por.exe'
    $item = Get-Item -LiteralPath $exe -Force -ErrorAction Stop
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'por.exe must be a regular file, not a link'
    }
    $meta = Join-Path $dir '.pooria-integrity'
    $metaItem = Get-Item -LiteralPath $meta -Force -ErrorAction SilentlyContinue
    if ($null -ne $metaItem -and ($metaItem.PSIsContainer -or ($metaItem.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        throw '.pooria-integrity must be a regular file, not a link or directory'
    }
    $hash = Get-Sha256 $exe
    Set-Content -LiteralPath $meta -Value "por=$hash" -Encoding Ascii -ErrorAction Stop
}
function Test-ToolchainIntegrity([string]$dir) {
    $dirItem = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    if ($null -eq $dirItem -or -not $dirItem.PSIsContainer -or ($dirItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Write-ErrM "health check failed: toolchain directory is missing or is a link in $dir"
        return $false
    }
    $exe = Join-Path $dir 'por.exe'
    $meta = Join-Path $dir '.pooria-integrity'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf) -or -not (Test-Path -LiteralPath $meta -PathType Leaf)) {
        Write-ErrM "health check failed: missing por.exe or integrity metadata in $dir"
        return $false
    }
    try {
        $exeItem = Get-Item -LiteralPath $exe -Force -ErrorAction Stop
        $metaItem = Get-Item -LiteralPath $meta -Force -ErrorAction Stop
        if ($exeItem.PSIsContainer -or $metaItem.PSIsContainer -or ($exeItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($metaItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Write-ErrM "health check failed: por.exe or integrity metadata is a link in $dir"
            return $false
        }
        $want = Get-ManifestValue $meta 'por' ''
        if (-not (Test-IsSha256Hex $want)) {
            Write-ErrM "health check failed: invalid por checksum metadata in $dir"
            return $false
        }
        $got = Get-Sha256 $exe
        if ($got -ne $want.ToLowerInvariant()) {
            Write-ErrM "health check failed: por.exe checksum mismatch in $dir; the installed binary was changed"
            return $false
        }
        return $true
    } catch {
        Write-ErrM "health check failed: could not verify por.exe in $dir ($($_.Exception.Message))"
        return $false
    }
}
function Get-ToolchainVersion([string]$dir) {
    if (-not (Test-ToolchainIntegrity $dir)) { return $null }
    $exe = Join-Path $dir 'por.exe'
    try {
        $out = & $exe version 2>&1 | Select-Object -First 1
        if ($LASTEXITCODE -ne 0) { return $null }
        if ($out -match '(\d+\.\d+(\.\d+)?)') { return $Matches[1] }
    } catch { }
    return $null
}
function Test-ToolchainHealth([string]$dir) {
    $exe = Join-Path $dir 'por.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { Write-ErrM "health check failed: no executable 'por.exe' in $dir"; return $false }
    if (-not (Test-ToolchainIntegrity $dir)) { return $false }
    try {
        $out = @(& $exe version 2>&1)
        if ($LASTEXITCODE -ne 0 -or $out.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$out[0])) {
            Write-ErrM "health check failed: 'por version' did not run in $dir"
            return $false
        }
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
        if (-not (Test-ToolchainHealth (Get-VersionDir $final))) {
            Lock-Release
            Exit-With 8 "installed version $final is broken — repair it with: pooriaup repair $final"
        }
        Write-Ok "POORIA $final is already installed"
        if (-not (Get-Active)) {
            Set-Active $final; Push-History $final
            Write-Ok "activated $final"
        }
        # A repeated install is also a repair for missing shims/PATH entries.
        Write-Shims
        if ($modifyPath) { [void](Add-UserPath (Join-Path $PoriaHome 'bin')) }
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
    $healthChecked = $false
    if ($script:ResMode -eq 'source') {
        Write-Step "Building POORIA from source (ref $(if ($ref) { $ref } else { $script:ResRef }))"
        $useRef = if ($ref) { $ref } else { $script:ResRef }
        $topName = Invoke-SourceBuild $useRef $stage
        $stageTop = Join-Path $stage $topName
        try { Write-ToolchainIntegrity $stageTop }
        catch {
            Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
            Lock-Release
            Exit-With 8 "could not record the built por.exe checksum ($($_.Exception.Message))"
        }
        $pv = Get-ToolchainVersion $stageTop
        if ($pv) { $healthChecked = $true } else { $pv = '0.0.0' }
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
            $mVersion = Get-ManifestValue $mf 'version' ''
            $mOS = Get-ManifestValue $mf 'os' ''
            $mArch = Get-ManifestValue $mf 'arch' ''
            $mChannel = Get-ManifestValue $mf 'channel' ''
            if ($mVersion -and $mVersion -ne $script:ResVersion) {
                Exit-With 4 "manifest version '$mVersion' does not match requested version '$($script:ResVersion)'"
            }
            if ($mOS -and $mOS -ne $os) { Exit-With 4 "manifest os '$mOS' does not match host $os" }
            if ($mArch -and $mArch -ne $arch) { Exit-With 4 "manifest arch '$mArch' does not match host $arch" }
            if ($mChannel -and $mChannel -ne $channel) {
                Write-WarnM "manifest declares channel '$mChannel' but '$channel' was requested — use --channel $mChannel for updates of this version"
            }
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

    if ($script:ResMode -eq 'source') {
        # Finish all staged metadata before replacing an existing installation.
        $meta = @(
            "version=$final",
            "source-repo=$SourceRepo",
            "source-ref=$(if ($ref) { $ref } else { $script:ResRef })",
            "source-sha=$(Get-ManifestValue (Join-Path $stageTop '.pooria-source') 'source-sha' 'unknown')",
            "os=$os", "arch=$arch", "channel=$channel",
            "installed-at=$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))",
            'built-from-source=1'
        )
        Set-Content -LiteralPath (Join-Path $stageTop '.pooria-release') -Value $meta -Encoding Ascii -ErrorAction Stop
    }

    try { Write-ToolchainIntegrity $stageTop }
    catch {
        Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
        Lock-Release
        Exit-With 8 "could not record the staged por.exe checksum ($($_.Exception.Message))"
    }

    Write-Step 'Health check'
    # Get-ToolchainVersion already performed a verified version run for a
    # valid source build. Do not execute por.exe a second time just to repeat
    # that same health check; all other paths still require the health gate.
    if (($script:ResMode -ne 'source' -or -not $healthChecked) -and -not (Test-ToolchainHealth $stageTop)) {
        Write-ErrM 'installation aborted — the staged toolchain failed its health check'
        Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
        Lock-Release
        exit 8
    }

    $dest = Get-VersionDir $final
    $backup = ''
    if (Test-Path -LiteralPath $dest) {
        $oldItem = Get-Item -LiteralPath $dest -Force
        if (-not $oldItem.PSIsContainer -or ($oldItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
            Lock-Release
            Exit-With 1 "version destination $dest is not a real directory; refusing to replace it"
        }
        if (-not $reinstall) {
            Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
            Lock-Release
            Exit-With 1 "version $final already exists (use --reinstall)"
        }
        $backup = "$dest.previous.$PID"
        $backupN = 0
        while (Test-Path -LiteralPath $backup) {
            $backupN++
            $backup = "$dest.previous.$PID.$backupN"
        }
        try { Move-Item -LiteralPath $dest -Destination $backup -ErrorAction Stop }
        catch {
            Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
            Lock-Release
            Exit-With 1 "cannot preserve existing version $final before reinstall ($($_.Exception.Message))"
        }
    }
    try {
        New-Item -ItemType Directory -Path (Split-Path $dest) -Force -ErrorAction Stop | Out-Null
        Move-Item -LiteralPath $stageTop -Destination $dest -ErrorAction Stop
    } catch {
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            try { Move-Item -LiteralPath $backup -Destination $dest -ErrorAction Stop }
            catch { Write-WarnM "could not restore previous version from $backup; it is preserved there" }
        }
        Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
        Lock-Release
        Exit-With 1 "cannot move toolchain into $dest; previous version was restored when possible ($($_.Exception.Message))"
    }
    if ($backup) {
        try { Remove-Item -Recurse -Force -LiteralPath $backup -ErrorAction Stop }
        catch { Write-WarnM "could not remove backup $backup; remove it manually after verifying the reinstall" }
    }
    Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue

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
            Write-Shims
            if ($modifyPath) { [void](Add-UserPath (Join-Path $PoriaHome 'bin')) }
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
    Lock-Acquire
    if (-not (Test-Installed $target)) {
        Lock-Release
        Exit-With 7 "version $target is not installed (see: pooriaup list)"
    }
    if (-not (Test-ToolchainHealth (Get-VersionDir $target))) {
        Lock-Release
        Exit-With 1 "cannot activate broken version $target — repair it first: pooriaup repair $target"
    }
    Set-Active $target
    Push-History $target
    Write-Shims
    Lock-Release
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

# ---------------------------------------------------------------- repair
function Invoke-Repair([string]$target, [bool]$modifyPath) {
    $os = Get-HostOs; $arch = Get-HostArch
    Assert-SupportedPlatform
    Initialize-Home
    if ($target) {
        $target = Normalize-Version $target
        if (-not (Test-Installed $target)) {
            Exit-With 7 "version $target is not installed — use: pooriaup install $target"
        }
    } else {
        $target = Get-Active
        if (-not $target) { Exit-With 7 'no active version to repair — run: pooriaup install' }
    }
    $channel = Get-Setting 'channel' 'stable'
    Write-Info "repairing POORIA $target from verified artifacts"
    Invoke-Install $target $channel $os $arch $false '' $true $modifyPath ''
    Write-Ok "repair complete: $target"
}

# -------------------------------------------------------------- uninstall
function Remove-Version([string]$ver) {
    $d = Get-VersionDir $ver
    if (Test-Path -LiteralPath $d) {
        $item = Get-Item -LiteralPath $d -Force -ErrorAction Stop
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Exit-With 1 "refusing to remove unsafe version path $d"
        }
        try { Remove-Item -Recurse -Force -LiteralPath $d -ErrorAction Stop }
        catch { Exit-With 1 "could not remove version $ver at $d ($($_.Exception.Message)). Check permissions and retry." }
    }
}
function Get-NewestInstalled {
    $best = ''
    $vroot = Join-Path $PoriaHome 'versions'
    if (Test-Path $vroot) {
        foreach ($d in Get-ChildItem $vroot -Directory -ErrorAction SilentlyContinue) {
            if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if (-not (Test-Installed $d.Name)) { continue }
            if (-not (Test-ToolchainHealth $d.FullName 2>$null)) { continue }
            if (-not $best -or (Test-SemverGt $d.Name $best)) { $best = $d.Name }
        }
    }
    return $best
}
function Invoke-Purge([bool]$modifyPath) {
    $releaseLock = -not $script:Locked
    if ($releaseLock) { Lock-Acquire }
    try {
        # PATH is user state, not part of the locked toolchain tree; change it
        # only after ownership of the operation lock has been established.
        if ($modifyPath) { Remove-UserPath (Join-Path $PoriaHome 'bin') }
        foreach ($d in 'versions', 'bin', 'staging', 'cache', 'components', 'history', 'log') {
            $p = Join-Path $PoriaHome $d
            if (Test-Path -LiteralPath $p) { Remove-Item -Recurse -Force -LiteralPath $p -ErrorAction Stop }
        }
        foreach ($f in 'settings.conf', 'active') {
            $p = Join-Path $PoriaHome $f
            if (Test-Path -LiteralPath $p) { Remove-Item -Force -LiteralPath $p -ErrorAction Stop }
        }
    } catch {
        Exit-With 1 "POORIA cleanup incomplete at $PoriaHome ($($_.Exception.Message)). Check permissions and retry: pooriaup uninstall --all --purge"
    } finally {
        if ($releaseLock) { Lock-Release }
    }
    if ($modifyPath) { Write-Ok "POORIA fully removed from $PoriaHome (PATH entries cleaned)" }
    else { Write-Ok "POORIA fully removed from $PoriaHome (PATH left unchanged)" }
}
function Invoke-Uninstall([string[]]$rest) {
    $target = ''; $all = $false; $purge = $false; $modifyPath = $true; $force = $false
    foreach ($a in $rest) {
        if ($a -match '^--?all$') { $all = $true }
        elseif ($a -match '^--?purge$') { $purge = $true }
        elseif ($a -match '^--?no-modify-path$') { $modifyPath = $false }
        elseif ($a -match '^--?force$') { $force = $true }
        elseif ($a -match '^-') { Exit-With 2 "uninstall: unknown option $a" }
        else { $target = $a }
    }
    Initialize-Home
    if ($purge -and -not $target -and -not $all) { Invoke-Purge $modifyPath; return }
    Lock-Acquire
    if ($all) {
        if ($purge) {
            Invoke-Purge $modifyPath
            Lock-Release
            return
        }
        if ($modifyPath) { Remove-UserPath (Join-Path $PoriaHome 'bin') }
        $vroot = Join-Path $PoriaHome 'versions'
        if (Test-Path -LiteralPath $vroot) {
            foreach ($d in Get-ChildItem -LiteralPath $vroot -Directory) { Remove-Version $d.Name }
        }
        $activeFile = Join-Path $PoriaHome 'active'
        if (Test-Path -LiteralPath $activeFile) { Remove-Item -Force -LiteralPath $activeFile -ErrorAction Stop }
        Write-Ok 'all POORIA versions removed (pooriaup itself kept — use --purge for a full cleanup)'
        Lock-Release
        return
    }
    if (-not $target) { Lock-Release; Exit-With 2 'usage: pooriaup uninstall <version>|--all [--purge]' }
    $target = Normalize-Version $target
    if (-not (Test-Installed $target)) {
        $d = Get-VersionDir $target
        $item = $null
        if (Test-Path -LiteralPath $d) { $item = Get-Item -LiteralPath $d -Force -ErrorAction Stop }
        if (-not $force -or $null -eq $item -or -not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Lock-Release
            Exit-With 7 "version $target is not installed (use --force only to remove an incomplete directory)"
        }
    }
    Remove-Version $target
    $active = Get-Active
    if ($active -eq $target) {
        $next = Get-NewestInstalled
        if ($next -and (Test-ToolchainHealth (Get-VersionDir $next))) {
            Set-Active $next; Write-Shims; Write-Ok "active version removed — switched to $next"
        } else {
            $activeFile = Join-Path $PoriaHome 'active'
            if (Test-Path -LiteralPath $activeFile) { Remove-Item -Force -LiteralPath $activeFile -ErrorAction Stop }
            if ($next) { Write-WarnM "remaining version $next failed its health check — run: pooriaup repair $next" }
            else { Write-WarnM 'no versions left — POORIA is no longer active (reinstall with: pooriaup install)' }
        }
    }
    Write-Ok "uninstalled $target"
    Lock-Release
}

# ------------------------------------------------------------- components
function Install-Components([string]$csv, [string]$ver, [string]$channel) {
    if (-not $csv) { return }
    Assert-SafeVersion $ver
    $os = Get-HostOs; $arch = Get-HostArch
    $release = Join-Path (Get-VersionDir $ver) '.pooria-release'
    $repo = Get-ManifestValue $release 'repo' $MirrorRepo
    $tag = Get-ManifestValue $release 'tag' $ver
    if (-not (Test-SafeRepoSlug $repo) -or -not (Test-SafeVersion $tag)) {
        Exit-With 4 "unsafe repository or release metadata for POORIA $ver — refusing component download"
    }
    $mf = Join-Path (Get-VersionDir $ver) '.manifest'
    if (Test-Path -LiteralPath $mf) {
        $mfItem = Get-Item -LiteralPath $mf -Force -ErrorAction Stop
        if ($mfItem.PSIsContainer -or ($mfItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Exit-With 4 "refusing unsafe component manifest: $mf"
        }
    }
    if (-not (Test-Path -LiteralPath $mf)) {
        $base = Get-DistBase
        $mfPath = Join-Path (Get-VersionDir $ver) '.manifest'
        if ($base) {
            $t = Get-DistText $base (Get-ManifestName $ver $os $arch)
            if ($t) { Set-Content $mfPath $t -Encoding UTF8 } else { $mf = '' }
        } else {
            try {
                Invoke-Download "$GitHub/$repo/releases/download/$tag/$(Get-ManifestName $ver $os $arch)" $mfPath
                $mf = $mfPath
            } catch { $mf = '' }
        }
    }
    $pend = @((Get-Setting 'components.pending' '') -split ',' | Where-Object { $_ })
    foreach ($c in ($csv -split ',' | Where-Object { $_ })) {
        Assert-SafeComponentName $c
        $state = Get-ManifestValue $mf "component.$c" ''
        if ($state -eq 'available') {
            $asset = Get-ManifestValue $mf "component.$c.asset" ''
            Assert-SafeAssetName $asset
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
            if (Test-Path -LiteralPath $dest) {
                $destItem = Get-Item -LiteralPath $dest -Force -ErrorAction Stop
                if (-not $destItem.PSIsContainer -or ($destItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    Exit-With 1 "refusing unsafe component destination: $dest"
                }
            } else {
                New-Item -ItemType Directory -Path $dest -Force | Out-Null
            }
            try {
                Get-ChildItem -LiteralPath (Join-Path (Join-Path $stage 'x') $top) | ForEach-Object { Move-Item -LiteralPath $_.FullName -Destination $dest -Force -ErrorAction Stop }
            } catch {
                Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
                Exit-With 1 "could not move all files for component '$c' ($($_.Exception.Message))"
            }
            Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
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
            Assert-SafeComponentName $n
            $active = Get-Active
            if (-not $active) { Exit-With 7 'no active version — run: pooriaup install' }
            Lock-Acquire
            Install-Components $n $active (Get-Setting 'channel' 'stable')
            Lock-Release
        }
        'uninstall' {
            $n = if ($rest.Count -gt 1) { $rest[1] } else { '' }
            if (-not $n) { Exit-With 2 'usage: pooriaup component uninstall <name>' }
            Assert-SafeComponentName $n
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
        if ($ownerPid) { $alive = Test-ProcessAlive $ownerPid }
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
    T 'extra semver components rejected' 'False' "$(Test-Semver '1.2.3.4')"
    T 'empty prerelease rejected' 'False' "$(Test-Semver '1.2.3-')"
    T 'repository slug accepted' 'True' "$(Test-SafeRepoSlug 'xpoorib/pooria-language')"
    T 'component traversal rejected' 'False' "$(Test-SafeComponentName '../../x')"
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
  repair [version]      Reinstall a broken version from verified artifacts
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
  POORIA_SOURCE_SHA256   Required SHA-256 for a remote codeload source archive
  POORIA_DOWNLOAD_TIMEOUT Download ceiling in seconds (default: 600)
  POORIA_CODELOAD        Source archive base URL (default: codeload.github.com)
'@
}

# ------------------------------------------------------------------ main
function Main([string[]]$argv) {
    # Internal entry point used by bin/por.cmd. It deliberately runs before
    # global option parsing so tool arguments are never interpreted as
    # pooriaup options. Health checking verifies the active binary first.
    if ($argv.Count -gt 0 -and $argv[0] -eq '__por-run') {
        Assert-SafeHome
        $active = Get-Active
        if (-not $active) { Write-ErrM 'pooriaup: no safe active POORIA version'; exit 127 }
        $dir = Get-VersionDir $active
        if (-not (Test-ToolchainIntegrity $dir)) {
            Write-ErrM "pooriaup: active version '$active' is missing, changed, or broken; run: pooriaup repair $active"
            exit 127
        }
        $toolArgs = @()
        if ($argv.Count -gt 1) { $toolArgs = @($argv[1..($argv.Count - 1)]) }
        try {
            & (Join-Path $dir 'por.exe') @toolArgs
            $toolRc = $LASTEXITCODE
        } catch {
            Write-ErrM "pooriaup: could not execute the verified active toolchain: $($_.Exception.Message)"
            exit 127
        }
        if ($null -eq $toolRc) { $toolRc = 1 }
        exit $toolRc
    }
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

    if ($purge -and $cmd -ne 'uninstall') {
        Exit-With 2 '--purge requires the uninstall command; refusing to ignore it'
    }
    if ($DownloadTimeoutSeconds -notmatch '^[0-9]{1,9}$') {
        Exit-With 2 'POORIA_DOWNLOAD_TIMEOUT must be a positive integer number of seconds'
    }
    if ([int]$DownloadTimeoutSeconds -le 0) {
        Exit-With 2 'POORIA_DOWNLOAD_TIMEOUT must be greater than zero'
    }
    if ($ManifestPin -and -not (Test-IsSha256Hex $ManifestPin)) {
        Exit-With 2 'POORIA_MANIFEST_SHA256 must be a 64-character hexadecimal digest'
    }
    if ($SourceSha256 -and -not (Test-IsSha256Hex $SourceSha256)) {
        Exit-With 2 'POORIA_SOURCE_SHA256 must be a 64-character hexadecimal digest'
    }
    if (-not (Test-SafeRepoSlug $SourceRepo)) { Exit-With 2 "unsafe POORIA_SOURCE_REPO '$SourceRepo'" }
    if (-not (Test-SafeRepoSlug $MirrorRepo)) { Exit-With 2 "unsafe POORIA_MIRROR_REPO '$MirrorRepo'" }
    if ($ref -and -not (Test-SafeRef $ref)) { Exit-With 2 "unsafe source ref '$ref'" }
    if ($dist) { $script:DistBase = $dist; $script:DistBaseMemo = $null }
    if ($offline) { $script:Offline = $offline; $script:DistBaseMemo = $null }
    if ($fs) { $script:FromSourceEnv = $true }
    if ($nb) { $script:NoBuildEnv = $true }
    $needsHome = $cmd -notin @('help', 'version', 'selftest')
    if ($needsHome) { Assert-SafeHome }
    if (-not $chGiven -and $needsHome) { $ch = Get-Setting 'channel' 'stable' }
    if ($needsHome) { Assert-SafeChannel $ch }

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
            if (-not $mp) { $u += '--no-modify-path' }
            Invoke-Update $u
        }
        'list' { Invoke-List }
        'ls' { Invoke-List }
        'use' {
            if ($positional.Count -eq 0) { Exit-With 2 'usage: pooriaup use <version>' }
            Invoke-Use $positional[0]
        }
        'rollback' { Invoke-Rollback }
        'repair' {
            $target = if ($positional.Count -gt 0) { $positional[0] } else { '' }
            Invoke-Repair $target $mp
        }
        'uninstall' {
            $u = @($positional)
            foreach ($f in $rest) { if ($f -match '^--?(all|purge|force|no-modify-path)$') { $u += $f } }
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
