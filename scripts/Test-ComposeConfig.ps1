<#
.SYNOPSIS
Validates every combination of the compose files the module uses, with `docker compose config`, without docker.
.DESCRIPTION
Sets the variables the module would set from a configuration file, then runs `compose config --quiet` on
compose.yaml alone, with compose.nocache.yaml and with compose.ci.yaml, and on compose.runners.yaml. Nothing is
started, pulled or registered. Test-FleetCompose does the same before its end-to-end test, which needs images.
.PARAMETER ConfigPath
The fleet configuration to take the variables from.
.PARAMETER ComposeExe
The docker compose binary. Defaults to the module's pinned one, from Install-Compose.
.EXAMPLE
./scripts/Test-ComposeConfig.ps1 -ConfigPath ./tests/fixtures/hosted.psd1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigPath,
    [string]$ComposeExe
)
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot '..' 'RunnerFleet.psd1') -Force -PassThru
if (-not $ComposeExe) { $ComposeExe = Install-Compose -ConfigPath $ConfigPath }
$config = Get-FleetConfig -Path $ConfigPath
# The variables compose.yaml reads come from the module's own private helper, so this check can't drift from it.
$environment = & $module { param($c) Get-FleetComposeEnvironment $c } $config
$environment.RUNNER_NAME_PREFIX = "$($config.Project)-repo"
foreach ($name in $environment.Keys) { [Environment]::SetEnvironmentVariable($name, [string]$environment[$name]) }

$compose = Join-Path (Split-Path -Parent $module.Path) 'compose'
$combinations = @(
    , @('compose.yaml')
    , @('compose.yaml', 'compose.nocache.yaml')
    , @('compose.yaml', 'compose.ci.yaml')
    , @('compose.runners.yaml')
)
foreach ($files in $combinations) {
    $arguments = foreach ($file in $files) { '-f'; Join-Path $compose $file }
    & $ComposeExe @arguments config --quiet
    if ($LASTEXITCODE) { throw "$($files -join ' + ') is not valid: $LASTEXITCODE" }
    "valid: $($files -join ' + ')" | Out-Host
}
