param(
    [ValidateSet('run', 'scan')] [string]$Mode = 'run',
    [string]$Only = '',
    [switch]$Force   # bypass per-app once-per-day stamps
)

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgPath = Join-Path $Root 'apps_config.json'
$CdpJs = Join-Path $Root 'cdp.js'
$LogDir = Join-Path $Root 'logs'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }
$LogFile = Join-Path $LogDir 'checkin.log'

function Log([string]$msg) {
    $line = ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Test-CdpPort([int]$p) {
    try {
        $null = Invoke-WebRequest -Uri ("http://127.0.0.1:{0}/json/version" -f $p) -UseBasicParsing -TimeoutSec 2
        return $true
    } catch { return $false }
}

# Per-app once-per-day stamps: the scheduled task fires on every logon plus a
# fixed daily time (for apps whose credits refresh mid-morning, e.g. Qoder at
# 10:00 UTC+8). Each app keeps its own stamp in logs\lastrun_<app>.txt so the
# logon run handles early-refresh apps and the daily run picks up the rest.
# An app with "refreshAt" set is skipped entirely before that time, because
# before the refresh its UI still shows YESTERDAY's claimed state, which the
# engine would misread as ALREADY (this cost us Qoder's credits on 2026-11-30).
$Today = Get-Date -Format 'yyyy-MM-dd'

$Node = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
if (-not $Node) { Log 'FATAL: node.exe not found on PATH'; exit 1 }

$Cfg = Get-Content -Path $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json

Log ("==== run start (mode={0}) ====" -f $Mode)
$results = @()

foreach ($a in $Cfg.apps) {
    if ($Only -and $a.name -ne $Only) { continue }

    $safe = ($a.name -replace '[\\/:*?"<>|\s]', '_')
    $appStamp = Join-Path $LogDir ("lastrun_{0}.txt" -f $safe)

    if ($Mode -eq 'run' -and -not $Only -and -not $Force) {
        if (Test-Path $appStamp) {
            $last = (Get-Content $appStamp -Raw -ErrorAction SilentlyContinue).Trim()
            if ($last -eq $Today) {
                Log ("SKIP {0}: already handled today" -f $a.name)
                $results += ("SKIP  " + $a.name + " (done today)")
                continue
            }
        }
        if ($a.refreshAt) {
            $cut = Get-Date ($Today + ' ' + $a.refreshAt)
            if ((Get-Date) -lt $cut) {
                Log ("SKIP {0}: before daily refresh {1}, will run at/after it" -f $a.name, $a.refreshAt)
                $results += ("SKIP  " + $a.name + " (before refresh)")
                continue
            }
        }
    }

    if (-not $a.enabled) {
        Log ("SKIP {0}: disabled ({1})" -f $a.name, $a.note)
        $results += ("SKIP  " + $a.name)
        continue
    }

    $port = [int]$a.port
    $started = $false
    $procs = @(Get-Process -Name $a.process -ErrorAction SilentlyContinue)

    if ($procs.Count -gt 0) {
        if (-not (Test-CdpPort $port)) {
            Log ("SKIP {0}: already running without debug port (close it, the tool will start it next time)" -f $a.name)
            $results += ("SKIP  " + $a.name + " (already running)")
            continue
        }
        Log ("{0}: already running in debug mode" -f $a.name)
    } else {
        if (-not (Test-Path $a.exe)) {
            Log ("FAIL {0}: exe not found {1}" -f $a.name, $a.exe)
            $results += ("FAIL  " + $a.name + " (exe missing)")
            continue
        }
        # Tauri/WebView2 apps ignore the --remote-debugging-port command line
        # switch; the loader env var must be set BEFORE process creation so the
        # spawned WebView2 child inherits it.
        if ($a.webview2) { $env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS = "--remote-debugging-port={0}" -f $port }
        Start-Process -FilePath $a.exe -ArgumentList ("--remote-debugging-port={0}" -f $port) -ErrorAction SilentlyContinue | Out-Null
        $started = $true
        Log ("START {0} (debug port {1})" -f $a.name, $port)
    }

    $deadline = (Get-Date).AddSeconds([int]$a.waitSeconds)
    while (-not (Test-CdpPort $port) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (-not (Test-CdpPort $port)) {
        Log ("FAIL {0}: debug port {1} never came up" -f $a.name, $port)
        $results += ("FAIL  " + $a.name + " (no debug port)")
        if ($started -and -not $a.keepRunning) { Get-Process -Name $a.process -ErrorAction SilentlyContinue | Stop-Process -Force }
        continue
    }
    Start-Sleep -Seconds 4

    if ($Mode -eq 'scan') {
        $dump = & $Node $CdpJs $port --list 2>&1 | Out-String
        Log ("SCAN {0}:{1}{2}" -f $a.name, [Environment]::NewLine, $dump.Trim())
        $results += ("SCAN  " + $a.name)
    } else {
        $openers = @()
        if ($a.openers) { $openers = @($a.openers | Where-Object { $_ }) }
        $labels = (@{ actions = @($a.actions); done = @($a.done); openers = $openers; bubble = [bool]$a.bubble; lsKey = [string]$a.lsKey } | ConvertTo-Json -Compress)
        $labelFile = Join-Path $LogDir '_labels.json'
        [System.IO.File]::WriteAllText($labelFile, $labels, (New-Object System.Text.UTF8Encoding($false)))
        $tries = 1
        if ($a.retries) { $tries = [int]$a.retries }
        $out = ''
        for ($i = 1; $i -le $tries; $i++) {
            $out = (& $Node $CdpJs $port --signin ("@" + $labelFile) 2>&1 | Out-String).Trim()
            if ($out -notmatch 'NOTFOUND') { break }
            if ($i -lt $tries) {
                Log ("RETRY {0}: {1}/{2} still NOTFOUND, waiting 5s" -f $a.name, $i, $tries)
                Start-Sleep -Seconds 5
            }
        }
        foreach ($ln in ($out -split "`r?`n")) { if ($ln.Trim()) { Log ("RESULT {0}: {1}" -f $a.name, $ln.Trim()) } }
        $results += ($a.name + ": " + $out)

        # Stamp the day when the app reached a conclusion: OK / ALREADY /
        # NOTFOUND (popup genuinely absent today). No stamp for SKIP (user's
        # own instance may close later), FAIL (transient) or UNVERIFIED (want
        # a re-run to verify the claim landed).
        if (-not $Only) {
            if ($out -match '\bOK\b|ALREADY|NOTFOUND') {
                Set-Content -Path $appStamp -Value $Today -Encoding UTF8
                Log ("stamp {0}: {1} recorded" -f $a.name, $Today)
            } else {
                Log ("stamp {0}: NOT set, a later trigger will retry" -f $a.name)
            }
        }
    }

    if ($started -and -not $a.keepRunning) {
        Start-Sleep -Milliseconds 300
        Get-Process -Name $a.process -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Log ("CLOSED {0}" -f $a.name)
    }
}

Log ("==== run done ====")
Log ($results -join " | ")
