# Module manifest for RunnerFleet: the self-hosted GitHub Actions runner fleet under docker compose (ADR 0015),
# with its disk-space guard (ADR 0021). The scripts in ci/runner-fleet/ are thin wrappers around these functions.
@{
    RootModule           = 'RunnerFleet.psm1'
    ModuleVersion        = '0.1.0'
    GUID                 = '6a0c7a52-58e4-4d0b-9d2f-3c1d3b1f7e21'
    Author               = 'Justin Dearing'
    CompanyName          = 'zippy1981'
    Copyright            = '(c) Justin Dearing. All rights reserved.'
    Description          = 'Start, scale, drain and test self-hosted GitHub Actions runners in Windows containers under docker compose, with a free disk space guard.'
    PowerShellVersion    = '7.4'
    CompatiblePSEditions = @('Core')
    FunctionsToExport    = @(
        'Install-Compose'
        'Set-RunnerCount'
        'Start-RepoRunner'
        'Start-RunnerFleet'
        'Stop-ActionRunner'
        'Test-FleetCompose'
        'Test-FleetDiskSpace'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @('Start-RepoRunners', 'Stop-ActionRunners')
    PrivateData          = @{
        PSData = @{
            Tags       = @('GitHub', 'Actions', 'runner', 'Windows', 'containers', 'docker', 'compose', 'nanoserver')
            ProjectUri = 'https://github.com/zippy1981/windows-nano-demos/tree/main/ci/runner-fleet'
        }
    }
}
