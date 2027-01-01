# Lint

Run markdown lint and ADR validation.

```sh
npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
pwsh -NoProfile -File scripts/Test-Adr.ps1
```

Report failures with file paths and fixes. Do not disable lint rules.
