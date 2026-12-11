# The fleet that CI's compose jobs validate and test on a GitHub-hosted windows-2025 runner. Nothing registers: the
# compose-config job only validates, and Test-FleetCompose runs runner1's connectivity check instead of start.ps1.
# The images are windows-nano-demos' published runner and artifact cache, which meet the image contract in README.md.
@{
    # The configuration schema this file is written for (README.md).
    SchemaVersion = 1
    GitHub  = @{ Owner = 'kothar-hq'; Repository = 'windows-runner-fleet' }
    Prefix  = 'ci-fleet-'
    Project = 'ci-fleet-hosted'
    Runner  = @{ Image = 'docker.io/zippy1981/windows-nano-gh-runner:2025' }
    Network = @{ Name = 'ci-fleet-hosted' }
    Cache   = @{ Enabled = $true; Image = 'docker.io/zippy1981/windows-nano-artifact-cache:2025' }
    Compose = @{ Directory = '{LocalAppData}\windows-runner-fleet-ci\docker-compose' }
}
