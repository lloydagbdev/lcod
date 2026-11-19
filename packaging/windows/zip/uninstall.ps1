<#
.SYNOPSIS
Removes an install made by install.ps1 (the same as install.ps1 -Uninstall).
.PARAMETER Prefix
Where Fugon was installed. Default: %LOCALAPPDATA%\Programs\Fugon.
#>
[CmdletBinding()]
param(
    [string]$Prefix = $(Join-Path $env:LOCALAPPDATA 'Programs\Fugon')
)
& (Join-Path $PSScriptRoot 'install.ps1') -Prefix $Prefix -Uninstall
exit $LASTEXITCODE
