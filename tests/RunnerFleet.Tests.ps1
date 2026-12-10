<#
.SYNOPSIS
Pester tests for the RunnerFleet module and the wrapper scripts in ci/runner-fleet/.
.DESCRIPTION
Mocks docker, gh, curl.exe, Get-PSDrive and docker compose, so nothing starts, stops, registers or downloads, and
the real disk doesn't matter.
.EXAMPLE
Invoke-Pester -Path ./ci/runner-fleet/RunnerFleet/tests
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The fake compose and mocks run in the module''s scope, so what they record is global')]
[CmdletBinding()]
param()

BeforeAll {
    $script:moduleDir = Split-Path -Parent $PSScriptRoot
    $script:fleetDir = Split-Path -Parent $script:moduleDir
    Import-Module $script:moduleDir -Force
    $script:saved = @{}
    foreach ($name in 'FLEET_MIN_FREE_GB', 'RUNNER_REPO', 'RUNNER_NAME_PREFIX', 'RUNNER_IMAGE', 'CACHE_IMAGE', 'CACHE_ROOT',
        'FLEET_PROJECT', 'FLEET_NETWORK', 'CACHE_IP', 'RUNNER_TOKEN', 'FLEET_SUBNET', 'FLEET_GATEWAY') {
        $script:saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }

    # A stand-in for docker compose: records each call and the token it saw.
    $global:ComposeCalls = [Collections.Generic.List[object]]::new()
    function global:Invoke-FakeCompose {
        $global:ComposeCalls.Add([pscustomobject]@{ Arguments = @($args); Token = $env:RUNNER_TOKEN })
        $global:LASTEXITCODE = 0
    }
}

AfterAll {
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Item Function:\Invoke-FakeCompose -ErrorAction SilentlyContinue
    Remove-Module RunnerFleet -ErrorAction SilentlyContinue
}

