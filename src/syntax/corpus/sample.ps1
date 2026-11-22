<#
    A small deployment helper, written for the syntax corpus.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Environment,

    [string[]]$Services = @("api", "worker"),

    [int]$Retries = 3,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# The script-level configuration.
$config = @{
    Environment = $Environment
    Region      = "eu-west-1"
    Endpoints   = @{
        api    = "https://api.example.com"
        worker = "https://worker.example.com"
    }
    Timeout     = 30
    Retries     = $Retries
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet("Info", "Warn", "Error")]
        [string]$Level = "Info"
    )

    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$stamp] [$Level] $Message"
}

function Test-Endpoint {
    param([string]$Url)

    try {
        $response = Invoke-WebRequest -Uri $Url -TimeoutSec $config.Timeout -UseBasicParsing
        return $response.StatusCode -eq 200
    }
    catch {
        Write-Log -Message "Request failed: $($_.Exception.Message)" -Level "Error"
        return $false
    }
}

$script:deployed = 0

foreach ($service in $Services) {
    $url = $config.Endpoints[$service]
    Write-Log "Checking $service at $url"

    if ($DryRun) {
        Write-Log -Message "Would deploy $service" -Level "Warn"
        continue
    }

    $ok = Test-Endpoint -Url $url
    if (-not $ok) {
        throw "Service $service is not reachable"
    }

    $payload = @{
        name    = $service
        version = "1.2.$($script:deployed)"
        target  = $Environment
        labels  = @("managed", "corpus")
    } | ConvertTo-Json -Depth 4

    $payload | Out-File -FilePath "$PSScriptRoot/$service.json" -Encoding utf8
    $script:deployed++

    Write-Log -Message "Deployed $service" -Level "Info"
}

switch ($Environment) {
    "dev" {
        Write-Log "Development run"
    }
    "prod" {
        $notice = @"
Deployment finished.
Services: $($Services -join ", ")
Count: $script:deployed
"@
        Write-Log $notice
    }
    default {
        Write-Warning "Unknown environment: $Environment"
    }
}

$summary = $Services | ForEach-Object { "$_=$($config.Endpoints[$_])" } | Sort-Object
$summary | ForEach-Object { Write-Output $_ }

$hex = 0xFF
$big = 1_000_000
$ratio = 1.5e3
$literal = 'a single quoted $text'
$escaped = "tab:`there and newline:`n"
Write-Output $literal $escaped $hex $big $ratio
