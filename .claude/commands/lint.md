# Lint

Run markdown lint and ADR validation.

```sh
npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
python3 scripts/validate-adrs.py
```

Report failures with file paths and fixes. Do not disable lint rules.
