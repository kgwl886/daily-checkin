# Register (or remove) the logon scheduled task for the daily-checkin tool.
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Uninstall
param(
    [switch]$Uninstall,
    [string]$Time = '',
    [string]$RefreshTime = '10:05'
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script = Join-Path $Root 'checkin.ps1'
$TaskName = 'DailyCheckin'

if ($Uninstall) {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Removed scheduled task '$TaskName'."
    } else {
        Write-Host "Scheduled task '$TaskName' not found."
    }
    exit 0
}

if (-not (Test-Path $Script)) { throw "checkin.ps1 not found: $Script" }

# Auto-detect installed clients first: generates apps_config.json on fresh
# clones, repairs missing exe paths on existing ones (never overwrites custom
# rules whose exe still exists).
$Detect = Join-Path $Root 'detect_apps.ps1'
if (Test-Path $Detect) { & $Detect }
if (-not (Test-Path (Join-Path $Root 'apps_config.json'))) {
    throw "apps_config.json missing after detection. Run detect_apps.ps1 and edit it manually."
}

# conhost --headless: Win11's default terminal is Windows Terminal, which
# IGNORES -WindowStyle Hidden and pops a visible empty PowerShell window for
# the whole run (minutes since the plain-launch feature). Running powershell
# under a headless conhost shows nothing at all, whatever the default
# terminal is (build >= 22621).
$action = New-ScheduledTaskAction -Execute 'conhost.exe' `
    -Argument ('--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode run' -f $Script)

if ($Time) {
    # fixed daily time, e.g. 09:30
    $trigger = New-ScheduledTaskTrigger -Daily -At $Time
    $desc = "Runs daily at $Time."
} else {
    # logon run handles early-refresh apps; a second daily trigger (default
    # 10:05) picks up apps whose credits refresh mid-morning (e.g. Qoder 10:00)
    $logon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $refresh = New-ScheduledTaskTrigger -Daily -At $RefreshTime
    $trigger = @($logon, $refresh)
    $desc = "Runs at user logon and daily at $RefreshTime."
}

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Description $desc `
    -Principal (New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Limited) `
    -Force | Out-Null

Write-Host "Registered scheduled task '$TaskName' -> $desc"
Write-Host "It runs: powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Script`" -Mode run"
Write-Host "Log file: $(Join-Path $Root 'logs\checkin.log')"
Write-Host "Test now: Start-ScheduledTask -TaskName $TaskName"
Write-Host "Remove:   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Uninstall"
