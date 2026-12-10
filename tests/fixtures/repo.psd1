# A repository fleet for the tests: zippy1981/windows-nano-demos' fleet.psd1, where this module came from. Five
# repository runners named <COMPUTERNAME>-nano, -nano2 ... -nano5, the artifact cache on 172.31.250.0/24, and
# <COMPUTERNAME>-base1, -base2 for windows-nano-baseimages. Never put a token here: the module rejects a Token key.
@{
    # The configuration schema this file is written for (README.md).
    SchemaVersion = 1
    GitHub      = @{
        Scope      = 'Repo'
        Owner      = 'zippy1981'
        Repository = 'windows-nano-demos'
    }
    # Every compose project and container the module starts, scales or stops starts with this.
    Prefix      = 'windows-nano-'
    Project     = 'windows-nano-ci'
    Runner      = @{
        Image         = 'windows-nano-gh-runner:2022'
        Count         = 5
        NameFormat    = '{ComputerName}-nano{N}'
        OmitNumberOne = $true
        Labels        = @('nanoserver', 'docker')
    }
    Network     = @{
        Name    = 'windows-nano-ci'
        Subnet  = '172.31.250.0/24'
        Gateway = '172.31.250.1'
    }
    Cache       = @{
        Enabled      = $true
        Image        = 'windows-nano-artifact-cache:2025'
        Ip           = '172.31.250.10'
        Root         = 'C:\ProgramData\windows-nano-demos\artifact-cache'
        # Relative to this file. Test-FleetCompose builds the cache image from it.
        BuildContext = '../../nano-server/nano-server-artifact-cache'
    }
    Disk        = @{
        MinFreeGB = 20
    }
    Compose     = @{
        Directory = '{LocalAppData}\windows-nano-demos\docker-compose'
    }
    # The runners started by hand with run-runner.ps1 before the fleet (ADR 0015), for Stop-ActionRunner.
    HandStarted = @{
        NamePattern  = '{ComputerName}-nano*'
        ImagePattern = '*windows-nano-gh-runner*'
    }
    RepoRunners = @{
        NamePrefixes = @{
            'windows-nano-baseimages' = '{ComputerName}-base'
        }
    }
}
