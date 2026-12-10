# PLT-0001: Runners are Windows containers on the host's Docker pipe, under Compose

**Date:** 2026-12-10
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

Building and testing Windows container images needs a Windows host with Docker Engine in Windows containers mode. GitHub-hosted Windows runners can do it, but each job starts cold: it pulls multi-gigabyte base images every time, and Nano Server images built for one Windows release can only run on a matching host. windows-nano-demos built its images on its own host instead, first with runners started by hand ([its ADR 0003](https://github.com/zippy1981/windows-nano-demos/blob/main/docs/adr/0003-self-hosted-nanoserver-runners-using-host-docker-daemon-via-named-pipe.md)), then under Docker Compose with an artifact cache beside them ([its ADR 0015](https://github.com/zippy1981/windows-nano-demos/blob/main/docs/adr/0015-runner-fleet-and-artifact-cache-run-under-docker-compose.md)). This module came out of that work.

## Decision

- Each runner is a Nano Server container running the GitHub Actions runner, with **process isolation** and the host's Docker named pipe (`\\.\pipe\docker_engine`) mounted, so jobs build and run containers on the host and reuse its cached layers.
- Runners have **no bind mounts** of host folders. The only volume they mount is the empty, read-only `disk-probe` named volume ([OP-0002](../operational/OP-0002-runners-check-free-disk-space-before-every-job.md)).
- **Docker Compose** describes the fleet: `compose/compose.yaml` has the optional artifact cache at a fixed address on a nat network, and `runner1` to `runner5`, which restart unless stopped and wait for a healthy cache. `compose.runners.yaml` adds another repository's runners on the same network, `compose.nocache.yaml` drops the cache, and `compose.ci.yaml` turns the fleet into a throwaway test.
- The module downloads a **pinned standalone `docker-compose.exe`**, checked against its SHA-256, instead of relying on a Compose plugin.
- The runner image is a contract, not part of this repository: it reads `RUNNER_URL`, `RUNNER_TOKEN`, `RUNNER_NAME`, `RUNNER_LABELS` and `RUNNER_GROUP`, and should run a job-started hook that reads the disk probe. [zippy1981/windows-nano-gh-runner](https://hub.docker.com/r/zippy1981/windows-nano-gh-runner) is one that meets it.

## Alternatives Considered

### GitHub-hosted Windows runners only

- Pros: no host to run; each job is isolated.
- Cons: cold image caches, slow pulls, and only the Windows versions GitHub offers.
- Rejected because: the module exists for owners who build Windows images on their own host.

### Hyper-V isolation for the runners

- Pros: a stronger boundary between a job and the host.
- Cons: the Docker pipe can't be mounted, so jobs couldn't build images on the host.
- Rejected because: the pipe is the point. [SEC-0001](../security/SEC-0001-security-model.md) records what that costs.

### Plain `docker run` scripts

- Pros: no Compose.
- Cons: the network, the cache's fixed address, restart policies and ordering all lived in scripts.
- Rejected because: Compose states them in one reviewable, testable file.

## Consequences

- A runner, and any job on it, is administrator on the host ([SEC-0001](../security/SEC-0001-security-model.md)).
- The runner image's Windows version must match one the host can run under process isolation.
- A fleet has at most five runners, because the compose files have five runner services.
