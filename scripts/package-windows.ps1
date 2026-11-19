<#
.SYNOPSIS
Builds a release zip for this Windows machine's architecture.

.DESCRIPTION
Builds with Zig into a staging directory and writes dist\fugon-<version>-windows-<arch>.zip
and dist\SHA256SUMS (or into $env:DIST_DIR). The zip holds bin\ and share\ as installed,
install.ps1, uninstall.ps1, README.txt, VERSION, LICENSE and THIRD_PARTY_NOTICES.md under
one top directory, fugon-<version>-windows-<arch>\. Debug-symbol files (.pdb) are left out.
#>
[CmdletBinding()]
param(
    [string]$Zig = 'zig'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$dist = if ($env:DIST_DIR) { $env:DIST_DIR } else { Join-Path $repo 'dist' }
$zipDir = Join-Path $repo 'packaging\windows\zip'

function Die([string]$msg) {
    [Console]::Error.WriteLine("scripts\package-windows.ps1: $msg")
    exit 1
}

# The manifest's .version, shown as build.zig's displayVersion does: a one-letter pre-release is written tight
# ("0.0.1-a" is "0.0.1a", "0.0.1-ab" is "0.0.1ab"); any other version is shown as it is.
$m = Select-String -LiteralPath (Join-Path $repo 'build.zig.zon') -Pattern '^\s*\.version\s*=\s*"([^"]*)"' | Select-Object -First 1
if (-not $m) { Die 'no .version in build.zig.zon' }
$raw = $m.Matches[0].Groups[1].Value
$version = $raw
if ($raw -match '^(\d+\.\d+\.\d+)-([A-Za-z])$') { $version = $Matches[1] + $Matches[2] }

$arch = switch ($env:PROCESSOR_ARCHITECTURE) {
    'AMD64' { 'x86_64' }
    'ARM64' { 'aarch64' }
    default { $env:PROCESSOR_ARCHITECTURE.ToLower() }
}
$name = "fugon-$version-windows-$arch"
$zip = Join-Path $dist "$name.zip"

if (-not (Get-Command $Zig -ErrorAction SilentlyContinue)) { Die "zig not found ($Zig); Zig 0.17.1 is needed to build the zip" }
$have = (& $Zig version) | Select-Object -First 1
if ($have -ne '0.17.1') { Die "Zig 0.17.1 is needed, but '$Zig version' printed '$have'" }

# Everything below happens in a directory this script made, and removes only that directory.
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('fugon-package.' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Write-Host "packaging Fugon $version for windows-$arch"
    $stage = Join-Path $tmp 'stage'
    $top = Join-Path $stage $name
    New-Item -ItemType Directory -Force -Path $stage, $dist | Out-Null

    Push-Location $repo
    try {
        & $Zig build -Doptimize=ReleaseSafe --prefix $top
        if ($LASTEXITCODE -ne 0) { Die "zig build failed ($LASTEXITCODE)" }
    } finally { Pop-Location }

    Get-ChildItem -LiteralPath $top -Recurse -Filter *.pdb | Remove-Item -Force

    # The zip's own installer, the notices (they must travel with every binary) and the version at the top.
    Copy-Item (Join-Path $zipDir 'install.ps1'), (Join-Path $zipDir 'uninstall.ps1') $top
    Copy-Item (Join-Path $repo 'LICENSE'), (Join-Path $repo 'THIRD_PARTY_NOTICES.md') $top
    Copy-Item (Join-Path $top 'share\fugon\VERSION') (Join-Path $top 'VERSION')
    (Get-Content -Raw -LiteralPath (Join-Path $zipDir 'README.txt')).Replace('@VERSION@', $version).Replace('@ARCH@', $arch) |
        Set-Content -NoNewline -Encoding ASCII -LiteralPath (Join-Path $top 'README.txt')

    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    Compress-Archive -Path $top -DestinationPath $zip -CompressionLevel Optimal

    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLower()
    # the same "<hash>  <file>" lines sha256sum writes, LF-ended
    [System.IO.File]::WriteAllText((Join-Path $dist 'SHA256SUMS'), "$hash  $name.zip`n")
    Write-Host "wrote $zip"
    Write-Host "wrote $(Join-Path $dist 'SHA256SUMS')"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
