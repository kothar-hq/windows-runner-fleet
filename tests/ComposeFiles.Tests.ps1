<#
.SYNOPSIS
Pester tests: the compose files keep a fleet safe, and Test-FleetCompose keeps its test isolated from the running fleet.
.DESCRIPTION
The files take every owner-specific value from the environment the module sets (PLT-0002), so these checks read the
YAML and the module's source without docker. They are the PowerShell port of tests/test_compose_files.py (136 pytest
cases, one Pester case each; PLT-0003), which came from zippy1981/windows-nano-demos' tests/test_compose.py. The checks
of that repository's own fleet.psd1 and wrapper scripts stayed there.

Needs the powershell-yaml module: Install-PSResource powershell-yaml -Version 0.4.12 -TrustRepository
.EXAMPLE
Invoke-Pester -Path ./tests/ComposeFiles.Tests.ps1
#>
[CmdletBinding()]
param()

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'ComposeFiles.Helpers.ps1')
    $root = Split-Path -Parent $PSScriptRoot
    $runnerNames = 1..5 | ForEach-Object { "runner$_" }
    $script:runnerCases = $runnerNames | ForEach-Object { @{ Runner = $_ } }
    $script:composeFileCases = 'compose.yaml', 'compose.runners.yaml', 'compose.ci.yaml', 'compose.nocache.yaml' | ForEach-Object { @{ File = $_ } }
    $script:runnerFileCases = 'compose.yaml', 'compose.runners.yaml' | ForEach-Object { @{ File = $_ } }
    $script:ciServiceCases = @((Read-YamlFile -Path (Join-Path $root 'compose/compose.ci.yaml'))['services'].Keys | Sort-Object) | ForEach-Object { @{ Service = $_ } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ComposeFiles.Helpers.ps1')
    $script:root = Split-Path -Parent $PSScriptRoot
    $script:composeDir = Join-Path $script:root 'compose'
    $script:pipe = '\\.\pipe\docker_engine'
    $script:runners = 1..5 | ForEach-Object { "runner$_" }

    function script:Read-Compose([string]$Name) { Read-YamlFile -Path (Join-Path $script:composeDir $Name) }
    function script:Read-ComposeText([string]$Name) { Read-RepoText -Path (Join-Path $script:composeDir $Name) }
    function script:Get-Function([string]$Name) { Get-ModuleFunction -Source $script:module -Name $Name }
    # The Python tests' class-per-runner checks look at both runner files the same way
    function script:Get-PipeVolume($Service) { @($Service['volumes'] | Where-Object { $_['type'] -ceq 'npipe' }) }

    $script:fleet = script:Read-Compose 'compose.yaml'
    $script:ci = script:Read-Compose 'compose.ci.yaml'
    $script:nocache = script:Read-Compose 'compose.nocache.yaml'
    $script:repoRunners = script:Read-Compose 'compose.runners.yaml'
    $script:services = $script:fleet['services']
    $script:cache = $script:services['artifact-cache']
    $script:network = $script:fleet['networks']['fleet']
    $script:cacheIp = Get-ComposeDefault -Value $script:cache['networks']['fleet']['ipv4_address']
    $script:subnet = Get-ComposeDefault -Value $script:network['ipam']['config'][0]['subnet']
    $script:module = Read-RepoText -Path (Join-Path $script:root 'RunnerFleet.psm1')
    $script:e2eSteps = @((Read-YamlFile -Path (Join-Path $script:root '.github/workflows/ci.yml'))['jobs']['compose-e2e']['steps'])
}

# --- compose.yaml ---

