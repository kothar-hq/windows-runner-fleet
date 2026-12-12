# Changelog

All notable changes to RunnerFleet. Versions follow [Semantic Versioning](https://semver.org/): until 1.0 a minor version may break the configuration schema, and `SchemaVersion` names the schema a release reads.

## Unreleased

- CI measures code coverage (`scripts/Invoke-Tests.ps1`, `make test`), fails below an 80% floor, and uploads coverage and test results to Codecov.

## 0.4.0

- `Runner.PerContainer` (1 to 16, default 1, environment variable `FLEET_PER_CONTAINER`, `-PerContainer` on `Start-RunnerFleet` and `Start-RepoRunner`) runs several runners in each container by passing `RUNNER_COUNT` to the runner image. They register as `<name>`, `<name>-2` ... `<name>-<n>`. At 1 nothing is passed and the containers' environment is unchanged. See [PLT-0003](docs/adr/platform/PLT-0003-several-runners-per-container-are-drained-as-one-unit-and-verified-after-start.md).
  - `Stop-ActionRunner`, `Set-RunnerCount` and `Invoke-FleetMaintenance` treat a container as busy while any of its runners is, reading `RUNNER_COUNT` from the container, so a container is never stopped mid-job.
  - After `compose up`, `Start-RunnerFleet` and `Start-RepoRunner` wait up to `-RegistrationTimeoutSeconds` (default 180) for every runner to be online, and fail naming the image if fewer register: an image too old for `RUNNER_COUNT` registers one per container.
  - Lowering `PerContainer` leaves the extra runners registered (offline) in GitHub. Remove them under Settings, Actions, Runners.
  - A runner name too long for the `-<n>` suffix (64 characters at most) is a configuration problem.
- `Disk.WarnFreeGB` (default 40, 0 turns it off, environment variable `FLEET_WARN_FREE_GB`) is passed to every runner container as `FLEET_WARN_FREE_GB`, so the image's job-started hook warns between it and `Disk.MinFreeGB`. A value at or below the minimum is valid and leaves no warning band. `Get-FleetConfig` reports `WarnFreeGB` and `PerContainer`.
- `Push-FleetEnvironment` now removes a variable it is given `$null` for, instead of setting it to empty, so compose sees it as unset.
- `scripts/Test-ComposeConfig.ps1` also checks the rendered `FLEET_WARN_FREE_GB` and `RUNNER_COUNT`.
- `Invoke-FleetMaintenance` now finds every dangling image (#17). It used to take the dangling images from a plain `docker image ls`, which on Windows shows only some of them as `<none>:<none>`. On one host that was 1 of 236. It now also asks for `docker image ls --filter dangling=true`, Docker's own set. Each image is still removed on its own with `docker rmi`, never forced, and only while no runner is busy.

## 0.3.0

- **Breaking:** a configuration file must name its schema with `SchemaVersion = 1`. `Get-FleetConfig` refuses a file without one, or with a schema it doesn't read, and reports `SchemaVersion` in its result.
- The first release from kothar-hq/windows-runner-fleet: `RunnerFleet-0.3.0.zip` and `SHA256SUMS` on the GitHub release. The manifest lists its files and points at this repository, its licence and this changelog.
- `Invoke-FleetMaintenance` removes dangling images (and, with `-StaleCiOlderThan`, stale CI images) one by one with `docker rmi` when no runner is busy, with `-Wait`, `-WhatIf`, a report of free space, kept images and `docker system df`, and an elevated, report-only `-IncludeOrphanReport` for unreferenced layer folders ([OP-0004](docs/adr/operational/OP-0004-host-maintenance-removes-images-only-when-the-fleet-is-idle.md)).
- The module moved here from [zippy1981/windows-nano-demos](https://github.com/zippy1981/windows-nano-demos) with its history (`ci/runner-fleet/RunnerFleet/` and the compose files' earlier paths).
- `Test-FleetCompose` keeps the download client's CA under `%TEMP%`, which current Nano Server images' `ContainerUser` can write.
- `Test-FleetCompose` removes stale `ci-compose-*` test projects that still hold its subnet before it starts, and has `-CleanupOnly` for a CI step that runs even when the job is cancelled. `-Project` must start with `ci-compose-`.

## 0.2.0

- Configured per owner from a `.psd1` file, environment variables and parameters: repository or organization runners, runner groups, `Prefix`, network, cache, Docker pipe, free-space minimum. The compose files have no owner-specific defaults.

## 0.1.0

- The runner fleet's scripts in windows-nano-demos became the `RunnerFleet` module: `Start-RunnerFleet`, `Start-RepoRunner`, `Set-RunnerCount`, `Stop-ActionRunner`, `Test-FleetDiskSpace`, `Install-Compose` and `Test-FleetCompose`, with the free disk space guard.
