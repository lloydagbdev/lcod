<#
.SYNOPSIS
Builds this source checkout and installs Fugon under a prefix (Windows).

.DESCRIPTION
Builds with Zig 0.17.1 into a staging directory, then runs the same installer a release
zip carries (packaging\windows\zip\install.ps1). Run it from anywhere; it finds the
repository itself.

.PARAMETER Prefix
Install under this directory (default: %LOCALAPPDATA%\Programs\Fugon). Must be absolute.
.PARAMETER Zig
The Zig 0.17.1 command to use (default: zig on PATH).
.PARAMETER NoDesktop
Skip the desktop editor.
.PARAMETER NoPath
Do not add <Prefix>\bin to the user's PATH.
.PARAMETER NoShortcut
Do not make the Start Menu shortcut.
.PARAMETER Uninstall
Remove what an install into the prefix made (no build).
#>
[CmdletBinding()]
param(
    [string]$Prefix = $(Join-Path $env:LOCALAPPDATA 'Programs\Fugon'),
    [string]$Zig = 'zig',
    [switch]$NoDesktop,
    [switch]$NoPath,
    [switch]$NoShortcut,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $repo 'packaging\windows\zip\install.ps1'

function Die([string]$msg) {
    [Console]::Error.WriteLine("scripts\install.ps1: $msg")
    exit 1
}

$common = @{ Prefix = $Prefix }
if ($NoPath) { $common.NoPath = $true }
if ($NoShortcut) { $common.NoShortcut = $true }

if ($Uninstall) {
    & $installer @common -Uninstall
    exit $LASTEXITCODE
}

if (-not (Get-Command $Zig -ErrorAction SilentlyContinue)) { Die "zig not found ($Zig); Zig 0.17.1 is needed" }
$have = (& $Zig version) | Select-Object -First 1
if ($have -ne '0.17.1') { Die "Zig 0.17.1 is needed, but '$Zig version' printed '$have'" }

$stage = Join-Path ([System.IO.Path]::GetTempPath()) ('fugon-install.' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    Write-Host 'building Fugon with Zig 0.17.1'
    Push-Location $repo
    try {
        $zargs = @('build', '-Doptimize=ReleaseSafe', '--prefix', $stage)
        if ($NoDesktop) { $zargs += '-Ddesktop=false' }
        & $Zig @zargs
        if ($LASTEXITCODE -ne 0) { Die "zig build failed ($LASTEXITCODE)" }
    } finally { Pop-Location }
    & $installer @common -Source $stage
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
}
