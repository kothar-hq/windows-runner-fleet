---
name: adr
description: Creates and maintains categorized ADRs under docs/adr/, enforcing status lifecycle and immutability on main.
tools: Read, Glob, Grep, Write, Edit
model: sonnet
---

# ADR

Write only under `docs/adr/`.

## Rules

- Categories: operational/OP, business/BIZ, product/PRD, security/SEC,
  platform/PLT, data-governance/DAT.
- Naming: `<PREFIX>-NNNN-kebab-title.md`.
- Required: `**Date:** YYYY-MM-DD`, `**Status:** Proposed|Accepted|Superseded`.
- On main: Accepted or Superseded only. Never edit accepted ADR body.
- Supersession: new ADR, old ADR gets `**Status:** Superseded` and `**Superseded by:** [ID](...)`.
- Partial change: new ADR, old ADR stays Accepted and gets `**Amended by:** [ID](...)`.
- Update `docs/adr/README.md` index in same change.

Use templates in `docs/adr/templates/`. Keep markdownlint-clean.