Describe 'compose.yaml' {
    It 'fleet has the cache and five runners' {
        (@($script:services.Keys | Sort-Object) -join ',') | Should -BeExactly ((@('artifact-cache') + $script:runners | Sort-Object) -join ',')
    }

    It 'fleet requires the owner-specific setting <Variable>' -ForEach @(
        @{ Variable = 'FLEET_PROJECT' }, @{ Variable = 'RUNNER_IMAGE' }, @{ Variable = 'RUNNER_REPO' }, @{ Variable = 'FLEET_NETWORK' }
    ) {
        $text = script:Read-ComposeText 'compose.yaml'
        $text.Contains((Get-ComposeRequired -Variable $Variable)) | Should -BeTrue -Because "$Variable must be required, so a raw compose up never guesses an owner"
        [regex]::IsMatch($text, '\$\{' + $Variable + ':-') | Should -BeFalse -Because "$Variable must have no default"
    }

    It '<File> names no owner' -ForEach $script:composeFileCases {
        $text = script:Read-ComposeText $File
        [regex]::IsMatch($text, 'zippy1981|windows-nano|DEARING') | Should -BeFalse -Because 'owner-specific values belong in the config file'
    }

    Context 'TestRunner <Runner>' -ForEach $script:runnerCases {
        It 'uses process isolation and the docker pipe' {
            $service = $script:services[$Runner]
            $service['isolation'] | Should -BeExactly 'process' -Because 'the docker pipe can only be mounted with process isolation'
            $pipes = @(script:Get-PipeVolume $service)
            $pipes.Count | Should -Be 1
            (Get-ComposeDefault -Value $pipes[0]['source']) | Should -BeExactly $script:pipe
            $pipes[0]['target'] | Should -BeExactly $script:pipe
        }

        It 'has no bind mounts' {
            $binds = @($script:services[$Runner]['volumes'] | Where-Object { $_['type'] -cnotin 'npipe', 'volume' })
            $binds.Count | Should -Be 0 -Because "$Runner must not bind-mount host folders"
        }

        It 'restarts and waits for a healthy cache' {
            $service = $script:services[$Runner]
            $service['restart'] | Should -BeExactly 'unless-stopped'
            $service['depends_on'].Count | Should -Be 1
            @($service['depends_on'].Keys) | Should -BeExactly @('artifact-cache')
            $service['depends_on']['artifact-cache'].Count | Should -Be 1
            $service['depends_on']['artifact-cache']['condition'] | Should -BeExactly 'service_healthy'
            @($service['networks']).Count | Should -Be 1
            @($service['networks'])[0] | Should -BeExactly 'fleet'
        }

        It 'takes the token from the environment' {
            $token = $script:services[$Runner]['environment']['RUNNER_TOKEN']
            $token -cmatch '^\$\{RUNNER_TOKEN(:-)?\}\z' | Should -BeTrue -Because "$Runner has a literal registration token"
        }

        It 'gets the cache address' {
            $environment = $script:services[$Runner]['environment']
            Test-IPv4Equal -Address (Get-ComposeDefault -Value $environment['ARTIFACT_CACHE_IP']) -Other $script:cacheIp | Should -BeTrue
            $environment['ARTIFACT_CACHE_NETWORK'] | Should -BeExactly $script:network['name']
        }

        It 'takes its name from the module' {
            $number = $Runner.Substring('runner'.Length)
            $name = $script:services[$Runner]['environment']['RUNNER_NAME']
            $name.StartsWith((Get-ComposeRequired -Variable "RUNNER_NAME_$number"), [StringComparison]::Ordinal) | Should -BeTrue
        }

        It 'can join a runner group' {
            $script:services[$Runner]['environment']['RUNNER_GROUP'] | Should -BeExactly '${RUNNER_GROUP:-}'
        }
    }

    It 'cache has a fixed address inside the fleet subnet' {
        $script:network['driver'] | Should -BeExactly 'nat'
        Test-IPv4InNetwork -Address $script:cacheIp -Cidr $script:subnet | Should -BeTrue
        $gateway = Get-ComposeDefault -Value $script:network['ipam']['config'][0]['gateway']
        Test-IPv4InNetwork -Address $gateway -Cidr $script:subnet | Should -BeTrue
        @($script:cache['networks']['fleet']['aliases']) -ccontains 'artifact-cache' | Should -BeTrue
    }

    It 'cache has a healthcheck on healthz' {
        @($script:cache['healthcheck']['test']) -ccontains 'http://localhost:8080/healthz' | Should -BeTrue
    }

    It 'cache keeps its folder <Target> on the host' -ForEach @(
        @{ Target = 'C:\cache' }, @{ Target = 'C:\caddy-data' }
    ) {
        $mounts = @($script:cache['volumes'] | Where-Object { $_['target'] -ceq $Target })
        $mounts.Count | Should -Be 1
        $mounts[0]['type'] | Should -BeExactly 'bind'
        $mounts[0]['source'].StartsWith('${CACHE_ROOT:-', [StringComparison]::Ordinal) | Should -BeTrue
    }
}

