#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Lend (and take back) an SSH private key to the svc-claude user.

.EXAMPLE
  .\Grant-ClaudeSshKey.ps1 -Action Grant  -KeyPath $HOME\.ssh\id_ed25519_deploy -Hours 4
  .\Grant-ClaudeSshKey.ps1 -Action List
  # ssh-agent route (key ends up in svc-claude's own agent store; no key file left behind):
  .\Grant-ClaudeSshKey.ps1 -Action AgentAdd   -KeyPath $HOME\.ssh\id_ed25519_deploy
  .\Grant-ClaudeSshKey.ps1 -Action AgentList
  .\Grant-ClaudeSshKey.ps1 -Action AgentClear   # ssh-add -D as svc-claude
  .\Grant-ClaudeSshKey.ps1 -Action Revoke -KeyPath $HOME\.ssh\id_ed25519_deploy
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Grant', 'Revoke', 'List', 'AgentAdd', 'AgentList', 'AgentClear')][string]$Action,
    [string]$KeyPath,
    [int]$Hours = 0,                       # >0: a SYSTEM task deletes the copy after this long
    [string]$UserName = 'svc-claude'
)
$ErrorActionPreference = 'Stop'

$user = Get-LocalUser -Name $UserName
$sid  = $user.SID.Value
$prof = (Get-CimInstance Win32_UserProfile | Where-Object SID -eq $sid).LocalPath
if (-not $prof) { throw "$UserName has no profile yet. Do the first interactive login (runas ... /profile) first." }
$sshDir = Join-Path $prof '.ssh'

if ($Action -eq 'List') {
    if (Test-Path $sshDir) { Get-ChildItem $sshDir -Force | Select-Object Name, Length, LastWriteTime }
    else { 'No .ssh folder; nothing granted.' }
    return
}

if ($Action -like 'Agent*') {
    # Keys in the Windows ssh-agent are per account and persist (registry) until cleared.
    # Each action opens a console as svc-claude (runas asks for its password; ssh-add asks for the passphrase).
    Set-Service ssh-agent -StartupType Automatic
    if ((Get-Service ssh-agent).Status -ne 'Running') { Start-Service ssh-agent }
    $who = "$env:COMPUTERNAME\$UserName"
    function Invoke-AsClaude([string]$Cmd) { runas /user:$who /profile "cmd /c $Cmd & pause" }
    switch ($Action) {
        'AgentList'  { Invoke-AsClaude 'ssh-add -l' }
        'AgentClear' { Invoke-AsClaude 'ssh-add -D' }
        'AgentAdd'   {
            if (-not $KeyPath -or -not (Test-Path -LiteralPath $KeyPath)) { throw '-KeyPath must be an existing private key' }
            New-Item -ItemType Directory $sshDir -Force | Out-Null
            $tmp = Join-Path $sshDir 'agent-load.tmp'     # needs a profile path without spaces
            Copy-Item -LiteralPath $KeyPath $tmp -Force
            icacls $tmp /inheritance:r /grant:r "*${sid}:R" '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
            try {
                Invoke-AsClaude "ssh-add $tmp"
                Read-Host 'Press Enter once ssh-add has finished in the other window' | Out-Null
            }
            finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            'Loaded. Check with -Action AgentList. Remove with -Action AgentClear.'
        }
    }
    return
}

if (-not $KeyPath) { throw '-KeyPath is required' }
$leaf     = Split-Path $KeyPath -Leaf
$dest     = Join-Path $sshDir $leaf
$taskName = 'ClaudeRC-SshExpire-' + ($leaf -replace '[^A-Za-z0-9_.-]', '_')

if ($Action -eq 'Revoke') {
    Remove-Item -LiteralPath $dest, "$dest.pub" -Force -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    "Revoked $leaf. Anything it already copied or used is out of your hands; rotate the key if that matters."
    return
}

if (-not (Test-Path -LiteralPath $KeyPath)) { throw "Key not found: $KeyPath" }
New-Item -ItemType Directory $sshDir -Force | Out-Null
Copy-Item -LiteralPath $KeyPath $dest -Force
if (Test-Path -LiteralPath "$KeyPath.pub") { Copy-Item -LiteralPath "$KeyPath.pub" "$dest.pub" -Force }

# OpenSSH on Windows rejects keys readable by anyone other than owner/SYSTEM/Administrators/self.
icacls $sshDir /inheritance:r /grant:r "*${sid}:(OI)(CI)F" '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
icacls $dest   /inheritance:r /grant:r "*${sid}:R"          '*S-1-5-18:F'          '*S-1-5-32-544:F'          | Out-Null

if ($Hours -gt 0) {
    $cmd = "Remove-Item -LiteralPath '$dest','$dest.pub' -Force -ErrorAction SilentlyContinue; " +
           "Unregister-ScheduledTask -TaskName '$taskName' -Confirm:`$false"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -EncodedCommand $enc"
    $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours($Hours)
    $pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable
    Register-ScheduledTask -TaskName $taskName -Action $act -Trigger $trg -Principal $pri -Settings $set -Force | Out-Null
    "Granted $leaf to $UserName until about $((Get-Date).AddHours($Hours))."
} else {
    "Granted $leaf to $UserName until you run -Action Revoke."
}
"Use it as $UserName with:  ssh -i $dest -o IdentitiesOnly=yes user@host"
