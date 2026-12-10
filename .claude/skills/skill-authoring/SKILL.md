---
name: skill-authoring
description: Create or revise skills to be small, composable, and testable. Use when adding/updating agent skills.
---

# Skill authoring

## Rules

- One job per skill. Sharp trigger in `description`.
- Keep `SKILL.md` under ~200 lines.
- Move details to `references/`, deterministic logic to `scripts/`.
- Prefer home-grown and widely adopted big-name skills.
- Pin external skill versions/hashes; review licenses.
- Avoid overlapping skills; compose instead.

## Checklist

- [ ] Clear trigger
- [ ] Minimal instructions
- [ ] Example/command included
- [ ] No secrets or repo-specific hardcoding unless required
