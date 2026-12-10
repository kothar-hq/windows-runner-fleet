# RunnerFleet: start, scale, drain and test the self-hosted GitHub Actions runner fleet under docker compose
# (ADR 0015), with the disk-space guard of ADR 0021. The scripts in ci/runner-fleet/ are thin wrappers around these
# functions, so their old paths keep working. Nothing here ever prunes, or touches a container it didn't select.
Set-StrictMode -Version 3.0

# The compose files live next to the module's folder: ci/runner-fleet/.
$script:FleetRoot = Split-Path -Parent $PSScriptRoot

# Bump both together, from the release's docker-compose-windows-x86_64.exe.sha256.
$script:ComposeVersion = 'v5.7.0'
$script:ComposeSha256 = 'f5dc759702aec5c0602e247aa861d14853216e3f481c4eaaf83621a035ecf92f'

# Every Test-FleetCompose project, and so every container, volume and network it creates, starts with this. Its
# cleanup touches nothing else: the live fleet's project and network are named differently and use another subnet.
$script:TestProjectPrefix = 'ci-compose-'

#region Private helpers

function Get-FleetFile {
    <#
    .SYNOPSIS
    The full path of one of the fleet's compose files.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)
    Join-Path $script:FleetRoot $Name
}

function ConvertTo-MinFreeGB {
    <#
    .SYNOPSIS
    Parses a minimum free space in GB: empty means 20, anything that isn't a number of 0 or more throws.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowEmptyString()][AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 20.0 }
    $parsed = 0.0
    $ok = [double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)
    if (-not $ok -or $parsed -lt 0 -or [double]::IsNaN($parsed) -or [double]::IsInfinity($parsed)) {
        throw "the minimum free space '$Value' (-MinFreeGB or FLEET_MIN_FREE_GB) must be a number of GB, 0 or more"
    }
    $parsed
}

function Assert-FleetDiskSpace {
    <#
    .SYNOPSIS
    Throws when Docker's data-root drive is below the minimum, unless -SkipDiskCheck; returns the minimum it used.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([string]$MinFreeGB, [switch]$SkipDiskCheck, [string]$Action = 'Starting runners')
    $disk = Test-FleetDiskSpace -MinFreeGB $MinFreeGB
    if ($disk.Enough) { "Disk: $($disk.Message)" | Out-Host }
    elseif ($SkipDiskCheck) { Write-Warning "Disk: $($disk.Message). $Action anyway (-SkipDiskCheck)." }
    else { throw "Disk: $($disk.Message). $Action refused. Free space on the host first (never docker prune here), or pass -SkipDiskCheck." }
    $disk.MinFreeGB
}

function Get-RegistrationToken {
    <#
    .SYNOPSIS
    A short-lived runner registration token for a repository, from the gh CLI.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Repo)
    $token = gh api -X POST "repos/$Repo/actions/runners/registration-token" --jq .token
    if (-not $token) { throw "could not get a registration token for $Repo" }
    $token
}

function Invoke-ComposeUp {
    <#
    .SYNOPSIS
    Runs compose up --wait for some services with a registration token in the environment, then removes the token.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComposeExe,
        [Parameter(Mandatory)][string]$ComposeFile,
        [Parameter(Mandatory)][string[]]$Service,
        [Parameter(Mandatory)][string]$Repo
    )
    $env:RUNNER_TOKEN = Get-RegistrationToken -Repo $Repo
    try {
        & $ComposeExe -f $ComposeFile up -d --wait @Service | Out-Host
        if ($LASTEXITCODE) { throw "compose up failed: $LASTEXITCODE" }
    }
    finally {
        Remove-Item Env:RUNNER_TOKEN -ErrorAction SilentlyContinue
    }
    & $ComposeExe -f $ComposeFile ps | Out-Host
}

function Assert-ImagePresent {
    <#
    .SYNOPSIS
    Throws unless every image is already on this host.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Image)
    foreach ($name in $Image) {
        docker image inspect $name *> $null
        if ($LASTEXITCODE) { throw "image $name is not on this host; build it or pull it first" }
    }
}

function Get-RunnerContainer {
    <#
    .SYNOPSIS
    The running runner containers Stop-ActionRunner selects, with each one's registration name and repository.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$NamePattern, [string]$ImagePattern, [bool]$IncludeFleet, [string[]]$Container, [string]$DefaultRepo)
    $lines = docker ps --format '{{.Names}}|{{.Image}}|{{.Label "com.docker.compose.project"}}'
    if ($LASTEXITCODE) { throw "docker ps failed: $LASTEXITCODE" }
    foreach ($line in $lines) {
        $name, $image, $project = $line -split '\|', 3
        if ($Container) {
            if ($Container -notcontains $name) { continue }
        }
        elseif (-not ($image -like $ImagePattern -or $name -like $NamePattern) -or ($project -and -not $IncludeFleet)) {
            continue
        }
        $envVars = docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $name
        $runnerName = ($envVars | Where-Object { $_ -like 'RUNNER_NAME=*' } | Select-Object -First 1) -replace '^RUNNER_NAME=', ''
        $url = ($envVars | Where-Object { $_ -like 'RUNNER_URL=*' } | Select-Object -First 1) -replace '^RUNNER_URL=', ''
        $runnerRepo = if ($url -match '^https://github\.com/([^/]+/[^/]+?)/?$') { $Matches[1] } else { $DefaultRepo }
        [pscustomobject]@{ Container = $name; Image = $image; RunnerName = $runnerName ? $runnerName : $name; Repo = $runnerRepo }
    }
}

