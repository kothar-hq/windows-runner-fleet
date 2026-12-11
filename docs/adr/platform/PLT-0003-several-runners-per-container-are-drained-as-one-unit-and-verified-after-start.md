# PLT-0003: Several runners per container are drained as one unit and verified after start

**Date:** 2026-12-11
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

A GitHub Actions runner takes one job at a time, so a container takes several jobs at once only by running several runners. The runner image's entrypoint does this with `RUNNER_COUNT` (1 to 16): the runners are named `<RUNNER_NAME>`, `<RUNNER_NAME>-2`, `<RUNNER_NAME>-3` and so on, each in its own folder, in one container. One container with three runners costs one container's overhead and one disk-probe volume, not three.

That breaks two things the fleet relied on when a container was a runner. First, [PLT-0001](PLT-0001-runners-are-windows-containers-on-the-host-docker-pipe-under-compose.md) and the README promise that a runner is stopped only after GitHub reports it idle. A container's stop ends every runner in it, so the container is idle only when all of its runners are. Second, an image that predates `RUNNER_COUNT` ignores the variable and registers one runner, so a fleet configured for three per container would run a third of the capacity, and nothing would say so: the containers start, stay up and look healthy.

## Decision

- **`Runner.PerContainer`** (1 to 16, default 1) is a fleet setting, passed to every runner container as `RUNNER_COUNT`. It applies to the fleet and to `Start-RepoRunner`'s containers. At 1 the module sets no `RUNNER_COUNT`, and the compose files leave the variable out of the container's environment (a null value, which Compose takes from the environment and omits when unset), so a fleet that doesn't use the setting has exactly the environment it had before it existed. `Disk.WarnFreeGB` (default 40, 0 off) is passed as `FLEET_WARN_FREE_GB` in the same way, and has the image's default.
- **A container is busy while any of its runners is.** `Stop-ActionRunner` reads `RUNNER_NAME` and `RUNNER_COUNT` from the container's own environment, so it covers containers a different configuration started and hand-started ones, and asks GitHub about `<name>`, `<name>-2` ... `<name>-<count>`: the names the image's `start.ps1` registers. `Set-RunnerCount` drains through `Stop-ActionRunner`, and `Invoke-FleetMaintenance` uses the same check. A runner GitHub doesn't know counts as idle, as before; an unreadable `RUNNER_COUNT` counts as 1.
- **The module verifies the registrations after `compose up`.** With `PerContainer` above 1, `Start-RunnerFleet` and `Start-RepoRunner` wait up to `-RegistrationTimeoutSeconds` (default 180) for GitHub to list as online every name the containers should register. If fewer than `PerContainer` times the container count are online by then, it throws, naming the image and the missing names, and says an image too old for `RUNNER_COUNT` registers one runner per container. It leaves the containers running; fixing the image or lowering `PerContainer` is the operator's decision. If GitHub can't be asked, it fails rather than assume.
- **Lowering `PerContainer` leaves registrations behind.** Recreating a container with a lower count starts fewer runners, and the extra ones stay listed in GitHub as offline until someone removes them under Settings, Actions, Runners. The module doesn't delete them: it makes no delete call to GitHub anywhere else, and a wrong name would remove a live runner. The README says so, as the image's README does.

## Alternatives Considered

### Treat each container as one runner, and scale by adding containers

- Pros: no change to draining; one runner per container is the simplest model.
- Cons: every container costs its own start-up, memory and registration; the compose files stop at five runners.
- Rejected because: the image already runs several runners per container, and the fleet should be able to use it.

### Drain only the container's first runner

- Pros: no per-name lookup.
- Cons: stopping the container ends the other runners' jobs.
- Rejected because: it breaks the promise that no job is cut off.

### Check the container's log, or `docker exec`, for the runners

- Pros: no GitHub call.
- Cons: ties the module to the image's log text, and a runner can start and still fail to register.
- Rejected because: GitHub's list of online runners is what decides whether jobs can run.

### Don't verify, and document the image requirement

- Pros: less code.
- Cons: an old image fails silently with a fraction of the capacity.
- Rejected because: the failure is easy to detect and costly to miss.

### Delete the extra registrations when lowering the count

- Pros: no manual clean-up.
- Cons: a destructive API call the module otherwise never makes, on names it infers.
- Rejected because: leaving offline runners listed is harmless, and deleting a live one is not.

## Consequences

- A fleet with one runner per container behaves, and renders, as before.
- With several, a stop or scale-down waits for the busiest runner in the container, so it can take as long as the longest job in it. `-Force` still ends them.
- The registration check counts online runners with the expected names. Runners that are online from the containers the call just replaced can make a check pass early; it is a guard against a wrong image, not a proof of capacity.
- An image without `RUNNER_COUNT` support can still run at `PerContainer` 1, and the check never runs for it.
- Changing `PerContainer` recreates the containers, which ends their jobs. Drain first with `Set-RunnerCount -Count 0` or `Stop-ActionRunner`.
