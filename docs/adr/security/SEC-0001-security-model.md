# SEC-0001: Security model

**Date:** 2026-12-10
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

A runner with the host's Docker pipe ([PLT-0001](../platform/PLT-0001-runners-are-windows-containers-on-the-host-docker-pipe-under-compose.md)) is administrator on the host: any job it runs can start a privileged container, read the host's disks, and reach whatever the host can. The module itself runs as an administrator. Its hosts are often shared with other runners and other work.

## Decision

- **Fork guard, or no public fork pull requests.** The README's security section comes first and says never to attach these runners to a public repository that takes pull requests from forks unless every job has a fork guard and no workflow uses `pull_request_target`. Private repositories, or an organization runner group limited to the repositories that need it, are the recommended setups.
- **Persistent runners, stated plainly.** Runners keep their registration and work folder between jobs and share the host's image cache, so jobs must clean up after themselves. Ephemeral, just-in-time runners need a GitHub App and a supervisor the module doesn't have yet.
- **Tokens only at run time.** A registration token comes from `gh` or a `SecureString` parameter, is set only for the one `docker compose up` that needs it, and is removed afterwards. Configuration keys that look like secrets are rejected.
- **The `Prefix` bound.** The module never starts, scales or stops a compose project or container whose name doesn't start with the configured `Prefix`, nor a hand-started container that doesn't match `HandStarted`. `Test-FleetCompose` only creates and removes projects named `ci-compose-*`, on a subnet that must not overlap the fleet's.
- **Never prune, never delete.** No `docker ... prune`, ever; the disk guard only reads ([OP-0002](../operational/OP-0002-runners-check-free-disk-space-before-every-job.md)).
- **Pinned downloads.** `docker-compose.exe` is checked against a pinned SHA-256; consumers pin the module's release the same way ([OP-0003](../operational/OP-0003-releases-and-distribution.md)).
- **No self-hosted runners for this repository's own CI.** It is meant to be public, so its CI runs on GitHub-hosted runners only. The real-host test runs in a consumer's repository (windows-nano-demos' `Compose files` workflow) before it moves its pin.

## Alternatives Considered

### Hyper-V isolated runners without the pipe

- Pros: a real boundary between job and host.
- Cons: jobs can't build images on the host.
- Rejected because: building on the host is the module's purpose. The README says what it costs.

### Ephemeral runners now

- Pros: a fresh container per job.
- Cons: needs a GitHub App, a supervisor and token handling the module doesn't have.
- Rejected because: out of scope for now; persistent runners are documented as such.

## Consequences

- Safe use depends on the owner's repository settings, which the module can only document.
- The `Prefix` and `ci-compose-` checks are tested (Pester and `tests/test_compose_files.py`), so a change that weakens them fails CI.
