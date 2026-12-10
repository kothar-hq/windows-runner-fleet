# RunnerFleet

A PowerShell module that runs private, self-hosted GitHub Actions runners in Windows containers on one Windows host, under Docker Compose, so your own repositories can build Windows container images. It starts, scales, drains and tests the runners. It keeps them off a full disk, and it never touches containers that aren't its own.

Each runner is a Nano Server container that drives the host's Docker engine through its named pipe. Jobs build and run containers on the host, and reuse its cached base layers. Optionally, the fleet also runs an artifact cache on a fixed address that builds can download through.

windows-nano-demos uses it for its own fleet. Its configuration, [`../fleet.psd1`](../fleet.psd1), is a complete example.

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
- **A runner image**: [`zippy1981/windows-nano-gh-runner`](https://hub.docker.com/r/zippy1981/windows-nano-gh-runner) (built from [`nano-server-gh-runner`](../../../nano-server/nano-server-gh-runner/README.md)), or your own image with the same entrypoint contract (`RUNNER_URL`, `RUNNER_TOKEN`, `RUNNER_NAME`, `RUNNER_LABELS`, `RUNNER_GROUP`). Pull it before starting the fleet.
- **docker compose**: the module downloads the pinned standalone binary and checks its SHA-256 (`Install-Compose`), so no plugin is needed.

## Getting started

1. **Pull a runner image** that matches the host:

   ```pwsh
   docker pull zippy1981/windows-nano-gh-runner:2025
   ```

2. **Write a configuration**, for example `C:\fleet\fleet.psd1`. This one starts two runners for one private repository:

   ```powershell
   @{
       GitHub = @{ Owner = 'octo-org'; Repository = 'octo-repo' }
       Runner = @{ Image = 'zippy1981/windows-nano-gh-runner:2025' }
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
| `Install-Compose` | Downloads the pinned `docker-compose.exe` and checks its SHA-256 |
| `Test-FleetCompose` | Tests the compose files end to end under a throwaway project, without registering runners |

`Get-Help <function> -Full` has every parameter. Every function that starts or stops anything supports `-WhatIf`.

## Configuration

A PowerShell data file (`.psd1`). Settings come from, lowest precedence first:

1. the module's defaults (below);
2. the configuration file: `-ConfigPath`, else `$env:RUNNER_FLEET_CONFIG`;
3. environment variables (below);
4. function parameters, such as `-Count` or `-RunnerImage`.

An unknown key is an error, so a typo can't silently leave a default in place.

| Setting | Default | Environment variable | What it is |
| --- | --- | --- | --- |
| `GitHub.Scope` | `Repo` | `FLEET_SCOPE` | `Repo` registers runners to one repository, `Org` to an organization |
| `GitHub.Owner` | required | `FLEET_OWNER` | The user or organization |
| `GitHub.Repository` | required for `Repo` | `FLEET_REPOSITORY` | The repository's name. Must be empty for `Org`. |
| `Prefix` | `runner-fleet` | `FLEET_PREFIX` | Every compose project the module starts, scales or stops starts with this. Containers outside it are never touched. |
| `Project` | `runner-fleet` | `FLEET_PROJECT` | The fleet's compose project. Must start with `Prefix`. |
| `Runner.Image` | required | `RUNNER_IMAGE` | The runner image, already on the host |
| `Runner.Count` | `2` | `FLEET_RUNNER_COUNT` | Runners to start, 1 to 5 |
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
| `Compose.Directory` | `{LocalAppData}\RunnerFleet\docker-compose` | | Where `Install-Compose` keeps the binary |
| `HandStarted.NamePattern`, `HandStarted.ImagePattern` | none | | Runners started by hand, outside compose, that `Stop-ActionRunner` may drain and stop |
| `RepoRunners.Count` | `2` | | Default `-Count` for `Start-RepoRunner` |
| `RepoRunners.NamePrefix` | `{ComputerName}-{Repository}` | | Name prefix for another repository's runners |
| `RepoRunners.NamePrefixes` | none | | Per repository name prefixes: `@{ 'octo-tools' = '{ComputerName}-tools' }` |

An organization's fleet, with no cache, on a second Docker engine:

```powershell
@{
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

## Free disk space

When Docker's data-root drive fills up, builds and runners fail with "not enough space" and HNS errors. Two checks guard against it, and neither ever deletes anything:

- `Start-RunnerFleet`, `Start-RepoRunner` and `Set-RunnerCount` (when it starts runners) refuse below `Disk.MinFreeGB`. `-SkipDiskCheck` overrides it.
- The runner image's job-started hook fails each job before its first step when the host is below the minimum. A container's own `C:` is a 127 GB sandbox that says nothing about the host, so the compose files mount an empty named volume, `disk-probe`, at `C:\fleet-disk-probe`: named volumes live under Docker's data root, so its free space is the host drive's.

## Safety rules

Whatever the configuration says, the module:

- never runs `docker ... prune`;
- never starts, scales or stops a compose project or container whose name doesn't start with `Prefix`, or a hand-started container that doesn't match `HandStarted`;
- stops runners only after GitHub reports them idle, unless `-Force`;
- refuses to start runners on a low disk, unless `-SkipDiskCheck`;
- holds a registration token only for the `compose up` that needs it.

## Files

| Path | What it is |
| --- | --- |
| `RunnerFleet.psd1`, `RunnerFleet.psm1` | The module |
| `compose/compose.yaml` | The fleet: `artifact-cache` and `runner1` … `runner5` |
| `compose/compose.nocache.yaml` | Merged over `compose.yaml` when `Cache.Enabled` is `$false` |
| `compose/compose.runners.yaml` | Another repository's runners on the fleet's network |
| `compose/compose.ci.yaml` | `Test-FleetCompose`'s overrides: throwaway volumes, and a connectivity check instead of registering |
| `tests/RunnerFleet.Tests.ps1` | Pester tests, run against windows-nano-demos' configuration and against an organization's |