Describe 'compose.nocache.yaml' {
    It 'override drops <Runner> cache dependency' -ForEach $script:runnerCases {
        $dependsOn = $script:nocache['services'][$Runner]['depends_on']
        $dependsOn -is [System.Collections.IDictionary] | Should -BeTrue
        $dependsOn.Count | Should -Be 0
        # The parsed value is a plain empty mapping; the tag is what makes Compose reset the inherited dependency
        $text = script:Read-ComposeText 'compose.nocache.yaml'
        [regex]::IsMatch($text, "(?m)^  ${Runner}:\n    depends_on: !reset \{\}\s*$") | Should -BeTrue
    }

    It 'override only touches runners' {
        (@($script:nocache['services'].Keys | Sort-Object) -join ',') | Should -BeExactly (($script:runners | Sort-Object) -join ',')
    }
}

# --- compose.ci.yaml and Test-FleetCompose ---

Describe 'compose.ci.yaml and Test-FleetCompose' {
    It 'ci overrides never restart: <Service>' -ForEach $script:ciServiceCases {
        $script:ci['services'][$Service]['restart'] | Should -BeExactly 'no'
    }

    It 'ci cache uses throwaway volumes, not host folders' {
        $volumes = @($script:ci['services']['artifact-cache']['volumes'])
        (@($volumes | ForEach-Object { $_['target'] } | Sort-Object) -join '|') | Should -BeExactly (@('C:\cache', 'C:\caddy-data' | Sort-Object) -join '|')
        @($volumes | Where-Object { $_['type'] -cne 'volume' }).Count | Should -Be 0
        (script:Read-ComposeText 'compose.ci.yaml').Contains('!override') | Should -BeTrue -Because "replace, don't merge"
    }

    It 'ci runner checks connectivity instead of registering' {
        $command = @($script:ci['services']['runner1']['entrypoint']) -join ' '
        $command.Contains('start.ps1') | Should -BeFalse
        $command.Contains('docker version') | Should -BeTrue
        $command.Contains('runner check passed') | Should -BeTrue
    }

    It 'ci starts only runner1' {
        (@($script:ci['services'].Keys | Sort-Object) -join ',') | Should -BeExactly 'artifact-cache,runner1'
        $text = script:Get-Function 'Test-FleetCompose'
        foreach ($other in $script:runners | Select-Object -Skip 1) { $text.Contains($other) | Should -BeFalse -Because "Test-FleetCompose mentions $other" }
    }

    It 'ci test uses a different subnet from the default fleet' {
        $testSubnet = Get-ModuleFunctionDefault -Source $script:module -Function 'Test-FleetCompose' -Name 'Subnet'
        Test-IPv4NetworkOverlap -Cidr $testSubnet -Other $script:subnet | Should -BeFalse -Because "a CI run must not collide with a running fleet's network"
        Test-IPv4InNetwork -Address (Get-ModuleFunctionDefault -Source $script:module -Function 'Test-FleetCompose' -Name 'CacheIp') -Cidr $testSubnet | Should -BeTrue
        Test-IPv4InNetwork -Address (Get-ModuleFunctionDefault -Source $script:module -Function 'Test-FleetCompose' -Name 'Gateway') -Cidr $testSubnet | Should -BeTrue
    }

    It 'ci test removes stale projects before starting' {
        $body = (script:Get-Function 'Test-FleetCompose').Split([string[]]@("`n    try {"), 2, [StringSplitOptions]::None)[0]
        $body.Contains("`n    Remove-StaleFleetTestProject ") | Should -BeTrue -Because "remove a cancelled run's leftovers before starting"
    }

    It 'ci test has a cleanup-only mode for test projects' {
        $text = script:Get-Function 'Test-FleetCompose'
        $text.Contains('[switch]$CleanupOnly') | Should -BeTrue
        $text.Contains("[ValidatePattern('^ci-compose-')]") | Should -BeTrue -Because '-Project must be a test project'
    }

    It 'ci test cleanup only touches test projects: <Function>' -ForEach @(
        @{ Function = 'Remove-FleetTestProject' }, @{ Function = 'Remove-StaleFleetTestProject' }
    ) {
        $script:module.Contains('$script:TestProjectPrefix = ''ci-compose-''') | Should -BeTrue
        $text = script:Get-Function $Function
        $text.Contains('StartsWith($script:TestProjectPrefix)') | Should -BeTrue -Because "$Function must check the prefix"
        (Get-ComposeDefault -Value $script:network['name']).StartsWith('ci-compose-', [StringComparison]::Ordinal) | Should -BeFalse -Because "a fleet's network must never match the prefix"
        $text.Contains('prune') | Should -BeFalse -Because 'never prune on a shared host'
    }

    It 'compose binary is pinned by version and sha256' {
        $script:module -cmatch '\$script:ComposeVersion = ''v\d+\.\d+\.\d+''' | Should -BeTrue
        $script:module -cmatch '\$script:ComposeSha256 = ''[0-9a-f]{64}''' | Should -BeTrue
    }
}

