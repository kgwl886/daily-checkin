# Auto-detect installed checkin clients and generate/repair apps_config.json.
#   powershell -NoProfile -ExecutionPolicy Bypass -File detect_apps.ps1
# Detection order per app: running process -> well-known install dirs on all
# fixed drives -> Start Menu/Desktop shortcuts -> registry uninstall entries.
# Existing config entries whose exe still exists are left untouched, so custom
# rules are never overwritten. Apps not found are disabled (new config only).

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgPath = Join-Path $Root 'apps_config.json'
$ExamplePath = Join-Path $Root 'apps_config.example.json'

# Per-app detection knowledge. dirHints are relative to install roots
# (LOCALAPPDATA\Programs, ProgramFiles*, every fixed drive root and its
# "Program Files*" dirs). rootHints are relative to fixed drive roots only.
$DetectTable = @{
    'Trae CN' = @{
        exeName = 'Trae CN.exe'; procName = 'Trae CN'; regEx = 'Trae'
        dirHints = @('Trae CN\Trae CN.exe')
        rootHints = @()
    }
    'Tuanjie Cowork' = @{
        exeName = 'cowork.exe'; procName = 'cowork'; regEx = 'Tuanjie|Cowork'
        dirHints = @('Tuanjie Cowork\cowork.exe')
        rootHints = @('Unity\Editors\Tuanjie Cowork\cowork.exe')
    }
    'WorkBuddy' = @{
        exeName = 'WorkBuddy.exe'; procName = 'WorkBuddy'; regEx = 'WorkBuddy'
        dirHints = @('WorkBuddy\WorkBuddy.exe')
        rootHints = @()
    }
    'Doubao' = @{
        exeName = 'Doubao.exe'; procName = 'Doubao'; regEx = 'Doubao'
        dirHints = @('Doubao\app\Doubao.exe', 'Doubao\Doubao.exe')
        rootHints = @()
    }
    'Qoder CN' = @{
        exeName = 'Qoder CN.exe'; procName = 'Qoder CN'; regEx = 'Qoder'
        dirHints = @('Qoder CN\Qoder CN.exe')
        rootHints = @()
    }
}

function Normalize-AppPath([string]$name, [string]$path) {
    if (-not $path) { return $null }
    $path = $path.Trim('"')
    if (-not (Test-Path $path)) { return $null }
    # Doubao: the outer launcher swallows CLI args; the real target is app\Doubao.exe
    if ($name -eq 'Doubao') {
        $parent = Split-Path -Parent $path
        if ((Split-Path -Leaf $parent) -ne 'app') {
            $inner = Join-Path $parent 'app\Doubao.exe'
            if (Test-Path $inner) { return $inner }
        }
    }
    return $path
}

function Find-FromProcess($t) {
    try {
        $p = Get-Process -Name $t.procName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($p -and $p.Path) { return $p.Path }
    } catch {}
    return $null
}

function Get-InstallRoots {
    $roots = @()
    if ($env:LOCALAPPDATA) { $roots += Join-Path $env:LOCALAPPDATA 'Programs' }
    if ($env:ProgramFiles) { $roots += $env:ProgramFiles }
    if (${env:ProgramFiles(x86)}) { $roots += ${env:ProgramFiles(x86)} }
    $script:drives = @()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -eq 'Fixed' -and $d.IsReady) {
            $r = $d.RootDirectory.FullName
            $script:drives += $r
            $roots += $r
            $roots += Join-Path $r 'Program Files'
            $roots += Join-Path $r 'Program Files (x86)'
        }
    }
    return ($roots | Select-Object -Unique)
}

function Find-FromDirs($t, $roots) {
    foreach ($r in $roots) {
        foreach ($h in $t.dirHints) {
            $p = Join-Path $r $h
            if (Test-Path $p) { return $p }
        }
    }
    foreach ($r in $script:drives) {
        foreach ($h in $t.rootHints) {
            $p = Join-Path $r $h
            if (Test-Path $p) { return $p }
        }
    }
    return $null
}