function Get-RunnerBusyMap {
    <#
    .SYNOPSIS
    "repository/registration name" -> busy, for every runner GitHub knows in those repositories.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string[]]$Repo)
    $map = @{}
    foreach ($one in $Repo) {
        $json = gh api "repos/$one/actions/runners" --paginate --jq '.runners[] | {name, busy}'
        if ($LASTEXITCODE) { throw "listing the runners of $one failed: $LASTEXITCODE" }
        foreach ($line in $json) { $r = $line | ConvertFrom-Json; $map["$one/$($r.name)"] = [bool]$r.busy }
    }
    $map
}

#endregion

function Install-Compose {
    <#
    .SYNOPSIS
    Downloads the pinned standalone docker compose binary, checks its SHA-256, and returns its path.
    .DESCRIPTION
    Neither the host nor the runner image has the Compose plugin (ADR 0015). This fetches
    docker-compose-windows-x86_64.exe for the pinned version into -Destination\<version>\, verifies it against the
    pinned SHA-256, and reuses it on later runs. A file that fails the check is deleted.
    .PARAMETER Destination
    The folder to keep downloaded versions in.
    .EXAMPLE
    $compose = Install-Compose
    & $compose version
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Destination = (Join-Path $env:LOCALAPPDATA 'windows-nano-demos\docker-compose')
    )
    $dir = Join-Path $Destination $script:ComposeVersion
    $exe = Join-Path $dir 'docker-compose.exe'
    $pinned = { param([string]$Path) (Test-Path $Path) -and (Get-FileHash $Path -Algorithm SHA256).Hash -eq $script:ComposeSha256 }
    if (-not (& $pinned $exe)) {
        New-Item -ItemType Directory -Force $dir | Out-Null
        $partial = "$exe.download"
        $url = "https://github.com/docker/compose/releases/download/$script:ComposeVersion/docker-compose-windows-x86_64.exe"
        curl.exe -fsSL --retry 3 -o $partial $url
        if ($LASTEXITCODE) { throw "downloading $url failed: $LASTEXITCODE" }
        if (-not (& $pinned $partial)) {
            Remove-Item -Force $partial
            throw "docker compose $script:ComposeVersion failed its SHA-256 check"
        }
        Move-Item -Force $partial $exe
    }
    $exe
}

function Test-FleetDiskSpace {
    <#
    .SYNOPSIS
    Measures the free space on the drive that holds Docker's data root, and says whether it meets the fleet's minimum.
    .DESCRIPTION
    Runs on the host. It asks docker info for DockerRootDir (C:\ProgramData\docker by default), and reads the free
    space of that drive, where images, build cache, containers and volumes all live (ADR 0021).

    Returns one object: DockerRootDir, Drive, FreeGB, MinFreeGB, Enough and Message. Free space equal to the minimum
    is enough. A minimum of 0 turns the check off. It throws when docker isn't reachable or the minimum isn't a
    number, so a broken setup is never read as "enough". It only reads: it never prunes or deletes anything.
    .PARAMETER MinFreeGB
    The least free space in GB. Defaults to $env:FLEET_MIN_FREE_GB, else 20.
    .PARAMETER DockerRootDir
    Measure this folder's drive instead of asking docker info.
    .EXAMPLE
    Test-FleetDiskSpace -MinFreeGB 40
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$MinFreeGB = $env:FLEET_MIN_FREE_GB,
        [string]$DockerRootDir
    )
    $min = ConvertTo-MinFreeGB $MinFreeGB
    if (-not $DockerRootDir) {
        $DockerRootDir = (docker info --format '{{.DockerRootDir}}' 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -or -not $DockerRootDir) {
            throw "docker info failed ($LASTEXITCODE), so the free space on Docker's data-root drive is unknown. Is the docker engine running?"
        }
    }
    $drive = (Split-Path -Qualifier $DockerRootDir).TrimEnd(':')
    $freeGB = [math]::Round((Get-PSDrive -Name $drive -PSProvider FileSystem).Free / 1GB, 2)
    $enough = $min -eq 0 -or $freeGB -ge $min
    $message = if ($min -eq 0) {
        "$freeGB GB free on ${drive}: (Docker data root $DockerRootDir); disk check off"
    }
    elseif ($enough) {
        "$freeGB GB free on ${drive}: (Docker data root $DockerRootDir), minimum $min GB"
    }
    else {
        "only $freeGB GB free on ${drive}: (Docker data root $DockerRootDir), below the minimum of $min GB"
    }
    [pscustomobject]@{
        DockerRootDir = $DockerRootDir
        Drive         = $drive
        FreeGB        = $freeGB
        MinFreeGB     = $min
        Enough        = $enough
        Message       = $message
    }
}

