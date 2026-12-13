# OP-0005: The module registers the weekly maintenance task on request

**Date:** 2026-12-13
**Status:** Proposed
**Supersedes:** —
**Superseded by:** —

## Context

[OP-0004](OP-0004-host-maintenance-removes-images-only-when-the-fleet-is-idle.md) made `Invoke-FleetMaintenance` the supported way to clear dangling and stale CI images, and expects it to run weekly between jobs. The README showed how to schedule that by hand, and said the module never installs a task.

On the host that runs the `windows-nano-ci` and `windows-nano-baseimages` fleets, nothing scheduled it. Rebuilds piled up 253 dangling images in a few days, and the data-root drive fell to 20 GB free. Writing the task by hand means getting several details right that are easy to miss:

- `gh` keeps its login in the user's credential store. A task that runs while the user is logged off (S4U, or a service account) can't read it, so `Invoke-FleetMaintenance` fails its busy check. The README example was registered with `-RunLevel Highest` and no principal, which hides this.
- The task needs the right `pwsh`, the full path of the module and configuration, and quoting that survives Task Scheduler's command line.
- Without an exit code and a log, a run that found the fleet busy looks the same as one that worked.
- Elevation is only needed for `-IncludeOrphanReport`. Without it, the user has to be able to reach the Docker pipe ([#22](https://github.com/kothar-hq/windows-runner-fleet/issues/22)).

## Decision

`Register-FleetMaintenanceTask` registers that task when the user runs it. The module never registers one on its own, from `Start-RunnerFleet` or anywhere else.

- **It only schedules `Invoke-FleetMaintenance`.** Every limit in OP-0004 still applies: only while no runner is busy, `docker rmi` one image at a time, never prune. The task adds no new way to delete anything.
- **As the current user, only while logged on** (logon type `Interactive`), so `gh` can read its login. No password is stored.
- **Not elevated, unless `-IncludeOrphanReport`.** That switch needs an elevated session to register, and makes the task run elevated. Otherwise, registering from a non-elevated session that can't reach Docker fails, and registering from an elevated one warns, because elevation hides whether the user can reach the pipe.
- **It checks the configuration first**, and the task uses absolute paths: the `pwsh` running the command, this copy of the module's manifest, and the configuration file.
- **Every run writes a transcript** to `-LogDirectory`, default `%LOCALAPPDATA%\RunnerFleet\maintenance`. The exit code is 0 for completed, 1 for still busy after `-Wait`, and 2 for an error.
- **Task settings.** The default schedule is Sunday at 03:00, with `-Wait` two hours. A missed run starts when the host is next available, a second instance is ignored, and a run stops after `-Wait` plus two hours.
- **Safe re-registration.** An existing task with the same name and path is replaced only with `-Force`. `-WhatIf` shows the task's command and registers nothing.

## Alternatives Considered

### Keep the README example only

- Pros: the module stays out of Task Scheduler.
- Cons: every owner rewrites the same task, and the obvious version (elevated, no principal, no log, no exit code) fails or fails silently.
- Rejected because: the gap it leaves is how the host filled up.

### Run maintenance from `Start-RunnerFleet` or a long-running loop

- Pros: no scheduler.
- Cons: maintenance would happen only when the fleet is (re)started, or would need a supervisor process.
- Rejected because: OP-0004 wants it between jobs, on a quiet schedule, which is what Task Scheduler is for.

### Run the task as SYSTEM or with a stored password

- Pros: it runs while nobody is logged on.
- Cons: SYSTEM has no `gh` login. A stored password is a credential the module would ask for and Task Scheduler would keep, which [SEC-0001](../security/SEC-0001-security-model.md) avoids.
- Rejected because: an owner who needs it can still register a task by hand. The cmdlet covers the common, logged-on host.

## Consequences

- One command sets up weekly maintenance correctly, and `-WhatIf` shows exactly what it will run.
- No run happens while the user is logged off. On a host where nobody stays logged on, the owner registers a task by hand.
- A task registered from an elevated session can still fail at run time if the user can't reach the Docker pipe. Its log and exit code (2) show it. [#22](https://github.com/kothar-hq/windows-runner-fleet/issues/22) tracks setting that access up.
- The task points at this copy of the module. After installing a new release elsewhere, register again with `-Force`.
