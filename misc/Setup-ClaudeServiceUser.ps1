#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Creates a low-privilege local user (default: svc-claude) that runs a Claude Code
  Remote Control server at boot, so you can drive it from Claude desktop / mobile.

.DESCRIPTION
  Gives that user ONLY:
    * access to the dockerd named pipe (via a docker-users group + daemon.json "group")
    * rights to query/start/stop the Docker service (service ACL, nothing else)
    * read-only VSS info, via a SYSTEM-run snapshot task it may trigger (default),
      or Backup Operators membership (-Vss BackupOperators, much broader)
    * Modify rights on one work folder
  SSH keys are NOT granted here; use Grant-ClaudeSshKey.ps1 when you want to.

  Safe to re-run (idempotent). Run from an elevated Windows PowerShell / pwsh.

.NOTES
  docker-users membership is effectively administrator on the host: a container can
  bind-mount C:\ and run as ContainerAdministrator. Treat svc-claude as an admin
  you are choosing not to name one.
#>
[CmdletBinding()]
param(
    [string]$UserName      = 'svc-claude',
    [string]$WorkDir       = 'C:\ClaudeWork',
    [string]$DockerService = 'docker',
    [ValidateSet('Broker', 'BackupOperators', 'None')][string]$Vss = 'Broker',
    [string]$SessionName   = "$env:COMPUTERNAME-claude",
    [ValidateSet('Nssm', 'Task')][string]$Runner = 'Nssm',   # Nssm needs nssm.exe on PATH
    [switch]$RestartDocker
)

$ErrorActionPreference = 'Stop'
$Root      = 'C:\ProgramData\ClaudeRC'
$DockerGrp = 'docker-users'
$VssTask   = 'ClaudeRC-VssSnapshot'
$RcTask    = 'ClaudeRC'

function Add-ToGroup([string]$Group) {
    try { Add-LocalGroupMember -Group $Group -Member $UserName -ErrorAction Stop }
    catch [Microsoft.PowerShell.Commands.MemberExistsException] { }
}

function Grant-LogonRight([string]$Right, [string]$Sid) {
    # SeServiceLogonRight for NSSM, SeBatchLogonRight for a scheduled task.
    $tmp = Join-Path $env:TEMP ('sec' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $tmp | Out-Null
    try {
        $cur = Join-Path $tmp 'cur.inf'
        secedit /export /cfg $cur /areas USER_RIGHTS | Out-Null
        $line = Select-String -Path $cur -Pattern ('^' + $Right + '\s*=\s*(.*)$') | Select-Object -First 1
        $existing = if ($line) { $line.Matches[0].Groups[1].Value.Trim() } else { '' }
        if ($existing -match [regex]::Escape($Sid)) { return }
        $new = if ($existing) { "$existing,*$Sid" } else { "*$Sid" }
        @('[Unicode]', 'Unicode=yes', '[Version]', 'signature="$CHICAGO$"', 'Revision=1',
          '[Privilege Rights]', "$Right = $new") |
            Set-Content (Join-Path $tmp 'new.inf') -Encoding Unicode
        secedit /configure /db (Join-Path $tmp 'new.sdb') /cfg (Join-Path $tmp 'new.inf') /areas USER_RIGHTS | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "secedit failed to grant $Right" }
    }
    finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

function Grant-ServiceControl([string]$Name, [string]$Sid) {
    # Adds: query config, query status, enumerate deps, start, stop, interrogate, read-control.
    $raw  = (& sc.exe sdshow $Name) -join ''
    $sddl = ($raw -split '\s+' | Where-Object { $_ -like 'D:*' } | Select-Object -First 1)
    if (-not $sddl) { throw "Could not read security descriptor for service '$Name': $raw" }
    if ($sddl -match [regex]::Escape(";;;$Sid)")) { Write-Host "  service ACL already has $Sid"; return }
    $m = [regex]::Match($sddl, '^(D:.*?\))(S:.*)?$')
    $newSddl = $m.Groups[1].Value + "(A;;CCLCSWRPWPLORC;;;$Sid)" + $m.Groups[2].Value
    & sc.exe sdset $Name $newSddl | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "sc sdset failed for '$Name'" }
}