function Start-RunnerFleet {
    <#
    .SYNOPSIS
    Starts the runner fleet: the artifact cache and the self-hosted runners under docker compose.
    .DESCRIPTION
    Installs the pinned docker compose binary, refuses to start while hand-started runner containers that use the
    same registration names are still running (stop them with Stop-ActionRunner), refuses to start when Docker's
    data-root drive has less than -MinFreeGB free (unless -SkipDiskCheck), creates the cache's host folders, gets a
    registration token with the gh CLI, and runs compose up --wait. The runners register with --replace, so they
    take over the names of the runners they replace, and get the minimum as FLEET_MIN_FREE_GB for their job hook.
    .PARAMETER Repo
    The repository the runners serve.
    .PARAMETER Count
    How many runners to start, runner1 up.
    .PARAMETER NamePrefix
    Registration names are <prefix>-nano, <prefix>-nano2 ...
    .PARAMETER RunnerImage
    The runner image, already on this host.
    .PARAMETER CacheImage
    The artifact cache image, already on this host.
    .PARAMETER CacheRoot
    The host folder that keeps the cache's files and CA.
    .PARAMETER ComposeExe
    A docker compose binary. Defaults to Install-Compose's.
    .PARAMETER MinFreeGB
    Least free GB on Docker's data-root drive. Defaults to FLEET_MIN_FREE_GB, else 20.
    .PARAMETER SkipDiskCheck
    Start even when the drive is below -MinFreeGB. The runners' job hook still checks before each job.
    .EXAMPLE
    Start-RunnerFleet
    .EXAMPLE
    Start-RunnerFleet -Count 2 -RunnerImage windows-nano-gh-runner:2025 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Repo = 'zippy1981/windows-nano-demos',
        [ValidateRange(1, 5)][int]$Count = 5,
        [string]$NamePrefix = $env:COMPUTERNAME,
        [string]$RunnerImage = 'windows-nano-gh-runner:2022',
        [string]$CacheImage = 'windows-nano-artifact-cache:2025',
        [string]$CacheRoot = 'C:\ProgramData\windows-nano-demos\artifact-cache',
        [string]$ComposeExe,
        [string]$MinFreeGB = $env:FLEET_MIN_FREE_GB,
        [switch]$SkipDiskCheck
    )
    if (-not $ComposeExe) { $ComposeExe = Install-Compose }
    $composeFile = Get-FleetFile 'compose.yaml'
    $services = @('artifact-cache') + (1..$Count | ForEach-Object { "runner$_" })

    # Two runners with one registration name would take each other's jobs and registration.
    $names = 1..5 | ForEach-Object { if ($_ -eq 1) { "$NamePrefix-nano" } else { "$NamePrefix-nano$_" } }
    $running = docker ps --format '{{.Names}}|{{.Label "com.docker.compose.project"}}' | ForEach-Object {
        $name, $project = $_ -split '\|', 2
        if (-not $project -and $names -contains $name) { $name }
    }
    if ($running) { throw "old runner containers are still running: $($running -join ', '). Stop them first with Stop-ActionRunner." }

    Assert-ImagePresent -Image $RunnerImage, $CacheImage
    $min = Assert-FleetDiskSpace -MinFreeGB $MinFreeGB -SkipDiskCheck:$SkipDiskCheck -Action 'Starting the fleet'

    $env:FLEET_MIN_FREE_GB = "$min"
    $env:RUNNER_REPO = $Repo
    $env:RUNNER_NAME_PREFIX = $NamePrefix
    $env:RUNNER_IMAGE = $RunnerImage
    $env:CACHE_IMAGE = $CacheImage
    $env:CACHE_ROOT = $CacheRoot

    if (-not $PSCmdlet.ShouldProcess("$($services -join ', ') from $composeFile", 'compose up')) { return }

    New-Item -ItemType Directory -Force (Join-Path $CacheRoot 'cache'), (Join-Path $CacheRoot 'caddy-data') | Out-Null
    Invoke-ComposeUp -ComposeExe $ComposeExe -ComposeFile $composeFile -Service $services -Repo $Repo
}

