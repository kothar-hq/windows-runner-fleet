<#
.SYNOPSIS
Pester tests for the RunnerFleet module and the wrapper scripts in ci/runner-fleet/.
.DESCRIPTION
Mocks docker, gh, curl.exe, Get-PSDrive and docker compose, so nothing starts, stops, registers or downloads, and
the real disk doesn't matter. Runs the module against this repository's fleet.psd1 and against a configuration for
another owner: an organization, another prefix, no artifact cache and another docker pipe.
.EXAMPLE
Invoke-Pester -Path ./ci/runner-fleet/RunnerFleet/tests
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The fake compose and mocks run in the module''s scope, so what they record is global')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'A made-up token, to test that -RegistrationToken is used')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingComputerNameHardcoded', '', Justification = 'Made-up host names fill {ComputerName} in runner names; nothing connects to them')]
[CmdletBinding()]
param()

BeforeAll {
    $script:moduleDir = Split-Path -Parent $PSScriptRoot
    $script:fleetDir = Split-Path -Parent $script:moduleDir
    $script:repoConfig = Join-Path $script:fleetDir 'fleet.psd1'
    Import-Module $script:moduleDir -Force

    # Every variable the module reads or sets, so the developer's shell can't change a result, and is restored.
    $script:variables = @('RUNNER_FLEET_CONFIG', 'RUNNER_TOKEN', 'RUNNER_REPO', 'RUNNER_NAME_PREFIX', 'FLEET_SCOPE', 'FLEET_OWNER',
        'FLEET_REPOSITORY', 'FLEET_PREFIX', 'FLEET_PROJECT', 'RUNNER_IMAGE', 'FLEET_RUNNER_COUNT', 'RUNNER_LABELS', 'RUNNER_GROUP',
        'FLEET_NETWORK', 'FLEET_SUBNET', 'FLEET_GATEWAY', 'FLEET_CACHE', 'CACHE_IMAGE', 'CACHE_IP', 'CACHE_ROOT', 'DOCKER_PIPE',
        'FLEET_MIN_FREE_GB') + (1..5 | ForEach-Object { "RUNNER_NAME_$_" })
    $script:saved = @{}
    foreach ($name in $script:variables) { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }

    $script:configDir = Join-Path ([IO.Path]::GetTempPath()) "runnerfleet-tests-$([guid]::NewGuid().ToString('n'))"
    New-Item -ItemType Directory -Path $script:configDir | Out-Null
    function script:New-TestConfig([string]$Name, [string]$Body) {
        $path = Join-Path $script:configDir "$Name.psd1"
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
            'RUNNER_GROUP', 'DOCKER_PIPE', 'CACHE_IMAGE', 'FLEET_MIN_FREE_GB', 'RUNNER_NAME_1', 'RUNNER_NAME_3', 'RUNNER_NAME_PREFIX') {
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
            $script:exported = @('Get-FleetConfig', 'Install-Compose', 'Set-RunnerCount', 'Start-RepoRunner', 'Start-RunnerFleet',
                'Stop-ActionRunner', 'Test-FleetCompose', 'Test-FleetConfig', 'Test-FleetDiskSpace')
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
            'Get-FleetConfig', 'Install-Compose', 'Set-RunnerCount', 'Start-RepoRunner', 'Start-RunnerFleet', 'Stop-ActionRunner',
            'Test-FleetCompose', 'Test-FleetConfig', 'Test-FleetDiskSpace'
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

    Describe 'wrapper scripts' {
        It '<Script> takes the same parameters as <Function>' -ForEach @(
            @{ Script = 'Install-Compose.ps1'; Function = 'Install-Compose' }
            @{ Script = 'Test-FleetDiskSpace.ps1'; Function = 'Test-FleetDiskSpace' }
            @{ Script = 'Start-RunnerFleet.ps1'; Function = 'Start-RunnerFleet' }
            @{ Script = 'Start-RepoRunners.ps1'; Function = 'Start-RepoRunner' }
            @{ Script = 'Stop-ActionRunners.ps1'; Function = 'Stop-ActionRunner' }
            @{ Script = 'Set-RunnerCount.ps1'; Function = 'Set-RunnerCount' }
            @{ Script = 'test-compose.ps1'; Function = 'Test-FleetCompose' }
        ) {
            $scriptCommand = Get-Command (Join-Path $script:fleetDir $Script)
            $scriptCommand.Parameters.Keys | Sort-Object | Should -Be ((Get-Command $Function).Parameters.Keys | Sort-Object)
            # Same positions too, so positional calls written for the old scripts still bind the same way.
            $positional = { param($c) $c.Parameters.Values | Where-Object { $_.ParameterSets.Values.Position -ge 0 } | ForEach-Object Name }
            @(& $positional $scriptCommand) | Should -Be @(& $positional (Get-Command $Function))
        }

        It 'Test-FleetDiskSpace.ps1 forwards to the module' {
            $result = & (Join-Path $script:fleetDir 'Test-FleetDiskSpace.ps1') -DockerRootDir "$($env:SystemDrive ?? 'C:')\docker" -MinFreeGB 0
            $result.Enough | Should -BeTrue
        }
    }

    Describe 'Get-FleetConfig' {
        Context 'this repository''s fleet.psd1' {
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
                $script:repo.CacheBuildContext | Should -Be ([IO.Path]::GetFullPath((Join-Path $script:fleetDir '../../nano-server/nano-server-artifact-cache')))
                Test-Path $script:repo.CacheBuildContext | Should -BeTrue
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
                Should -Invoke gh -ModuleName RunnerFleet -ParameterFilter { $args -contains 'orgs/acme-corp/actions/runners/registration-token' }
                Should -Invoke New-Item -ModuleName RunnerFleet -Times 0
            }

            It 'applies its own minimum free space' {
                Mock Get-PSDrive { [pscustomobject]@{ Free = 40GB } } -ModuleName RunnerFleet
            { Start-RunnerFleet -ConfigPath $script:orgConfig -ComposeExe Invoke-FakeCompose } | Should -Throw '*below the minimum of 50 GB*'
            }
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

        It 'says so when nothing is running' {
            Mock docker { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
            Stop-ActionRunner -ConfigPath $script:repoConfig | Should -BeNullOrEmpty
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
