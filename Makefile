.PHONY: lint lint-md lint-md-fix lint-ps adr-validate test pester

lint: lint-md adr-validate lint-ps

lint-md:
	npx -y markdownlint-cli@0.50.0 --dot '**/*.md'

lint-md-fix:
	npx -y markdownlint-cli@0.50.0 --dot --fix '**/*.md'

lint-ps:
	pwsh -NoProfile -File scripts/Invoke-ScriptAnalyzer.ps1

adr-validate:
	pwsh -NoProfile -File scripts/Test-Adr.ps1

test: pester

pester:
	pwsh -NoProfile -Command "Invoke-Pester -Path ./tests -CI"
