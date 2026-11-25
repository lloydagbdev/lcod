<#
.SYNOPSIS
Removes an install made by install.ps1 (the same as install.ps1 -Uninstall).
.PARAMETER Prefix
Where Lcod was installed. Default: %LOCALAPPDATA%\Programs\Lcod.
#>
[CmdletBinding()]
param(
    [string]$Prefix = $(Join-Path $env:LOCALAPPDATA 'Programs\Lcod')
)
& (Join-Path $PSScriptRoot 'install.ps1') -Prefix $Prefix -Uninstall
exit $LASTEXITCODE
