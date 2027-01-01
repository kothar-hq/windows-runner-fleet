# RunnerFleet

[![ci](https://github.com/kothar-hq/windows-runner-fleet/actions/workflows/ci.yml/badge.svg)](https://github.com/kothar-hq/windows-runner-fleet/actions/workflows/ci.yml) [![codecov](https://codecov.io/gh/kothar-hq/windows-runner-fleet/graph/badge.svg)](https://codecov.io/gh/kothar-hq/windows-runner-fleet)

A PowerShell module that runs private, self-hosted GitHub Actions runners in Windows containers on one Windows host, under Docker Compose, so your own repositories can build Windows container images. It starts, scales, drains and tests the runners. It keeps them off a full disk, and it never touches containers that aren't its own.

Each runner is a Nano Server container that drives the host's Docker engine through its named pipe. Jobs build and run containers on the host, and reuse its cached base layers. Optionally, the fleet also runs an artifact cache on a fixed address that builds can download through.

[zippy1981/windows-nano-demos](https://github.com/zippy1981/windows-nano-demos), where the module started, uses it for its own fleet. Its configuration, [`ci/runner-fleet/fleet.psd1`](https://github.com/zippy1981/windows-nano-demos/blob/main/ci/runner-fleet/fleet.psd1), is a complete example, and a copy is in [`tests/fixtures/repo.psd1`](tests/fixtures/repo.psd1).

Released under the [MIT licence](LICENSE). Report security problems as [SECURITY.md](SECURITY.md) says.

## Read this first: security

A self-hosted runner with the Docker pipe is **administrator on the host**. Any code a job runs can take over the machine, read anything on it, and reach anything it can reach.

- **Never attach these runners to a public repository that takes pull requests from forks** unless every job carries a fork guard and no workflow uses `pull_request_target`. A fork's pull request can change the workflow it runs. The guard skips a job when the pull request comes from a fork:

  ```yaml
  jobs:
    build:
      if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
      runs-on: [self-hosted, windows, docker]
  ```

- In the repository's **Settings → Actions → General**, require approval for all outside collaborators.
- Prefer **private repositories**, or an organization with a **runner group** limited to the repositories that need it (`Runner.Group`).
- Keep secrets in **environments** with protection rules, so a job on a branch can't read publishing credentials.
- These runners are **persistent, not ephemeral**: a runner keeps its registration and its work folder between jobs, and jobs share the host's Docker engine and image cache. One job can see what an earlier one left behind. Jobs must clean up their own images, containers and `docker login` state. Ephemeral, just-in-time runners give each job a fresh container, but need a GitHub App and a supervisor, which this module doesn't have yet.
- The registration token is fetched when runners start, put into the environment of that one `docker compose` call, and removed. It is never written to the configuration, and the module refuses a configuration with a `Token`, `Secret` or `Password` key. A token expires an hour after it is issued, and runners only need it for their first registration.

## Prerequisites

- **A Windows host** that runs Windows containers with process isolation: Windows Server 2022 or 2025, or Windows 11 24H2 (build 26100) or later. The runner image's Windows version must be one the host can run under process isolation, because the Docker pipe can only be mounted into a process-isolated container.
- **Docker Engine in Windows containers mode**, with the `Containers` feature, and enough disk for base images and build cache: 100 GB or more is comfortable. The module refuses to start runners below `Disk.MinFreeGB` free (20 GB by default).
- **PowerShell 7.4 or later**, run as an administrator on the host.
- **The `gh` CLI**, logged in as an administrator of the repository or organization, so the module can fetch registration tokens. Or pass a token to `-RegistrationToken` yourself.
- **A runner image**: [`zippy1981/windows-nano-gh-runner`](https://hub.docker.com/r/zippy1981/windows-nano-gh-runner), built from [kothar-hq/windows-runner-fleet-images](https://github.com/kothar-hq/windows-runner-fleet-images) (the runner image and the artifact cache, with their security scans), or your own image that meets [the runner image contract](#the-runner-image-contract). Pull it before starting the fleet.
- **docker compose**: the module downloads the pinned standalone binary and checks its SHA-256 (`Install-Compose`), so no plugin is needed.

## Install

Download `RunnerFleet-<version>.zip` and `SHA256SUMS` from a [release](https://github.com/kothar-hq/windows-runner-fleet/releases), check the hash, and import the `RunnerFleet` folder inside:

```pwsh
$version = '0.4.0'
$base = "https://github.com/kothar-hq/windows-runner-fleet/releases/download/v$version"
curl.exe -fsSLO "$base/RunnerFleet-$version.zip"
curl.exe -fsSLO "$base/SHA256SUMS"
$expected = ((Get-Content SHA256SUMS) -match "RunnerFleet-$version.zip") -split '\s+' | Select-Object -First 1
if ((Get-FileHash "RunnerFleet-$version.zip" -Algorithm SHA256).Hash -ne $expected) { throw 'checksum mismatch' }
Expand-Archive "RunnerFleet-$version.zip" -DestinationPath C:\fleet\modules
Import-Module C:\fleet\modules\RunnerFleet
```

A script that starts a fleet should pin the version **and** its SHA-256, rather than read `SHA256SUMS` at run time: the module runs as an administrator with the Docker pipe ([OP-0003](docs/adr/operational/OP-0003-releases-and-distribution.md)). The module isn't on the PowerShell Gallery yet.

## Getting started

1. **Pull a runner image** that matches the host:

   ```pwsh
   docker pull zippy1981/windows-nano-gh-runner:2025
   ```

2. **Write a configuration**, for example `C:\fleet\fleet.psd1`. This one starts two runners for one private repository:

   ```powershell
   @{
       SchemaVersion = 1
       GitHub        = @{ Owner = 'octo-org'; Repository = 'octo-repo' }
       Runner        = @{ Image = 'zippy1981/windows-nano-gh-runner:2025' }
   }
   ```

3. **Check it.** Every problem is listed at once:

   ```pwsh
   Import-Module ./RunnerFleet
   Test-FleetConfig -Path C:\fleet\fleet.psd1
   ```

4. **See what would start**, then start it:

   ```pwsh
   Start-RunnerFleet -ConfigPath C:\fleet\fleet.psd1 -WhatIf
   Start-RunnerFleet -ConfigPath C:\fleet\fleet.psd1
   ```

   The runners appear under the repository's **Settings → Actions → Runners** with the labels `self-hosted`, `Windows`, `X64` and those in `Runner.Labels`.

5. **Use them** in a workflow, with the fork guard:

   ```yaml
   jobs:
     build:
       if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
       runs-on: [self-hosted, windows, docker]
       timeout-minutes: 60
       steps:
         - uses: actions/checkout@v4
         - run: docker build --memory 4g -t my-image:${{ github.sha }} .
         - run: docker rmi my-image:${{ github.sha }}
   ```

Set `RUNNER_FLEET_CONFIG` to the file's path to leave out `-ConfigPath`.

## Commands

| Function | What it does |
| --- | --- |
| `Get-FleetConfig` | Reads, merges and validates the configuration; throws on any problem |
| `Test-FleetConfig` | The same checks, returning `Valid` and `Problems` instead of throwing |
| `Start-RunnerFleet` | Checks free disk space, gets a token, and starts the runners (and the cache) with `compose up --wait` |
| `Start-RepoRunner` | Starts runners for another repository on the fleet's network, in their own compose project |
| `Set-RunnerCount` | Keeps `runner1` to `runner<Count>` running in each of the fleet's projects; stops the rest after their jobs |
| `Stop-ActionRunner` | Waits until GitHub reports each selected runner idle, then stops its container |
| `Test-FleetDiskSpace` | Free space on Docker's data-root drive against the minimum |
| `Invoke-FleetMaintenance` | When no runner is busy, removes dangling images (and optionally stale CI images) one by one with `docker rmi`, and reports free space, what was kept and why; `-WhatIf` shows the plan |
| `Register-FleetMaintenanceTask` | Registers a weekly scheduled task that runs `Invoke-FleetMaintenance` as you, with a log and an exit code per run; `-WhatIf` shows the task's command |
| `Install-Compose` | Downloads the pinned `docker-compose.exe` and checks its SHA-256 |
| `Test-FleetCompose` | Tests the compose files end to end under a throwaway project, without registering runners |

`Get-Help <function> -Full` has every parameter. Every function that starts or stops anything supports `-WhatIf`.

## Configuration

A PowerShell data file (`.psd1`). Settings come from, lowest precedence first:

1. the module's defaults (below);
2. the configuration file: `-ConfigPath`, else `$env:RUNNER_FLEET_CONFIG`;
3. environment variables (below);
4. function parameters, such as `-Count` or `-RunnerImage`.

An unknown key is an error, so a typo can't silently leave a default in place. A file must say which schema it is written for with `SchemaVersion = 1`; a release refuses a schema it doesn't read, and a breaking change to the schema gets a new number and a new major version (minor while on 0.x).

| Setting | Default | Environment variable | What it is |
| --- | --- | --- | --- |
| `GitHub.Scope` | `Repo` | `FLEET_SCOPE` | `Repo` registers runners to one repository, `Org` to an organization |
| `GitHub.Owner` | required | `FLEET_OWNER` | The user or organization |
| `GitHub.Repository` | required for `Repo` | `FLEET_REPOSITORY` | The repository's name. Must be empty for `Org`. |
| `Prefix` | `runner-fleet` | `FLEET_PREFIX` | Every compose project the module starts, scales or stops starts with this. Containers outside it are never touched. |
| `Project` | `runner-fleet` | `FLEET_PROJECT` | The fleet's compose project. Must start with `Prefix`. |
| `Runner.Image` | required | `RUNNER_IMAGE` | The runner image, already on the host |
| `Runner.Count` | `2` | `FLEET_RUNNER_COUNT` | Containers to start, 1 to 5 |
| `Runner.PerContainer` | `1` | `FLEET_PER_CONTAINER` | Runners in each container, 1 to 16, passed as `RUNNER_COUNT`. Needs a runner image that supports it. See [Several runners per container](#several-runners-per-container). |
| `Runner.NameFormat` | `{ComputerName}-runner{N}` | | Registration names. `{N}` is the runner's number; `{ComputerName}`, `{Owner}` and `{Repository}` are filled in. |
| `Runner.OmitNumberOne` | `$false` | | Leave `{N}` empty for the first runner (`host-nano`, `host-nano2` ...) |
| `Runner.Labels` | `nanoserver`, `docker` | `RUNNER_LABELS` (comma-separated) | Labels besides `self-hosted`, `Windows` and `X64` |
| `Runner.Group` | none | `RUNNER_GROUP` | An organization's runner group. Needs `Org` scope. |
| `Network.Name` | `runner-fleet` | `FLEET_NETWORK` | The nat network the runners and the cache share |
| `Network.Subnet`, `Network.Gateway` | `172.31.250.0/24`, `.1` | `FLEET_SUBNET`, `FLEET_GATEWAY` | Must not overlap a VPN or another network on the host |
| `Cache.Enabled` | `$false` | `FLEET_CACHE` | Run the artifact cache beside the runners |
| `Cache.Image` | required if enabled | `CACHE_IMAGE` | The cache image |
| `Cache.Ip` | `172.31.250.10` | `CACHE_IP` | The cache's fixed address, inside the subnet |
| `Cache.Root` | `C:\ProgramData\RunnerFleet\artifact-cache` | `CACHE_ROOT` | Host folder for cached files and the cache's CA |
| `Cache.BuildContext` | none | | Folder `Test-FleetCompose` builds the cache image from, relative to the configuration file |
| `Docker.Pipe` | `\\.\pipe\docker_engine` | `DOCKER_PIPE` | The host's Docker engine pipe |
| `Disk.MinFreeGB` | `20` | `FLEET_MIN_FREE_GB` | Least free space on Docker's data-root drive to start runners, and for each job to start. `0` turns it off. |
| `Disk.WarnFreeGB` | `40` | `FLEET_WARN_FREE_GB` | Free space below which a job still runs but gets a `Low disk space` warning, passed to each runner as `FLEET_WARN_FREE_GB`. `0` turns the warning off. At or below `Disk.MinFreeGB` there is no warning band. Checked like `Disk.MinFreeGB`: a number of GB, 0 or more. |
| `Compose.Directory` | `{LocalAppData}\RunnerFleet\docker-compose` | | Where `Install-Compose` keeps the binary |
| `HandStarted.NamePattern`, `HandStarted.ImagePattern` | none | | Runners started by hand, outside compose, that `Stop-ActionRunner` may drain and stop |
| `RepoRunners.Count` | `2` | | Default `-Count` for `Start-RepoRunner` |
| `RepoRunners.NamePrefix` | `{ComputerName}-{Repository}` | | Name prefix for another repository's runners |
| `RepoRunners.NamePrefixes` | none | | Per repository name prefixes: `@{ 'octo-tools' = '{ComputerName}-tools' }` |

An organization's fleet, with no cache, on a second Docker engine:

```powershell
@{
    SchemaVersion = 1
    GitHub  = @{ Scope = 'Org'; Owner = 'octo-org' }
    Prefix  = 'octo-'
    Project = 'octo-builders'
    Runner  = @{ Image = 'zippy1981/windows-nano-gh-runner:2025'; Count = 3; NameFormat = 'build-{ComputerName}-{N}'; Group = 'windows' }
    Network = @{ Name = 'octo-net'; Subnet = '10.99.0.0/24'; Gateway = '10.99.0.1' }
    Cache   = @{ Ip = '10.99.0.10' }
    Docker  = @{ Pipe = '\\.\pipe\docker_engine_octo' }
    Disk    = @{ MinFreeGB = 50 }
}
```

## Several runners per container

A runner takes one job at a time. `Runner.PerContainer` (or `-PerContainer`, or `FLEET_PER_CONTAINER`) runs several in each container: the module passes it to the runner image as `RUNNER_COUNT`, and the container registers `<name>`, `<name>-2` ... `<name>-<n>`, where `<name>` is the registration name from `Runner.NameFormat` (or `Start-RepoRunner`'s prefix and number). `Runner.Count` is then the number of containers, so `Runner.Count = 2` with `Runner.PerContainer = 3` is six runners. The default, 1, passes nothing and changes nothing. [PLT-0003](docs/adr/platform/PLT-0003-several-runners-per-container-are-drained-as-one-unit-and-verified-after-start.md) records the decisions.

- **Draining.** Stopping a container ends every runner's job in it, so `Stop-ActionRunner` (and `Set-RunnerCount` and `Invoke-FleetMaintenance`, which use the same check) treat a container as busy while any one of its runners is busy in GitHub. They read `RUNNER_NAME` and `RUNNER_COUNT` from the container itself and ask about each name it registers. A container is never stopped mid-job, except with `-Force` after the drain time.
- **Old images.** After `compose up`, `Start-RunnerFleet` and `Start-RepoRunner` wait for every expected runner to be online in GitHub (`-RegistrationTimeoutSeconds`, default 180; 0 checks once). If fewer than `PerContainer` times the number of containers register, they fail naming the image: an image too old for `RUNNER_COUNT` ignores it and registers one runner per container. The containers are left running. Use a current `zippy1981/windows-nano-gh-runner`, or set `Runner.PerContainer` to 1.
- **Lowering it leaves registrations behind.** Recreating a container with a lower `PerContainer` starts fewer runners, but the ones it no longer starts stay registered in GitHub, offline, until you remove them under the repository's (or organization's) **Settings, Actions, Runners**. The module never deletes runners.
- **Changing it recreates the containers**, which ends their jobs. Drain first: `Set-RunnerCount -Count 0`, then start again with the new setting.
- A registration name has to leave room for the `-2` to `-16` suffix inside GitHub's 64 characters; the configuration check says when it doesn't.

## Free disk space

When Docker's data-root drive fills up, builds and runners fail with "not enough space" and HNS errors. Two checks guard against it, and neither ever deletes anything:

- `Start-RunnerFleet`, `Start-RepoRunner` and `Set-RunnerCount` (when it starts runners) refuse below `Disk.MinFreeGB`. `-SkipDiskCheck` overrides it.
- The runner image's job-started hook fails each job before its first step when the host is below the minimum, and, between `Disk.MinFreeGB` and `Disk.WarnFreeGB`, adds a `Low disk space` warning to the job. Both come from the compose environment (`FLEET_MIN_FREE_GB`, `FLEET_WARN_FREE_GB`). A container's own `C:` is a 127 GB sandbox that says nothing about the host, so the compose files mount an empty named volume, `disk-probe`, at `C:\fleet-disk-probe`: named volumes live under Docker's data root, so its free space is the host drive's.

## Host maintenance

Dangling images and stale CI images pile up on a shared host until its disk fills. `Invoke-FleetMaintenance` is the supported way to clear them ([OP-0004](docs/adr/operational/OP-0004-host-maintenance-removes-images-only-when-the-fleet-is-idle.md)). Run it on the host. See the plan first:

```pwsh
Invoke-FleetMaintenance -ConfigPath C:\fleet\fleet.psd1 -WhatIf
```

What it does, in order:

1. Reports free space on Docker's data-root drive.
2. Checks that no runner is busy: every runner container with the prefix (or matching `HandStarted`), asked of GitHub. If one is busy it names it and stops with `Status = Busy`, unless `-Wait 02:00:00` polls (every `-PollSeconds`, 15 by default) until the host is idle or the time runs out. It checks again just before the first removal. It never stops or recreates runners or the artifact cache, and if GitHub can't be asked it fails rather than assume idle.
3. Removes each dangling image with `docker rmi <id>`, never `docker image prune`. An image `docker rmi` refuses (in use) is kept and counted. Nothing is forced.
4. With `-StaleCiOlderThan 7.00:00:00`, also removes tagged images that match `-StaleCiPattern` (default `*:ci-*`) and are strictly older than that. Images a container was created from, the runner and cache images (and other tags of their IDs), anything matching `HandStarted.ImagePattern`, and images whose creation time can't be read are kept.
5. Reports free space before and after, the images removed, the images kept with the reason for each, and `docker system df`. Windows frees layers a little late, so "after" can undercount.
6. With `-IncludeOrphanReport`, lists layer folders under `<data-root>\windowsfilter` that no image (`image\windowsfilter\layerdb\sha256\*\cache-id`) or container (`layerdb\mounts\*\mount-id`, `init-id`) references, marking folders written in the last 3 hours as `Recent`. It needs an elevated session; without one it says so and skips the report. **It only reports and never deletes.** It gives folder counts and no sizes: Windows layers share files through hard links, so summed folder sizes over-count what removing the folders would free, and a sum would be a misleading "reclaimable" figure.

It returns one object: `Status` (`Completed` or `Busy`), `FreeGBBefore`, `FreeGBAfter`, `Removed`, `WouldRemove`, `Kept` (each with a `Category` and `Reason`), the counts, `SystemDf`, `BusyRunners` and `OrphanReport`. A busy host is a status, not an error, so a script decides what to do.

To run it every week between jobs, register a scheduled task with `Register-FleetMaintenanceTask` ([OP-0005](docs/adr/operational/OP-0005-the-module-registers-the-weekly-maintenance-task-on-request.md)). Check what it will run first:

```pwsh
Register-FleetMaintenanceTask -ConfigPath C:\fleet\fleet.psd1 -WhatIf
Register-FleetMaintenanceTask -ConfigPath C:\fleet\fleet.psd1 -StaleCiOlderThan 7.00:00:00
```

The task:

- runs `Invoke-FleetMaintenance` weekly (default Sunday at 03:00; `-DaysOfWeek`, `-At`), waiting up to `-Wait` (default two hours) for the runners to go idle, with `-StaleCiOlderThan` if you give it;
- runs **as you, only while you're logged on**, because `gh` keeps its login in your credential store, which a task running while you're logged off can't read. No password is stored;
- runs **without elevation**, so your account must be able to reach the Docker pipe without it: for example as a member of the group named by `"group"` in the engine's `daemon.json` ([#22](https://github.com/kothar-hq/windows-runner-fleet/issues/22)). Registering from a non-elevated session that can't reach Docker fails; registering from an elevated one warns. `-IncludeOrphanReport` makes the task run elevated, and must be registered from an elevated session;
- writes a transcript per run to `-LogDirectory` (default `%LOCALAPPDATA%\RunnerFleet\maintenance`) and exits 0 (completed), 1 (runners still busy after `-Wait`) or 2 (an error), which Task Scheduler shows as the last run result;
- starts after a missed run when the host is next available, ignores a second instance, and stops after `-Wait` plus two hours.

It is registered in the `\RunnerFleet\` folder as `RunnerFleet maintenance` (`-TaskPath`, `-TaskName`), and an existing one is replaced only with `-Force`. It points at this copy of the module, so register again with `-Force` after installing a new release. Remove it with `Unregister-ScheduledTask -TaskName 'RunnerFleet maintenance' -TaskPath '\RunnerFleet\'`.

A job could still start between the check and a removal. Pick a quiet time, and remember that `docker rmi` refuses an image a container uses.

## Safety rules

Whatever the configuration says, the module:

- never runs `docker ... prune`, and deletes only the images `Invoke-FleetMaintenance` removes, one at a time with `docker rmi`, when no runner is busy;
- registers a scheduled task only when you run `Register-FleetMaintenanceTask`, and that task only runs `Invoke-FleetMaintenance`;
- never starts, scales or stops a compose project or container whose name doesn't start with `Prefix`, or a hand-started container that doesn't match `HandStarted`;
- stops runners only after GitHub reports them idle, unless `-Force`, and a container that runs several only when all of them are idle;
- refuses to start runners on a low disk, unless `-SkipDiskCheck`;
- holds a registration token only for the `compose up` that needs it;
- in `Test-FleetCompose`, only creates and removes projects named `ci-compose-*`, on a subnet that doesn't overlap the fleet's.

[SEC-0001](docs/adr/security/SEC-0001-security-model.md) records the security model.

## The runner image contract

The module doesn't build a runner image; it starts one. An image works with the compose files when it:

- runs on Nano Server (or Server Core) under **process isolation**, at a Windows version the host can run;
- optionally runs `RUNNER_COUNT` runners in one container, named `RUNNER_NAME`, `RUNNER_NAME-2` ..., which `Runner.PerContainer` above 1 needs (the module fails if too few register);
- registers and runs the GitHub Actions runner from these variables: `RUNNER_URL` (the repository or organization URL), `RUNNER_TOKEN` (a registration token, only needed the first time), `RUNNER_NAME`, `RUNNER_LABELS` (comma-separated) and `RUNNER_GROUP` (optional, organizations only);
- keeps its registration between restarts, since the services restart unless stopped;
- talks to Docker through `\\.\pipe\docker_engine`, which the compose files mount from `Docker.Pipe`;
- ideally sets `ACTIONS_RUNNER_HOOK_JOB_STARTED` to a hook that reads free space under `C:\fleet-disk-probe` and fails the job below `FLEET_MIN_FREE_GB` ([OP-0002](docs/adr/operational/OP-0002-runners-check-free-disk-space-before-every-job.md));
- for `Test-FleetCompose`, has `pwsh`, `curl.exe` and the `docker` CLI, which `compose.ci.yaml`'s connectivity check runs instead of the runner.

The artifact cache image, when `Cache.Enabled` is `$true`, answers `http://localhost:8080/healthz`, serves its root certificate at `http://<Cache.Ip>:8080/root.crt`, and keeps its data in `C:\cache` and `C:\caddy-data`. windows-nano-demos' [`nano-server-artifact-cache`](https://github.com/zippy1981/windows-nano-demos/tree/main/nano-server/nano-server-artifact-cache) is one.

## Development

CI runs on GitHub-hosted runners only (`.github/workflows/ci.yml`): actionlint, PSScriptAnalyzer with the rules in `tools/psscriptanalyzer/`, Pester on Windows (including the compose files' safety rules), `compose config` for every file combination, and `Test-FleetCompose` end to end on `windows-2025` (weekly, by hand, and on pull requests that change `compose/`). Locally:

```sh
make lint   # markdownlint, PSScriptAnalyzer
make test   # Pester, with code coverage (scripts/Invoke-Tests.ps1)
```

The repository uses PowerShell only ([PLT-0004](docs/adr/platform/PLT-0004-the-repository-uses-powershell-only.md)). The compose tests read YAML with the `powershell-yaml` module, which `make test` needs once: `Install-PSResource powershell-yaml -Version 0.4.12 -TrustRepository`. The ADRs are checked by the shared [adr-governance](https://github.com/kothar-hq/adr-governance) action ([OP-0006](docs/adr/operational/OP-0006-the-shared-adr-governance-action-checks-adrs.md)); `make adr-validate` runs it from a clone next to this repository.

`make test` writes `coverage.xml` (Cobertura) and `test-results.xml` (JUnit), and fails when a test fails or coverage of `RunnerFleet.psm1` and `scripts/` drops below 80%. CI uploads both to [Codecov](https://codecov.io/gh/kothar-hq/windows-runner-fleet), whose checks are informational. Raise the floor in `scripts/Invoke-Tests.ps1` as coverage grows; never lower it to get a change through.

A release is a merged pull request that changes `ModuleVersion` in `RunnerFleet.psd1`, with a matching section in [CHANGELOG.md](CHANGELOG.md) ([OP-0003](docs/adr/operational/OP-0003-releases-and-distribution.md)). Comments in the compose files that cite "ADR 00NN" refer to windows-nano-demos' [ADRs](https://github.com/zippy1981/windows-nano-demos/tree/main/docs/adr); this repository's are in [docs/adr](docs/adr/README.md).

## Files

| Path | What it is |
| --- | --- |
| `RunnerFleet.psd1`, `RunnerFleet.psm1` | The module |
| `compose/compose.yaml` | The fleet: `artifact-cache` and `runner1` … `runner5` |
| `compose/compose.nocache.yaml` | Merged over `compose.yaml` when `Cache.Enabled` is `$false` |
| `compose/compose.runners.yaml` | Another repository's runners on the fleet's network |
| `compose/compose.ci.yaml` | `Test-FleetCompose`'s overrides: throwaway volumes, and a connectivity check instead of registering |
| `tests/RunnerFleet.Tests.ps1` | Pester tests, run against windows-nano-demos' configuration and against an organization's |
| `tests/ComposeFiles.Tests.ps1`, `tests/ComposeFiles.Helpers.ps1` | Pester tests of the compose files' safety rules and the module's source (need `powershell-yaml`), and their helpers |
