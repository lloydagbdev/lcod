<#
.SYNOPSIS
Installs the Fugon files that sit beside this script (a release zip), or uninstalls them.

.DESCRIPTION
This is not scripts\install.ps1: it needs no compiler and copies only what the zip holds
(bin\, share\). It also installs from a staging directory given with -Source, which is
how scripts\install.ps1 uses it after building.

.PARAMETER Prefix
Where to install. Default: %LOCALAPPDATA%\Programs\Fugon. Must be an absolute path.
.PARAMETER Source
The directory that holds bin\ and share\ (default: the directory of this script).
.PARAMETER NoDesktop
Leave out the desktop editor and its Start Menu shortcut.
.PARAMETER NoPath
Do not add <Prefix>\bin to the user's PATH.
.PARAMETER NoShortcut
Do not make the Start Menu shortcut for the desktop editor.
.PARAMETER Uninstall
Remove what an install into the prefix made (the PATH entry and the shortcut too).
#>
[CmdletBinding()]
param(
    [string]$Prefix = $(Join-Path $env:LOCALAPPDATA 'Programs\Fugon'),
    [string]$Source,
    [switch]$NoDesktop,
    [switch]$NoPath,
    [switch]$NoShortcut,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

function Die([string]$msg) {
    [Console]::Error.WriteLine("install.ps1: $msg")
    exit 1
}

if (-not $Prefix) { Die 'the prefix is empty' }
if (-not [System.IO.Path]::IsPathRooted($Prefix)) { Die "the prefix must be an absolute path: $Prefix" }
$Prefix = [System.IO.Path]::GetFullPath($Prefix).TrimEnd('\')

$binDir = Join-Path $Prefix 'bin'
$docDir = Join-Path $Prefix 'share\doc\fugon'
$shareDir = Join-Path $Prefix 'share\fugon'
$shortcut = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Fugon.lnk'

function Remove-File([string]$path) {
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Force
        Write-Host "removed $path"
    }
}

function Remove-DirIfEmpty([string]$path) {
    if ((Test-Path -LiteralPath $path -PathType Container) -and -not (Get-ChildItem -LiteralPath $path -Force)) {
        Remove-Item -LiteralPath $path -Force
        Write-Host "removed $path"
    }
}

# The user's own PATH (what a new terminal starts with), not the machine's: no administrator needed. It is read and
# written in the registry as it is stored (unexpanded, with its value kind), so a %VAR% entry of the user's survives.
$envKey = 'HKCU:\Environment'

function Get-UserPath {
    $v = (Get-Item -LiteralPath $envKey).GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    if ($v) { $v } else { '' }
}

function Set-UserPath([string]$value) {
    $kind = 'ExpandString'
    try { $kind = (Get-Item -LiteralPath $envKey).GetValueKind('Path').ToString() } catch { }
    Set-ItemProperty -LiteralPath $envKey -Name 'Path' -Value $value -Type $kind
    # tell running programs (Explorer, new terminals) the environment changed: setting a variable broadcasts it
    [Environment]::SetEnvironmentVariable('FUGON_ENV_CHANGED', $null, 'User')
}

function Test-OnUserPath([string]$dir) {
    foreach ($e in (Get-UserPath).Split(';')) {
        if ($e.Trim().TrimEnd([char]92) -ieq $dir) { return $true }
    }
    return $false
}

function Add-ToUserPath([string]$dir) {
    if (Test-OnUserPath $dir) { return }
    $p = Get-UserPath
    Set-UserPath $(if ($p) { $p.TrimEnd(';') + ';' + $dir } else { $dir })
    Write-Host "added $dir to your PATH (open a new terminal to see it)"
}

function Remove-FromUserPath([string]$dir) {
    if (-not (Test-OnUserPath $dir)) { return }
    $keep = (Get-UserPath).Split(';') | Where-Object { $_.Trim().TrimEnd([char]92) -ine $dir }
    Set-UserPath ($keep -join ';')
    Write-Host "removed $dir from your PATH"
}

function New-Shortcut([string]$lnk, [string]$target, [string]$workDir) {
    $dir = Split-Path -Parent $lnk
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $sh = New-Object -ComObject WScript.Shell
    $s = $sh.CreateShortcut($lnk)
    $s.TargetPath = $target
    $s.WorkingDirectory = $workDir
    $s.Description = 'Fugon code editor'
    $s.Save()
    Write-Host "installed $lnk"
}

function Uninstall-Fugon {
    Remove-File (Join-Path $binDir 'fugon.exe')
    Remove-File (Join-Path $binDir 'fugon-desktop.exe')
    Remove-File $shortcut
    foreach ($name in 'README.md', 'LICENSE', 'THIRD_PARTY_NOTICES.md', 'ROADMAP.md', 'USER_GUIDE.md') {
        Remove-File (Join-Path $docDir $name)
    }
    Remove-File (Join-Path $shareDir 'VERSION')
    Remove-DirIfEmpty $docDir
    Remove-DirIfEmpty $shareDir
    Remove-DirIfEmpty (Join-Path $Prefix 'share\doc')
    Remove-DirIfEmpty (Join-Path $Prefix 'share')
    Remove-DirIfEmpty $binDir
    Remove-DirIfEmpty $Prefix
    Remove-FromUserPath $binDir
}

if ($Uninstall) {
    Uninstall-Fugon
    exit 0
}

if (-not $Source) { $Source = Split-Path -Parent $MyInvocation.MyCommand.Path }
$Source = [System.IO.Path]::GetFullPath($Source)
if (-not (Test-Path -LiteralPath (Join-Path $Source 'bin\fugon.exe'))) {
    Die "$Source does not look like an unpacked Fugon release (no bin\fugon.exe)"
}
if (-not (Test-Path -LiteralPath (Join-Path $Source 'share\doc\fugon\LICENSE'))) {
    Die "$Source has no share\doc\fugon\LICENSE"
}

function Copy-Installed([string]$from, [string]$to) {
    # a running editor keeps its .exe locked: say so instead of a bare "access denied"
    try { Copy-Item -LiteralPath $from -Destination $to -Force }
    catch { Die "could not write $to ($($_.Exception.Message)); is Fugon running? close it and try again" }
    Write-Host "installed $to"
}

New-Item -ItemType Directory -Force -Path $binDir, $docDir, $shareDir | Out-Null
Copy-Installed (Join-Path $Source 'bin\fugon.exe') (Join-Path $binDir 'fugon.exe')
$desktop = Join-Path $Source 'bin\fugon-desktop.exe'
$haveDesktop = (-not $NoDesktop) -and (Test-Path -LiteralPath $desktop)
if ($haveDesktop) {
    Copy-Installed $desktop (Join-Path $binDir 'fugon-desktop.exe')
}
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $Source 'share\doc\fugon') -File) {
    Copy-Installed $f.FullName (Join-Path $docDir $f.Name)
}
Copy-Installed (Join-Path $Source 'share\fugon\VERSION') (Join-Path $shareDir 'VERSION')

if ($haveDesktop -and -not $NoShortcut) {
    New-Shortcut $shortcut (Join-Path $binDir 'fugon-desktop.exe') $env:USERPROFILE
}
if (-not $NoPath) { Add-ToUserPath $binDir }

$version = (Get-Content -LiteralPath (Join-Path $shareDir 'VERSION') -TotalCount 1)
Write-Host ''
Write-Host "installed Fugon $version in $Prefix"
if ($NoPath -and -not (Test-OnUserPath $binDir)) {
    Write-Host ''
    Write-Host "$binDir is not on your PATH; add it for this terminal with:"
    Write-Host "  `$env:Path = `"$binDir;`$env:Path`""
}