# ---------------------------------------------------------------- 1. user
Write-Host "[1/6] Local user '$UserName'"
$sec   = Read-Host "Password for '$UserName' (new or existing; handed to Windows for the service/task, not saved by this script)" -AsSecureString
$plain = ([System.Net.NetworkCredential]::new('', $sec)).Password
$user  = Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue
if (-not $user) {
    $user = New-LocalUser -Name $UserName -Password $sec -FullName 'Claude Code service user' `
        -Description 'Runs Claude Code Remote Control' -PasswordNeverExpires -UserMayNotChangePassword
} else {
    Set-LocalUser -Name $UserName -Password $sec -PasswordNeverExpires $true
}
$sid = $user.SID.Value
Add-ToGroup (Get-LocalGroup -SID 'S-1-5-32-545').Name      # Users
Grant-LogonRight $(if ($Runner -eq 'Nssm') { 'SeServiceLogonRight' } else { 'SeBatchLogonRight' }) $sid

# ---------------------------------------------------------------- 2. dockerd pipe
Write-Host "[2/6] dockerd named pipe access via '$DockerGrp'"
if (-not (Get-LocalGroup -Name $DockerGrp -ErrorAction SilentlyContinue)) {
    New-LocalGroup -Name $DockerGrp -Description 'May use the dockerd named pipe (admin-equivalent)' | Out-Null
}
Add-ToGroup $DockerGrp

$cfgPath = 'C:\ProgramData\docker\config\daemon.json'
New-Item -ItemType Directory (Split-Path $cfgPath) -Force | Out-Null
$raw = if (Test-Path $cfgPath) { Get-Content $cfgPath -Raw } else { '' }
$cfg = if ($raw -and $raw.Trim()) { $raw | ConvertFrom-Json } else { [pscustomobject]@{} }
$curGroup = if ($cfg.PSObject.Properties['group']) { [string]$cfg.group } else { '' }
$daemonChanged = $false
if (($curGroup -split ',') -notcontains $DockerGrp) {
    if (Test-Path $cfgPath) { Copy-Item $cfgPath "$cfgPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)" }
    $newGroup = if ($curGroup) { "$curGroup,$DockerGrp" } else { $DockerGrp }
    $cfg | Add-Member -NotePropertyName group -NotePropertyValue $newGroup -Force
    [IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
    $daemonChanged = $true
}

# ---------------------------------------------------------------- 3. restart docker service
Write-Host "[3/6] Start/stop rights on service '$DockerService'"
if (Get-Service -Name $DockerService -ErrorAction SilentlyContinue) {
    Grant-ServiceControl $DockerService $sid
} else {
    Write-Warning "Service '$DockerService' not found. If dockerd isn't registered yet: dockerd --register-service"
}

# ---------------------------------------------------------------- 4. VSS
Write-Host "[4/6] VSS access mode: $Vss"
New-Item -ItemType Directory "$Root\vss" -Force | Out-Null
switch ($Vss) {
    'BackupOperators' {
        Add-ToGroup (Get-LocalGroup -SID 'S-1-5-32-551').Name
        Write-Warning 'Backup Operators grants SeBackupPrivilege: svc-claude can read ANY file on disk (incl. registry hives).'
    }
    'Broker' {
        @'
$out = 'C:\ProgramData\ClaudeRC\vss'
$tmp = Join-Path $out 'shadows.json.tmp'
[pscustomobject]@{
    collected = (Get-Date).ToString('o')
    shadows   = @(Get-CimInstance Win32_ShadowCopy | Select-Object ID, InstallDate, VolumeName, DeviceObject, ClientAccessible, Persistent)
    storage   = @(Get-CimInstance Win32_ShadowStorage | Select-Object @{n='Volume';e={$_.Volume.DeviceID}}, @{n='DiffVolume';e={$_.DiffVolume.DeviceID}}, AllocatedSpace, UsedSpace, MaxSpace)
    volumes   = @(Get-Volume | Select-Object DriveLetter, FileSystemLabel, FileSystem, Size, SizeRemaining, UniqueId)
} | ConvertTo-Json -Depth 5 | Set-Content $tmp -Encoding UTF8
Move-Item $tmp (Join-Path $out 'shadows.json') -Force
'@ | Set-Content "$Root\Collect-Vss.ps1" -Encoding UTF8

        @'
# Run by svc-claude: asks the SYSTEM task to refresh the snapshot list, then prints it.
$f  = 'C:\ProgramData\ClaudeRC\vss\shadows.json'
$t0 = Get-Date
Start-ScheduledTask -TaskName 'ClaudeRC-VssSnapshot'
for ($i = 0; $i -lt 60; $i++) {
    if ((Test-Path $f) -and ((Get-Item $f).LastWriteTime -gt $t0)) { break }
    Start-Sleep -Milliseconds 500
}
Get-Content $f -Raw
'@ | Set-Content "$Root\Get-VssShadows.ps1" -Encoding UTF8

        $act = New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Root\Collect-Vss.ps1`""
        $pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $VssTask -Action $act -Principal $pri -Force | Out-Null
        $ts = New-Object -ComObject Schedule.Service
        $ts.Connect()
        $ts.GetFolder('\').GetTask($VssTask).SetSecurityDescriptor("D:(A;;FA;;;BA)(A;;FA;;;SY)(A;;FRFX;;;$sid)", 0)
        icacls "$Root\vss" /grant "*${sid}:(OI)(CI)R" | Out-Null
    }
}