# --- The end-to-end job in ci.yml: like windows-nano-demos' Compose files workflow, it cleans up when cancelled ---

Describe 'the end-to-end job in ci.yml' {
    BeforeAll {
        function script:Get-E2eRun([string]$Flag) {
            @($script:e2eSteps | Where-Object { $_.Contains('run') -and $_['run'].Contains('Test-FleetCompose') -and (-not $Flag -or $_['run'].Contains($Flag)) })
        }
    }

    It 'e2e cleans up even when cancelled' {
        $cleanup = @(script:Get-E2eRun '-CleanupOnly')
        $cleanup.Count | Should -Be 1
        $condition = if ($cleanup[0].Contains('if')) { $cleanup[0]['if'] } else { '' }
        $condition.Contains('always()') | Should -BeTrue -Because 'the cleanup step must run on failure and cancellation'
        [array]::IndexOf($script:e2eSteps, $cleanup[0]) | Should -Be ($script:e2eSteps.Count - 1) -Because 'clean up after the test, as the last step'
    }

    It 'e2e project names differ between attempts' {
        $projects = @(script:Get-E2eRun | ForEach-Object { $_['env']['PROJECT'] } | Sort-Object -Unique -CaseSensitive)
        $projects.Count | Should -Be 1
        $projects[0] | Should -BeExactly 'ci-compose-${{ github.run_id }}-${{ github.run_attempt }}'
    }
}

# --- Runners for other repositories (compose.runners.yaml, Start-RepoRunner) ---

Describe 'compose.runners.yaml' {
    It 'repo runners file starts only runners' {
        (@($script:repoRunners['services'].Keys | Sort-Object) -join ',') | Should -BeExactly (($script:runners | Sort-Object) -join ',') -Because 'the cache belongs to the fleet; this file must not start another one'
    }

    It 'repo runners join the fleet network' {
        $joined = $script:repoRunners['networks']['fleet']
        $joined['external'] -is [bool] | Should -BeTrue
        $joined['external'] | Should -BeTrue -Because "join the fleet's network, never create a second one on its subnet"
        $joined['name'] | Should -BeExactly $script:network['name']
    }

    It 'repo runners require their setting <Variable>' -ForEach @(
        @{ Variable = 'FLEET_PROJECT' }, @{ Variable = 'RUNNER_REPO' }, @{ Variable = 'RUNNER_NAME_PREFIX' }, @{ Variable = 'RUNNER_IMAGE' }, @{ Variable = 'FLEET_NETWORK' }
    ) {
        (script:Read-ComposeText 'compose.runners.yaml').Contains((Get-ComposeRequired -Variable $Variable)) | Should -BeTrue -Because "$Variable must be required, so the runners never default to the fleet's"
    }

    Context 'TestRepoRunner <Runner>' -ForEach $script:runnerCases {
        It 'uses process isolation and the docker pipe' {
            $service = $script:repoRunners['services'][$Runner]
            $service['isolation'] | Should -BeExactly 'process'
            $pipes = @(script:Get-PipeVolume $service)
            $pipes.Count | Should -Be 1
            (Get-ComposeDefault -Value $pipes[0]['source']) | Should -BeExactly $script:pipe
            $pipes[0]['target'] | Should -BeExactly $script:pipe
        }

        It 'has no bind mounts' {
            $binds = @($script:repoRunners['services'][$Runner]['volumes'] | Where-Object { $_['type'] -cnotin 'npipe', 'volume' })
            $binds.Count | Should -Be 0 -Because "$Runner must not bind-mount host folders"
        }

        It 'takes the token from the environment' {
            $token = $script:repoRunners['services'][$Runner]['environment']['RUNNER_TOKEN']
            $token -cmatch '^\$\{RUNNER_TOKEN(:-)?\}\z' | Should -BeTrue
        }

        It 'gets the fleet cache address' {
            $environment = $script:repoRunners['services'][$Runner]['environment']
            Test-IPv4Equal -Address (Get-ComposeDefault -Value $environment['ARTIFACT_CACHE_IP']) -Other $script:cacheIp | Should -BeTrue
            $environment['ARTIFACT_CACHE_NETWORK'] | Should -BeExactly $script:network['name']
        }

        It 'names itself the prefix and its number' {
            $name = $script:repoRunners['services'][$Runner]['environment']['RUNNER_NAME']
            $name.StartsWith((Get-ComposeRequired -Variable 'RUNNER_NAME_PREFIX'), [StringComparison]::Ordinal) | Should -BeTrue
            $name.EndsWith('}' + $Runner.Substring('runner'.Length), [StringComparison]::Ordinal) | Should -BeTrue
        }
    }
}