function Start-RepoRunner {
    <#
    .SYNOPSIS
    Starts self-hosted runners for another repository, on the runner fleet's network and artifact cache.
    .DESCRIPTION
    A runner on a personal account serves exactly one repository, so the fleet's runners can't also take another
    repository's jobs. This starts a separate compose project from compose.runners.yaml, one per repository, whose
    runners join the fleet's network (Start-RunnerFleet must have started it) and get the cache's address. It gets a
    registration token with the gh CLI and runs compose up --wait. The runners register with --replace. Like
    Start-RunnerFleet, it refuses to start below -MinFreeGB free on Docker's data-root drive, unless -SkipDiskCheck.
    .PARAMETER Repo
    The repository, owner/name.
    .PARAMETER Count
    How many runners, 1 to 5.
    .PARAMETER Project
    The compose project. Defaults to the repository's name, for example windows-nano-baseimages.
    .PARAMETER NamePrefix
    Registration names are this plus 1, 2 ... Defaults to <COMPUTERNAME>-base for windows-nano-baseimages, and
    <COMPUTERNAME>-<repository name> otherwise.
    .PARAMETER RunnerImage
    The runner image, already on this host.
    .PARAMETER Network
    The fleet's network.
    .PARAMETER CacheIp
    The artifact cache's fixed address.
    .PARAMETER ComposeExe
    A docker compose binary. Defaults to Install-Compose's.
    .PARAMETER MinFreeGB
    Least free GB on Docker's data-root drive. Defaults to FLEET_MIN_FREE_GB, else 20.
    .PARAMETER SkipDiskCheck
    Start even when the drive is below -MinFreeGB.
    .EXAMPLE
    Start-RepoRunner -Repo zippy1981/windows-nano-baseimages
    .EXAMPLE
    Start-RepoRunner -Repo zippy1981/windows-nano-baseimages -Count 3 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Alias('Start-RepoRunners')]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[\w.-]+/[\w.-]+$')][string]$Repo,
        [ValidateRange(1, 5)][int]$Count = 2,
        [string]$Project,
        [string]$NamePrefix,
        [string]$RunnerImage = 'windows-nano-gh-runner:2022',
        [string]$Network = 'windows-nano-ci',
        [string]$CacheIp = '172.31.250.10',
        [string]$ComposeExe,
        [string]$MinFreeGB = $env:FLEET_MIN_FREE_GB,
        [switch]$SkipDiskCheck
    )
    $repoName = ($Repo -split '/')[1]
    if ($repoName -eq 'windows-nano-demos') { throw 'windows-nano-demos has the fleet itself: use Start-RunnerFleet' }
    if (-not $Project) { $Project = $repoName.ToLowerInvariant() }
    if ($Project -eq 'windows-nano-ci') { throw 'windows-nano-ci is the fleet''s project; pick another -Project' }
    if (-not $NamePrefix) {
        $NamePrefix = if ($repoName -eq 'windows-nano-baseimages') { "$env:COMPUTERNAME-base" } else { "$env:COMPUTERNAME-$repoName" }
    }
    if (-not $ComposeExe) { $ComposeExe = Install-Compose }
    $composeFile = Get-FleetFile 'compose.runners.yaml'
    $services = 1..$Count | ForEach-Object { "runner$_" }

    docker network inspect $Network *> $null
    if ($LASTEXITCODE) { throw "network $Network doesn't exist: start the fleet first with Start-RunnerFleet" }
    Assert-ImagePresent -Image $RunnerImage
    $min = Assert-FleetDiskSpace -MinFreeGB $MinFreeGB -SkipDiskCheck:$SkipDiskCheck -Action "Starting $Repo's runners"

    $env:FLEET_MIN_FREE_GB = "$min"
    $env:FLEET_PROJECT = $Project
    $env:FLEET_NETWORK = $Network
    $env:CACHE_IP = $CacheIp
    $env:RUNNER_REPO = $Repo
    $env:RUNNER_NAME_PREFIX = $NamePrefix
    $env:RUNNER_IMAGE = $RunnerImage

    $names = $services | ForEach-Object { "$NamePrefix$($_ -replace '^runner')" }
    if (-not $PSCmdlet.ShouldProcess("$($names -join ', ') for $Repo (project $Project)", 'compose up')) { return }
    Invoke-ComposeUp -ComposeExe $ComposeExe -ComposeFile $composeFile -Service $services -Repo $Repo
}

