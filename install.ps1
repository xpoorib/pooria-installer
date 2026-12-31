# install.ps1 — official POORIA installer for Windows.
#
#   powershell -ExecutionPolicy Bypass -File install.ps1
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Channel prerelease
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Offline .\pooria-0.1.0-offline-windows-x86_64.tar.gz
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall -Purge
#
# The manager is never executed until its SHA-256 sidecar has been verified.
# Downloads are published atomically and offline archives are checked before
# extraction. No administrator rights are required.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$InstallerVersion = '0.1.0'
$PoriaHome = if ($env:POORIA_HOME) { $env:POORIA_HOME } else { Join-Path $env:USERPROFILE '.pooria' }
$DistBase = $env:POORIA_DIST_BASE
$Offline = $env:POORIA_OFFLINE
$ManagerUrl = $env:POORIA_MANAGER_URL
$DownloadTimeoutSeconds = if ($env:POORIA_DOWNLOAD_TIMEOUT) { $env:POORIA_DOWNLOAD_TIMEOUT } else { 600 }
$script:PathCleanupFailed = $false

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
  -NoModifyPath                Do not touch the user PATH or PowerShell profiles
  -DryRun                      Show what would be done, change nothing, use no network
  -Uninstall                   Remove installed versions and clean PATH entries
  -Purge                       With -Uninstall, also remove all POORIA data
  -Help                        Show help

--channel style flags are accepted too. A manager without a valid
pooriaup.ps1.sha256 sidecar is refused rather than executed.

ENVIRONMENT
  POORIA_SOURCE_SHA256   Required SHA-256 for a remote codeload source archive
  POORIA_DOWNLOAD_TIMEOUT Download ceiling in seconds (default: 600)
'@
}

# ------------------------------------------------------------------ options
$opt = @{
    Version = ''; Channel = ''; Dist = ''; Offline = ''; Ref = ''
    Comps = ''; Prefix = ''; Manager = ''
    FS = $false; NB = $false; MP = $true; Dry = $false
    Uninstall = $false; Purge = $false
}

$argv = @($args)
$ValueFlags = @('version', 'channel', 'distbase', 'offline', 'ref',
                'components', 'prefix', 'managerurl')
for ($i = 0; $i -lt $argv.Count; $i++) {
    $a = [string]$argv[$i]
    $inline = $null
    $eq = $a.IndexOf('=')
    if ($a.Length -gt 1 -and $a[0] -eq '-' -and $eq -gt 0) {
        $inline = $a.Substring($eq + 1)
        $a = $a.Substring(0, $eq)
    }
    $flag = ($a -replace '-', '').ToLowerInvariant()

    if ($ValueFlags -contains $flag) {
        $val = $inline
        if ($null -eq $val) {
            if ($i + 1 -ge $argv.Count) { Write-ErrM "missing value for option $a"; exit 2 }
            $i++
            $val = [string]$argv[$i]
        }
        switch ($flag) {
            'version'    { $opt.Version = $val }
            'channel'    { $opt.Channel = $val }
            'distbase'   { $opt.Dist = $val }
            'offline'    { $opt.Offline = $val }
            'ref'        { $opt.Ref = $val }
            'components' { $opt.Comps = $val }
            'prefix'     { $opt.Prefix = $val }
            'managerurl' { $opt.Manager = $val }
        }
        continue
    }

    if ($flag -eq 'fromsource')    { $opt.FS = $true;  continue }
    if ($flag -eq 'nobuild')       { $opt.NB = $true;  continue }
    if ($flag -eq 'nomodifypath')  { $opt.MP = $false; continue }
    if ($flag -eq 'dryrun')        { $opt.Dry = $true; continue }
    if ($flag -eq 'uninstall')     { $opt.Uninstall = $true; continue }
    if ($flag -eq 'purge')         { $opt.Purge = $true; continue }
    if ($flag -eq 'help' -or $flag -eq 'h') { Show-Help; exit 0 }

    Write-ErrM "unknown option: $a (see: install.ps1 -Help)"
    exit 2
}