# --- Set-RunnerCount scales runner services only, and drains through Stop-ActionRunner ---

Describe 'Set-RunnerCount and Stop-ActionRunner' {
    It 'Set-RunnerCount matches every runner service and nothing else in <File>' -ForEach $script:runnerFileCases {
        $match = [regex]::Match((script:Get-Function 'Set-RunnerCount'), '\$service -match ''([^'']+)''')
        $match.Success | Should -BeTrue -Because 'Set-RunnerCount selects services by a pattern'
        foreach ($service in (script:Read-Compose $File)['services'].Keys) {
            $matched = [regex]::IsMatch($service, '\A(?:' + $match.Groups[1].Value + ')')
            $matched | Should -Be $service.StartsWith('runner', [StringComparison]::Ordinal) -Because "${File}: $service"
        }
    }

    It 'Set-RunnerCount stops through the draining stop function' {
        $text = script:Get-Function 'Set-RunnerCount'
        $text.Contains('Stop-ActionRunner ') | Should -BeTrue
        $text.Contains('docker stop') | Should -BeFalse -Because 'stop runners only after they finish their jobs'
    }

    It 'scaling and stopping keep to the configured prefix: <Function>' -ForEach @(
        @{ Function = 'Set-RunnerCount' }, @{ Function = 'Stop-ActionRunner' }
    ) {
        (script:Get-Function $Function).Contains('Prefix') | Should -BeTrue -Because 'never touch containers outside the configured prefix'
    }
}

# --- The disk-space guard (OP-0002) ---

