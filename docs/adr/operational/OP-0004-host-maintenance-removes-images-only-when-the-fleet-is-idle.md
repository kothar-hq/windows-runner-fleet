# OP-0004: Host maintenance removes images only when the fleet is idle

**Date:** 2026-12-11
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

On 2026-12-11 the shared host's Docker data-root drive filled to 0 bytes. About 300 dangling images and stale CI and experiment images had built up, and jobs failed with Windows layer-store errors. Cleaning up by hand took hours. [OP-0002](OP-0002-runners-check-free-disk-space-before-every-job.md) only warns and refuses to start work: its checks never delete, and [SEC-0001](../security/SEC-0001-security-model.md) says the module never prunes. The hosts this module targets forbid `docker ... prune` because the daemon is shared with other runners and other work. A supported, scriptable routine is still needed, and it has to be safe to run on a schedule.

## Decision

`Invoke-FleetMaintenance` is the module's one command that deletes anything, and its limits are fixed:

- **Only when no runner is busy.** It asks GitHub, as `Stop-ActionRunner` does, about every runner container with the configured prefix or matching `HandStarted`. A busy runner stops the run with `Status = Busy`, unless `-Wait` gives a time to poll. It checks again just before the first removal. If GitHub can't be asked, it fails rather than assume idle.
- **Images only, one at a time, by `docker rmi`, never forced.** It never runs `docker image prune`, and never removes containers, volumes or networks, and never stops or recreates a runner or the artifact cache. An image `docker rmi` refuses is kept and counted.
- **Never an image in use or the fleet's own.** An image any container (running or stopped) was created from is kept. So are the runner image, the cache image, anything matching `HandStarted.ImagePattern`, and any other tag of those images' IDs.
- **Dangling images by default.** Stale CI images are opt-in (`-StaleCiOlderThan`), match `-StaleCiPattern` (default `*:ci-*`, never only wildcards), must be strictly older than the threshold, and are removed by tag, so an image with other tags is only untagged. An image whose age can't be read is kept.
- **`-WhatIf` plans without changing anything.**
- **The orphan report only reports.** `-IncludeOrphanReport` lists `windowsfilter` layer folders that no image `cache-id` and no container `mount-id` or `init-id` names, and marks those written in the last 3 hours as Recent. It needs elevation, and says so when it has none. It never deletes, and reports folder counts and no sizes, because Windows layers share files through hard links and summed folder sizes over-count what removing them would free. It refuses to call every folder an orphan when it finds no references at all.

This narrows "never delete" in OP-0002 and SEC-0001 to "never prune, and delete only these images, only when idle." Those records stay accepted: the disk guards still only read.

## Alternatives Considered

### `docker image prune`

- Pros: one command.
- Cons: removes whatever is unused at that moment on a shared daemon, including images other sessions are about to use.
- Rejected because: the target hosts forbid it, and SEC-0001 says never.

### Delete orphaned layer folders

- Pros: could free space `docker rmi` can't.
- Cons: the layer store is Docker's. Hard-linked files make a folder's size and safety hard to judge, and a layer being written looks like an orphan.
- Rejected because: a mistake corrupts the daemon. The report lets a person decide.

### Clean up from the runners' job hooks

- Pros: no scheduler.
- Cons: a job can't know whether another runner's job is using an image, and jobs would delete each other's layers.
- Rejected because: the host-level command can see every runner.

## Consequences

- A weekly run between jobs, or after `-Wait`, keeps dangling images from piling up. The README has an example.
- A host that is never idle never gets cleaned; the command reports `Busy` and the caller decides.
- A job can still start between the check and a removal. The second check narrows that window; it doesn't close it, and `docker rmi` refusing an image in use is the last guard.
- Free space after removal can lag, as Windows frees layers asynchronously.
- Orphan folders stay until a person removes them with Docker stopped, or by other means.