function Get-LnkTargets {
    # scanned lazily, shared across apps
    if ($script:lnkDone) { return $script:lnkTargets }
    $script:lnkTargets = @()
    $script:lnkDone = $true
    $dirs = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
        ([Environment]::GetFolderPath('Desktop')),
        ([Environment]::GetFolderPath('CommonDesktopDirectory'))
    )
    $ws = New-Object -ComObject WScript.Shell
    foreach ($d in $dirs) {
        if (-not $d -or -not (Test-Path $d)) { continue }
        foreach ($f in Get-ChildItem $d -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue) {
            try {
                $s = $ws.CreateShortcut($f.FullName)
                if ($s.TargetPath) { $script:lnkTargets += $s.TargetPath }
            } catch {}
        }
    }
    return $script:lnkTargets
}

function Find-FromShortcuts($t) {
    foreach ($target in (Get-LnkTargets)) {
        if ((Split-Path -Leaf $target) -eq $t.exeName -and (Test-Path $target)) { return $target }
    }
    return $null
}

function Find-FromRegistry($t) {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($k in $keys) {
        foreach ($item in Get-ItemProperty $k -ErrorAction SilentlyContinue) {
            if ($item.DisplayName -and ($item.DisplayName -match $t.regEx)) {
                if ($item.DisplayIcon) {
                    $icon = $item.DisplayIcon
                    if ($icon -match '^"([^"]+)"') { $icon = $Matches[1] }
                    else { $icon = $icon -replace ',\s*\d+$', '' }
                    if ((Split-Path -Leaf $icon) -eq $t.exeName -and (Test-Path $icon)) { return $icon }
                }
                if ($item.InstallLocation) {
                    $p = Join-Path $item.InstallLocation $t.exeName
                    if (Test-Path $p) { return $p }
                }
            }
        }
    }
    return $null
}

function Find-AppExe($app) {
    $t = $DetectTable[$app.name]
    $key = $app.name
    if (-not $t) {
        # config display names may differ (e.g. Chinese alias); match by process name
        $entry = $DetectTable.GetEnumerator() | Where-Object { $_.Value.procName -eq $app.process } | Select-Object -First 1
        if ($entry) { $t = $entry.Value; $key = $entry.Key }
    }
    if (-not $t) { return $null }
    $roots = Get-InstallRoots
    $finders = @('Find-FromProcess', 'Find-FromDirs', 'Find-FromShortcuts', 'Find-FromRegistry')
    foreach ($f in $finders) {
        $p = $null
        if ($f -eq 'Find-FromDirs') { $p = Find-FromDirs $t $roots }
        else { $p = & $f $t }
        $p = Normalize-AppPath $key $p
        if ($p) { return @{ path = $p; via = $f } }
    }
    return $null
}

# ---- main ----
$isNew = -not (Test-Path $CfgPath)
if ($isNew) {
    if (-not (Test-Path $ExamplePath)) { Write-Error "apps_config.example.json not found: $ExamplePath"; exit 1 }
    $Cfg = Get-Content $ExamplePath -Raw -Encoding UTF8 | ConvertFrom-Json
} else {
    $Cfg = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

$changed = $isNew
$missing = @()
foreach ($a in $Cfg.apps) {
    if ($a.exe -and (Test-Path $a.exe)) {
        Write-Host ("OK      {0}: {1}" -f $a.name, $a.exe)
        continue
    }
    $hit = Find-AppExe $a
    if ($hit) {
        $a.exe = $hit.path
        $a.enabled = $true
        $changed = $true
        Write-Host ("FOUND   {0}: {1}  [{2}]" -f $a.name, $hit.path, $hit.via)
    } else {
        if ($isNew) { $a.enabled = $false; $changed = $true }
        $missing += $a.name
        Write-Host ("MISSING {0}: not installed or not recognized (skipped)" -f $a.name)
    }
}

if ($changed) {
    $Cfg | ConvertTo-Json -Depth 10 | Set-Content -Path $CfgPath -Encoding UTF8
    Write-Host "Config written: $CfgPath"
} else {
    Write-Host "Config unchanged: $CfgPath"
}
if ($missing.Count -gt 0) {
    Write-Host ("Not detected: {0}. Edit {1} manually if you install them later, or re-run this script." -f ($missing -join ', '), $CfgPath)
}
exit 0
