<#
.SYNOPSIS
  Registers computer_use_mcp.exe to run in the logged-in interactive user session (At log on),
  NEVER as a Session 0 Windows Service.
#>
param(
  [Parameter(Mandatory = $true)][string]$ExePath,
  [Parameter(Mandatory = $true)][string]$BindHost,
  [int]$Port = 8765,
  [Parameter(Mandatory = $true)][string]$TokenFile,
  [string]$AllowedHost = "*.ts.net:*",
  [string]$AllowedIp = "100.*",
  [switch]$Elevated,
  [switch]$AllowSystemActions
)

$TaskName = "ComputerUseMcpServer"
$Args = "--transport http --host $BindHost --port $Port --token-file `"$TokenFile`" --allowed-host `"$AllowedHost`" --allowed-ip `"$AllowedIp`""
if ($AllowSystemActions) {
  $Args += " --allow-system-actions"
}

$Action = New-ScheduledTaskAction -Execute $ExePath -Argument $Args
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$RunLevel = if ($Elevated) { "Highest" } else { "Limited" }
$Principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel $RunLevel
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)

Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Principal $Principal -Settings $Settings -Force | Out-Null
Write-Host "Registered interactive Task Scheduler task '$TaskName' ($RunLevel) binding $BindHost`:$Port"
