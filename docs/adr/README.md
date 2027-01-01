# Architecture Decision Records

ADRs capture significant decisions. They explain why, not just what.

## Categories

| Category | Prefix | Directory | Use for |
| --- | --- | --- | --- |
| Operational | `OP` | `operational/` | tooling, CI/CD, infra, runbooks, release mechanics |
| Business | `BIZ` | `business/` | scope, vendor/product, cost, stakeholder decisions |
| Security | `SEC` | `security/` | threat model, authn/z, secrets, supply chain, data handling |
| Platform | `PLT` | `platform/` | architecture, runtime, data model, API contracts |

## Rules

1. Number sequentially within category: `OP-0001-kebab-title.md`.
2. Lifecycle: `Proposed` -> `Accepted` -> `Superseded`.
3. On `main`, ADR status must be `Accepted` or `Superseded`. CI fails a pull request into `main` that has a
   `Proposed` ADR, so accept it before merging.
4. Accepted ADR bodies are immutable. To reverse, create a new ADR and mark the old
   one `Superseded`, with a `Superseded by` line that links the new one. If only part of it changed, it stays
   `Accepted` and gets an `**Amended by:** [NEW-ID](...)` line. Nothing else in it may change.
5. Every ADR has `**Date:** YYYY-MM-DD`.
6. Update this index in the same change as ADR additions/status changes.
7. The [adr-governance](https://github.com/kothar-hq/adr-governance) action enforces these rules in CI.

## Index

| Category | ID | Title | Status | Date |
| --- | --- | --- | --- | --- |
| Operational | [OP-0001](operational/OP-0001-record-architecture-decisions.md) | Record architecture decisions | Accepted | 2026-11-25 |
| Operational | [OP-0002](operational/OP-0002-runners-check-free-disk-space-before-every-job.md) | Runners check free disk space before every job | Accepted | 2026-12-10 |
| Operational | [OP-0003](operational/OP-0003-releases-and-distribution.md) | Releases and distribution | Accepted | 2026-12-10 |
| Operational | [OP-0004](operational/OP-0004-host-maintenance-removes-images-only-when-the-fleet-is-idle.md) | Host maintenance removes images only when the fleet is idle | Accepted | 2026-12-11 |
| Operational | [OP-0005](operational/OP-0005-the-module-registers-the-weekly-maintenance-task-on-request.md) | The module registers the weekly maintenance task on request | Accepted | 2026-12-13 |
| Operational | [OP-0006](operational/OP-0006-the-shared-adr-governance-action-checks-adrs.md) | The shared adr-governance action checks the ADRs | Accepted | 2027-01-01 |
| Platform | [PLT-0001](platform/PLT-0001-runners-are-windows-containers-on-the-host-docker-pipe-under-compose.md) | Runners are Windows containers on the host's Docker pipe, under Compose | Accepted | 2026-12-10 |
| Platform | [PLT-0002](platform/PLT-0002-the-fleet-is-configured-per-owner.md) | The fleet is configured per owner | Accepted | 2026-12-10 |
| Platform | [PLT-0003](platform/PLT-0003-several-runners-per-container-are-drained-as-one-unit-and-verified-after-start.md) | Several runners per container are drained as one unit and verified after start | Accepted | 2026-12-11 |
| Platform | [PLT-0004](platform/PLT-0004-the-repository-uses-powershell-only.md) | The repository uses PowerShell only | Accepted | 2026-12-11 |
| Security | [SEC-0001](security/SEC-0001-security-model.md) | Security model | Accepted | 2026-12-10 |
| Operational | [OP-9999](operational/OP-9999-throwaway-proof.md) | Throwaway proof | Proposed | 2027-01-01 |