# ---------------------------------------------------------------- 5. work dir + wrapper
Write-Host "[5/6] Work folder and launcher"
New-Item -ItemType Directory $WorkDir -Force | Out-Null
icacls $WorkDir /grant "*${sid}:(OI)(CI)M" | Out-Null

$claudeMd = Join-Path $WorkDir 'CLAUDE.md'
if (-not (Test-Path $claudeMd)) {
@"
# Host notes (Windows, runs as local user $UserName, not an administrator)
- Docker: ``docker`` works via the dockerd named pipe (docker-users group).
- Restart Docker: ``Restart-Service $DockerService`` (you have start/stop rights on that one service only).
- VSS: run ``powershell -File $Root\Get-VssShadows.ps1`` for shadow copies and storage as JSON (read-only; mode: $Vss).
- SSH keys are only present while the owner has granted them in ~\.ssh. If a key is missing, ask; do not look elsewhere.
- Everything else needs an administrator. Ask the user rather than trying to work around it.
"@ | Set-Content $claudeMd -Encoding UTF8
}

(@'
$ErrorActionPreference = 'Continue'
$log = Join-Path $env:LOCALAPPDATA 'ClaudeRC.log'
Set-Location '__WORKDIR__'
$claude = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
if (-not (Test-Path $claude)) {
    $c = Get-Command claude -ErrorAction SilentlyContinue
    if ($c) { $claude = $c.Source } else { "$(Get-Date -f s) claude not found; install it as this user first" | Add-Content $log; exit 1 }
}
while ($true) {
    "$(Get-Date -f s) starting remote-control" | Add-Content $log
    & $claude remote-control --name '__NAME__' 2>&1 | Add-Content $log
    "$(Get-Date -f s) exited ($LASTEXITCODE); restarting in 30s" | Add-Content $log
    Start-Sleep -Seconds 30
}
'@ -replace '__WORKDIR__', $WorkDir -replace '__NAME__', $SessionName) |
    Set-Content "$Root\Start-ClaudeRC.ps1" -Encoding UTF8

# ---------------------------------------------------------------- 6. boot task
Write-Host "[6/6] Runner: $Runner ($RcTask)"
if ($Runner -eq 'Nssm') {
    $nssm = (Get-Command nssm.exe -ErrorAction SilentlyContinue).Source
    if (-not $nssm) { throw 'nssm.exe not on PATH. Install it (choco install nssm, or nssm.cc) or re-run with -Runner Task.' }
    Unregister-ScheduledTask -TaskName $RcTask -Confirm:$false -ErrorAction SilentlyContinue
    & $nssm status $RcTask *> $null
    if ($LASTEXITCODE -eq 0) { & $nssm stop $RcTask *> $null; & $nssm remove $RcTask confirm *> $null }
    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    & $nssm install $RcTask $psExe -NoProfile -ExecutionPolicy Bypass -File "$Root\Start-ClaudeRC.ps1" *> $null
    & $nssm set $RcTask AppDirectory $WorkDir *> $null
    & $nssm set $RcTask ObjectName "$env:COMPUTERNAME\$UserName" $plain *> $null
    & $nssm set $RcTask Start SERVICE_AUTO_START *> $null
    & $nssm set $RcTask AppExit Default Restart *> $null
    & $nssm set $RcTask AppRestartDelay 30000 *> $null
    & $nssm set $RcTask Description "Claude Code Remote Control as $UserName" *> $null
    $startCmd = "Start-Service $RcTask"
} else {
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Root\Start-ClaudeRC.ps1`""
    $trg = New-ScheduledTaskTrigger -AtStartup
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 99 `
        -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $RcTask -Action $act -Trigger $trg -Settings $set `
        -User "$env:COMPUTERNAME\$UserName" -Password $plain -RunLevel Limited -Force | Out-Null
    $startCmd = "Start-ScheduledTask $RcTask"
}
$plain = $null

if ($RestartDocker -and $daemonChanged) { Restart-Service $DockerService -Force }
elseif ($daemonChanged) { Write-Warning "daemon.json changed: run 'Restart-Service $DockerService' for the pipe permission to apply." }

Write-Host @"

Done. One-time interactive steps, as $UserName (the boot task can't answer prompts):

  1. runas /user:.\$UserName /profile "powershell.exe -NoExit -Command Set-Location $WorkDir"
  2. In that window:   irm https://claude.ai/install.ps1 | iex
  3.                   claude                 (log in with your claude.ai account, trust the folder, /exit)
  4.                   claude remote-control  (answer y to the one-time prompt, then Ctrl+C)
  5. Back in your admin shell:  $startCmd
  6. Open the Claude app > Code, look for the session named '$SessionName'.

Verify (as $UserName):  docker version ; Restart-Service $DockerService
"@
