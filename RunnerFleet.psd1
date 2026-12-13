# Module manifest for RunnerFleet: self-hosted GitHub Actions runners in Windows containers under docker compose,
# configured per owner (a .psd1 file), with a free disk space guard. A release is a merged pull request that changes
# ModuleVersion (docs/adr/operational/OP-0003-releases-and-distribution.md).
@{
    RootModule           = 'RunnerFleet.psm1'
    ModuleVersion        = '0.4.0'
    GUID                 = '6a0c7a52-58e4-4d0b-9d2f-3c1d3b1f7e21'
    Author               = 'Justin Dearing'
    CompanyName          = 'kothar-hq'
    Copyright            = '(c) 2026 Justin Dearing. MIT licence.'
    Description          = 'Start, scale, drain and test self-hosted GitHub Actions runners in Windows containers under docker compose, with a free disk space guard.'
    PowerShellVersion    = '7.4'
    CompatiblePSEditions = @('Core')
    FunctionsToExport    = @(
        'Get-FleetConfig'
        'Install-Compose'
        'Invoke-FleetMaintenance'
        'Register-FleetMaintenanceTask'
        'Set-RunnerCount'
        'Start-RepoRunner'
        'Start-RunnerFleet'
        'Stop-ActionRunner'
        'Test-FleetCompose'
        'Test-FleetConfig'
        'Test-FleetDiskSpace'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @('Start-RepoRunners', 'Stop-ActionRunners')
    # Everything the release zip holds, relative to the module's folder. Nothing outside it.
    FileList             = @(
        'RunnerFleet.psd1'
        'RunnerFleet.psm1'
        'README.md'
        'LICENSE'
        'CHANGELOG.md'
        'compose/compose.yaml'
        'compose/compose.nocache.yaml'
        'compose/compose.runners.yaml'
        'compose/compose.ci.yaml'
    )
    PrivateData          = @{
        PSData = @{
            Tags         = @('GitHub', 'Actions', 'runner', 'Windows', 'containers', 'docker', 'compose', 'nanoserver')
            LicenseUri   = 'https://github.com/kothar-hq/windows-runner-fleet/blob/main/LICENSE'
            ProjectUri   = 'https://github.com/kothar-hq/windows-runner-fleet'
            ReleaseNotes = 'https://github.com/kothar-hq/windows-runner-fleet/blob/main/CHANGELOG.md'
        }
    }
}
