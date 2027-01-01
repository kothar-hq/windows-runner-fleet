# Lint

Run markdown lint and ADR validation.

```sh
npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
pwsh -NoProfile -File ../adr-governance/scripts/Test-Adr.ps1
```

The ADR check needs a clone of <https://github.com/kothar-hq/adr-governance> next to this repository. CI runs it too.

Report failures with file paths and fixes. Do not disable lint rules.
