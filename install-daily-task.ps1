# Registers a Windows scheduled task that runs the bot every day at the given time.
# Run once:  powershell -ExecutionPolicy Bypass -File install-daily-task.ps1 -At 11:00
# Remove:    Unregister-ScheduledTask -TaskName "Daily Pick Bot" -Confirm:$false
param([string]$At = '11:00')

$script = Join-Path $PSScriptRoot 'daily-pick.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`"" -WorkingDirectory $PSScriptRoot
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable
Register-ScheduledTask -TaskName 'Daily Pick Bot' -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
Write-Host "Scheduled 'Daily Pick Bot' every day at $At."
