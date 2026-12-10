# Changelog

All notable changes to RunnerFleet. Versions follow [Semantic Versioning](https://semver.org/): until 1.0 a minor version may break the configuration schema, and `SchemaVersion` names the schema a release reads.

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