Describe 'the disk-space guard' {
    Context 'TestDiskProbe <File> <Runner>' -ForEach @(
        foreach ($file in 'compose.yaml', 'compose.runners.yaml') { foreach ($runner in 1..5 | ForEach-Object { "runner$_" }) { @{ File = $file; Runner = $runner } } }
    ) {
        It 'mounts the probe read-only' {
            $volumes = @((script:Read-Compose $File)['services'][$Runner]['volumes'])
            @($volumes | Where-Object { Test-DiskProbeVolume -Volume $_ }).Count | Should -BeGreaterThan 0 -Because "the job-started hook reads the host's free space through it"
            $others = @($volumes | Where-Object { $_['type'] -ceq 'volume' -and -not (Test-DiskProbeVolume -Volume $_) })
            $others.Count | Should -Be 0 -Because "$Runner should mount no other volume"
        }

        It 'gets the free-space minimum' {
            (script:Read-Compose $File)['services'][$Runner]['environment']['FLEET_MIN_FREE_GB'] | Should -BeExactly '${FLEET_MIN_FREE_GB:-20}'
        }

        # Ported from #13's test_gets_the_warning_level
        It 'gets the warning level' {
            (script:Read-Compose $File)['services'][$Runner]['environment']['FLEET_WARN_FREE_GB'] | Should -BeExactly '${FLEET_WARN_FREE_GB:-40}' -Because "the same default as the image's hook (OP-0002)"
        }

        # Ported from #13's test_gets_runner_count_only_when_the_module_sets_it. A null value: Compose takes it from the
        # environment and leaves it out when unset, so one runner per container (where the module sets nothing) renders
        # the environment it always had. A ":-1" default would change it.
        It 'gets RUNNER_COUNT only when the module sets it' {
            $environment = (script:Read-Compose $File)['services'][$Runner]['environment']
            $environment.Contains('RUNNER_COUNT') | Should -BeTrue
            $environment['RUNNER_COUNT'] | Should -BeNullOrEmpty
            $null -eq $environment['RUNNER_COUNT'] | Should -BeTrue -Because 'a null, not an empty string'
        }
    }

    # Ported from #13's test_runner_files_pass_the_same_free_space_and_count_settings
    It 'runner files pass the same free-space and count settings to every runner: <File>' -ForEach $script:runnerFileCases {
        $services = (script:Read-Compose $File)['services']
        foreach ($variable in 'FLEET_MIN_FREE_GB', 'FLEET_WARN_FREE_GB', 'RUNNER_COUNT') {
            $values = @($script:runners | ForEach-Object {
                    $environment = $services[$_]['environment']
                    if (-not $environment.Contains($variable)) { '<missing>' } elseif ($null -eq $environment[$variable]) { '<null>' } else { "$($environment[$variable])" }
                } | Sort-Object -Unique -CaseSensitive)
            $values.Count | Should -Be 1 -Because "${File}: $variable differs between runners"
        }
    }

    # Ported from #13's test_ci_runner_reports_the_warning_level
    It 'ci runner reports the warning level' {
        (@($script:ci['services']['runner1']['entrypoint']) -join ' ').Contains('FLEET_WARN_FREE_GB') | Should -BeTrue
    }

    # Ported from #13's test_module_gets_the_environment_variables_from_one_place
    It 'module sets the compose environment variables in one place' {
        $body = script:Get-Function 'Get-FleetComposeEnvironment'
        foreach ($variable in 'FLEET_WARN_FREE_GB', 'RUNNER_COUNT') {
            $body.Contains($variable) | Should -BeTrue -Because "Get-FleetComposeEnvironment must set $variable for the compose files"
        }
        $body.Contains('-gt 1') | Should -BeTrue -Because 'RUNNER_COUNT is set only above one runner per container'
    }

    It 'probe is a named volume of the project: <File>' -ForEach $script:runnerFileCases {
        $probe = (script:Read-Compose $File)['volumes']['disk-probe']
        $probe -is [System.Collections.IDictionary] | Should -BeTrue -Because "a named volume, so it lives under Docker's data root"
        $probe.Count | Should -Be 0
    }

    It 'ci runner checks the disk probe' {
        (@($script:ci['services']['runner1']['entrypoint']) -join ' ').Contains('C:\fleet-disk-probe') | Should -BeTrue
    }

    It 'start and scale functions check the disk: <Function>' -ForEach @(
        @{ Function = 'Start-RunnerFleet' }, @{ Function = 'Start-RepoRunner' }, @{ Function = 'Set-RunnerCount' }
    ) {
        $text = script:Get-Function $Function
        $text.Contains('Assert-FleetDiskSpace') | Should -BeTrue
        $text.Contains('[switch]$SkipDiskCheck') | Should -BeTrue
    }

    # Removing an environment variable (the registration token) is fine; files, images and containers are not.
    It 'disk check never prunes or deletes: <Function>' -ForEach @(
        @{ Function = 'Test-FleetDiskSpace' }, @{ Function = 'Assert-FleetDiskSpace' }, @{ Function = 'Start-RunnerFleet' }
        @{ Function = 'Start-RepoRunner' }, @{ Function = 'Set-RunnerCount' }
    ) {
        $code = Get-PowerShellCode -Text (script:Get-Function $Function)
        [regex]::IsMatch($code, 'docker\s+(\w+\s+)?prune|Remove-Item(?!\s+Env:)|docker\s+(rm|rmi)\b') | Should -BeFalse -Because "$Function must only read"
    }

    It 'module never prunes' {
        [regex]::IsMatch((Get-PowerShellCode -Text $script:module), 'docker\s+(\w+\s+)?prune') | Should -BeFalse -Because 'never prune on a shared host'
    }
}
