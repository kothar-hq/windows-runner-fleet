# OP-0002: Runners check free disk space before every job

**Date:** 2026-12-10
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

When Docker's data-root drive fills up, builds and runners fail halfway with "not enough space" and HNS errors, and the daemon itself can break. windows-nano-demos' host hit 0.02 GB free twice in one day ([its ADR 0021](https://github.com/zippy1981/windows-nano-demos/blob/main/docs/adr/0021-runners-check-free-disk-space-before-every-job.md)). Inside a runner container, `C:` is a 127 GB sandbox disk that says nothing about the host. A named volume, though, is a folder under Docker's data root, so its free space is the host drive's, under process and Hyper-V isolation alike.

## Decision

- **Runners mount an empty named volume, `disk-probe`, read-only at `C:\fleet-disk-probe`**, in `compose.yaml` and `compose.runners.yaml`. It isn't a bind mount, so runners still see no host folder.
- **The runner image's job-started hook** reads free space through the probe and fails the job before its first step below `FLEET_MIN_FREE_GB` (default 20). `0` turns it off; a value that isn't a number fails the job.
- **The module refuses to start runners on a low disk.** `Start-RunnerFleet`, `Start-RepoRunner` and `Set-RunnerCount` (when it starts runners) check Docker's data-root drive against `Disk.MinFreeGB`. `-SkipDiskCheck` overrides it.
- **The checks only read.** They never prune or delete. Freeing space on a shared host stays a human decision.

## Alternatives Considered

### Measure the container's own drive

- Pros: no volume.
- Cons: it is the sandbox, not the host.
- Rejected because: it reports the wrong disk.

### Prune automatically when space is low

- Pros: self-healing.
- Cons: the daemon is shared, and a prune removes what other runners and sessions need.
- Rejected because: the module never prunes ([SEC-0001](../security/SEC-0001-security-model.md)).

### A compose healthcheck

- Pros: visible in `docker ps`.
- Cons: Docker doesn't take an unhealthy container out of service.
- Rejected because: the hook already stops the jobs.

## Consequences

- On a full host every job fails fast with the same message; re-running them after freeing space is the recovery.
- The minimum is one number per fleet.
- The hook is the runner image's job; an image without it still gets the start-time check.
