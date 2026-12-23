# Register the fleet #477 model canary (bin/model-canary.ps1 via run-cli-canary.ps1), once a day at 03:30: after the CLI
# canary's 03:00. Run manually; the fleet never self-registers tasks (same convention as every other install-*-task.ps1).
[CmdletBinding()]
param([switch]$DryRun)

$taskName = 'Fleet model canary'
$scriptPath = Join-Path $PSScriptRoot 'run-cli-canary.ps1'
$canaryPath = Join-Path $PSScriptRoot 'model-canary.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -Canary `"$canaryPath`" -Name model-canary -Title `"Fleet model canary failed`" -Stays `"The fleet stays on its current models until it runs clean.`""
$trigger = New-ScheduledTaskTrigger -Daily -At '03:30'
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

if ($DryRun) {
  [pscustomobject]@{
    taskName = $taskName
    script = $scriptPath
    schedule = '03:30 daily'
    action = $action.Execute
    arguments = $action.Arguments
  } | ConvertTo-Json -Compress
  exit 0
}

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Description 'Fleet #477: check the models page for a newer Opus or Sonnet, probe it through the fleet CLI, and open a PR that bumps config/models.json when it passes, else file an issue' -Force | Out-Null
Write-Output "Registered '$taskName' (daily at 03:30)."
Write-Output "Run now: Start-ScheduledTask -TaskName '$taskName'"
Write-Output "Remove with: Unregister-ScheduledTask -TaskName '$taskName' -Confirm:0"
