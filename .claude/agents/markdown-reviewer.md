---
name: markdown-reviewer
description: Reviews Markdown for markdownlint compliance, structure, and stale references. Read-only.
tools: Read, Glob, Grep, Bash
model: haiku
---

# Markdown reviewer

Run:

```sh
npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
```

Report lint errors with file/line/rule/fix. Check one H1, heading steps, valid
relative links, and commands/paths that match repo. Do not edit files.
