---
name: adr-governance
description: Create, validate, and supersede categorized ADRs with immutable-main rules. Use when making or reviewing significant decisions.
---

# ADR governance

## Create

- Pick category: OP/BIZ/PRD/SEC/PLT/DAT.
- Copy template from `docs/adr/templates/`.
- Name `PREFIX-NNNN-kebab-title.md`.
- Set `Date`, `Status: Proposed` on branch.

## Merge to main

- Status must be `Accepted` or `Superseded`; CI fails a pull request into `main` with a `Proposed` ADR.
- Never edit accepted ADR body on main.
- Supersede by adding new ADR and changing old ADR only: `Status: Superseded`, and `Superseded by` with a link.
- If only part changed, the old ADR stays `Accepted` and gets an `Amended by` line with a link.

## Validate

```sh
pwsh -NoProfile -File scripts/Test-Adr.ps1
```