function Stop-ActionRunner {
    <#
    .SYNOPSIS
    Drains and stops the GitHub Actions runner containers running on this host.
    .DESCRIPTION
    Selects running containers whose image matches -ImagePattern, or whose name matches -NamePattern. Containers
    that belong to a Compose project (the runner fleet) are skipped unless -IncludeFleet. -Container instead selects
    exactly the named containers, fleet or not (Set-RunnerCount uses it).

    For each one it reads the runner's registration name (RUNNER_NAME, or the container name) and repository
    (RUNNER_URL, or -Repo), and stops the container with docker stop once GitHub reports that runner idle in that
    repository, so no job is cut off. Runners GitHub doesn't know count as idle. Runners still busy after
    -DrainMinutes are left running, and it throws, unless -Force, which stops them anyway.

    Containers are only stopped, not removed, so a rollback can inspect them. -Remove deletes them as well.
    Run it on the host, never from a workflow job: a job would stop its own runner.
    .PARAMETER Repo
    The repository of runners whose RUNNER_URL doesn't say.
    .PARAMETER NamePattern
    Container names to select.
    .PARAMETER ImagePattern
    Images to select.
    .PARAMETER Container
    Exactly these containers, instead of selecting by -NamePattern and -ImagePattern.
    .PARAMETER DrainMinutes
    How long to wait for busy runners.
    .PARAMETER PollSeconds
    How often to ask GitHub.
    .PARAMETER StopTimeoutSeconds
    docker stop's timeout.
    .PARAMETER IncludeFleet
    Also select compose containers.
    .PARAMETER Force
    Stop runners still busy after -DrainMinutes.
    .PARAMETER Remove
    Remove the containers after stopping them.
    .EXAMPLE
    Stop-ActionRunner -WhatIf
    .EXAMPLE
    Stop-ActionRunner -Container windows-nano-ci-runner5-1
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Alias('Stop-ActionRunners')]
    param(
        [string]$Repo = 'zippy1981/windows-nano-demos',
        [string]$NamePattern = "$env:COMPUTERNAME-nano*",
        [string]$ImagePattern = '*windows-nano-gh-runner*',
        [string[]]$Container,
        [ValidateRange(0, 720)][int]$DrainMinutes = 60,
        [ValidateRange(1, 300)][int]$PollSeconds = 15,
        [ValidateRange(1, 600)][int]$StopTimeoutSeconds = 60,
        [switch]$IncludeFleet,
        [switch]$Force,
        [switch]$Remove
    )
    # A script block, not a nested function, so ShouldProcess is this function's own (-WhatIf, -Confirm).
    $stopOne = {
        param($Target, [string]$Note, [int]$Timeout, [bool]$AlsoRemove)
        $result = 'WhatIf'
        if ($PSCmdlet.ShouldProcess("$($Target.Container) (runner $($Target.RunnerName))", 'docker stop')) {
            docker stop -t $Timeout $Target.Container | Out-Host
            if ($LASTEXITCODE) { throw "docker stop $($Target.Container) failed: $LASTEXITCODE" }
            $result = 'Stopped'
            if ($AlsoRemove) {
                docker container rm $Target.Container | Out-Host
                if ($LASTEXITCODE) { throw "removing $($Target.Container) failed: $LASTEXITCODE" }
                $result = 'Removed'
            }
        }
        [pscustomobject]@{ Container = $Target.Container; RunnerName = $Target.RunnerName; Result = "$result$Note" }
    }

    $pending = [Collections.Generic.List[object]]@(Get-RunnerContainer $NamePattern $ImagePattern $IncludeFleet.IsPresent $Container $Repo)
    if (-not $pending.Count) {
        'No runner containers are running.' | Out-Host
        return
    }
    $notRunning = $Container | Where-Object { $pending.Container -notcontains $_ }
    if ($notRunning) { "Not running, so nothing to stop: $($notRunning -join ', ')" | Out-Host }
    "Runner containers to stop: $($pending.Container -join ', ')" | Out-Host

    $deadline = (Get-Date).AddMinutes($DrainMinutes)
    $results = [Collections.Generic.List[object]]::new()
    while ($pending.Count) {
        $busy = Get-RunnerBusyMap -Repo @($pending.Repo | Sort-Object -Unique)
        foreach ($target in @($pending)) {
            if ($busy["$($target.Repo)/$($target.RunnerName)"]) { continue }
            $results.Add((& $stopOne $target '' $StopTimeoutSeconds $Remove.IsPresent))
            [void]$pending.Remove($target)
        }
        if (-not $pending.Count) { break }
        if ((Get-Date) -ge $deadline) {
            if (-not $Force) {
                $results | Format-Table -AutoSize | Out-Host
                throw "still busy after $DrainMinutes minutes, left running: $($pending.RunnerName -join ', '). Rerun later, or with -Force."
            }
            foreach ($target in @($pending)) { $results.Add((& $stopOne $target ' (forced while busy)' $StopTimeoutSeconds $Remove.IsPresent)) }
            break
        }
        "Waiting for busy runners to finish their jobs: $($pending.RunnerName -join ', ')" | Out-Host
        Start-Sleep -Seconds $PollSeconds
    }
    $results
}