Describe 'the module' {
    It 'exports exactly the fleet functions' {
        (Get-Command -Module RunnerFleet -CommandType Function).Name | Sort-Object | Should -Be @(
            'Install-Compose', 'Set-RunnerCount', 'Start-RepoRunner', 'Start-RunnerFleet', 'Stop-ActionRunner',
            'Test-FleetCompose', 'Test-FleetDiskSpace')
    }

    It 'keeps the old plural names as aliases' {
        (Get-Alias Start-RepoRunners).ResolvedCommandName | Should -Be 'Start-RepoRunner'
        (Get-Alias Stop-ActionRunners).ResolvedCommandName | Should -Be 'Stop-ActionRunner'
    }

    It 'has a valid manifest' {
        $manifest = Test-ModuleManifest (Join-Path $script:moduleDir 'RunnerFleet.psd1')
        $manifest.ExportedFunctions.Keys | Sort-Object | Should -Be ((Get-Command -Module RunnerFleet -CommandType Function).Name | Sort-Object)
    }

    It '<Name> has help with a synopsis, an example and every parameter' -ForEach @(
        'Install-Compose', 'Set-RunnerCount', 'Start-RepoRunner', 'Start-RunnerFleet', 'Stop-ActionRunner',
        'Test-FleetCompose', 'Test-FleetDiskSpace' | ForEach-Object { @{ Name = $_ } }
    ) {
        $help = Get-Help $Name -Full
        $help.Synopsis | Should -Not -BeNullOrEmpty
        $help.Examples.Example | Should -Not -BeNullOrEmpty
        $common = [Management.Automation.PSCmdlet]::CommonParameters + [Management.Automation.PSCmdlet]::OptionalCommonParameters
        foreach ($parameter in (Get-Command $Name).Parameters.Keys | Where-Object { $_ -notin $common }) {
            ($help.Parameters.Parameter | Where-Object Name -EQ $parameter).Description | Should -Not -BeNullOrEmpty -Because "-$parameter needs help"
        }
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
        $scriptParameters = (Get-Command (Join-Path $script:fleetDir $Script)).Parameters.Keys | Sort-Object
        $scriptParameters | Should -Be ((Get-Command $Function).Parameters.Keys | Sort-Object)
    }

    It 'Test-FleetDiskSpace.ps1 forwards to the module' {
        $result = & (Join-Path $script:fleetDir 'Test-FleetDiskSpace.ps1') -DockerRootDir "$($env:SystemDrive ?? 'C:')\docker" -MinFreeGB 0
        $result.Enough | Should -BeTrue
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
}

Describe 'Test-FleetDiskSpace' {
    BeforeEach {
        Remove-Item Env:FLEET_MIN_FREE_GB -ErrorAction SilentlyContinue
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

    It 'throws on a minimum of <Value>' -ForEach @(
        @{ Value = 'lots' }
        @{ Value = '-1' }
        @{ Value = 'NaN' }
        @{ Value = 'Infinity' }
    ) {
        { Test-FleetDiskSpace -MinFreeGB $Value } | Should -Throw '*must be a number of GB*'
    }
}

Describe 'Start-RunnerFleet' {
    BeforeEach {
        $global:ComposeCalls.Clear()
        Mock Get-PSDrive { [pscustomobject]@{ Free = 50GB } } -ModuleName RunnerFleet
        Mock gh { $global:LASTEXITCODE = 0; 'registration-token' } -ModuleName RunnerFleet
        Mock New-Item {} -ModuleName RunnerFleet
        # docker info gives the data root; docker ps and image inspect succeed with no output.
        Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'info') { 'C:\ProgramData\docker' } } -ModuleName RunnerFleet
    }

    It 'starts the cache and the runners with a token, then removes the token' {
        Start-RunnerFleet -ComposeExe Invoke-FakeCompose -Count 2 -MinFreeGB 20
        $up = $global:ComposeCalls | Where-Object { $_.Arguments -contains 'up' }
        $up.Arguments[-3..-1] | Should -Be @('artifact-cache', 'runner1', 'runner2')
        $up.Token | Should -Be 'registration-token'
        $env:RUNNER_TOKEN | Should -BeNullOrEmpty
        $env:FLEET_MIN_FREE_GB | Should -Be '20'
    }

    It 'does nothing but check with -WhatIf' {
        Start-RunnerFleet -ComposeExe Invoke-FakeCompose -WhatIf
        $global:ComposeCalls | Should -BeNullOrEmpty
        Should -Invoke gh -ModuleName RunnerFleet -Times 0
    }

    It 'refuses while hand-started runners with the same names run' {
        Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'ps') { 'HOST-nano2|' } } -ModuleName RunnerFleet
        { Start-RunnerFleet -ComposeExe Invoke-FakeCompose -NamePrefix HOST -WhatIf } | Should -Throw '*HOST-nano2*'
    }

    It 'refuses when an image is missing' {
        Mock docker { $global:LASTEXITCODE = [int]($args[0] -eq 'image') } -ModuleName RunnerFleet
        { Start-RunnerFleet -ComposeExe Invoke-FakeCompose -WhatIf } | Should -Throw '*is not on this host*'
    }

    It 'refuses below the minimum free space' {
        Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
        { Start-RunnerFleet -ComposeExe Invoke-FakeCompose -MinFreeGB 20 } | Should -Throw '*only 5 GB free*-SkipDiskCheck*'
        $global:ComposeCalls | Should -BeNullOrEmpty
    }

    It 'warns and starts with -SkipDiskCheck' {
        Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
        Start-RunnerFleet -ComposeExe Invoke-FakeCompose -MinFreeGB 20 -SkipDiskCheck -WarningVariable warned 3>$null
        $warned | Should -Match 'anyway'
        $global:ComposeCalls | Should -Not -BeNullOrEmpty
    }

    It 'throws when compose up fails, and still removes the token' {
        function global:Invoke-FailingCompose { $global:LASTEXITCODE = 1 }
        { Start-RunnerFleet -ComposeExe Invoke-FailingCompose } | Should -Throw '*compose up failed*'
        $env:RUNNER_TOKEN | Should -BeNullOrEmpty
    }

    It 'throws when there is no registration token' {
        Mock gh { $global:LASTEXITCODE = 1 } -ModuleName RunnerFleet
        { Start-RunnerFleet -ComposeExe Invoke-FakeCompose } | Should -Throw '*registration token*'
    }
}