if ($opt.Prefix) { $PoriaHome = $opt.Prefix }
if ($opt.Dist) { $DistBase = $opt.Dist }
if ($opt.Offline) { $Offline = $opt.Offline }
if ($opt.Manager) { $ManagerUrl = $opt.Manager }
if ($opt.Purge -and -not $opt.Uninstall) {
    Exit-With 2 '-Purge requires -Uninstall; refusing to silently install or delete data.'
}
if ($opt.Channel -and $opt.Channel -notin @('stable', 'prerelease')) {
    Exit-With 2 "invalid channel '$($opt.Channel)' — expected 'stable' or 'prerelease'"
}
if ($DownloadTimeoutSeconds -notmatch '^[0-9]{1,9}$') {
    Exit-With 2 'POORIA_DOWNLOAD_TIMEOUT must be a positive integer number of seconds'
}
if ([int]$DownloadTimeoutSeconds -le 0) {
    Exit-With 2 'POORIA_DOWNLOAD_TIMEOUT must be greater than zero'
}
if ($env:POORIA_MANIFEST_SHA256 -and $env:POORIA_MANIFEST_SHA256 -notmatch '^[0-9a-fA-F]{64}$') {
    Exit-With 2 'POORIA_MANIFEST_SHA256 must be a 64-character hexadecimal digest'
}
if ($env:POORIA_SOURCE_SHA256 -and $env:POORIA_SOURCE_SHA256 -notmatch '^[0-9a-fA-F]{64}$') {
    Exit-With 2 'POORIA_SOURCE_SHA256 must be a 64-character hexadecimal digest'
}

# ---------------------------------------------------------------- platform
if ($env:OS -ne 'Windows_NT') {
    Exit-With 1 'this is the Windows installer — on Linux/macOS run install.sh instead.'
}
# Prefer the architecture seen by 64-bit Windows when a 32-bit PowerShell
# process is running; PROCESSOR_ARCHITECTURE alone would incorrectly say x86.
$arch = $env:PROCESSOR_ARCHITEW6432
if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
if ($arch -notin @('AMD64', 'x86_64', 'amd64')) {
    Exit-With 1 "unsupported CPU architecture: $arch — the supported platform is windows-x86_64."
}

# ------------------------------------------------------------- path safety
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
            Exit-With 1 "refusing to use '$PoriaHome' as POORIA_HOME: it is a system or user profile directory. Choose a dedicated subdirectory."
        }
    }
    if (Test-Path -LiteralPath $full) {
        $item = Get-Item -LiteralPath $full -Force
        if (-not $item.PSIsContainer) { Exit-With 1 "POORIA_HOME exists but is not a directory: $PoriaHome" }
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            Exit-With 1 "refusing symlink/junction POORIA_HOME '$PoriaHome'; choose a real directory."
        }
    }
    $script:PoriaHome = $full
    $env:POORIA_HOME = $full
}
Assert-SafeHome

