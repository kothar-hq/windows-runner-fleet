<#
.SYNOPSIS
Pester tests for the RunnerFleet module.
.DESCRIPTION
Mocks docker, gh, curl.exe, Get-PSDrive and docker compose, so nothing starts, stops, registers or downloads, and
the real disk doesn't matter. Runs the module against a repository's fleet (fixtures/repo.psd1, windows-nano-demos'
configuration) and against a configuration for another owner: an organization, another prefix, no artifact cache
and another docker pipe.
.EXAMPLE
Invoke-Pester -Path ./tests
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The fake compose and mocks run in the module''s scope, so what they record is global')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'A made-up token, to test that -RegistrationToken is used')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingComputerNameHardcoded', '', Justification = 'Made-up host names fill {ComputerName} in runner names; nothing connects to them')]
[CmdletBinding()]
param()

BeforeAll {
    $script:moduleDir = Split-Path -Parent $PSScriptRoot
    $script:repoConfig = Join-Path $PSScriptRoot 'fixtures/repo.psd1'
    # By the manifest's path: the checkout's folder isn't named RunnerFleet
    Import-Module (Join-Path $script:moduleDir 'RunnerFleet.psd1') -Force

    # Every variable the module reads or sets, so the developer's shell can't change a result, and is restored.
    $script:variables = @('RUNNER_FLEET_CONFIG', 'RUNNER_TOKEN', 'RUNNER_REPO', 'RUNNER_NAME_PREFIX', 'FLEET_SCOPE', 'FLEET_OWNER',
        'FLEET_REPOSITORY', 'FLEET_PREFIX', 'FLEET_PROJECT', 'RUNNER_IMAGE', 'FLEET_RUNNER_COUNT', 'RUNNER_LABELS', 'RUNNER_GROUP',
        'FLEET_NETWORK', 'FLEET_SUBNET', 'FLEET_GATEWAY', 'FLEET_CACHE', 'CACHE_IMAGE', 'CACHE_IP', 'CACHE_ROOT', 'DOCKER_PIPE',
        'FLEET_MIN_FREE_GB', 'FLEET_WARN_FREE_GB', 'FLEET_PER_CONTAINER', 'RUNNER_COUNT') + (1..5 | ForEach-Object { "RUNNER_NAME_$_" })
    $script:saved = @{}
    foreach ($name in $script:variables) { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }

    $script:configDir = Join-Path ([IO.Path]::GetTempPath()) "runnerfleet-tests-$([guid]::NewGuid().ToString('n'))"
    New-Item -ItemType Directory -Path $script:configDir | Out-Null
    # Writes a configuration file, with SchemaVersion = 1 added unless the body names one or -NoSchemaVersion.
    function script:New-TestConfig([string]$Name, [string]$Body, [switch]$NoSchemaVersion) {
        $path = Join-Path $script:configDir "$Name.psd1"
        if (-not ($NoSchemaVersion -or $Body -match 'SchemaVersion')) { $Body = $Body -replace '^\s*@\{', '@{ SchemaVersion = 1; ' }
        Set-Content -LiteralPath $path -Value $Body
        $path
    }
    # Another owner's fleet: organization runners in a runner group, another prefix and pipe, and no cache.
    $script:orgConfig = New-TestConfig 'org' @'
@{
    GitHub  = @{ Scope = 'Org'; Owner = 'acme-corp' }
    Prefix  = 'acme-'
    Project = 'acme-builders'
    Runner  = @{ Image = 'acme/runner:ltsc2025'; Count = 3; NameFormat = 'build-{ComputerName}-{N}'; Labels = 'windows,containers'; Group = 'windows' }
    Network = @{ Name = 'acme-net'; Subnet = '10.99.0.0/24'; Gateway = '10.99.0.1' }
    Cache   = @{ Ip = '10.99.0.10' }
    Docker  = @{ Pipe = '\\.\pipe\docker_engine_acme' }
    Disk    = @{ MinFreeGB = 50 }
    Compose = @{ Directory = 'D:\tools\compose' }
}
'@
    $script:minimalConfig = New-TestConfig 'minimal' "@{ GitHub = @{ Owner = 'octo-org'; Repository = 'octo-repo' }; Runner = @{ Image = 'runner:1' } }"

    # A stand-in for docker compose: records each call, with the variables compose would have read.
    $global:ComposeCalls = [Collections.Generic.List[object]]::new()
    function global:Invoke-FakeCompose {
        $seen = @{}
        foreach ($name in 'RUNNER_TOKEN', 'RUNNER_REPO', 'FLEET_PROJECT', 'FLEET_NETWORK', 'FLEET_SUBNET', 'RUNNER_IMAGE', 'RUNNER_LABELS',
            'RUNNER_GROUP', 'DOCKER_PIPE', 'CACHE_IMAGE', 'FLEET_MIN_FREE_GB', 'FLEET_WARN_FREE_GB', 'RUNNER_COUNT', 'RUNNER_NAME_1', 'RUNNER_NAME_3', 'RUNNER_NAME_PREFIX') {
            $seen[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $global:ComposeCalls.Add([pscustomobject]@{ Arguments = @($args); Env = $seen })
        $global:LASTEXITCODE = 0
    }
    function global:Get-ComposeUp { $global:ComposeCalls | Where-Object { $_.Arguments -contains 'up' } | Select-Object -First 1 }
}

AfterAll {
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Item -LiteralPath $script:configDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Function:\Invoke-FakeCompose, Function:\Get-ComposeUp -ErrorAction SilentlyContinue
    Remove-Module RunnerFleet -ErrorAction SilentlyContinue
}

Describe 'RunnerFleet' {
    BeforeEach {
        foreach ($name in $script:variables) { [Environment]::SetEnvironmentVariable($name, $null) }
    }

    Describe 'the module' {
        BeforeAll {
            $script:exported = @('Get-FleetConfig', 'Install-Compose', 'Invoke-FleetMaintenance', 'Register-FleetMaintenanceTask', 'Set-RunnerCount', 'Start-RepoRunner',
                'Start-RunnerFleet', 'Stop-ActionRunner', 'Test-FleetCompose', 'Test-FleetConfig', 'Test-FleetDiskSpace')
        }

        It 'exports exactly the fleet functions' {
            (Get-Command -Module RunnerFleet -CommandType Function).Name | Sort-Object | Should -Be $script:exported
        }

        It 'keeps the old plural names as aliases' {
            (Get-Alias Start-RepoRunners).ResolvedCommandName | Should -Be 'Start-RepoRunner'
            (Get-Alias Stop-ActionRunners).ResolvedCommandName | Should -Be 'Stop-ActionRunner'
        }

        It 'has a valid manifest that lists them' {
            $manifest = Test-ModuleManifest (Join-Path $script:moduleDir 'RunnerFleet.psd1')
            $manifest.ExportedFunctions.Keys | Sort-Object | Should -Be $script:exported
        }

        It '<_> has help with a synopsis, an example and every parameter' -ForEach @(
            'Get-FleetConfig', 'Install-Compose', 'Invoke-FleetMaintenance', 'Register-FleetMaintenanceTask', 'Set-RunnerCount', 'Start-RepoRunner', 'Start-RunnerFleet',
            'Stop-ActionRunner', 'Test-FleetCompose', 'Test-FleetConfig', 'Test-FleetDiskSpace'
        ) {
            $help = Get-Help $_ -Full
            $help.Synopsis | Should -Not -BeNullOrEmpty
            $help.Examples.Example | Should -Not -BeNullOrEmpty
            $common = [Management.Automation.PSCmdlet]::CommonParameters + [Management.Automation.PSCmdlet]::OptionalCommonParameters
            foreach ($parameter in (Get-Command $_).Parameters.Keys | Where-Object { $_ -notin $common }) {
                ($help.Parameters.Parameter | Where-Object Name -EQ $parameter).Description | Should -Not -BeNullOrEmpty -Because "-$parameter needs help"
            }
        }

        It 'names nothing specific to one owner outside its comments' {
            $code = Get-Content (Join-Path $script:moduleDir 'RunnerFleet.psm1') -Raw
            $code | Should -Not -Match 'zippy1981|windows-nano|DEARING'
        }
    }

    Describe 'Get-FleetConfig' {
        Context 'a repository''s fleet (windows-nano-demos)' {
            BeforeAll { $script:repo = Get-FleetConfig -Path $script:repoConfig -ComputerName HOST }

            It 'reproduces the fleet as it was before the module was generic' {
                $script:repo.Target | Should -Be 'zippy1981/windows-nano-demos'
                $script:repo.Url | Should -Be 'https://github.com/zippy1981/windows-nano-demos'
                $script:repo.Project | Should -Be 'windows-nano-ci'
                $script:repo.RunnerNames | Should -Be @('HOST-nano', 'HOST-nano2', 'HOST-nano3', 'HOST-nano4', 'HOST-nano5')
                $script:repo.RunnerCount | Should -Be 5
                $script:repo.RunnerImage | Should -Be 'windows-nano-gh-runner:2022'
                $script:repo.RunnerLabels | Should -Be 'nanoserver,docker'
                $script:repo.NetworkName | Should -Be 'windows-nano-ci'
                $script:repo.Subnet | Should -Be '172.31.250.0/24'
                $script:repo.CacheEnabled | Should -BeTrue
                $script:repo.CacheImage | Should -Be 'windows-nano-artifact-cache:2025'
                $script:repo.CacheIp | Should -Be '172.31.250.10'
                $script:repo.CacheRoot | Should -Be 'C:\ProgramData\windows-nano-demos\artifact-cache'
                $script:repo.DockerPipe | Should -Be '\\.\pipe\docker_engine'
                $script:repo.MinFreeGB | Should -Be 20
                $script:repo.ComposeDirectory | Should -Be (Join-Path $env:LOCALAPPDATA 'windows-nano-demos\docker-compose')
                $script:repo.HandStartedNamePattern | Should -Be 'HOST-nano*'
                $script:repo.HandStartedImagePattern | Should -Be '*windows-nano-gh-runner*'
                $script:repo.RepoRunnerNamePrefixes['windows-nano-baseimages'] | Should -Be 'HOST-base'
            }

            It 'finds the cache''s build context relative to the file' {
                $fixtures = Split-Path -Parent $script:repoConfig
                $script:repo.CacheBuildContext | Should -Be ([IO.Path]::GetFullPath((Join-Path $fixtures '../../nano-server/nano-server-artifact-cache')))
            }
        }

        Context 'another owner''s configuration' {
            It 'reads organization runners, another prefix, pipe and network, and no cache' {
                $org = Get-FleetConfig -Path $script:orgConfig -ComputerName WIN1
                $org.Scope | Should -Be 'Org'
                $org.Target | Should -Be 'acme-corp'
                $org.Url | Should -Be 'https://github.com/acme-corp'
                $org.RunnerNames[0..2] | Should -Be @('build-WIN1-1', 'build-WIN1-2', 'build-WIN1-3')
                $org.RunnerLabels | Should -Be 'windows,containers'
                $org.RunnerGroup | Should -Be 'windows'
                $org.CacheEnabled | Should -BeFalse
                $org.DockerPipe | Should -Be '\\.\pipe\docker_engine_acme'
                $org.ComposeDirectory | Should -Be 'D:\tools\compose'
                $org.MinFreeGB | Should -Be 50
            }

            It 'fills the rest from generic defaults' {
                $minimal = Get-FleetConfig -Path $script:minimalConfig -ComputerName WIN1
                $minimal.Prefix | Should -Be 'runner-fleet'
                $minimal.Project | Should -Be 'runner-fleet'
                $minimal.RunnerCount | Should -Be 2
                $minimal.RunnerNames[0] | Should -Be 'WIN1-runner1'
                $minimal.CacheEnabled | Should -BeFalse
                $minimal.HandStartedNamePattern | Should -Be ''
            }

            It 'reads the file from RUNNER_FLEET_CONFIG' {
                $env:RUNNER_FLEET_CONFIG = $script:orgConfig
                (Get-FleetConfig).Target | Should -Be 'acme-corp'
            }
        }

        Context 'Disk.WarnFreeGB and Runner.PerContainer' {
            It 'default to 40 GB and one runner per container' {
                $config = Get-FleetConfig -Path $script:minimalConfig
                $config.WarnFreeGB | Should -Be 40
                $config.PerContainer | Should -Be 1
            }

            It 'keep the defaults in this repository''s fleet, which sets neither' {
                $config = Get-FleetConfig -Path $script:repoConfig
                $config.WarnFreeGB | Should -Be 40
                $config.PerContainer | Should -Be 1
            }

            It 'come from the file, then the environment, then the override' {
                $path = New-TestConfig 'warn-per' "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; PerContainer = 2 }; Disk = @{ WarnFreeGB = 60 } }"
                $config = Get-FleetConfig -Path $path
                $config.WarnFreeGB | Should -Be 60
                $config.PerContainer | Should -Be 2
                $env:FLEET_WARN_FREE_GB = '70'
                $env:FLEET_PER_CONTAINER = '3'
                $config = Get-FleetConfig -Path $path
                $config.WarnFreeGB | Should -Be 70
                $config.PerContainer | Should -Be 3
                $config = Get-FleetConfig -Path $path -Override @{ 'Disk.WarnFreeGB' = '80'; 'Runner.PerContainer' = 4 }
                $config.WarnFreeGB | Should -Be 80
                $config.PerContainer | Should -Be 4
            }

            It 'accept 0 (warning off) and 16 runners' {
                $path = New-TestConfig 'warn-off' "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; PerContainer = 16 }; Disk = @{ WarnFreeGB = 0 } }"
                $config = Get-FleetConfig -Path $path
                $config.WarnFreeGB | Should -Be 0
                $config.PerContainer | Should -Be 16
            }

            It 'accept a warning level at or below the minimum, which leaves no warning band' -ForEach @(
                @{ Warn = 10 }, @{ Warn = 20 }
            ) {
                $path = New-TestConfig 'warn-low' "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Disk = @{ MinFreeGB = 20; WarnFreeGB = $Warn } }"
                (Test-FleetConfig -Path $path).Valid | Should -BeTrue
                (Get-FleetConfig -Path $path).WarnFreeGB | Should -Be $Warn
            }
        }

        Context 'precedence' {
            It 'lets environment variables override the file' {
                $env:RUNNER_IMAGE = 'env/runner:1'
                $env:FLEET_RUNNER_COUNT = '1'
                $env:RUNNER_LABELS = 'a,b'
                $env:FLEET_CACHE = 'false'
                $config = Get-FleetConfig -Path $script:repoConfig
                $config.RunnerImage | Should -Be 'env/runner:1'
                $config.RunnerCount | Should -Be 1
                $config.RunnerLabels | Should -Be 'a,b'
                $config.CacheEnabled | Should -BeFalse
            }

            It 'lets overrides beat the environment' {
                $env:RUNNER_IMAGE = 'env/runner:1'
                (Get-FleetConfig -Path $script:repoConfig -Override @{ 'Runner.Image' = 'param/runner:1' }).RunnerImage | Should -Be 'param/runner:1'
            }
        }

        Context 'validation' {
            It 'rejects <Name>' -ForEach @(
                @{ Name = 'an unknown key'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; Cuont = 2 } }"; Expect = 'unknown setting Runner.Cuont' }
                @{ Name = 'a stored token'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r'; Token = 'ghp_x' }; Runner = @{ Image = 'i' } }"; Expect = 'GitHub.Token looks like a secret' }
                @{ Name = 'no owner'; Body = "@{ GitHub = @{ Repository = 'r' }; Runner = @{ Image = 'i' } }"; Expect = 'GitHub.Owner' }
                @{ Name = 'no image'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' } }"; Expect = 'Runner.Image is required' }
                @{ Name = 'too many runners'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; Count = 9 } }"; Expect = 'Runner.Count' }
                @{ Name = 'a project outside the prefix'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Prefix = 'acme-'; Project = 'other'; Runner = @{ Image = 'i' } }"; Expect = 'must start with Prefix' }
                @{ Name = 'a bad subnet'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Network = @{ Subnet = '10.0.0.0/40' } }"; Expect = 'Network.Subnet' }
                @{ Name = 'a gateway outside the subnet'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Network = @{ Subnet = '10.1.0.0/24'; Gateway = '10.2.0.1' }; Cache = @{ Ip = '10.1.0.10' } }"; Expect = 'Network.Gateway' }
                @{ Name = 'a runner group without an organization'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; Group = 'g' } }"; Expect = 'Runner.Group needs Org scope' }
                @{ Name = 'a repository with Org scope'; Body = "@{ GitHub = @{ Scope = 'Org'; Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' } }"; Expect = 'must be empty for Org scope' }
                @{ Name = 'a name format without {N}'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; NameFormat = 'same' } }"; Expect = 'must contain {N}' }
                @{ Name = 'a cache without an image'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Cache = @{ Enabled = `$true } }"; Expect = 'Cache.Image is required' }
                @{ Name = 'a bad pipe'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Docker = @{ Pipe = 'C:\pipe' } }"; Expect = 'Docker.Pipe' }
                @{ Name = 'a bad minimum'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Disk = @{ MinFreeGB = 'lots' } }"; Expect = 'Disk.MinFreeGB' }
                @{ Name = 'a bad warning level'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Disk = @{ WarnFreeGB = 'lots' } }"; Expect = 'Disk.WarnFreeGB' }
                @{ Name = 'a negative warning level'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Disk = @{ WarnFreeGB = -1 } }"; Expect = 'Disk.WarnFreeGB' }
                @{ Name = 'no runners per container'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; PerContainer = 0 } }"; Expect = 'Runner.PerContainer is ''0''' }
                @{ Name = 'too many runners per container'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; PerContainer = 17 } }"; Expect = 'Runner.PerContainer is ''17''' }
                @{ Name = 'a runners per container that isn''t a number'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; PerContainer = 'many' } }"; Expect = 'Runner.PerContainer is ''many''' }
                @{ Name = 'a name too long for the extra runners'; Body = "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i'; PerContainer = 16; NameFormat = '$('x' * 62){N}' } }"; Expect = 'too long for Runner.PerContainer 16' }
                @{ Name = 'a section that isn''t a table'; Body = "@{ GitHub = 'o/r'; Runner = @{ Image = 'i' } }"; Expect = 'GitHub must be a table' }
            ) {
                $path = New-TestConfig 'invalid' $Body
                { Get-FleetConfig -Path $path } | Should -Throw "*$Expect*"
                $result = Test-FleetConfig -Path $path
                $result.Valid | Should -BeFalse
                ($result.Problems -join "`n") | Should -BeLike "*$Expect*"
            }

            It 'reports a missing file' {
                { Get-FleetConfig -Path (Join-Path $script:configDir 'missing.psd1') } | Should -Throw '*doesn''t exist*'
            }

            It 'requires SchemaVersion in a file' {
                $path = New-TestConfig 'no-schema' "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' } }" -NoSchemaVersion
                { Get-FleetConfig -Path $path } | Should -Throw '*SchemaVersion is required: add SchemaVersion = 1*'
            }

            It 'refuses a schema it doesn''t read' {
                $path = New-TestConfig 'schema-2' "@{ SchemaVersion = 2; GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' } }"
                { Get-FleetConfig -Path $path } | Should -Throw "*SchemaVersion 2 isn't one this RunnerFleet reads (1)*"
            }

            It 'reports the schema it read' {
                (Get-FleetConfig -Path $script:minimalConfig).SchemaVersion | Should -Be 1
            }

            It 'reports every problem at once' {
                $path = New-TestConfig 'many' "@{ GitHub = @{ Owner = '' }; Runner = @{ Count = 0 } }"
                (Test-FleetConfig -Path $path).Problems.Count | Should -BeGreaterThan 2
            }

            It 'passes this repository''s and the other owner''s files' {
                (Test-FleetConfig -Path $script:repoConfig).Valid | Should -BeTrue
                (Test-FleetConfig -Path $script:orgConfig).Valid | Should -BeTrue
            }
        }
    }

    Describe 'Install-Compose' {
        It 'throws when the download fails' {
            Mock curl.exe { $global:LASTEXITCODE = 22 } -ModuleName RunnerFleet
            { Install-Compose -Destination $TestDrive } | Should -Throw '*downloading*failed: 22*'
        }

        It 'deletes a download that fails the SHA-256 check' {
            Mock curl.exe {
                $out = $args[[array]::IndexOf($args, '-o') + 1]
                Set-Content -Path $out -Value 'not docker compose'
                $global:LASTEXITCODE = 0
            } -ModuleName RunnerFleet
            { Install-Compose -Destination $TestDrive } | Should -Throw '*failed its SHA-256 check*'
            Get-ChildItem -Recurse -File $TestDrive | Should -BeNullOrEmpty
        }

        It 'keeps downloads in the configuration''s Compose.Directory' {
            Mock curl.exe { $global:LASTEXITCODE = 22 } -ModuleName RunnerFleet
            $path = New-TestConfig 'compose-dir' "@{ GitHub = @{ Owner = 'o'; Repository = 'r' }; Runner = @{ Image = 'i' }; Compose = @{ Directory = '$TestDrive\c' } }"
            { Install-Compose -ConfigPath $path } | Should -Throw
            Test-Path (Join-Path $TestDrive 'c') | Should -BeTrue
        }
    }

    Describe 'Test-FleetDiskSpace' {
        BeforeEach {
            Mock docker { $global:LASTEXITCODE = 0; 'D:\docker-data' } -ModuleName RunnerFleet
            Mock Get-PSDrive { [pscustomobject]@{ Free = 25GB } } -ModuleName RunnerFleet
        }

        It 'measures the drive of docker info''s data root' {
            $result = Test-FleetDiskSpace -MinFreeGB 20
            $result.DockerRootDir | Should -Be 'D:\docker-data'
            $result.Drive | Should -Be 'D'
            $result.FreeGB | Should -Be 25
            $result.Enough | Should -BeTrue
            Should -Invoke Get-PSDrive -ModuleName RunnerFleet -ParameterFilter { $Name -eq 'D' }
        }

        It 'is enough exactly at the minimum' {
            Mock Get-PSDrive { [pscustomobject]@{ Free = 20GB } } -ModuleName RunnerFleet
            (Test-FleetDiskSpace -MinFreeGB 20).Enough | Should -BeTrue
        }

        It 'is not enough below the minimum, and says how much is free' {
            Mock Get-PSDrive { [pscustomobject]@{ Free = 0.02GB } } -ModuleName RunnerFleet
            $result = Test-FleetDiskSpace -MinFreeGB 20
            $result.Enough | Should -BeFalse
            $result.Message | Should -Match 'only 0\.02 GB free on D:.*below the minimum of 20 GB'
        }

        It 'defaults to 20 GB, or FLEET_MIN_FREE_GB' {
            Mock Get-PSDrive { [pscustomobject]@{ Free = 19GB } } -ModuleName RunnerFleet
            (Test-FleetDiskSpace).MinFreeGB | Should -Be 20
            $env:FLEET_MIN_FREE_GB = '10'
            (Test-FleetDiskSpace).Enough | Should -BeTrue
        }

        It 'is off at 0' {
            Mock Get-PSDrive { [pscustomobject]@{ Free = 0 } } -ModuleName RunnerFleet
            $result = Test-FleetDiskSpace -MinFreeGB 0
            $result.Enough | Should -BeTrue
            $result.Message | Should -Match 'off'
        }

        It 'skips docker when given the data root' {
            (Test-FleetDiskSpace -DockerRootDir 'E:\docker').Drive | Should -Be 'E'
            Should -Invoke docker -ModuleName RunnerFleet -Times 0
        }

        It 'throws when docker is unavailable' {
            Mock docker { $global:LASTEXITCODE = 1 } -ModuleName RunnerFleet
            { Test-FleetDiskSpace -MinFreeGB 20 } | Should -Throw '*docker info failed*'
        }

        It 'throws on a minimum of <_>' -ForEach @('lots', '-1', 'NaN', 'Infinity') {
            { Test-FleetDiskSpace -MinFreeGB $_ } | Should -Throw '*must be a number of GB*'
        }
    }

    Describe 'Start-RunnerFleet' {
        BeforeEach {
            $global:ComposeCalls.Clear()
            Mock Get-PSDrive { [pscustomobject]@{ Free = 80GB } } -ModuleName RunnerFleet
            Mock gh { $global:LASTEXITCODE = 0; 'registration-token' } -ModuleName RunnerFleet
            Mock New-Item {} -ModuleName RunnerFleet
            # docker info gives the data root; docker ps and image inspect succeed with no output.
            Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'info') { 'C:\ProgramData\docker' } } -ModuleName RunnerFleet
        }

        Context 'this repository''s fleet' {
            It 'starts the cache and the runners with today''s names, a token for that call only, and the minimum' {
                Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST
                $up = Get-ComposeUp
                $up.Arguments[-3..-1] | Should -Be @('artifact-cache', 'runner1', 'runner2')
                $up.Arguments -join ' ' | Should -Not -Match 'nocache'
                $up.Env.RUNNER_TOKEN | Should -Be 'registration-token'
                $up.Env.RUNNER_REPO | Should -Be 'zippy1981/windows-nano-demos'
                $up.Env.FLEET_PROJECT | Should -Be 'windows-nano-ci'
                $up.Env.RUNNER_NAME_1 | Should -Be 'HOST-nano'
                $up.Env.RUNNER_NAME_3 | Should -Be 'HOST-nano3'
                $up.Env.CACHE_IMAGE | Should -Be 'windows-nano-artifact-cache:2025'
                $up.Env.FLEET_MIN_FREE_GB | Should -Be '20'
                $up.Env.FLEET_WARN_FREE_GB | Should -Be '40'
                $up.Env.RUNNER_COUNT | Should -BeNullOrEmpty -Because 'one runner per container leaves the environment as it was'
                Should -Invoke gh -ModuleName RunnerFleet -ParameterFilter { $args -contains 'repos/zippy1981/windows-nano-demos/actions/runners/registration-token' }
            }

            It 'leaves no token or compose variable behind' {
                $env:FLEET_PROJECT = 'windows-nano-mine'
                Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose
                $env:RUNNER_TOKEN | Should -BeNullOrEmpty
                $env:RUNNER_NAME_1 | Should -BeNullOrEmpty
                $env:FLEET_PROJECT | Should -Be 'windows-nano-mine'
            }

            It 'uses a token it is given instead of gh' {
                $token = ConvertTo-SecureString 'given-token' -AsPlainText -Force
                Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -RegistrationToken $token
                (Get-ComposeUp).Env.RUNNER_TOKEN | Should -Be 'given-token'
                Should -Invoke gh -ModuleName RunnerFleet -Times 0
            }

            It 'does nothing but check with -WhatIf' {
                Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -WhatIf
                $global:ComposeCalls | Should -BeNullOrEmpty
                Should -Invoke gh -ModuleName RunnerFleet -Times 0
            }

            It 'refuses while hand-started runners with the same names run' {
                Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'ps') { 'HOST-nano2|' } } -ModuleName RunnerFleet
                { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -NamePrefix HOST -WhatIf } | Should -Throw '*HOST-nano2*'
            }

            It 'refuses when an image is missing' {
                Mock docker { $global:LASTEXITCODE = [int]($args[0] -eq 'image') } -ModuleName RunnerFleet
                { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -WhatIf } | Should -Throw '*is not on this host*'
            }

            It 'refuses below the minimum free space' {
                Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
                { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -MinFreeGB 20 } | Should -Throw '*only 5 GB free*-SkipDiskCheck*'
                $global:ComposeCalls | Should -BeNullOrEmpty
            }

            It 'warns and starts with -SkipDiskCheck' {
                Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
                Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -MinFreeGB 20 -SkipDiskCheck -WarningVariable warned 3>$null
                $warned | Should -Match 'anyway'
                Get-ComposeUp | Should -Not -BeNullOrEmpty
            }

            It 'throws when compose up fails, and still removes the token' {
                function global:Invoke-FailingCompose { $global:LASTEXITCODE = 1 }
                { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FailingCompose } | Should -Throw '*compose up failed*'
                $env:RUNNER_TOKEN | Should -BeNullOrEmpty
            }

            It 'throws when there is no registration token' {
                Mock gh { $global:LASTEXITCODE = 1 } -ModuleName RunnerFleet
                { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose } | Should -Throw '*registration token*'
            }
        }

        Context 'another owner''s fleet' {
            It 'starts organization runners without the cache, on its pipe, group and network' {
                Mock Get-PSDrive { [pscustomobject]@{ Free = 60GB } } -ModuleName RunnerFleet
                Start-RunnerFleet -ConfigPath $script:orgConfig -ComposeExe Invoke-FakeCompose -NamePrefix WIN1
                $up = Get-ComposeUp
                $up.Arguments[-3..-1] | Should -Be @('runner1', 'runner2', 'runner3')
                $up.Arguments | Should -Not -Contain 'artifact-cache'
                ($up.Arguments -join ' ') | Should -Match 'compose\.nocache\.yaml'
                $up.Env.RUNNER_REPO | Should -Be 'acme-corp'
                $up.Env.FLEET_PROJECT | Should -Be 'acme-builders'
                $up.Env.FLEET_NETWORK | Should -Be 'acme-net'
                $up.Env.FLEET_SUBNET | Should -Be '10.99.0.0/24'
                $up.Env.DOCKER_PIPE | Should -Be '\\.\pipe\docker_engine_acme'
                $up.Env.RUNNER_GROUP | Should -Be 'windows'
                $up.Env.RUNNER_LABELS | Should -Be 'windows,containers'
                $up.Env.RUNNER_IMAGE | Should -Be 'acme/runner:ltsc2025'
                $up.Env.RUNNER_NAME_1 | Should -Be 'build-WIN1-1'
                $up.Env.CACHE_IMAGE | Should -BeNullOrEmpty
                $up.Env.FLEET_MIN_FREE_GB | Should -Be '50'
                $up.Env.FLEET_WARN_FREE_GB | Should -Be '40'
                Should -Invoke gh -ModuleName RunnerFleet -ParameterFilter { $args -contains 'orgs/acme-corp/actions/runners/registration-token' }
                Should -Invoke New-Item -ModuleName RunnerFleet -Times 0
            }

            It 'applies its own minimum free space' {
                Mock Get-PSDrive { [pscustomobject]@{ Free = 40GB } } -ModuleName RunnerFleet
            { Start-RunnerFleet -ConfigPath $script:orgConfig -ComposeExe Invoke-FakeCompose } | Should -Throw '*below the minimum of 50 GB*'
            }
        }
    }

    Describe 'the compose environment' {
        BeforeAll {
            $script:composeEnvironment = { param($Path, $Override) Get-FleetComposeEnvironment (Get-FleetConfig -Path $Path -Override $Override -ComputerName HOST) }
        }

        It 'passes the warning level, whatever the minimum is' {
            $environment = & (Get-Module RunnerFleet) $script:composeEnvironment $script:repoConfig @{ 'Disk.WarnFreeGB' = '65'; 'Disk.MinFreeGB' = '30' }
            $environment.FLEET_WARN_FREE_GB | Should -Be '65'
            $environment.FLEET_MIN_FREE_GB | Should -Be '30'
        }

        It 'passes 0 through, so the image''s warning is off' {
            (& (Get-Module RunnerFleet) $script:composeEnvironment $script:repoConfig @{ 'Disk.WarnFreeGB' = '0' }).FLEET_WARN_FREE_GB | Should -Be '0'
        }

        It 'passes RUNNER_COUNT only above one runner per container' -ForEach @(
            @{ PerContainer = 1; Expected = $null }, @{ PerContainer = 2; Expected = '2' }, @{ PerContainer = 16; Expected = '16' }
        ) {
            (& (Get-Module RunnerFleet) $script:composeEnvironment $script:repoConfig @{ 'Runner.PerContainer' = $PerContainer }).RUNNER_COUNT | Should -Be $Expected
        }

        It 'changes nothing else for the default of one runner per container' {
            $environment = & (Get-Module RunnerFleet) $script:composeEnvironment $script:repoConfig @{}
            # The variables every release before PerContainer and WarnFreeGB set, with this fixture's values
            $before = @{
                FLEET_PROJECT = 'windows-nano-ci'; FLEET_NETWORK = 'windows-nano-ci'; FLEET_SUBNET = '172.31.250.0/24'; FLEET_GATEWAY = '172.31.250.1'
                CACHE_IP = '172.31.250.10'; CACHE_IMAGE = 'windows-nano-artifact-cache:2025'; CACHE_ROOT = 'C:\ProgramData\windows-nano-demos\artifact-cache'
                RUNNER_IMAGE = 'windows-nano-gh-runner:2022'; RUNNER_REPO = 'zippy1981/windows-nano-demos'; RUNNER_LABELS = 'nanoserver,docker'
                RUNNER_GROUP = ''; DOCKER_PIPE = '\\.\pipe\docker_engine'; FLEET_MIN_FREE_GB = '20'
                RUNNER_NAME_1 = 'HOST-nano'; RUNNER_NAME_2 = 'HOST-nano2'; RUNNER_NAME_3 = 'HOST-nano3'; RUNNER_NAME_4 = 'HOST-nano4'; RUNNER_NAME_5 = 'HOST-nano5'
            }
            foreach ($name in $before.Keys) { $environment[$name] | Should -Be $before[$name] -Because $name }
            # Exactly one new value (the warning level, which the image's hook has always defaulted to 40), and no RUNNER_COUNT
            @($environment.Keys | Where-Object { $_ -notin $before.Keys } | Sort-Object) | Should -Be @('FLEET_WARN_FREE_GB', 'RUNNER_COUNT')
            $environment.FLEET_WARN_FREE_GB | Should -Be '40'
            $environment.RUNNER_COUNT | Should -BeNullOrEmpty
        }

        It 'leaves a variable unset, not empty, when Push-FleetEnvironment is given $null, and puts it back' {
            [Environment]::SetEnvironmentVariable('RUNNER_COUNT', '7')
            $saved = & (Get-Module RunnerFleet) { Push-FleetEnvironment -Environment @{ RUNNER_COUNT = $null } }
            [Environment]::GetEnvironmentVariable('RUNNER_COUNT') | Should -BeNullOrEmpty
            cmd.exe /c 'set RUNNER_COUNT 1>nul 2>nul'
            $LASTEXITCODE | Should -Be 1 -Because 'a child process must not see an empty RUNNER_COUNT'
            & (Get-Module RunnerFleet) { param($s) Pop-FleetEnvironment -Saved $s } $saved
            [Environment]::GetEnvironmentVariable('RUNNER_COUNT') | Should -Be '7'
        }
    }

    Describe 'Start-RunnerFleet with several runners per container' {
        BeforeEach {
            $global:ComposeCalls.Clear()
            $global:Now = [datetime]'2026-12-11T12:00:00'
            $global:Online = @()
            Mock Get-Date { $global:Now } -ModuleName RunnerFleet
            Mock Start-Sleep { $global:Now = $global:Now.AddSeconds($Seconds) } -ModuleName RunnerFleet
            Mock Get-PSDrive { [pscustomobject]@{ Free = 80GB } } -ModuleName RunnerFleet
            Mock New-Item {} -ModuleName RunnerFleet
            Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'info') { 'C:\ProgramData\docker' } } -ModuleName RunnerFleet
            # The registration token, or the runners GitHub lists as online
            Mock gh {
                $global:LASTEXITCODE = 0
                if ($args -contains 'repos/zippy1981/windows-nano-demos/actions/runners/registration-token') { 'registration-token' }
                elseif ($args -contains 'repos/zippy1981/windows-nano-demos/actions/runners') { $global:Online }
                else { throw "unexpected gh call: $args" }
            } -ModuleName RunnerFleet
        }

        It 'gives every container RUNNER_COUNT and waits for PerContainer x containers runners to register' {
            $global:Online = 'HOST-nano', 'HOST-nano-2', 'HOST-nano-3', 'HOST-nano2', 'HOST-nano2-2', 'HOST-nano2-3', 'unrelated'
            Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST -PerContainer 3
            (Get-ComposeUp).Env.RUNNER_COUNT | Should -Be '3'
            [Environment]::GetEnvironmentVariable('RUNNER_COUNT') | Should -BeNullOrEmpty -Because 'compose variables are removed afterwards'
            Should -Invoke gh -ModuleName RunnerFleet -ParameterFilter { $args -contains 'repos/zippy1981/windows-nano-demos/actions/runners' }
        }

        It 'takes PerContainer from the configuration file' {
            $path = New-TestConfig 'per-container-file' ((Get-Content $script:repoConfig -Raw) -replace "Count         = 5", "Count         = 5`n        PerContainer  = 2")
            $global:Online = 'HOST-nano', 'HOST-nano-2', 'HOST-nano2', 'HOST-nano2-2'
            Start-RunnerFleet -ConfigPath $path -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST
            (Get-ComposeUp).Env.RUNNER_COUNT | Should -Be '2'
        }

        It 'waits for runners that register late' {
            $global:Online = 'HOST-nano', 'HOST-nano2'
            $global:Polls = 0
            Mock gh {
                $global:LASTEXITCODE = 0
                if ($args -contains 'repos/zippy1981/windows-nano-demos/actions/runners/registration-token') { return 'registration-token' }
                $global:Polls++
                if ($global:Polls -ge 3) { 'HOST-nano', 'HOST-nano-2', 'HOST-nano2', 'HOST-nano2-2' } else { 'HOST-nano', 'HOST-nano2' }
            } -ModuleName RunnerFleet
            Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST -PerContainer 2
            $global:Polls | Should -Be 3
        }

        It 'fails naming the image when an old image registers one runner per container' {
            $global:Online = 'HOST-nano', 'HOST-nano2'
            { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST -PerContainer 2 -RegistrationTimeoutSeconds 30 } |
                Should -Throw '*image windows-nano-gh-runner:2022 registered only 2 of the 4 runners*not online: HOST-nano-2, HOST-nano2-2*too old for RUNNER_COUNT*'
            Should -Invoke Start-Sleep -ModuleName RunnerFleet
        }

        It 'does not count runners that are registered but offline, or another container''s' {
            # GitHub lists only the online ones to the module (the query filters them); a leftover -2 from a bigger earlier count is not online
            $global:Online = 'HOST-nano', 'HOST-nano2', 'HOST-nano3-2'
            { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST -PerContainer 2 -RegistrationTimeoutSeconds 0 } | Should -Throw '*registered only 2 of the 4*'
        }

        It 'checks once with a timeout of 0' {
            $global:Online = 'HOST-nano'
            { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 1 -NamePrefix HOST -PerContainer 2 -RegistrationTimeoutSeconds 0 } | Should -Throw '*registered only 1 of the 2*'
            Should -Invoke Start-Sleep -ModuleName RunnerFleet -Times 0
        }

        It 'throws when GitHub can''t be asked, rather than assume the runners registered' {
            Mock gh {
                if ($args -contains 'repos/zippy1981/windows-nano-demos/actions/runners/registration-token') { $global:LASTEXITCODE = 0; return 'registration-token' }
                $global:LASTEXITCODE = 1
            } -ModuleName RunnerFleet
            { Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 1 -NamePrefix HOST -PerContainer 2 } | Should -Throw '*listing the runners*failed*'
        }

        It 'does not ask GitHub about registrations with one runner per container' {
            Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Count 2 -NamePrefix HOST
            Should -Invoke gh -ModuleName RunnerFleet -Times 1
            Should -Invoke gh -ModuleName RunnerFleet -Times 0 -ParameterFilter { $args -contains 'repos/zippy1981/windows-nano-demos/actions/runners' }
        }

        It 'does nothing with -WhatIf' {
            Start-RunnerFleet -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -PerContainer 3 -WhatIf
            $global:ComposeCalls | Should -BeNullOrEmpty
            Should -Invoke gh -ModuleName RunnerFleet -Times 0
        }
    }

    Describe 'Start-RepoRunner' {
        BeforeEach {
            $global:ComposeCalls.Clear()
            Mock Get-PSDrive { [pscustomobject]@{ Free = 80GB } } -ModuleName RunnerFleet
            Mock gh { $global:LASTEXITCODE = 0; 'registration-token' } -ModuleName RunnerFleet
            Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'info') { 'C:\ProgramData\docker' } } -ModuleName RunnerFleet
        }

        It 'names windows-nano-baseimages runners <host>-base, in a project named after it' {
            Start-RepoRunner -ConfigPath $script:repoConfig -Repo zippy1981/windows-nano-baseimages -ComposeExe Invoke-FakeCompose
            $up = Get-ComposeUp
            $up.Env.FLEET_PROJECT | Should -Be 'windows-nano-baseimages'
            $up.Env.RUNNER_NAME_PREFIX | Should -Be "$env:COMPUTERNAME-base"
            $up.Env.RUNNER_REPO | Should -Be 'zippy1981/windows-nano-baseimages'
            $up.Arguments[-2..-1] | Should -Be @('runner1', 'runner2')
        }

        It 'passes the warning level, and RUNNER_COUNT only above one runner per container' {
            Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -ComposeExe Invoke-FakeCompose -Count 1
            $up = Get-ComposeUp
            $up.Env.FLEET_WARN_FREE_GB | Should -Be '40'
            $up.Env.RUNNER_COUNT | Should -BeNullOrEmpty
        }

        It 'runs several runners per container and waits for them to register' {
            $global:Now = [datetime]'2026-12-11T12:00:00'
            Mock Get-Date { $global:Now } -ModuleName RunnerFleet
            Mock Start-Sleep { $global:Now = $global:Now.AddSeconds($Seconds) } -ModuleName RunnerFleet
            Mock gh {
                $global:LASTEXITCODE = 0
                if ($args -contains 'repos/a/b/actions/runners/registration-token') { return 'registration-token' }
                if ($args -contains 'repos/a/b/actions/runners') { "$env:COMPUTERNAME-b1", "$env:COMPUTERNAME-b1-2", "$env:COMPUTERNAME-b1-3" }
            } -ModuleName RunnerFleet
            Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -NamePrefix "$env:COMPUTERNAME-b" -ComposeExe Invoke-FakeCompose -Count 1 -PerContainer 3
            (Get-ComposeUp).Env.RUNNER_COUNT | Should -Be '3'
        }

        It 'fails naming the image when an old image registers one runner per container' {
            $global:Now = [datetime]'2026-12-11T12:00:00'
            Mock Get-Date { $global:Now } -ModuleName RunnerFleet
            Mock Start-Sleep { $global:Now = $global:Now.AddSeconds($Seconds) } -ModuleName RunnerFleet
            Mock gh {
                $global:LASTEXITCODE = 0
                if ($args -contains 'repos/a/b/actions/runners/registration-token') { return 'registration-token' }
                "$env:COMPUTERNAME-b1", "$env:COMPUTERNAME-b2"
            } -ModuleName RunnerFleet
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -NamePrefix "$env:COMPUTERNAME-b" -ComposeExe Invoke-FakeCompose -Count 2 -PerContainer 2 -RegistrationTimeoutSeconds 20 } |
                Should -Throw '*image windows-nano-gh-runner:2022 registered only 2 of the 4 runners*'
        }

        It 'adds the prefix to a project name that lacks it' {
            Start-RepoRunner -ConfigPath $script:repoConfig -Repo someone/Other-Repo -ComposeExe Invoke-FakeCompose -Count 1
            $up = Get-ComposeUp
            $up.Env.FLEET_PROJECT | Should -Be 'windows-nano-other-repo'
            $up.Env.RUNNER_NAME_PREFIX | Should -Be "$env:COMPUTERNAME-Other-Repo"
        }

        It 'joins another owner''s network with its pipe' {
            Start-RepoRunner -ConfigPath $script:orgConfig -Repo acme-corp/tools -ComposeExe Invoke-FakeCompose -MinFreeGB 1
            $up = Get-ComposeUp
            $up.Env.FLEET_PROJECT | Should -Be 'acme-tools'
            $up.Env.FLEET_NETWORK | Should -Be 'acme-net'
            $up.Env.DOCKER_PIPE | Should -Be '\\.\pipe\docker_engine_acme'
            $up.Env.RUNNER_GROUP | Should -Be ''
        }

        It 'refuses the fleet''s own repository, its project and projects outside the prefix' {
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo zippy1981/windows-nano-demos -ComposeExe Invoke-FakeCompose } | Should -Throw '*Start-RunnerFleet*'
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -Project windows-nano-ci -ComposeExe Invoke-FakeCompose } | Should -Throw '*fleet''s project*'
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -Project elsewhere -ComposeExe Invoke-FakeCompose } | Should -Throw '*prefix*'
        }

        It 'refuses when the fleet network is missing' {
            Mock docker { $global:LASTEXITCODE = [int]($args[0] -eq 'network') } -ModuleName RunnerFleet
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -ComposeExe Invoke-FakeCompose } | Should -Throw '*start the fleet first*'
        }

        It 'refuses below the minimum free space, unless -SkipDiskCheck' {
            Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -ComposeExe Invoke-FakeCompose -WhatIf } | Should -Throw '*only 5 GB free*'
            { Start-RepoRunner -ConfigPath $script:repoConfig -Repo a/b -ComposeExe Invoke-FakeCompose -SkipDiskCheck -WhatIf 3>$null } | Should -Not -Throw
        }
    }

    Describe 'Stop-ActionRunner' {
        BeforeEach {
            Mock Start-Sleep {} -ModuleName RunnerFleet
            $global:Stopped = [Collections.Generic.List[string]]::new()
            Mock docker {
                $global:LASTEXITCODE = 0
                switch ($args[0]) {
                    'ps' {
                        'HOST-nano|windows-nano-gh-runner:2022|'
                        'windows-nano-ci-runner1-1|windows-nano-gh-runner:2022|windows-nano-ci'
                        'someone-else-runner1-1|windows-nano-gh-runner:2022|someone-else'
                        'web|nginx|'
                    }
                    'inspect' { "RUNNER_NAME=$($args[-1])", 'RUNNER_URL=https://github.com/o/r' }
                    'stop' { $global:Stopped.Add($args[-1]) }
                }
            } -ModuleName RunnerFleet
            Mock gh { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
        }

        It 'stops idle hand-started runners and skips compose and other containers' {
            $result = Stop-ActionRunner -ConfigPath $script:repoConfig -NamePattern 'HOST-nano*'
            $global:Stopped | Should -Be @('HOST-nano')
            $result.Result | Should -Be 'Stopped'
        }

        It 'with -IncludeFleet, stops compose runners with the prefix only' {
            Stop-ActionRunner -ConfigPath $script:repoConfig -NamePattern 'HOST-nano*' -IncludeFleet 3>$null | Out-Null
            $global:Stopped | Should -Be @('HOST-nano', 'windows-nano-ci-runner1-1')
        }

        It 'never stops a named container outside the prefix' {
            Stop-ActionRunner -ConfigPath $script:repoConfig -Container someone-else-runner1-1, web 3>$null | Out-Null
            $global:Stopped | Should -BeNullOrEmpty
        }

        It 'selects fleet containers by name with -Container' {
            Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1 | Out-Null
            $global:Stopped | Should -Be @('windows-nano-ci-runner1-1')
        }

        It 'stops nothing with -WhatIf' {
            (Stop-ActionRunner -ConfigPath $script:repoConfig -NamePattern 'HOST-nano*' -WhatIf).Result | Should -Be 'WhatIf'
            $global:Stopped | Should -BeNullOrEmpty
        }

        It 'leaves busy runners running after the drain time, and throws' {
            Mock gh { $global:LASTEXITCODE = 0; '{"name":"HOST-nano","busy":true}' } -ModuleName RunnerFleet
            { Stop-ActionRunner -ConfigPath $script:repoConfig -NamePattern 'HOST-nano*' -DrainMinutes 0 } | Should -Throw '*still busy*'
            $global:Stopped | Should -BeNullOrEmpty
        }

        It 'stops busy runners with -Force' {
            Mock gh { $global:LASTEXITCODE = 0; '{"name":"HOST-nano","busy":true}' } -ModuleName RunnerFleet
            (Stop-ActionRunner -ConfigPath $script:repoConfig -NamePattern 'HOST-nano*' -DrainMinutes 0 -Force).Result | Should -Be 'Stopped (forced while busy)'
        }

        It 'asks an organization about its runners' {
            Mock docker {
                $global:LASTEXITCODE = 0
                switch ($args[0]) {
                    'ps' { 'acme-builders-runner1-1|acme/runner:ltsc2025|acme-builders' }
                    'inspect' { 'RUNNER_NAME=build-1', 'RUNNER_URL=https://github.com/acme-corp' }
                }
            } -ModuleName RunnerFleet
            Stop-ActionRunner -ConfigPath $script:orgConfig -Container acme-builders-runner1-1 | Out-Null
            Should -Invoke gh -ModuleName RunnerFleet -ParameterFilter { $args -contains 'orgs/acme-corp/actions/runners' }
        }

        Context 'a container with several runners (RUNNER_COUNT)' {
            BeforeEach {
                # One compose runner container, named windows-nano-ci-runner1-1, registered as HOST-nano, HOST-nano-2 and HOST-nano-3
                Mock docker {
                    $global:LASTEXITCODE = 0
                    switch ($args[0]) {
                        'ps' { 'windows-nano-ci-runner1-1|windows-nano-gh-runner:2025|windows-nano-ci' }
                        'inspect' { 'RUNNER_NAME=HOST-nano', 'RUNNER_COUNT=3', 'RUNNER_URL=https://github.com/o/r' }
                        'stop' { $global:Stopped.Add($args[-1]) }
                    }
                } -ModuleName RunnerFleet
                $global:BusyRunners = @()
                Mock gh {
                    $global:LASTEXITCODE = 0
                    foreach ($name in 'HOST-nano', 'HOST-nano-2', 'HOST-nano-3', 'HOST-nano-4') { '{{"name":"{0}","busy":{1}}}' -f $name, ($global:BusyRunners -contains $name).ToString().ToLower() }
                } -ModuleName RunnerFleet
            }

            It 'stops the container when none of its runners is busy' {
                (Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1).Result | Should -Be 'Stopped'
                $global:Stopped | Should -Be @('windows-nano-ci-runner1-1')
            }

            It 'never stops it mid-job while <Busy> is busy' -ForEach @(
                @{ Busy = 'HOST-nano' }, @{ Busy = 'HOST-nano-2' }, @{ Busy = 'HOST-nano-3' }
            ) {
                $global:BusyRunners = @($Busy)
                { Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1 -DrainMinutes 0 } | Should -Throw '*still busy*'
                $global:Stopped | Should -BeNullOrEmpty
            }

            It 'waits for the last runner to finish, then stops it' {
                $global:BusyRunners = @('HOST-nano-3')
                $global:Polls = 0
                Mock Start-Sleep { $global:Polls++; $global:BusyRunners = @() } -ModuleName RunnerFleet
                Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1 | Out-Null
                $global:Polls | Should -Be 1
                $global:Stopped | Should -Be @('windows-nano-ci-runner1-1')
            }

            It 'ignores a runner beyond RUNNER_COUNT, such as one left registered by an earlier, larger count' {
                $global:BusyRunners = @('HOST-nano-4')
                Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1 | Out-Null
                $global:Stopped | Should -Be @('windows-nano-ci-runner1-1')
            }

            It 'stops a busy container with -Force after the drain time' {
                $global:BusyRunners = @('HOST-nano-2')
                (Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1 -DrainMinutes 0 -Force).Result | Should -Be 'Stopped (forced while busy)'
            }

            It 'treats an unreadable RUNNER_COUNT as one runner' {
                Mock docker {
                    $global:LASTEXITCODE = 0
                    switch ($args[0]) {
                        'ps' { 'windows-nano-ci-runner1-1|windows-nano-gh-runner:2025|windows-nano-ci' }
                        'inspect' { 'RUNNER_NAME=HOST-nano', 'RUNNER_COUNT=lots', 'RUNNER_URL=https://github.com/o/r' }
                        'stop' { $global:Stopped.Add($args[-1]) }
                    }
                } -ModuleName RunnerFleet
                $global:BusyRunners = @('HOST-nano-2')
                Stop-ActionRunner -ConfigPath $script:repoConfig -Container windows-nano-ci-runner1-1 | Out-Null
                $global:Stopped | Should -Be @('windows-nano-ci-runner1-1')
            }

            It 'reports the container busy to host maintenance while any runner is busy' {
                $global:BusyRunners = @('HOST-nano-3')
                $busy = & (Get-Module RunnerFleet) { param($Path) Get-BusyFleetRunner -Config (Get-FleetConfig -Path $Path) } $script:repoConfig
                @($busy).Container | Should -Be @('windows-nano-ci-runner1-1')
                $global:BusyRunners = @()
                & (Get-Module RunnerFleet) { param($Path) Get-BusyFleetRunner -Config (Get-FleetConfig -Path $Path) } $script:repoConfig | Should -BeNullOrEmpty
            }
        }

        It 'says so when nothing is running' {
            Mock docker { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
            Stop-ActionRunner -ConfigPath $script:repoConfig | Should -BeNullOrEmpty
        }
    }

    Describe 'Set-RunnerCount with several runners per container' {
        It 'drains a container with several runners before scaling it down, through the real Stop-ActionRunner' {
            $global:Stopped = [Collections.Generic.List[string]]::new()
            $global:BusyRunners = @('HOST-nano2-2')
            Mock Start-Sleep {} -ModuleName RunnerFleet
            Mock docker {
                $global:LASTEXITCODE = 0
                switch ($args[0]) {
                    'ps' {
                        if ($args -contains '-a') { 'windows-nano-ci|runner1|windows-nano-ci-runner1-1|running'; 'windows-nano-ci|runner2|windows-nano-ci-runner2-1|running' }
                        else { 'windows-nano-ci-runner1-1|windows-nano-gh-runner:2025|windows-nano-ci'; 'windows-nano-ci-runner2-1|windows-nano-gh-runner:2025|windows-nano-ci' }
                    }
                    'inspect' {
                        $name = $args[-1] -eq 'windows-nano-ci-runner1-1' ? 'HOST-nano' : 'HOST-nano2'
                        "RUNNER_NAME=$name", 'RUNNER_COUNT=2', 'RUNNER_URL=https://github.com/o/r'
                    }
                    'stop' { $global:Stopped.Add($args[-1]) }
                }
            } -ModuleName RunnerFleet
            Mock gh {
                $global:LASTEXITCODE = 0
                foreach ($name in 'HOST-nano', 'HOST-nano-2', 'HOST-nano2', 'HOST-nano2-2') { '{{"name":"{0}","busy":{1}}}' -f $name, ($global:BusyRunners -contains $name).ToString().ToLower() }
            } -ModuleName RunnerFleet
            { Set-RunnerCount -ConfigPath $script:repoConfig -Count 1 -DrainMinutes 0 } | Should -Throw '*still busy*HOST-nano2*'
            $global:Stopped | Should -BeNullOrEmpty
            $global:BusyRunners = @()
            Set-RunnerCount -ConfigPath $script:repoConfig -Count 1 | Out-Null
            $global:Stopped | Should -Be @('windows-nano-ci-runner2-1')
        }
    }

    Describe 'Set-RunnerCount' {
        BeforeEach {
            Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
            Mock Stop-ActionRunner {} -ModuleName RunnerFleet
            Mock docker {
                $global:LASTEXITCODE = 0
                switch ($args[0]) {
                    'info' { 'C:\ProgramData\docker' }
                    'ps' {
                        'windows-nano-ci|runner1|windows-nano-ci-runner1-1|running'
                        'windows-nano-ci|runner2|windows-nano-ci-runner2-1|exited'
                        'someone-else|runner1|someone-else-runner1-1|running'
                    }
                }
            } -ModuleName RunnerFleet
        }

        It 'refuses to start runners below the minimum' {
            { Set-RunnerCount -ConfigPath $script:repoConfig -Count 2 -MinFreeGB 20 -WhatIf } | Should -Throw '*Starting windows-nano-ci-runner2-1 refused*'
        }

        It 'starts them with -SkipDiskCheck' {
            Set-RunnerCount -ConfigPath $script:repoConfig -Count 2 -MinFreeGB 20 -SkipDiskCheck 3>$null
            Should -Invoke docker -ModuleName RunnerFleet -ParameterFilter { $args[0] -eq 'start' }
        }

        It 'stops runners above the count through Stop-ActionRunner, never outside the prefix, without checking the disk' {
            Set-RunnerCount -ConfigPath $script:repoConfig -Count 0
            Should -Invoke Stop-ActionRunner -ModuleName RunnerFleet -ParameterFilter { $Container -contains 'windows-nano-ci-runner1-1' -and $Container -notcontains 'someone-else-runner1-1' }
            Should -Invoke Get-PSDrive -ModuleName RunnerFleet -Times 0
        }

        It 'refuses a project outside the prefix' {
            { Set-RunnerCount -ConfigPath $script:repoConfig -Count 0 -Project someone-else } | Should -Throw '*prefix*'
        }

        It 'warns about runners it can''t create' {
            Set-RunnerCount -ConfigPath $script:repoConfig -Count 3 -SkipDiskCheck -WarningVariable warned 3>$null
            $warned -join "`n" | Should -Match 'no runner3; create them with Start-RunnerFleet -Count 3'
        }

        It 'throws when there are no runner containers with the prefix' {
            { Set-RunnerCount -ConfigPath $script:orgConfig -Count 1 } | Should -Throw '*no compose runner containers with the prefix acme-*'
        }
    }

    Describe 'Invoke-FleetMaintenance' {
        BeforeAll {
            $script:t0 = [DateTimeOffset]::new(2026, 12, 11, 12, 0, 0, [timespan]::Zero)
            function script:New-ImageLine([string]$Id, [string]$Repository, [string]$Tag, [DateTimeOffset]$Created) {
                "sha256:$Id|$Repository|$Tag|$($Created.ToString('yyyy-MM-dd HH:mm:ss')) +0000 UTC"
            }
            $script:week = [timespan]::FromDays(7)
        }

        BeforeEach {
            $t0 = $script:t0
            $global:Now = $t0
            $global:Fake = @{
                Images          = @(
                    (New-ImageLine 'aaa' '<none>' '<none>' $t0.AddDays(-30))
                    (New-ImageLine 'bbb' '<none>' '<none>' $t0.AddDays(-30))
                    (New-ImageLine 'ccc' '<none>' '<none>' $t0.AddDays(-30))
                    (New-ImageLine 'old' 'acme/app' 'ci-old' $t0.AddDays(-10))
                    (New-ImageLine 'edge' 'acme/app' 'ci-exactly' $t0.AddDays(-7))
                    (New-ImageLine 'over' 'acme/app' 'ci-over' $t0.AddDays(-7).AddSeconds(-1))
                    (New-ImageLine 'under' 'acme/app' 'ci-under' $t0.AddDays(-7).AddSeconds(1))
                    (New-ImageLine 'used' 'acme/app' 'ci-used' $t0.AddDays(-20))
                    (New-ImageLine 'runner' 'windows-nano-gh-runner' '2022' $t0.AddDays(-40))
                    (New-ImageLine 'cache' 'windows-nano-artifact-cache' '2025' $t0.AddDays(-40))
                    (New-ImageLine 'web' 'nginx' 'latest' $t0.AddDays(-40))
                    'sha256:nodate|acme/app|ci-nodate|not a date'
                )
                # Dangling images that only docker image ls --filter dangling=true shows (issue #17)
                HiddenDangling  = @()
                Ids             = @{ 'windows-nano-gh-runner:2022' = 'sha256:runner'; 'windows-nano-artifact-cache:2025' = 'sha256:cache' }
                ContainerIds    = @('c1')
                ContainerImages = @('sha256:ccc', 'sha256:used', 'sha256:runner')
                # Containers docker ps -a listed that are removed before docker inspect asks about them
                Gone            = @()
                InspectError    = $null
                Runners         = @('windows-nano-ci-runner1-1|windows-nano-gh-runner:2022|windows-nano-ci', 'web|nginx|', 'someone-else-runner1-1|windows-nano-gh-runner:2022|someone-else')
                Refuse          = @('sha256:bbb')
                Rmi             = [Collections.Generic.List[string]]::new()
                Calls           = [Collections.Generic.List[string]]::new()
                GhCalls         = 0
                BusyFromCall    = 0
                BusyUntil       = [DateTimeOffset]::MinValue
                Free            = @(5.5, 9.25)
                DiskCalls       = 0
            }
            Mock Get-Date { $global:Now.UtcDateTime } -ModuleName RunnerFleet
            Mock Start-Sleep { $global:Now = $global:Now.AddSeconds($Seconds); $global:Fake.Calls.Add('sleep') } -ModuleName RunnerFleet
            Mock Test-FleetElevated { $true } -ModuleName RunnerFleet
            Mock Test-FleetDiskSpace {
                $free = $global:Fake.Free[[math]::Min($global:Fake.DiskCalls, $global:Fake.Free.Count - 1)]
                $global:Fake.DiskCalls++
                [pscustomobject]@{ DockerRootDir = 'D:\docker'; Drive = 'D'; FreeGB = $free; Enough = $true }
            } -ModuleName RunnerFleet
            Mock gh {
                $global:LASTEXITCODE = 0
                $global:Fake.GhCalls++
                $busy = ($global:Fake.BusyFromCall -and $global:Fake.GhCalls -ge $global:Fake.BusyFromCall) -or $global:Now -lt $global:Fake.BusyUntil
                '{"name":"windows-nano-ci-runner1-1","busy":' + ($busy ? 'true' : 'false') + '}'
            } -ModuleName RunnerFleet
            Mock docker {
                $global:LASTEXITCODE = 0
                $global:Fake.Calls.Add(($args -join ' '))
                switch ($args[0]) {
                    'image' {
                        if ($args[1] -eq 'ls' -and $args -contains 'dangling=true') {
                            @($global:Fake.Images | Where-Object { $_ -match '^[^|]+\|<none>\|<none>\|' }) + @($global:Fake.HiddenDangling)
                        }
                        elseif ($args[1] -eq 'ls') { $global:Fake.Images }
                        elseif ($global:Fake.Ids.ContainsKey($args[-1])) { $global:Fake.Ids[$args[-1]] }
                        else { $global:LASTEXITCODE = 1 }
                    }
                    'ps' { if ($args -contains '-a') { $global:Fake.ContainerIds } else { $global:Fake.Runners } }
                    'inspect' {
                        if ($args -contains '-f') { "RUNNER_NAME=$($args[-1])", 'RUNNER_URL=https://github.com/zippy1981/windows-nano-demos' }
                        elseif ($global:Fake.InspectError) { $global:LASTEXITCODE = 1; $global:Fake.InspectError }
                        else {
                            # docker inspect prints what it found, then fails if any container no longer exists.
                            $gone = @($args | Where-Object { $global:Fake.Gone -contains $_ })
                            $asked = @($args | Where-Object { $global:Fake.ContainerIds -contains $_ })
                            if ($asked.Count -gt $gone.Count) { $global:Fake.ContainerImages }
                            foreach ($id in $gone) { $global:LASTEXITCODE = 1; Write-Error "Error: No such container: $id" -ErrorAction Continue }
                        }
                    }
                    'rmi' {
                        $global:Fake.Rmi.Add($args[1])
                        if ($global:Fake.Refuse -contains $args[1]) { 'Error response from daemon: conflict: unable to delete (cannot be forced)'; $global:LASTEXITCODE = 1 }
                        else { "Deleted: $($args[1])" }
                    }
                    'system' { 'TYPE   TOTAL', 'Images 12' }
                }
            } -ModuleName RunnerFleet
        }

        AfterAll {
            $global:Fake = $null
            $global:Now = $null
        }

        Context 'a container removed between docker ps and docker inspect' {
            It 'asks again one container at a time, skips the one that is gone, and still keeps images in use' {
                $global:Fake.ContainerIds = @('c1', 'gone')
                $global:Fake.Gone = @('gone')
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null 6>$null
                $result.Status | Should -Be 'Completed'
                ($result.Kept | Where-Object Category -EQ 'InUse').Id | Should -Contain 'sha256:ccc'
                $global:Fake.Rmi | Should -Not -Contain 'sha256:ccc'
                $global:Fake.Calls | Should -Contain 'inspect --format {{.Image}} c1'
                $global:Fake.Calls | Should -Contain 'inspect --format {{.Image}} gone'
            }

            It 'still fails on any other docker inspect error, and removes nothing' {
                $global:Fake.InspectError = 'Error response from daemon: the daemon is shutting down'
                { Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null 6>$null } | Should -Throw '*docker inspect*shutting down*'
                $global:Fake.Rmi | Should -BeNullOrEmpty
            }
        }

        Context 'a busy runner' {
            BeforeEach { $global:Fake.BusyFromCall = 1 }

            It 'does nothing, and names the busy runner' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -WarningVariable warned -WarningAction SilentlyContinue
                $result.Status | Should -Be 'Busy'
                $result.BusyRunners.RunnerName | Should -Be 'windows-nano-ci-runner1-1'
                $global:Fake.Rmi | Should -BeNullOrEmpty
                Should -Invoke docker -ModuleName RunnerFleet -Times 0 -ParameterFilter { $args[0] -eq 'image' -and $args[1] -eq 'ls' }
                "$warned" | Should -Match 'windows-nano-ci-runner1-1'
            }

            It 'still reports free space first' {
                (Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null).FreeGBBefore | Should -Be 5.5
            }

            It 'never stops, removes or recreates containers' {
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null | Out-Null
                $global:Fake.Calls | Where-Object { $_ -match '^(stop|kill|rm|start|restart|compose|container)\b' } | Should -BeNullOrEmpty
            }

            It 'does not wait without -Wait' {
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null | Out-Null
                Should -Invoke Start-Sleep -ModuleName RunnerFleet -Times 0
            }

            It 'gives up when -Wait runs out, polling at -PollSeconds' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -Wait 00:01:00 -PollSeconds 20 3>$null
                $result.Status | Should -Be 'Busy'
                Should -Invoke Start-Sleep -ModuleName RunnerFleet -Times 3 -Exactly -ParameterFilter { $Seconds -eq 20 }
                $global:Fake.Rmi | Should -BeNullOrEmpty
            }

            It 'carries on once the runner goes idle within -Wait' {
                $global:Fake.BusyFromCall = 0
                $global:Fake.BusyUntil = $script:t0.AddSeconds(30)
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -Wait 00:05:00 -PollSeconds 20
                $result.Status | Should -Be 'Completed'
                Should -Invoke Start-Sleep -ModuleName RunnerFleet -Times 2 -Exactly
                $global:Fake.Rmi.Count | Should -BeGreaterThan 0
            }

            It 'fails closed when GitHub can''t be asked' {
                Mock gh { $global:LASTEXITCODE = 1 } -ModuleName RunnerFleet
                { Invoke-FleetMaintenance -ConfigPath $script:repoConfig } | Should -Throw '*listing the runners*'
                $global:Fake.Rmi | Should -BeNullOrEmpty
            }
        }

        It 'checks again before the first removal, and removes nothing if a runner became busy' {
            $global:Fake.BusyFromCall = 2
            $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null
            $result.Status | Should -Be 'Busy'
            $global:Fake.Rmi | Should -BeNullOrEmpty
        }

        Context 'dangling images' {
            It 'removes each by id with docker rmi, skips one docker refuses, and counts it' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig
                $result.Status | Should -Be 'Completed'
                $global:Fake.Rmi | Should -Be @('sha256:aaa', 'sha256:bbb')
                $result.Removed.Id | Should -Be @('sha256:aaa')
                $result.RemovedCount | Should -Be 1
                $result.RefusedCount | Should -Be 1
                ($result.Kept | Where-Object Id -EQ 'sha256:bbb').Reason | Should -Match 'docker rmi refused: Error response.*conflict'
            }

            It 'removes dangling images that only the dangling filter shows (issue #17)' {
                $t0 = [DateTimeOffset]::new(2026, 12, 11, 12, 0, 0, [timespan]::Zero)
                $global:Fake.HiddenDangling = @(
                    (New-ImageLine 'hid1' '<none>' '<none>' $t0.AddDays(-1))
                    (New-ImageLine 'hid2' '<none>' '<none>' $t0.AddDays(-2))
                    (New-ImageLine 'aaa' '<none>' '<none>' $t0.AddDays(-30))
                )
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig
                $result.Status | Should -Be 'Completed'
                @($global:Fake.Rmi | Sort-Object) | Should -Be @('sha256:aaa', 'sha256:bbb', 'sha256:hid1', 'sha256:hid2')
                $global:Fake.Rmi | Where-Object { $_ -eq 'sha256:aaa' } | Should -HaveCount 1 -Because 'an image both listings show is removed once'
                $global:Fake.Calls | Where-Object { $_ -match '^image ls .*--filter dangling=true' } | Should -Not -BeNullOrEmpty
            }

            It 'keeps a dangling image a container was created from, without asking docker' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig
                ($result.Kept | Where-Object Id -EQ 'sha256:ccc').Category | Should -Be 'InUse'
                $global:Fake.Rmi | Should -Not -Contain 'sha256:ccc'
            }

            It 'leaves tagged images alone without -StaleCiOlderThan' {
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig | Out-Null
                $global:Fake.Rmi | Where-Object { $_ -notmatch '^sha256:' } | Should -BeNullOrEmpty
            }

            It 'never prunes or forces, and touches nothing but images' {
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week | Out-Null
                $global:Fake.Calls | Where-Object { $_ -match 'prune|--force|\s-f\s' -and $_ -notmatch '^inspect -f' } | Should -BeNullOrEmpty
                $global:Fake.Calls | Where-Object { $_ -match '^(stop|kill|rm|start|restart|compose|container|network|volume)\b' } | Should -BeNullOrEmpty
            }

            It 'reports free space before and after, and docker system df' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig
                $result.FreeGBBefore | Should -Be 5.5
                $result.FreeGBAfter | Should -Be 9.25
                $result.DockerRootDir | Should -Be 'D:\docker'
                $result.SystemDf | Should -Contain 'Images 12'
            }

            It 'carries on when docker system df fails' {
                Mock docker {
                    $global:LASTEXITCODE = 0
                    switch ($args[0]) {
                        'image' { if ($args[1] -eq 'ls') { $global:Fake.Images } else { $global:LASTEXITCODE = 1 } }
                        'rmi' { "Deleted: $($args[1])" }
                        'system' { $global:LASTEXITCODE = 1 }
                    }
                } -ModuleName RunnerFleet
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig 3>$null
                $result.SystemDf | Should -BeNullOrEmpty
                $result.Status | Should -Be 'Completed'
            }
        }

        Context '-WhatIf' {
            It 'plans the removals and changes nothing' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week -WhatIf
                $global:Fake.Rmi | Should -BeNullOrEmpty
                $result.RemovedCount | Should -Be 0
                $result.WouldRemove.Id | Should -Be @('sha256:aaa', 'sha256:bbb', 'sha256:old', 'sha256:over')
                $result.WouldRemoveCount | Should -Be 4
            }

            It 'still reads: docker system df and the busy check' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -WhatIf
                $result.SystemDf | Should -Not -BeNullOrEmpty
                $global:Fake.GhCalls | Should -BeGreaterThan 0
            }
        }

        Context 'stale CI images' {
            It 'removes matching images older than the threshold, by tag and not id' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week
                $global:Fake.Rmi | Should -Contain 'acme/app:ci-old'
                $global:Fake.Rmi | Should -Contain 'acme/app:ci-over'
                $result.Removed.Kind | Should -Contain 'StaleCi'
            }

            It 'keeps an image exactly at the threshold, and one a second younger' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-exactly'
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-under'
                ($result.Kept | Where-Object Image -Like 'acme/app:ci-exactly*').Category | Should -Be 'TooNew'
                ($result.Kept | Where-Object Image -Like 'acme/app:ci-under*').Category | Should -Be 'TooNew'
            }

            It 'removes the exact-age image once the threshold is a second shorter' {
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan ($script:week - [timespan]::FromSeconds(1)) | Out-Null
                $global:Fake.Rmi | Should -Contain 'acme/app:ci-exactly'
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-under'
            }

            It 'keeps an image a container was created from' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-used'
                ($result.Kept | Where-Object Image -Like 'acme/app:ci-used*').Category | Should -Be 'InUse'
            }

            It 'keeps an image whose age it can''t read' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-nodate'
                ($result.Kept | Where-Object Image -Like 'acme/app:ci-nodate*').Category | Should -Be 'AgeUnknown'
            }

            It 'never removes the fleet''s runner or cache image, even if a pattern matches them' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan 1.00:00:00 -StaleCiPattern '*windows-nano*', '*:2022'
                $global:Fake.Rmi | Should -Not -Contain 'windows-nano-gh-runner:2022'
                $global:Fake.Rmi | Should -Not -Contain 'windows-nano-artifact-cache:2025'
                @($result.Kept | Where-Object Category -EQ 'Protected').Count | Should -Be 2
            }

            It 'protects an image sharing the runner image''s id under another tag' {
                $global:Fake.Images += New-ImageLine 'runner' 'acme/app' 'ci-runner-copy' $script:t0.AddDays(-90)
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week | Out-Null
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-runner-copy'
            }

            It 'protects images matching HandStarted.ImagePattern' {
                $global:Fake.Images += New-ImageLine 'hand' 'x/windows-nano-gh-runner' 'ci-1' $script:t0.AddDays(-90)
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week | Out-Null
                $global:Fake.Rmi | Should -Not -Contain 'x/windows-nano-gh-runner:ci-1'
            }

            It 'honours a custom pattern instead of *:ci-*' {
                $global:Fake.Images += New-ImageLine 'exp' 'lab/exp' 'try1' $script:t0.AddDays(-90)
                Invoke-FleetMaintenance -ConfigPath $script:repoConfig -StaleCiOlderThan $script:week -StaleCiPattern 'lab/*' | Out-Null
                $global:Fake.Rmi | Should -Contain 'lab/exp:try1'
                $global:Fake.Rmi | Should -Not -Contain 'acme/app:ci-old'
            }

            It 'refuses <Case>' -ForEach @(
                @{ Case = 'a pattern that is only wildcards'; Arguments = @{ StaleCiOlderThan = [timespan]::FromDays(1); StaleCiPattern = '*' }; Message = '*only wildcards*' }
                @{ Case = 'a zero age'; Arguments = @{ StaleCiOlderThan = [timespan]::Zero }; Message = '*longer than zero*' }
                @{ Case = 'a negative wait'; Arguments = @{ Wait = [timespan]::FromSeconds(-1) }; Message = '*must not be negative*' }
            ) {
                { Invoke-FleetMaintenance -ConfigPath $script:repoConfig @Arguments } | Should -Throw $Message
                $global:Fake.Rmi | Should -BeNullOrEmpty
            }
        }

        Context 'the orphan report' {
            It 'says so and skips it when not elevated' {
                Mock Test-FleetElevated { $false } -ModuleName RunnerFleet
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -IncludeOrphanReport -WarningVariable warned -WarningAction SilentlyContinue
                $result.OrphanReport.Status | Should -Be 'SkippedNotElevated'
                "$warned" | Should -Match 'elevated'
            }

            It 'is left out unless asked for' {
                (Invoke-FleetMaintenance -ConfigPath $script:repoConfig).OrphanReport | Should -BeNullOrEmpty
            }

            It 'reports a failure to read the data root without failing the run' {
                $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -IncludeOrphanReport 3>$null
                $result.OrphanReport.Status | Should -Be 'Failed'
                $result.Status | Should -Be 'Completed'
            }

            It 'is skipped while a runner is busy' {
                $global:Fake.BusyFromCall = 1
                (Invoke-FleetMaintenance -ConfigPath $script:repoConfig -IncludeOrphanReport 3>$null).OrphanReport | Should -BeNullOrEmpty
            }

            Context 'on a fake data root' {
                BeforeAll {
                    $script:root = Join-Path $script:configDir 'docker-root'
                    $filter = Join-Path $script:root 'windowsfilter'
                    $layerdb = Join-Path $script:root 'image/windowsfilter/layerdb'
                    foreach ($folder in 'A', 'B', 'B-init', 'C', 'D', 'E', 'F') { New-Item -ItemType Directory -Path (Join-Path $filter $folder) -Force | Out-Null }
                    # An image's layer A, whose cache-id has no trailing newline, and a container's layer B with its init layer
                    New-Item -ItemType Directory -Path (Join-Path $layerdb 'sha256/1111') -Force | Out-Null
                    [IO.File]::WriteAllText((Join-Path $layerdb 'sha256/1111/cache-id'), 'A')
                    # A layer with no cache-id
                    New-Item -ItemType Directory -Path (Join-Path $layerdb 'sha256/2222') -Force | Out-Null
                    New-Item -ItemType Directory -Path (Join-Path $layerdb 'mounts/container1') -Force | Out-Null
                    Set-Content -LiteralPath (Join-Path $layerdb 'mounts/container1/mount-id') -Value 'B'
                    Set-Content -LiteralPath (Join-Path $layerdb 'mounts/container1/init-id') -Value 'B-init'
                    # C is the orphan, written 5 hours before "now"; D 1 hour; E exactly 3 hours; F 2 hours 59 minutes
                    $written = @{ A = 100; B = 100; 'B-init' = 100; C = 300; D = 60; E = 180; F = 179 }
                    foreach ($name in $written.Keys) {
                        (Get-Item -LiteralPath (Join-Path $filter $name)).LastWriteTimeUtc = $script:t0.UtcDateTime.AddMinutes(-$written[$name])
                    }
                }

                It 'finds the folders no image or container references, with counts and no sizes' {
                    $report = InModuleScope RunnerFleet -Parameters @{ Root = $script:root; Now = $script:t0 } { Get-FleetOrphanLayer -DockerRootDir $Root -Now $Now }
                    $report.FolderCount | Should -Be 7
                    $report.ReferencedByImages | Should -Be 1
                    $report.ReferencedByContainers | Should -Be 2
                    $report.OrphanCount | Should -Be 4
                    ($report.Orphans.Name | Sort-Object) | Should -Be @('C', 'D', 'E', 'F')
                    $report.Orphans.Name | Should -Not -Contain 'A'
                    $report.Orphans.Name | Should -Not -Contain 'B'
                    $report.Orphans.Name | Should -Not -Contain 'B-init'
                    $report.Note | Should -Match 'hard links'
                    $report.PSObject.Properties.Name | Should -Not -Contain 'SizeGB'
                    $report.Orphans[0].PSObject.Properties.Name | Should -Not -Contain 'SizeGB'
                }

                It 'marks folders written in the last 3 hours as Recent, and not one at exactly 3 hours' {
                    $report = InModuleScope RunnerFleet -Parameters @{ Root = $script:root; Now = $script:t0 } { Get-FleetOrphanLayer -DockerRootDir $Root -Now $Now }
                    ($report.Orphans | Where-Object Recent).Name | Sort-Object | Should -Be @('D', 'F')
                    $report.RecentCount | Should -Be 2
                }

                It 'deletes nothing' {
                    InModuleScope RunnerFleet -Parameters @{ Root = $script:root; Now = $script:t0 } { Get-FleetOrphanLayer -DockerRootDir $Root -Now $Now } | Out-Null
                    (Get-ChildItem -LiteralPath (Join-Path $script:root 'windowsfilter') -Directory).Count | Should -Be 7
                }

                It 'is part of the maintenance result when elevated' {
                    Mock Test-FleetDiskSpace { [pscustomobject]@{ DockerRootDir = $script:root; Drive = 'D'; FreeGB = 5; Enough = $true } } -ModuleName RunnerFleet
                    $result = Invoke-FleetMaintenance -ConfigPath $script:repoConfig -IncludeOrphanReport
                    $result.OrphanReport.OrphanCount | Should -Be 4
                    $result.OrphanReport.Orphans.Name | Should -Contain 'C'
                }

                It 'refuses to call every folder an orphan when it finds no references' {
                    $bare = Join-Path $script:configDir 'bare-root'
                    New-Item -ItemType Directory -Path (Join-Path $bare 'windowsfilter/X'), (Join-Path $bare 'image/windowsfilter/layerdb/sha256'), (Join-Path $bare 'image/windowsfilter/layerdb/mounts') -Force | Out-Null
                    { InModuleScope RunnerFleet -Parameters @{ Root = $bare; Now = $script:t0 } { Get-FleetOrphanLayer -DockerRootDir $Root -Now $Now } } | Should -Throw '*Not calling every folder an orphan*'
                }

                It 'throws when it isn''t a Windows Docker data root' {
                    $empty = Join-Path $script:configDir 'not-a-root'
                    New-Item -ItemType Directory -Path $empty -Force | Out-Null
                    { InModuleScope RunnerFleet -Parameters @{ Root = $empty; Now = $script:t0 } { Get-FleetOrphanLayer -DockerRootDir $Root -Now $Now } } | Should -Throw '*not found*'
                }
            }
        }

        Context 'the docker CreatedAt format' {
            It 'parses <Text>' -ForEach @(
                @{ Text = '2026-12-01 10:22:33 +0000 UTC'; Expected = '2026-12-01T10:22:33+00:00' }
                @{ Text = '2026-12-01 10:22:33 -0530 EST'; Expected = '2026-12-01T10:22:33-05:30' }
                @{ Text = '2026-12-01 10:22:33 +0100 CET'; Expected = '2026-12-01T10:22:33+01:00' }
            ) {
                $parsed = InModuleScope RunnerFleet -Parameters @{ Text = $Text } { ConvertFrom-DockerCreatedAt $Text }
                $parsed.ToString('yyyy-MM-ddTHH:mm:sszzz') | Should -Be $Expected
            }

            It 'gives $null for text it doesn''t know' {
                InModuleScope RunnerFleet { ConvertFrom-DockerCreatedAt 'yesterday' } | Should -BeNullOrEmpty
            }
        }
    }

    Describe 'Register-FleetMaintenanceTask' {
        BeforeEach {
            $global:Registered = [Collections.Generic.List[object]]::new()
            $global:Elevated = $false
            $global:DockerReachable = $true
            $global:ExistingTask = $null
            Mock Test-FleetElevated { $global:Elevated } -ModuleName RunnerFleet
            Mock Test-FleetDockerReachable { $global:DockerReachable } -ModuleName RunnerFleet
            Mock Get-ScheduledTask { $global:ExistingTask } -ModuleName RunnerFleet
            # The New-ScheduledTask* cmdlets only build objects in memory, so they run for real; registering is mocked.
            Mock Register-ScheduledTask {
                $global:Registered.Add([pscustomobject]@{ TaskName = $TaskName; TaskPath = $TaskPath; Action = $Action; Trigger = $Trigger; Principal = $Principal; Settings = $Settings; Force = [bool]$Force })
            } -ModuleName RunnerFleet
            $script:logs = Join-Path $TestDrive 'logs'
        }

        It '-WhatIf returns the plan and registers nothing' {
            $plan = Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs -WhatIf
            $plan.Registered | Should -BeFalse
            $plan.TaskPath | Should -Be '\RunnerFleet\'
            $plan.RunLevel | Should -Be 'Limited'
            $plan.Schedule | Should -Be 'Weekly on Sunday at 03:00'
            $plan.Argument | Should -BeLike "-NoProfile -NonInteractive -Command `"*`""
            $plan.Argument | Should -BeLike "*-ConfigPath '$((Resolve-Path $script:repoConfig).Path)' -Wait '02:00:00'*"
            $plan.Argument | Should -BeLike "*Import-Module '*RunnerFleet.psd1'*"
            Should -Invoke Register-ScheduledTask -ModuleName RunnerFleet -Times 0 -Exactly
        }

        It 'registers a weekly, non-elevated task for the current user, only while logged on' {
            $result = Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs -DaysOfWeek Sunday, Wednesday -At '02:30' -Wait '01:00:00'
            $result.Registered | Should -BeTrue
            $global:Registered.Count | Should -Be 1
            $task = $global:Registered[0]
            $task.TaskName | Should -Be 'RunnerFleet maintenance'
            $task.Principal.UserId | Should -Be ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
            "$($task.Principal.LogonType)" | Should -Be 'Interactive'
            "$($task.Principal.RunLevel)" | Should -Be 'Limited'
            $task.Trigger.DaysOfWeek | Should -Be 9 -Because 'Sunday (1) and Wednesday (8)'
            [DateTimeOffset]::Parse($task.Trigger.StartBoundary).LocalDateTime.ToString('HH:mm') | Should -Be '02:30'
            $task.Settings.ExecutionTimeLimit | Should -Be 'PT3H'
            "$($task.Settings.MultipleInstances)" | Should -Be 'IgnoreNew'
            $task.Action.Execute | Should -Be (InModuleScope RunnerFleet { Get-FleetPwshPath })
            $task.Action.Arguments | Should -BeLike "*-Wait '01:00:00'*"
            $task.Action.Arguments | Should -Not -BeLike '*-StaleCiOlderThan*'
            $task.Force | Should -BeFalse
        }

        It 'passes -StaleCiOlderThan and -IncludeOrphanReport, and runs elevated for the report' {
            $global:Elevated = $true
            Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs -StaleCiOlderThan 7.00:00:00 -IncludeOrphanReport | Out-Null
            $task = $global:Registered[0]
            "$($task.Principal.RunLevel)" | Should -Be 'Highest'
            $task.Action.Arguments | Should -BeLike "*-StaleCiOlderThan '7.00:00:00' -IncludeOrphanReport*"
        }

        It 'refuses -IncludeOrphanReport from a session that is not elevated' {
            { Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs -IncludeOrphanReport } | Should -Throw '*elevated*'
            $global:Registered.Count | Should -Be 0
        }

        It 'refuses when this non-elevated session cannot reach Docker' {
            $global:DockerReachable = $false
            { Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs } | Should -Throw "*can't reach the Docker engine*"
            $global:Registered.Count | Should -Be 0
        }

        It 'warns from an elevated session, which hides whether the user can reach Docker without elevation' {
            $global:Elevated = $true
            Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs -WarningVariable warned -WarningAction SilentlyContinue | Out-Null
            "$warned" | Should -BeLike '*runs without elevation*'
            Should -Invoke Test-FleetDockerReachable -ModuleName RunnerFleet -Times 0 -Exactly
        }

        It 'refuses to replace an existing task without -Force, and replaces it with -Force' {
            $global:ExistingTask = [pscustomobject]@{ TaskName = 'RunnerFleet maintenance' }
            { Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs } | Should -Throw '*already exists*-Force*'
            Register-FleetMaintenanceTask -ConfigPath $script:repoConfig -LogDirectory $script:logs -Force | Out-Null
            $global:Registered[0].Force | Should -BeTrue
        }

        It 'checks the configuration before registering' {
            $bad = New-TestConfig 'bad-for-task' "@{ GitHub = @{ Owner = 'octo-org' } }"
            { Register-FleetMaintenanceTask -ConfigPath $bad -LogDirectory $script:logs } | Should -Throw '*problem*'
            { Register-FleetMaintenanceTask -ConfigPath (Join-Path $TestDrive 'missing.psd1') -LogDirectory $script:logs } | Should -Throw
            $global:Registered.Count | Should -Be 0
        }

        It 'builds a command that parses, uses no double quotes, and quotes paths with apostrophes' {
            $command = InModuleScope RunnerFleet {
                Get-FleetMaintenanceTaskCommand -ManifestPath "C:\o'brien\RunnerFleet.psd1" -ConfigPath 'C:\fleet\fleet.psd1' -LogDirectory 'C:\logs' -Wait '02:00:00' -StaleCiOlderThan '7.00:00:00'
            }
            $command | Should -Not -Match '"'
            $command | Should -BeLike "*Import-Module 'C:\o''brien\RunnerFleet.psd1'*"
            { [scriptblock]::Create($command) } | Should -Not -Throw
            $command | Should -BeLike '*exit $code'
        }

        It 'runs a Microsoft Store pwsh through its alias, which survives updates, and any other pwsh as it is' {
            $appData = Join-Path $TestDrive 'appdata'
            New-Item -ItemType Directory -Path (Join-Path $appData 'Microsoft\WindowsApps') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $appData 'Microsoft\WindowsApps\pwsh.exe') -Value ''
            $store = 'C:\Program Files\WindowsApps\Microsoft.PowerShell_7.7.1.0_x64__8wekyb3d8bbwe\pwsh.exe'
            InModuleScope RunnerFleet -Parameters @{ Store = $store; AppData = $appData } {
                Get-FleetPwshPath -Path $Store -LocalAppData $AppData | Should -Be (Join-Path $AppData 'Microsoft\WindowsApps\pwsh.exe')
                Get-FleetPwshPath -Path 'C:\Program Files\PowerShell\7\pwsh.exe' -LocalAppData $AppData | Should -Be 'C:\Program Files\PowerShell\7\pwsh.exe'
                Get-FleetPwshPath -Path $Store -LocalAppData (Join-Path $AppData 'none') -WarningVariable warned -WarningAction SilentlyContinue | Should -Be $Store
                "$warned" | Should -BeLike '*changes on every update*'
            }
        }
    }

    Describe 'Test-FleetCompose' {
        BeforeEach {
            $global:ComposeCalls.Clear()
            Mock docker { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
        }

        It 'throws when compose.yaml doesn''t validate, and still tears down' {
            function global:Invoke-InvalidCompose {
                $global:ComposeCalls.Add([pscustomobject]@{ Arguments = @($args); Env = @{ FLEET_PROJECT = $env:FLEET_PROJECT; RUNNER_REPO = $env:RUNNER_REPO } })
                $global:LASTEXITCODE = [int]($args -contains 'config')
            }
            { Test-FleetCompose -ConfigPath $script:repoConfig -ComposeExe Invoke-InvalidCompose -Project ci-compose-fleetstk-test -CacheImage cache:x } |
                Should -Throw '*compose.yaml is not valid*'
            $down = $global:ComposeCalls | Where-Object { $_.Arguments -contains 'down' }
            $down | Should -Not -BeNullOrEmpty
            $down.Env.FLEET_PROJECT | Should -Be 'ci-compose-fleetstk-test'
            $env:FLEET_PROJECT | Should -BeNullOrEmpty
            Should -Invoke docker -ModuleName RunnerFleet -Times 0 -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'refuses a test subnet that overlaps the fleet''s' {
            { Test-FleetCompose -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Subnet 172.31.250.0/24 } | Should -Throw '*overlaps*'
            $global:ComposeCalls | Should -BeNullOrEmpty
        }

        It 'needs a cache image or a build context' {
            { Test-FleetCompose -ConfigPath $script:orgConfig -ComposeExe Invoke-FakeCompose } | Should -Throw '*Cache.BuildContext*'
        }

        It 'refuses a project that isn''t a test project' {
            { Test-FleetCompose -ConfigPath $script:repoConfig -ComposeExe Invoke-FakeCompose -Project windows-nano-ci -CleanupOnly } |
                Should -Throw '*ci-compose-*'
            $global:ComposeCalls | Should -BeNullOrEmpty
        }

        Context 'stale test projects' {
            BeforeEach {
                # Three networks: a cancelled run's on the test subnet, another test project elsewhere, and a non-test
                # network on the same subnet (docker's name filter wouldn't return it, but it must be skipped anyway).
                Mock docker {
                    $global:LASTEXITCODE = 0
                    if ($args[0] -eq 'network' -and $args[1] -eq 'ls') { 'ci-compose-cancelled', 'ci-compose-elsewhere', 'windows-nano-ci' }
                    elseif ($args[0] -eq 'network' -and $args[1] -eq 'inspect' -and $args -contains '--format') {
                        @{ 'ci-compose-cancelled' = '172.31.251.0/24 '; 'ci-compose-elsewhere' = '10.9.8.0/24 '; 'windows-nano-ci' = '172.31.251.0/24 ' }[$args[2]]
                    }
                } -ModuleName RunnerFleet
            }

            It 'removes only a ci-compose-* project on the test subnet before starting' {
                function global:Invoke-InvalidCompose { $global:LASTEXITCODE = [int]($args -contains 'config') }
                { Test-FleetCompose -ConfigPath $script:repoConfig -ComposeExe Invoke-InvalidCompose -Project ci-compose-new -CacheImage cache:x } | Should -Throw
                Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' }
                Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' -and $args[2] -eq 'ci-compose-cancelled' }
            }

            It '-CleanupOnly removes this run''s project and the stale one, tests nothing, and restores the environment' {
                Test-FleetCompose -ConfigPath $script:orgConfig -ComposeExe Invoke-FakeCompose -Project ci-compose-123-1 -CleanupOnly
                $global:ComposeCalls.Arguments | Should -Not -Contain 'config'
                $global:ComposeCalls.Arguments | Should -Contain 'down'
                Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' -and $args[2] -eq 'ci-compose-123-1' }
                Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' -and $args[2] -eq 'ci-compose-cancelled' }
                Should -Invoke docker -ModuleName RunnerFleet -Times 0 -ParameterFilter { $args -contains 'prune' -or $args -contains 'windows-nano-ci' }
                $env:FLEET_PROJECT | Should -BeNullOrEmpty
            }
        }
    }
}