Describe 'Start-RepoRunner' {
    BeforeEach {
        $global:ComposeCalls.Clear()
        Mock Get-PSDrive { [pscustomobject]@{ Free = 50GB } } -ModuleName RunnerFleet
        Mock gh { $global:LASTEXITCODE = 0; 'registration-token' } -ModuleName RunnerFleet
        Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'info') { 'C:\ProgramData\docker' } } -ModuleName RunnerFleet
    }

    It 'starts a project named after the repository' {
        Start-RepoRunner -Repo someone/Other-Repo -ComposeExe Invoke-FakeCompose -Count 1
        $env:FLEET_PROJECT | Should -Be 'other-repo'
        $env:RUNNER_NAME_PREFIX | Should -Be "$env:COMPUTERNAME-Other-Repo"
        ($global:ComposeCalls | Where-Object { $_.Arguments -contains 'up' }).Arguments[-1] | Should -Be 'runner1'
    }

    It 'names windows-nano-baseimages runners <host>-base' {
        Start-RepoRunner -Repo zippy1981/windows-nano-baseimages -ComposeExe Invoke-FakeCompose -WhatIf
        $env:RUNNER_NAME_PREFIX | Should -Be "$env:COMPUTERNAME-base"
    }

    It 'refuses the fleet''s own repository and project' {
        { Start-RepoRunner -Repo zippy1981/windows-nano-demos -ComposeExe Invoke-FakeCompose } | Should -Throw '*Start-RunnerFleet*'
        { Start-RepoRunner -Repo a/b -Project windows-nano-ci -ComposeExe Invoke-FakeCompose } | Should -Throw '*fleet''s project*'
    }

    It 'refuses when the fleet network is missing' {
        Mock docker { $global:LASTEXITCODE = [int]($args[0] -eq 'network') } -ModuleName RunnerFleet
        { Start-RepoRunner -Repo a/b -ComposeExe Invoke-FakeCompose } | Should -Throw '*start the fleet first*'
    }

    It 'refuses below the minimum free space, unless -SkipDiskCheck' {
        Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } } -ModuleName RunnerFleet
        { Start-RepoRunner -Repo a/b -ComposeExe Invoke-FakeCompose -MinFreeGB 20 -WhatIf } | Should -Throw '*only 5 GB free*'
        { Start-RepoRunner -Repo a/b -ComposeExe Invoke-FakeCompose -MinFreeGB 20 -SkipDiskCheck -WhatIf 3>$null } | Should -Not -Throw
    }
}