function ConvertTo-LocalPath([string]$url) {
    if ($url -match '^file://') {
        try { return ([System.Uri]$url).LocalPath }
        catch { return $url.Substring(7) }
    }
    return $url
}
function Get-Sha256([string]$file) { (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower() }
function Test-IsSha256Hex([string]$s) { return ($s -match '^[0-9a-fA-F]{64}$') }
function Get-DistUrl([string]$base, [string]$name) {
    if ($base -match '^https?://' -or $base -match '^file://') { return "$base/$name" }
    return Join-Path $base $name
}

# Atomic download: a failed or empty transfer never replaces the destination.
function Invoke-Download([string]$url, [string]$dest) {
    $part = "$dest.part.$PID"
    if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
    try {
        if ($url -match '^file://') {
            $source = ConvertTo-LocalPath $url
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "local file not found: $source" }
            Copy-Item -LiteralPath $source $part -Force
        } elseif ($url -notmatch '^https?://') {
            if (-not (Test-Path -LiteralPath $url -PathType Leaf)) { throw "local file not found: $url" }
            Copy-Item -LiteralPath $url $part -Force
        } elseif (Test-HasCmd curl.exe) {
            & curl.exe -fL --retry 3 --retry-delay 1 --connect-timeout 10 `
                --max-time $DownloadTimeoutSeconds --speed-limit 1024 --speed-time 60 `
                -sS -A "pooria-installer/$InstallerVersion" -o $part $url
            if ($LASTEXITCODE -ne 0) { throw "download failed (curl exit $LASTEXITCODE): $url" }
        } else {
            Invoke-WebRequest -Uri $url -OutFile $part -UseBasicParsing `
                -UserAgent "pooria-installer/$InstallerVersion" -TimeoutSec $DownloadTimeoutSeconds
        }
        if (-not (Test-Path -LiteralPath $part -PathType Leaf) -or (Get-Item -LiteralPath $part).Length -eq 0) {
            throw "download produced an empty or incomplete file: $url"
        }
        if (Test-Path -LiteralPath $dest -PathType Container) { throw "download destination is a directory: $dest" }
        Move-Item -Force -LiteralPath $part -Destination $dest
    } catch {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        throw
    }
}

# --------------------------------------------------------- manager integrity
# Return an error string, or an empty string when the manager is verified.
# This lets uninstall refuse a tampered persisted manager without exiting the
# whole cleanup operation.
function Get-ManagerVerificationError([string]$mgr, [string]$sum) {
    try {
        if (-not (Test-Path -LiteralPath $mgr -PathType Leaf)) { return "manager script is missing: $mgr" }
        $mgrItem = Get-Item -LiteralPath $mgr -Force -ErrorAction Stop
        if ($mgrItem.PSIsContainer -or ($mgrItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return "manager script is not a regular file: $mgr"
        }
        if ($mgrItem.Length -eq 0) { return "manager script is empty: $mgr" }
        $binItem = Get-Item -LiteralPath (Split-Path $mgr -Parent) -Force -ErrorAction Stop
        if (-not $binItem.PSIsContainer -or ($binItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return "manager directory is not a real directory: $mgr"
        }
        if (-not (Test-Path -LiteralPath $sum -PathType Leaf)) {
            return "no SHA-256 checksum published for pooriaup.ps1 — refusing to execute unverified code. Use an official release/offline bundle or provide $sum."
        }
        $sumItem = Get-Item -LiteralPath $sum -Force -ErrorAction Stop
        if ($sumItem.PSIsContainer -or ($sumItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return "manager checksum sidecar is not a regular file: $sum"
        }
        $lines = @(Get-Content -LiteralPath $sum | Where-Object { $_.Trim() })
        if ($lines.Count -ne 1) { return "invalid pooriaup.ps1.sha256 sidecar: expected one checksum line" }
        $parts = @($lines[0] -split '\s+' | Where-Object { $_ })
        if ($parts.Count -eq 0 -or $parts.Count -gt 2 -or -not (Test-IsSha256Hex ($parts[0]))) { return 'invalid SHA-256 in pooriaup.ps1.sha256' }
        if ($parts.Count -eq 2) {
            $named = $parts[1].TrimStart('*')
            if ($named -ne 'pooriaup.ps1') { return "checksum sidecar names '$($parts[1])' instead of pooriaup.ps1" }
        }
        $want = $parts[0].ToLowerInvariant()
        $got = Get-Sha256 $mgr
        if ($got -ne $want) { return "pooriaup.ps1 checksum mismatch (expected $want, got $got) — refusing to run it" }
        return ''
    } catch { return "could not verify pooriaup.ps1 ($($_.Exception.Message))" }
}

# Delete a managed path without traversing reparse points. In particular, a
# junction below POORIA_HOME must not cause deletion outside that home.
function Remove-DirectPath([string]$path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }
    $isLink = [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    $isDirectory = $item.PSIsContainer -or [System.IO.Directory]::Exists($path)
    if ($isLink) {
        if ($isDirectory) { [System.IO.Directory]::Delete($path) }
        else { [System.IO.File]::Delete($path) }
        return
    }
    if ($isDirectory) {
        foreach ($child in @(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop)) {
            Remove-DirectPath (Join-Path $path $child.Name)
        }
        [System.IO.Directory]::Delete($path)
    } else {
        [System.IO.File]::Delete($path)
    }
}

function Clean-InstallBin([string]$bin, [bool]$keepLauncher) {
    $item = Get-Item -LiteralPath $bin -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }
    $binIsDirectory = $item.PSIsContainer -or [System.IO.Directory]::Exists($bin)
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $binIsDirectory) {
        Remove-DirectPath $bin
        return
    }
    $managerItem = Get-Item -LiteralPath (Join-Path $bin 'pooriaup.ps1') -Force -ErrorAction SilentlyContinue
    $keepManagerFiles = $null -ne $managerItem -and -not $managerItem.PSIsContainer -and -not ($managerItem.Attributes -band [IO.FileAttributes]::ReparsePoint)
    foreach ($child in @(Get-ChildItem -LiteralPath $bin -Force -ErrorAction Stop)) {
        $name = $child.Name
        $isManagerFile = $name -in @('pooriaup.ps1', 'pooriaup.ps1.sha256')
        $isLauncher = $name -eq 'pooriaup.cmd' -and $keepLauncher
        if ($isManagerFile -or $isLauncher) {
            if (-not $keepManagerFiles) {
                Remove-DirectPath (Join-Path $bin $name)
                continue
            }
            $childItem = Get-Item -LiteralPath (Join-Path $bin $name) -Force -ErrorAction SilentlyContinue
            # Preserve regular files for recovery, even if verification failed.
            # Never preserve a link or directory at an executable path.
            if ($null -eq $childItem -or $childItem.PSIsContainer -or ($childItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Remove-DirectPath (Join-Path $bin $name)
            }
            continue
        }
        Remove-DirectPath (Join-Path $bin $name)
    }
}

# --------------------------------------------------------- archive safety
function Test-ArchiveMemberPath([string]$p) {
    if (-not $p -or $p -eq '/' -or $p -eq '\') { return $false }
    if ($p -match '^[\\/]' -or $p -match '^[A-Za-z]:') { return $false }
    $norm = $p -replace '\\', '/'
    foreach ($seg in ($norm -split '/')) { if ($seg -eq '..') { return $false } }
    return $true
}
function Test-ArchiveMembersSafe([string]$archive) {
    if (-not (Test-HasCmd tar.exe)) { Exit-With 1 'tar.exe is required to read offline bundles (Windows 10 1803+).' }
    $list = & tar.exe -tzf $archive 2>$null
    if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot read archive $archive (corrupt or truncated?)" }
    $names = @($list | Where-Object { $_ -ne '' })
    if ($names.Count -eq 0) { Exit-With 4 "archive $archive is empty" }
    $verbose = & tar.exe -tvzf $archive 2>$null
    if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot inspect archive $archive" }
    if ($verbose -match '(?m)^[lhbcps]') {
        Exit-With 4 "unsafe archive $archive rejected (contains symlinks or special file members)"
    }
    foreach ($n in $names) {
        if (-not (Test-ArchiveMemberPath $n)) { Exit-With 4 "unsafe archive $archive rejected (absolute path or '..' member: $n)" }
    }
    return $names
}
function Get-ArchiveTop([string]$archive) {
    $names = @(Test-ArchiveMembersSafe $archive)
    $tops = @($names | ForEach-Object {
        $p = ($_.TrimEnd([char[]]@('/', '\')) -replace '\\', '/')
        while ($p.StartsWith('./')) { $p = $p.Substring(2) }
        if ($p) { ($p -split '/')[0] }
    } | Where-Object { $_ -and $_ -ne '.' -and $_ -ne '..' } | Sort-Object -Unique)
    if ($tops.Count -ne 1) { Exit-With 4 "archive $archive must contain exactly one top-level directory (found: $($tops -join ' '))" }
    return $tops[0]
}

# ------------------------------------------------------- PATH file cleanup
function Remove-PathMarkerBlocks {
    $documents = [Environment]::GetFolderPath('MyDocuments')
    $profiles = @(
        (Join-Path $env:USERPROFILE '.profile'),
        (Join-Path $env:USERPROFILE 'Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1'),
        (Join-Path $env:USERPROFILE 'Documents\PowerShell\Microsoft.PowerShell_profile.ps1')
    )
    if ($documents) {
        $profiles += (Join-Path $documents 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1')
        $profiles += (Join-Path $documents 'PowerShell\Microsoft.PowerShell_profile.ps1')
    }
    # Match only complete marker pairs. Do not consume surrounding whitespace
    # or remove an unmatched begin marker, which may belong to another edit.
    $pattern = '(?ms)^# >>> pooriaup >>>\r?\n.*?^# <<< pooriaup <<<(?:\r?\n|$)'
    foreach ($f in @($profiles | Sort-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        try {
            $content = [System.IO.File]::ReadAllText($f)
            if ($content -notlike '*# >>> pooriaup >>>*') { continue }
            $new = [regex]::Replace($content, $pattern, '')
            if ($new -ne $content) {
                # Write in place to retain the file's permissions/ownership.
                [System.IO.File]::WriteAllText($f, $new)
                Write-Info "removed PATH block from $f"
            }
        } catch {
            $script:PathCleanupFailed = $true
            Write-WarnM "could not remove PATH block from $f ($($_.Exception.Message)); edit it manually"
        }
    }
}
function Remove-UserPathEntry([string]$dir) {
    $cur = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (-not $cur) { return }
    $normalized = $dir.TrimEnd([char]92, [char]47)
    $parts = @($cur -split ';')
    $kept = @(); $removed = $false
    foreach ($part in $parts) {
        if ($part.TrimEnd([char]92, [char]47) -ieq $normalized) { $removed = $true }
        else { $kept += $part }
    }
    # Preserve unrelated entries, including empty entries and whitespace.
    if ($removed) {
        try { [Environment]::SetEnvironmentVariable('Path', ($kept -join ';'), 'User') }
        catch {
            $script:PathCleanupFailed = $true
            Write-WarnM "could not update the USER PATH ($($_.Exception.Message)); remove $dir manually"
        }
    }
}

# ------------------------------------------------------- uninstall path
if ($opt.Uninstall) {
    Write-Info "uninstalling POORIA from $PoriaHome"
    if ($opt.Dry) {
        Write-Info "[dry-run] would run: pooriaup uninstall --all$(if ($opt.Purge) { ' --purge' })"
        Write-Info "[dry-run] would $(if ($opt.Purge) { 'remove all POORIA data' } else { 'remove versions while keeping settings and the manager' })"
        exit 0
    }

    $ps1 = Join-Path (Join-Path $PoriaHome 'bin') 'pooriaup.ps1'
    $psSum = Join-Path (Join-Path $PoriaHome 'bin') 'pooriaup.ps1.sha256'
    $managerRc = 0
    $managerVerified = $false
    $managerItem = Get-Item -LiteralPath $ps1 -Force -ErrorAction SilentlyContinue
    if ($null -ne $managerItem) {
        $verifyError = Get-ManagerVerificationError $ps1 $psSum
        if ($verifyError) {
            Write-WarnM "persisted manager is not verified ($verifyError); using direct cleanup"
        } else {
            $managerVerified = $true
            $psExe = if (Test-HasCmd pwsh.exe) { 'pwsh.exe' } else { 'powershell.exe' }
            $unArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ps1, 'uninstall', '--all')
            if ($opt.Purge) { $unArgs += '--purge' }
            if (-not $opt.MP) { $unArgs += '--no-modify-path' }
            try {
                & $psExe @unArgs
                $managerRc = $LASTEXITCODE
            } catch {
                $managerRc = 1
                Write-WarnM "could not start pooriaup ($($_.Exception.Message)); using direct cleanup"
            }
            if ($managerRc -ne 0) { Write-WarnM "pooriaup exited $managerRc; completing direct cleanup" }
        }
    } else {
        Write-WarnM 'persisted manager is missing; using direct cleanup'
    }

    try {
        # Reconcile after every manager attempt, including a successful one.
        # The manager keeps bin/ for non-purge uninstall but can leave shims.
        if ($opt.Purge) {
            Remove-DirectPath $PoriaHome
        } else {
            # Keep settings.conf and regular manager files for recovery. An
            # unverified manager is retained but was never executed above.
            foreach ($d in 'versions', 'staging', 'cache', 'components', 'history', 'log') {
                Remove-DirectPath (Join-Path $PoriaHome $d)
            }
            $active = Join-Path $PoriaHome 'active'
            $activeItem = Get-Item -LiteralPath $active -Force -ErrorAction SilentlyContinue
            if ($null -ne $activeItem) {
                if ($activeItem.PSIsContainer -and -not ($activeItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw "active metadata is a directory: $active"
                }
                Remove-DirectPath $active
            }
            Clean-InstallBin -bin (Join-Path $PoriaHome 'bin') -keepLauncher $managerVerified
        }
    } catch {
        Exit-With 1 "could not remove POORIA data at $PoriaHome ($($_.Exception.Message)). Check permissions and retry."
    }

    if ($opt.MP) {
        Remove-PathMarkerBlocks
        Remove-UserPathEntry (Join-Path $PoriaHome 'bin')
    }
    if ($script:PathCleanupFailed) { Exit-With 1 'POORIA data was removed, but PATH cleanup was incomplete; see the warnings above.' }
    Write-Ok 'POORIA uninstalled. Open a new terminal to refresh PATH.'
    exit 0
}

# A dry run must not even fetch a manager or create a temporary directory.
if ($opt.Dry) {
    Write-Info "[dry-run] would install POORIA into $PoriaHome"
    Write-Info "[dry-run] would run the verified manager with: install $(if ($opt.Version) { $opt.Version } else { 'latest' })"
    if ($Offline) { Write-Info "[dry-run] offline source: $Offline" }
    elseif ($DistBase) { Write-Info "[dry-run] dist source: $DistBase" }
    exit 0
}

# ------------------------------------------------------- manager acquisition
# Never reuse a predictable temporary directory: a pre-planted manager or
# sidecar there must not become an input to execution.
$Work = Join-Path ([System.IO.Path]::GetTempPath()) ("pooria-install-" + [Guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $Work -ErrorAction Stop | Out-Null
    $workItem = Get-Item -LiteralPath $Work -Force -ErrorAction Stop
    if (-not $workItem.PSIsContainer -or ($workItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'temporary directory is not a real directory'
    }
} catch { Exit-With 1 "cannot create temporary directory $Work ($($_.Exception.Message))" }

function Obtain-Manager {
    $mgr = Join-Path $Work 'pooriaup.ps1'
    $sum = Join-Path $Work 'pooriaup.ps1.sha256'
    if ($ManagerUrl) {
        Write-Info "downloading pooriaup from $ManagerUrl"
        Invoke-Download $ManagerUrl $mgr
        try { Invoke-Download "$ManagerUrl.sha256" $sum } catch { Write-WarnM 'manager checksum sidecar is unavailable; verification will fail closed' }
        return
    }
    if ($Offline) {
        $ob = ConvertTo-LocalPath $Offline
        if ($ob -match '\.tar\.gz$|\.tgz$') {
            if (-not (Test-Path -LiteralPath $ob -PathType Leaf)) { Exit-With 4 "offline bundle does not exist: $ob" }
            if (-not (Test-Path -LiteralPath "$ob.sha256" -PathType Leaf)) {
                Exit-With 4 "offline bundle has no checksum sidecar ($ob.sha256) — refusing to extract it"
            }
            $lines = @(Get-Content -LiteralPath "$ob.sha256" | Where-Object { $_.Trim() })
            if ($lines.Count -ne 1) { Exit-With 4 'invalid offline bundle checksum sidecar' }
            $parts = @($lines[0] -split '\s+' | Where-Object { $_ })
            if ($parts.Count -eq 0 -or -not (Test-IsSha256Hex ($parts[0]))) { Exit-With 4 'invalid offline bundle SHA-256' }
            if ($parts.Count -gt 1 -and $parts[1].TrimStart('*') -ne [IO.Path]::GetFileName($ob)) {
                Exit-With 4 "offline bundle checksum sidecar names '$($parts[1])' instead of $([IO.Path]::GetFileName($ob))"
            }
            $got = Get-Sha256 $ob
            if ($got -ne $parts[0].ToLowerInvariant()) { Exit-With 4 "offline bundle checksum mismatch (expected $($parts[0]), got $got) — refusing to extract it" }
            Write-Ok 'offline bundle SHA-256 verified'
            $top = Get-ArchiveTop $ob
            $bundleDir = Join-Path $Work 'bundle'
            New-Item -ItemType Directory -Path $bundleDir -Force | Out-Null
            & tar.exe -xzf $ob -C $bundleDir 2>$null
            if ($LASTEXITCODE -ne 0) { Exit-With 4 "cannot extract offline bundle: $ob" }
            $ob = Join-Path $bundleDir $top
            if (-not (Test-Path -LiteralPath $ob -PathType Container)) { Exit-With 4 'offline bundle layout is invalid' }
        }
        if (-not (Test-Path -LiteralPath $ob -PathType Container)) { Exit-With 4 "offline path is not a directory: $ob" }
        $src = Join-Path $ob 'pooriaup.ps1'
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) {
            $candidates = @(Get-ChildItem -LiteralPath $ob -Recurse -Filter 'pooriaup.ps1' -File -ErrorAction SilentlyContinue)
            if ($candidates.Count -ne 1) { Exit-With 4 "offline bundle must contain exactly one pooriaup.ps1: $ob" }
            $src = $candidates[0].FullName
        }
        Copy-Item -LiteralPath $src $mgr -Force
        if (Test-Path -LiteralPath "$src.sha256" -PathType Leaf) { Copy-Item -LiteralPath "$src.sha256" $sum -Force }
        return
    }
    if ($DistBase) {
        $base = ConvertTo-LocalPath $DistBase
        Write-Info "downloading pooriaup from dist base $base"
        Invoke-Download (Get-DistUrl $base 'pooriaup.ps1') $mgr
        try { Invoke-Download (Get-DistUrl $base 'pooriaup.ps1.sha256') $sum } catch { Write-WarnM 'manager checksum sidecar is unavailable; verification will fail closed' }
        return
    }

    $rel = 'https://github.com/xpoorib/pooria-installer/releases/latest/download'
    Write-Info 'downloading pooriaup from GitHub Releases (latest stable)'
    try {
        Invoke-Download "$rel/pooriaup.ps1" $mgr
        try { Invoke-Download "$rel/pooriaup.ps1.sha256" $sum } catch { }
        return
    } catch { Write-WarnM 'release manager download failed; trying the repository copy only with its own checksum' }
    $raw = 'https://raw.githubusercontent.com/xpoorib/pooria-installer/main/pooriaup.ps1'
    try {
        Invoke-Download $raw $mgr
        Invoke-Download "$raw.sha256" $sum
        return
    } catch { }
    Exit-With 1 'could not obtain a checksummed pooriaup.ps1. Use an official release, an offline bundle, or -ManagerUrl with a matching .sha256 sidecar.'
}

try {
    try { Obtain-Manager } catch { Exit-With 1 $_.Exception.Message }

    $mgr = Join-Path $Work 'pooriaup.ps1'
    $mgrSum = Join-Path $Work 'pooriaup.ps1.sha256'
    $verifyError = Get-ManagerVerificationError $mgr $mgrSum
    if ($verifyError) { Exit-With 4 $verifyError }
    Write-Ok 'pooriaup.ps1 script SHA-256 verified'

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
    try { & $psExe @psArgs } catch { Exit-With 1 "could not start PowerShell ($($_.Exception.Message))" }
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { exit $rc }

    # Persist only the manager that was actually verified above.
    $binDir = Join-Path $PoriaHome 'bin'
    try {
        $binItem = Get-Item -LiteralPath $binDir -Force -ErrorAction SilentlyContinue
        if ($null -ne $binItem -and (-not $binItem.PSIsContainer -or ($binItem.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw "manager bin path is not a real directory: $binDir"
        }
        New-Item -ItemType Directory -Path $binDir -Force -ErrorAction Stop | Out-Null
        Copy-Item -LiteralPath $mgr (Join-Path $binDir 'pooriaup.ps1') -Force -ErrorAction Stop
        Copy-Item -LiteralPath $mgrSum (Join-Path $binDir 'pooriaup.ps1.sha256') -Force -ErrorAction Stop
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
        Set-Content -Path (Join-Path $binDir 'pooriaup.cmd') -Value $launcher -Encoding Ascii -ErrorAction Stop
    } catch { Exit-With 1 "could not persist pooriaup in $binDir ($($_.Exception.Message))" }
    Write-Ok "pooriaup installed → $binDir\pooriaup.cmd"

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $normalizedBin = $binDir.TrimEnd([char]92, [char]47)
    $pathFound = $false
    if ($userPath) {
        foreach ($entry in ($userPath -split ';')) {
            if ($entry.TrimEnd([char]92, [char]47) -ieq $normalizedBin) { $pathFound = $true; break }
        }
    }
    if (-not $pathFound -and $opt.MP) { Write-WarnM "$binDir is not in the USER PATH yet — open a new terminal for it to take effect." }
    Write-Ok 'POORIA is ready. Try:  por version  ·  pooriaup list  ·  pooriaup doctor'
} finally {
    try { Remove-DirectPath $Work } catch { Write-WarnM "could not remove temporary directory $Work ($($_.Exception.Message))" }
}
