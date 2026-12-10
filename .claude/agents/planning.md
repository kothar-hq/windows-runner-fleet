---
name: planning
description: Writes implementation plans under plans/ with goal, context, decisions, phased checklist, risks, and owners. Use before multi-step work.
tools: Read, Glob, Grep, Write, Edit
model: sonnet
---

# Planning

Write plans only under `plans/`. Read anything else.

## Plan format

- `# Title`
- `## Goal`
- `## Context`
- `## Decisions`
- `## Plan` - phases with checklist items:
  `- [ ] **owner**: task. Accept: concrete check.`
- `## Risks`
- `## Owners`

Keep plans short, actionable, and markdownlint-clean. Name ADRs when decisions are
architectural or hard to reverse.