function Set-RunnerCount {
    <#
    .SYNOPSIS
    Scales the compose runner projects up or down, for example to one runner each while the host is needed.
    .DESCRIPTION
    For each project (the fleet, windows-nano-ci, and the per-repository projects Start-RepoRunner starts), keeps
    runner1 to runner<Count> running and stops the rest:

    - Runners above -Count are stopped with Stop-ActionRunner -Container, which waits until GitHub reports each one
      idle, so no job is cut off (-DrainMinutes, -Force).
    - Stopped runners at or below -Count are started again with docker start. They are still registered with
      GitHub, so no token is needed. Starting is refused when Docker's data-root drive has less than -MinFreeGB
      free, unless -SkipDiskCheck. Stopping never checks.

    A runner the project never created can't be started here, because registering it needs a token: it names the
    start function to run instead. The artifact cache is never touched.
    .PARAMETER Count
    How many runners each project keeps running.
    .PARAMETER Project
    Compose projects to scale. Defaults to every project on this host that has runner services.
    .PARAMETER DrainMinutes
    How long to wait for busy runners before stopping them.
    .PARAMETER Force
    Stop runners still busy after -DrainMinutes.
    .PARAMETER MinFreeGB
    Least free GB on Docker's data-root drive before starting runners. Defaults to FLEET_MIN_FREE_GB, else 20.
    .PARAMETER SkipDiskCheck
    Start runners even when the drive is below -MinFreeGB.
    .EXAMPLE
    Set-RunnerCount -Count 1 -WhatIf
    .EXAMPLE
    Set-RunnerCount -Count 2 -Project windows-nano-ci
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][ValidateRange(0, 5)][int]$Count,
        [string[]]$Project,
        [ValidateRange(0, 720)][int]$DrainMinutes = 60,
        [switch]$Force,
        [string]$MinFreeGB = $env:FLEET_MIN_FREE_GB,
        [switch]$SkipDiskCheck
    )
    # Every compose runner container, running or stopped: project, service (runner<N>), name and state.
    $lines = docker ps -a --filter 'label=com.docker.compose.service' `
        --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Names}}|{{.State}}'
    if ($LASTEXITCODE) { throw "docker ps failed: $LASTEXITCODE" }
    $runners = @(foreach ($line in $lines) {
            $proj, $service, $name, $state = $line -split '\|', 4
            if ($service -match '^runner(\d+)$') {
                [pscustomobject]@{ Project = $proj; Number = [int]$Matches[1]; Container = $name; State = $state }
            }
        })
    # Not ForEach-Object Project: under -WhatIf it asks ShouldProcess for the property, and returns nothing.
    if (-not $Project) { $Project = @($runners | Select-Object -ExpandProperty Project | Sort-Object -Unique) }
    if (-not $Project) { throw 'no compose runner containers on this host: start them with Start-RunnerFleet' }

    $toStop = [Collections.Generic.List[string]]::new()
    $toStart = [Collections.Generic.List[string]]::new()
    foreach ($proj in $Project) {
        $mine = @($runners | Where-Object Project -EQ $proj | Sort-Object Number)
        if (-not $mine) { Write-Warning "project $proj has no runner containers"; continue }
        foreach ($runner in $mine) {
            if ($runner.Number -gt $Count -and $runner.State -eq 'running') { $toStop.Add($runner.Container) }
            if ($runner.Number -le $Count -and $runner.State -ne 'running') { $toStart.Add($runner.Container) }
        }
        $missing = 1..$Count | Where-Object { $mine.Number -notcontains $_ }
        if ($Count -and $missing) {
            $start = if ($proj -eq 'windows-nano-ci') { 'Start-RunnerFleet -Count' } else { 'Start-RepoRunner -Count' }
            Write-Warning "$proj has no runner$($missing -join ', runner'); create them with $start $Count"
        }
    }

    if ($toStart.Count) {
        $null = Assert-FleetDiskSpace -MinFreeGB $MinFreeGB -SkipDiskCheck:$SkipDiskCheck -Action "Starting $($toStart -join ', ')"
        if ($PSCmdlet.ShouldProcess($toStart -join ', ', 'docker start')) {
            docker start @toStart | Out-Host
            if ($LASTEXITCODE) { throw "docker start failed: $LASTEXITCODE" }
        }
    }
    if ($toStop.Count) {
        # Stop-ActionRunner does its own -WhatIf and -Confirm for each container.
        Stop-ActionRunner -Container $toStop -DrainMinutes $DrainMinutes -Force:$Force -WhatIf:$WhatIfPreference
    }
    if (-not ($toStart.Count -or $toStop.Count)) { "Already $Count runner(s) running in: $($Project -join ', ')" | Out-Host }
}

# Removes one Test-FleetCompose project's containers, volumes and network by name, without its compose environment.
function Remove-FleetTestProject {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Name)
    if (-not $Name.StartsWith($script:TestProjectPrefix)) { throw "refusing to remove ${Name}: not a test project" }
    if (-not $PSCmdlet.ShouldProcess($Name, 'remove test project')) { return }
    foreach ($id in @(docker ps -aq --filter "label=com.docker.compose.project=$Name")) {
        if ($id) { docker rm -f $id 2>&1 | Out-Host }
    }
    foreach ($volume in @(docker volume ls -q --filter "label=com.docker.compose.project=$Name")) {
        if ($volume) { docker volume remove $volume 2>&1 | Out-Host }
    }
    docker network inspect $Name *> $null
    if (-not $LASTEXITCODE) { docker network remove $Name 2>&1 | Out-Host }
}

# Removes earlier test projects whose network holds $Subnet. A cancelled run never reaches Test-FleetCompose's own
# cleanup, and its network keeps the fixed subnet, so every later run fails with HNS 0x1392 ("The object already
# exists"). Only one test runs at a time (the workflow's concurrency group), so any other test network on the subnet
# was left behind.
function Remove-StaleFleetTestProject {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Subnet, [string]$Keep)
    foreach ($name in @(docker network ls --filter "name=$script:TestProjectPrefix" --format '{{.Name}}')) {
        if (-not $name -or -not $name.StartsWith($script:TestProjectPrefix) -or $name -eq $Keep) { continue }
        $subnets = @(docker network inspect $name --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>$null) -join ' '
        if ($LASTEXITCODE -or ($subnets -split '\s+') -notcontains $Subnet) { continue }
        if (-not $PSCmdlet.ShouldProcess($name, 'remove stale test project')) { continue }
        "removing stale test project $name, which still holds $Subnet" | Out-Host
        Remove-FleetTestProject $name -Confirm:$false
    }
}

function Test-FleetCompose {
    <#
    .SYNOPSIS
    Tests the runner fleet's Compose files end to end, without registering any runner.
    .DESCRIPTION
    Validates compose.yaml alone and with compose.ci.yaml, and compose.runners.yaml. Then, under a throwaway project
    on its own subnet:
    - builds the artifact cache image (unless -CacheImage is given) and starts it with throwaway volumes;
    - downloads an artifact through it twice from a nanoserver client, by its fixed address (MISS, then HIT);
    - restarts it, and checks that the address is unchanged and the artifact is still a HIT;
    - runs runner1 with compose.ci.yaml's connectivity check: docker pipe, cache, GitHub and the disk probe.
    Everything is removed at the end, including volumes and the network, and the cache image if it built it.
    A cancelled run never reaches that cleanup, so before starting it also removes any earlier test project (named
    ci-compose-*) whose network still holds the subnet. It never prunes, and never touches another name.
    .PARAMETER ComposeExe
    The docker compose binary.
    .PARAMETER Project
    The throwaway compose project, which is also the network and the name prefix. It must start with ci-compose-.
    .PARAMETER CacheImage
    Use this cache image instead of building one.
    .PARAMETER RunnerImage
    The runner image for the connectivity check.
    .PARAMETER ClientImage
    The image the download client runs in.
    .PARAMETER Subnet
    The test network's subnet: never the fleet's.
    .PARAMETER Gateway
    The test network's gateway.
    .PARAMETER CacheIp
    The cache's address on the test network.
    .PARAMETER CleanupOnly
    Only remove -Project and any stale test project on the subnet, then return. Run it from a CI step that runs even
    when the job is cancelled (if: always()).
    .EXAMPLE
    Test-FleetCompose -ComposeExe (Install-Compose)
    .EXAMPLE
    Test-FleetCompose -ComposeExe $compose -Project ci-compose-123-1 -CleanupOnly
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComposeExe,
        [ValidatePattern('^ci-compose-')]
        [string]$Project = 'ci-compose-' + [guid]::NewGuid().ToString('n').Substring(0, 8),
        [string]$CacheImage,
        [string]$RunnerImage = 'windows-nano-gh-runner:2022',
        [string]$ClientImage = 'mcr.microsoft.com/windows/nanoserver:ltsc2025-amd64',
        [string]$Subnet = '172.31.251.0/24',
        [string]$Gateway = '172.31.251.1',
        [string]$CacheIp = '172.31.251.10',
        [switch]$CleanupOnly
    )
    $composeFile = Get-FleetFile 'compose.yaml'
    $ciFile = Get-FleetFile 'compose.ci.yaml'
    $builtImage = $null
    if (-not $CacheImage) {
        $CacheImage = "windows-nano-artifact-cache:$Project"
        $builtImage = $CacheImage
    }
    $env:FLEET_PROJECT = $Project
    $env:FLEET_NETWORK = $Project
    $env:FLEET_SUBNET = $Subnet
    $env:FLEET_GATEWAY = $Gateway
    $env:CACHE_IP = $CacheIp
    $env:CACHE_IMAGE = $CacheImage
    $env:RUNNER_IMAGE = $RunnerImage
    $env:RUNNER_NAME_PREFIX = $Project
    $artifact = 'https://www.7-zip.org/a/7zr.exe'

    function Invoke-TestCompose([string[]]$Arguments) {
        & $ComposeExe -f $composeFile -f $ciFile @Arguments | Out-Host
        if ($LASTEXITCODE) { throw "compose $($Arguments -join ' ') failed: $LASTEXITCODE" }
    }

    # Downloads the artifact through the cache's fixed address and returns the cache status of the final response.
    function Get-CachedDownload([string]$Label, [string]$Client) {
        $uri = [uri]$artifact
        $script = "curl.exe -fsS -o C:\root.crt http://${CacheIp}:8080/root.crt && curl.exe -fsSL --resolve $($uri.Host):443:$CacheIp --cacert C:\root.crt --ssl-revoke-best-effort -o NUL -D - $artifact"
        $headers = docker run --rm --name "$Project-$Label" --network $Project $Client cmd /S /C $script | Out-String
        if ($LASTEXITCODE) { throw "client download $Label failed: $LASTEXITCODE" }
        $last = @($headers -split '(?m)^(?=HTTP/)' | Where-Object { $_.Trim() })[-1]
        $status = [regex]::Match($last, '(?im)^Cache-Status:\s*(.+?)\s*$').Groups[1].Value
        if ($status -match ';\s*hit') { 'HIT' } elseif ($status -match 'fwd=') { 'MISS' } else { "UNKNOWN ($status)" }
    }

    function Assert-Same($Expected, $Actual, [string]$What) {
        if ($Expected -ne $Actual) { throw "$What should be $Expected, was $Actual" }
        "$What -> $Actual" | Out-Host
    }

    if ($CleanupOnly) {
        & $ComposeExe -f $composeFile -f $ciFile down -v --remove-orphans 2>&1 | Out-Host
        Remove-FleetTestProject $Project -Confirm:$false
        if ($builtImage) { docker image remove $builtImage 2>$null | Out-Null }
        Remove-StaleFleetTestProject -Subnet $Subnet -Confirm:$false
        return
    }

    Remove-StaleFleetTestProject -Subnet $Subnet -Keep $Project -Confirm:$false

    try {
        # The fleet file must also validate on its own, as Start-RunnerFleet uses it.
        & $ComposeExe -f $composeFile config --quiet
        if ($LASTEXITCODE) { throw "compose.yaml is not valid: $LASTEXITCODE" }
        Invoke-TestCompose config, --quiet
        # Start-RepoRunner's file only needs to validate: its runners would register with another repository.
        $env:RUNNER_REPO = 'zippy1981/windows-nano-baseimages'
        & $ComposeExe -f (Get-FleetFile 'compose.runners.yaml') config --quiet
        if ($LASTEXITCODE) { throw "compose.runners.yaml is not valid: $LASTEXITCODE" }
        Remove-Item Env:RUNNER_REPO
        'compose.yaml, compose.yaml + compose.ci.yaml and compose.runners.yaml are valid' | Out-Host

        if ($builtImage) {
            $context = Join-Path $script:FleetRoot '..\..\nano-server\nano-server-artifact-cache'
            docker build --memory 4g -t $builtImage $context | Out-Host
            if ($LASTEXITCODE) { throw "building $builtImage failed: $LASTEXITCODE" }
        }

        Invoke-TestCompose up, -d, --wait, artifact-cache
        $cache = (& $ComposeExe -f $composeFile -f $ciFile ps -q artifact-cache | Out-String).Trim()
        if (-not $cache) { throw 'the artifact-cache service has no container' }
        $ip = (docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $cache).Trim()
        Assert-Same $CacheIp $ip 'cache address'
        Assert-Same 'MISS' (Get-CachedDownload 'first' $ClientImage) 'first download'
        Assert-Same 'HIT' (Get-CachedDownload 'second' $ClientImage) 'second download'

        Invoke-TestCompose restart, artifact-cache
        Invoke-TestCompose up, -d, --wait, artifact-cache
        $ip = (docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $cache).Trim()
        Assert-Same $CacheIp $ip 'cache address after restart'
        Assert-Same 'HIT' (Get-CachedDownload 'third' $ClientImage) 'download after restart'

        Invoke-TestCompose up, -d, runner1
        $runner = (& $ComposeExe -f $composeFile -f $ciFile ps -a -q runner1 | Out-String).Trim()
        $exit = (docker wait $runner | Out-String).Trim()
        docker logs $runner 2>&1 | Out-Host
        Assert-Same '0' $exit 'runner1 connectivity check exit code'
        'compose test passed' | Out-Host
    }
    finally {
        & $ComposeExe -f $composeFile -f $ciFile down -v --remove-orphans 2>&1 | Out-Host
        if ($builtImage) { docker rmi $builtImage 2>$null | Out-Null }
    }
}

Export-ModuleMember -Function Install-Compose, Test-FleetDiskSpace, Start-RunnerFleet, Start-RepoRunner, Stop-ActionRunner,
    Set-RunnerCount, Test-FleetCompose -Alias Start-RepoRunners, Stop-ActionRunners