Describe 'Stop-ActionRunner' {
    BeforeEach {
        Mock Start-Sleep {} -ModuleName RunnerFleet
        $global:Stopped = [Collections.Generic.List[string]]::new()
        Mock docker {
            $global:LASTEXITCODE = 0
            switch ($args[0]) {
                'ps' { 'HOST-nano|windows-nano-gh-runner:2022|', 'windows-nano-ci-runner1-1|windows-nano-gh-runner:2022|windows-nano-ci', 'web|nginx|' }
                'inspect' { "RUNNER_NAME=$($args[-1])", 'RUNNER_URL=https://github.com/o/r' }
                'stop' { $global:Stopped.Add($args[-1]) }
            }
        } -ModuleName RunnerFleet
        Mock gh { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
    }

    It 'stops idle hand-started runners and skips the fleet and other containers' {
        $result = Stop-ActionRunner -NamePattern 'HOST-nano*'
        $global:Stopped | Should -Be @('HOST-nano')
        $result.Result | Should -Be 'Stopped'
    }

    It 'selects fleet containers by name with -Container' {
        Stop-ActionRunner -Container windows-nano-ci-runner1-1 | Out-Null
        $global:Stopped | Should -Be @('windows-nano-ci-runner1-1')
    }

    It 'stops nothing with -WhatIf' {
        (Stop-ActionRunner -NamePattern 'HOST-nano*' -WhatIf).Result | Should -Be 'WhatIf'
        $global:Stopped | Should -BeNullOrEmpty
    }

    It 'leaves busy runners running after the drain time, and throws' {
        Mock gh { $global:LASTEXITCODE = 0; '{"name":"HOST-nano","busy":true}' } -ModuleName RunnerFleet
        { Stop-ActionRunner -NamePattern 'HOST-nano*' -DrainMinutes 0 } | Should -Throw '*still busy*'
        $global:Stopped | Should -BeNullOrEmpty
    }

    It 'stops busy runners with -Force' {
        Mock gh { $global:LASTEXITCODE = 0; '{"name":"HOST-nano","busy":true}' } -ModuleName RunnerFleet
        (Stop-ActionRunner -NamePattern 'HOST-nano*' -DrainMinutes 0 -Force).Result | Should -Be 'Stopped (forced while busy)'
    }

    It 'says so when nothing is running' {
        Mock docker { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
        Stop-ActionRunner | Should -BeNullOrEmpty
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
                'ps' { 'windows-nano-ci|runner1|windows-nano-ci-runner1-1|running', 'windows-nano-ci|runner2|windows-nano-ci-runner2-1|exited' }
            }
        } -ModuleName RunnerFleet
    }

    It 'refuses to start runners below the minimum' {
        { Set-RunnerCount -Count 2 -MinFreeGB 20 -WhatIf } | Should -Throw '*Starting windows-nano-ci-runner2-1 refused*'
    }

    It 'starts them with -SkipDiskCheck' {
        Set-RunnerCount -Count 2 -MinFreeGB 20 -SkipDiskCheck 3>$null
        Should -Invoke docker -ModuleName RunnerFleet -ParameterFilter { $args[0] -eq 'start' }
    }

    It 'stops runners above the count through Stop-ActionRunner, without checking the disk' {
        Set-RunnerCount -Count 0
        Should -Invoke Stop-ActionRunner -ModuleName RunnerFleet -ParameterFilter { $Container -contains 'windows-nano-ci-runner1-1' }
        Should -Invoke Get-PSDrive -ModuleName RunnerFleet -Times 0
    }

    It 'warns about runners it can''t create' {
        Set-RunnerCount -Count 3 -SkipDiskCheck -WarningVariable warned 3>$null
        $warned -join "`n" | Should -Match 'no runner3; create them with Start-RunnerFleet -Count 3'
    }

    It 'throws when there are no runner containers' {
        Mock docker { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
        { Set-RunnerCount -Count 1 } | Should -Throw '*no compose runner containers*'
    }
}

Describe 'Test-FleetCompose' {
    It 'throws when compose.yaml doesn''t validate, and still tears down' {
        $global:ComposeCalls.Clear()
        function global:Invoke-InvalidCompose {
            $global:ComposeCalls.Add([pscustomobject]@{ Arguments = @($args) })
            $global:LASTEXITCODE = [int]($args -contains 'config')
        }
        Mock docker { $global:LASTEXITCODE = 0 } -ModuleName RunnerFleet
        { Test-FleetCompose -ComposeExe Invoke-InvalidCompose -Project ci-compose-fleetstk-test -CacheImage cache:x } | Should -Throw '*compose.yaml is not valid*'
        ($global:ComposeCalls | Where-Object { $_.Arguments -contains 'down' }) | Should -Not -BeNullOrEmpty
        $env:FLEET_PROJECT | Should -Be 'ci-compose-fleetstk-test'
        Should -Invoke docker -ModuleName RunnerFleet -Times 0 -ParameterFilter { $args[0] -eq 'rmi' }
    }

    It 'refuses a project that isn''t a test project' {
        $global:ComposeCalls.Clear()
        { Test-FleetCompose -ComposeExe Invoke-FakeCompose -Project runner-fleet -CleanupOnly } | Should -Throw '*ci-compose-*'
        $global:ComposeCalls | Should -BeNullOrEmpty
    }

    Context 'stale test projects' {
        BeforeEach {
            $global:ComposeCalls.Clear()
            # Three networks: a cancelled run's on the test subnet, another test project elsewhere, and a non-test
            # network that holds the same subnet (which docker's name filter would never return, but must be skipped).
            Mock docker {
                $global:LASTEXITCODE = 0
                if ($args[0] -eq 'network' -and $args[1] -eq 'ls') { 'ci-compose-cancelled', 'ci-compose-elsewhere', 'runner-fleet' }
                elseif ($args[0] -eq 'network' -and $args[1] -eq 'inspect' -and $args -contains '--format') {
                    @{ 'ci-compose-cancelled' = '172.31.251.0/24 '; 'ci-compose-elsewhere' = '10.9.8.0/24 '; 'runner-fleet' = '172.31.251.0/24 ' }[$args[2]]
                }
            } -ModuleName RunnerFleet
        }

        It 'removes only a ci-compose-* project on the test subnet before starting' {
            function global:Invoke-InvalidCompose { $global:LASTEXITCODE = [int]($args -contains 'config') }
            { Test-FleetCompose -ComposeExe Invoke-InvalidCompose -Project ci-compose-new -CacheImage cache:x } | Should -Throw
            Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' }
            Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' -and $args[2] -eq 'ci-compose-cancelled' }
        }

        It '-CleanupOnly removes this run''s project and the stale one, and tests nothing' {
            Test-FleetCompose -ComposeExe Invoke-FakeCompose -Project ci-compose-123-1 -CacheImage cache:x -CleanupOnly
            $global:ComposeCalls.Arguments | Should -Not -Contain 'config'
            $global:ComposeCalls.Arguments | Should -Contain 'down'
            Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' -and $args[2] -eq 'ci-compose-123-1' }
            Should -Invoke docker -ModuleName RunnerFleet -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'network' -and $args[1] -eq 'remove' -and $args[2] -eq 'ci-compose-cancelled' }
            Should -Invoke docker -ModuleName RunnerFleet -Times 0 -ParameterFilter { $args -contains 'prune' -or $args -contains 'runner-fleet' }
        }
    }
}
