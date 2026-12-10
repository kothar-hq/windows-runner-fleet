# Security policy

## Supported versions

Only the latest release gets fixes.

## Reporting a vulnerability

Report it privately through [GitHub's private vulnerability reporting](https://github.com/kothar-hq/windows-runner-fleet/security/advisories/new). Please don't open a public issue.

## What the module does on a host

RunnerFleet runs as an administrator on a Windows host and drives Docker Engine through its named pipe. **Access to the Docker pipe is administrator access to the host**, and so is any job that runs on the runners it starts. [SEC-0001](docs/adr/security/SEC-0001-security-model.md) records the model; in short:

- It never runs `docker ... prune`, and never deletes images, volumes or files outside its own test projects.
- It never starts, scales or stops a compose project or container whose name doesn't start with the configured `Prefix`. `Test-FleetCompose` only removes projects named `ci-compose-*`.
- A registration token is fetched with `gh` (or passed as a `SecureString`) when runners start, held only in the environment of the one `docker compose up` that needs it, and then removed. A configuration file with a `Token`, `Secret` or `Password` key is rejected.
- The runners are persistent, not ephemeral. Don't attach them to a public repository that takes pull requests from forks unless every job has a fork guard. The README's security section comes first for that reason.
- The pinned `docker-compose.exe` is checked against its SHA-256 before it is used.

## Releases

Each GitHub release has the module as `RunnerFleet-<version>.zip` and a `SHA256SUMS` file. Check the zip's hash before importing it, or pin the hash as windows-nano-demos does ([OP-0003](docs/adr/operational/OP-0003-releases-and-distribution.md)). Releases are built by `.github/workflows/release.yml` from the commit that changed `ModuleVersion`. The packages aren't signed yet.
