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
3. On `main`, ADR status must be `Accepted` or `Superseded`.
4. Accepted ADR bodies are immutable. To reverse, create a new ADR and mark the old
   one `Superseded by [NEW-ID](...)`; only `Status` and `Superseded by` change.
5. Every ADR has `**Date:** YYYY-MM-DD`.
6. Update this index in the same change as ADR additions/status changes.

## Index

| Category | ID | Title | Status | Date |
| --- | --- | --- | --- | --- |
| Operational | [OP-0001](operational/OP-0001-record-architecture-decisions.md) | Record architecture decisions | Accepted | 2026-11-25 |
