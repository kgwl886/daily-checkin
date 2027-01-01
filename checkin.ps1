param(
    [ValidateSet('run', 'scan')] [string]$Mode = 'run',
    [string]$Only = '',
    [switch]$Force,   # bypass per-app once-per-day stamps
    [switch]$Passive  # watch mode: never launch apps, only handle already-running ones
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
# Decode native (node) stdout as UTF-8: cdp.js prints UTF-8 button labels;
# with the default GBK codepage they were logged as mojibake (绔嬪嵆棰嗗彇).
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# Cross-process single-run lock: the watch task (every 10 min), the logon
# task and a manual run can overlap - two concurrent passes then fight over
# the same debug instance and the CDP fetches fail (ERR fetch failed). The
# lock is an EXCLUSIVELY-OPENED file handle (FileShare.None): the OS releases
# it automatically when the process dies, so no stale-lock detection is
# needed, and the open call is atomic (no TOCTOU between exists-check and
# create, which let two runs grab the lock in the same second).
$LockFile = Join-Path $LogDir '_run.lock'
$LockStream = $null
for ($li = 0; $li -lt 90; $li++) {
    try {
        $LockStream = [System.IO.File]::Open($LockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        break
    } catch { Start-Sleep -Seconds 1 }
}
if (-not $LockStream) {
    Log 'SKIP: another checkin run is in progress (waited 90s), exiting'
    exit 0
}
try {
    $LockStream.SetLength(0)
    $LockWriter = New-Object System.IO.StreamWriter($LockStream)
    $LockWriter.Write("$PID $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))")
    $LockWriter.Flush()
} catch {}
# keep $LockStream open for the whole run; the handle IS the lock

$Today = Get-Date -Format 'yyyy-MM-dd'

$Node = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
if (-not $Node) { Log 'FATAL: node.exe not found on PATH'; exit 1 }

$Cfg = Get-Content -Path $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json

Log ("==== run start (mode={0}) ====" -f $Mode)
$results = @()

# Launch runs may fire right at logon, before the network is up. Signin
# popups are server-delivered (Trae GTM), so a dead connection produced
# false NOTFOUNDs that then stamped the whole day as handled. Wait up to
# 40s for connectivity; the passive watch never launches, so skip it there.
if ($Mode -eq 'run' -and -not $Passive) {
    $netOk = $false
    for ($ni = 0; $ni -lt 40; $ni++) {
        try {
            $null = Invoke-WebRequest -Uri 'https://www.baidu.com' -UseBasicParsing -TimeoutSec 2
            $netOk = $true; break
        } catch { Start-Sleep -Seconds 1 }
    }
    if ($netOk) { Log ("network ready after {0}s" -f $ni) }
    else { Log 'network NOT ready after 40s, continuing anyway' }
    # sweep crash-report popups left behind by an earlier force-kill: Unity's
    # UnityCrashHandler64 can appear minutes after the kill and sit on screen
    Get-Process -Name 'UnityCrashHandler64' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
}

# ──────────────────────────────────────────────
#  Coordinate-click helpers for "clickcard" apps.
#  Tuanjie's new version renders the signin card ONLY in normally launched
#  instances (never in the debug-launched DOM) and writes handledDays on
#  display, so the lsKey check became a false ALREADY. When the user's own
#  instance is running we locate the main window, confirm the green claim
#  button by pixel color in the card area, then click it.
# ──────────────────────────────────────────────
if (-not ('WinCard' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class WinCard {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int n);
}
"@
}

function Get-CardWindowRect([string]$procName) {
    [WinCard]::SetProcessDPIAware() | Out-Null
    $script:cardRect = $null
    $script:cardHwnd = [IntPtr]::Zero
    $bestArea = 0
    $cb = {
        param($h, $l)
        if ([WinCard]::IsWindowVisible($h)) {
            $wpid = 0
            [WinCard]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
            $p = Get-Process -Id $wpid -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -eq $procName) {
                $cn = New-Object System.Text.StringBuilder 128
                [WinCard]::GetClassName($h, $cn, 128) | Out-Null
                # Tuanjie is a Tauri app: main window class is "Tauri Window".
                # Pet windows use the same class but park off-screen at -10000.
                if ($cn.ToString() -match 'Tauri Window|Chrome_WidgetWin') {
                    $r = New-Object WinCard+RECT
                    [WinCard]::GetWindowRect($h, [ref]$r) | Out-Null
                    if ($r.L -gt -1000 -and $r.T -gt -1000) {
                        $w = $r.R - $r.L; $ht = $r.B - $r.T
                        if ($w -ge 600 -and $ht -ge 400 -and ($w * $ht) -gt $bestArea) {
                            $bestArea = $w * $ht
                            $script:cardRect = @{ L = $r.L; T = $r.T; R = $r.R; B = $r.B }
                            $script:cardHwnd = $h
                        }
                    }
                }
            }
        }
        return $true
    }
    [WinCard]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
    return $script:cardRect
}

function Find-GreenButton($rect) {
    # Scan the window bottom-left corner for the signin claim button.
    # Capture uses PrintWindow (PW_RENDERFULLCONTENT): the window's OWN
    # pixels are read even when other windows cover it. The old
    # CopyFromScreen grabbed whatever was topmost on screen, so any window
    # overlapping the card area produced false NOTFOUNDs all day.
    # Detection is GAP-TOLERANT: the white label text splits the button's
    # green fill into short pieces, so contiguous-run matching never fired
    # on a real card. Per row we collect all green pixels, merge segments
    # across gaps <= 60px, and accept spans of 80-360 px. The vertical check
    # runs near the span's LEFT edge where the label text never reaches;
    # the wide upgrade-plan button fails the width/height limits.
    # Returns SCREEN coords or $null.
    try { Add-Type -AssemblyName System.Drawing } catch {}
    if (-not $script:cardHwnd -or $script:cardHwnd -eq [IntPtr]::Zero) { return $null }
    if ([WinCard]::IsIconic($script:cardHwnd)) { return $null }  # minimized: capture would be stale
    $w = $rect.R - $rect.L; $wh = $rect.B - $rect.T
    if ($w -le 0 -or $wh -le 0) { return $null }
    $bmp = New-Object System.Drawing.Bitmap($w, $wh)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $g.GetHdc()
    $ok = [WinCard]::PrintWindow($script:cardHwnd, $hdc, 2)
    $g.ReleaseHdc($hdc)
    $g.Dispose()
    if (-not $ok) { $bmp.Dispose(); return $null }
    # Tuanjie's claim button is TEAL rgb(41,163,131) - G-B is only ~32, so
    # the old (G-B)>40 threshold never matched a real button. 20 is enough
    # to keep grays out (grays have G-R ~ 0, filtered by the R test).
    $mTop = 320; $mRight = [Math]::Min(520, $w); $mBottom = 30
    $sy = $wh - $mTop          # scan region start, window-relative
    $sh = $mTop - $mBottom
    $cands = @()
    for ($yy = 0; $yy -lt $sh; $yy += 2) {
        # collect green pixel x-positions on this row
        $xs = New-Object System.Collections.Generic.List[int]
        for ($xx = 0; $xx -lt $mRight; $xx++) {
            $p = $bmp.GetPixel($xx, $sy + $yy)
            if (($p.G -gt 130) -and (($p.G - $p.R) -gt 50) -and (($p.G - $p.B) -gt 20)) { $xs.Add($xx) }
        }
        if ($xs.Count -lt 40) { continue }
        # merge into segments across gaps <= 60px (the label text strokes)
        $segs = New-Object System.Collections.Generic.List[object]
        $s0 = $xs[0]; $prev = $xs[0]
        for ($i = 1; $i -lt $xs.Count; $i++) {
            if ($xs[$i] - $prev -le 60) { $prev = $xs[$i] }
            else { $segs.Add(@{ a = $s0; b = $prev }); $s0 = $xs[$i]; $prev = $xs[$i] }
        }
        $segs.Add(@{ a = $s0; b = $prev })
        $seg = $null
        foreach ($s in $segs) { if (-not $seg -or ($s.b - $s.a) -gt ($seg.b - $seg.a)) { $seg = $s } }
        $sw = $seg.b - $seg.a + 1
        if ($sw -ge 80 -and $sw -le 360) {
            $cx = [int](($seg.a + $seg.b) / 2)
            # vertical green extent near the LEFT edge (label text never
            # reaches there); allow small gaps for rounded corners
            $vcx = $seg.a + [Math]::Min(8, [Math]::Max(2, [int]($sw / 8)))
            $v = 0; $gap = 0
            for ($v2 = $yy; $v2 -lt $sh; $v2++) {
                $p2 = $bmp.GetPixel($vcx, $sy + $v2)
                if (($p2.G -gt 130) -and (($p2.G - $p2.R) -gt 50) -and (($p2.G - $p2.B) -gt 20)) { $v++; $gap = 0 }
                else { $gap++; if ($gap -gt 6) { break } }
            }
            $gap = 0
            for ($v2 = $yy - 2; $v2 -ge 0; $v2--) {
                $p2 = $bmp.GetPixel($vcx, $sy + $v2)
                if (($p2.G -gt 130) -and (($p2.G - $p2.R) -gt 50) -and (($p2.G - $p2.B) -gt 20)) { $v++; $gap = 0 }
                else { $gap++; if ($gap -gt 6) { break } }
            }
            if ($v -le 100) { $cands += @{ x = $rect.L + $cx; y = $rect.T + $sy + $yy; w = $sw; v = $v } }
        }
    }
    $bmp.Dispose()
    # bottom-most candidate wins
    $best = $null
    foreach ($c in $cands) { if (-not $best -or $c.y -gt $best.y) { $best = $c } }
    if ($best) { return @{ x = $best.x; y = $best.y; w = $best.w } }
    return $null
}

function Close-PlainInstance([string]$procName, [string]$appName) {
    # Close gracefully first: force-killing a Unity editor makes it spawn
    # UnityCrashHandler64, whose crash-report window pops on the user MINUTES
    # later. WM_CLOSE lets it exit cleanly (no crash, no popup). Survivors get
    # force-killed after a grace period, and any crash handler that still
    # appeared is swept (it belongs to THIS launch's victim - never to the
    # user's own Unity session, which pid-reuse aside is long dead).
    Get-Process -Name $procName -ErrorAction SilentlyContinue |
        Where-Object { -not $script:plainBefore.ContainsKey($_.Id) } |
        ForEach-Object { $null = $_.CloseMainWindow() }
    Start-Sleep -Seconds 5
    Get-Process -Name $procName -ErrorAction SilentlyContinue |
        Where-Object { -not $script:plainBefore.ContainsKey($_.Id) } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Log ("CLOSED {0} (plain instance)" -f $appName)
    Start-Sleep -Seconds 6
    Get-Process -Name 'UnityCrashHandler64' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
}

function Invoke-CardClick($hwndRect, $x, $y) {
    # Bring the window to the foreground first so the click cannot land on a
    # covering window; simulate a tap on ALT to bypass foreground restrictions.
    $hwnd = [IntPtr]::Zero
    $cb2 = {
        param($h, $l)
        $r2 = New-Object WinCard+RECT
        [WinCard]::GetWindowRect($h, [ref]$r2) | Out-Null
        if ($r2.L -eq $hwndRect.L -and $r2.T -eq $hwndRect.T -and $r2.R -eq $hwndRect.R -and $r2.B -eq $hwndRect.B) {
            $script:cardHwnd = $h
            return $false
        }
        return $true
    }
    $script:cardHwnd = [IntPtr]::Zero
    [WinCard]::EnumWindows($cb2, [IntPtr]::Zero) | Out-Null
    if ($script:cardHwnd -ne [IntPtr]::Zero) {
        [WinCard]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)   # ALT down
        [WinCard]::SetForegroundWindow($script:cardHwnd) | Out-Null
        [WinCard]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)   # ALT up (KEYEVENTF_KEYUP)
        Start-Sleep -Milliseconds 350
    }
    [WinCard]::SetCursorPos([int]$x, [int]$y) | Out-Null
    Start-Sleep -Milliseconds 150
    [WinCard]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)       # LEFTDOWN
    Start-Sleep -Milliseconds 60
    [WinCard]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)       # LEFTUP
}

function Invoke-UiaSignin($a) {
    # UIAutomation click path for popup apps whose card never renders in
    # debug-launched instances (Trae suppresses the GTM popup when started
    # with --remote-debugging-port, so the CDP route never sees it). UIA
    # finds the real button by name inside the USER's own window: no debug
    # port, no pixel guessing, works while the window is covered.
    # Returns 'OK' / 'ALREADY' / 'UNVERIFIED' / 'NOTFOUND'.
    try { Add-Type -AssemblyName UIAutomationClient } catch {}
    try { Add-Type -AssemblyName UIAutomationTypes } catch {}
    $acts = @($a.actions | Where-Object { $_ })
    $dones = @($a.done | Where-Object { $_ })
    if (-not $acts.Count) { return 'NOTFOUND' }

    $pidSet = @{}
    foreach ($p in (Get-Process -Name $a.process -ErrorAction SilentlyContinue)) { $pidSet[$p.Id] = $true }
    if ($pidSet.Count -eq 0) { return 'NOTFOUND' }

    # Collect visible top-level windows of the app. Callback must stay
    # lightweight (no cmdlets) or enumeration silently breaks.
    $script:uiaHwnds = @()
    $cb = {
        param($h, $l)
        $wpid = 0
        [WinCard]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
        if ($pidSet.ContainsKey([int]$wpid) -and [WinCard]::IsWindowVisible($h)) {
            $script:uiaHwnds += $h
        }
        return $true
    }
    [WinCard]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
    if ($script:uiaHwnds.Count -eq 0) { return 'NOTFOUND' }

    $btnType = [System.Windows.Automation.ControlType]::Button
    $btnCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, $btnType)

    $findHit = {
        param($wantExact, $wantLike)
        # scans every app window; returns @{ el; name } for the first button
        # whose name equals one of $wantExact, or contains one of $wantLike
        foreach ($h in $script:uiaHwnds) {
            try { $el = [System.Windows.Automation.AutomationElement]::FromHandle($h) } catch { continue }
            $btns = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
            foreach ($b in $btns) {
                $nm = ''
                try { $nm = $b.Current.Name } catch { continue }
                if (-not $nm) { continue }
                if ($wantExact -contains $nm) { return @{ el = $b; name = $nm } }
                foreach ($d in $wantLike) { if ($nm -like "*$d*") { return @{ el = $b; name = $nm } } }
            }
        }
        return $null
    }

    # Chromium apps (Doubao) build their accessibility tree LAZILY: the
    # first UIA query returns only window-chrome buttons (~14 elements) and
    # the full web tree appears a few seconds AFTER that first query
    # touched the window (12 straight NOTFOUNDs 12-20..12-31 were exactly
    # this). The signin card itself pops even later (>90s on a fresh
    # launch), so poll for uiaPollSeconds (default 16) instead of a fixed
    # handful of rounds.
    $hit = $null
    $dlUia = (Get-Date).AddSeconds([Math]::Max(16, [int]$a.uiaPollSeconds))
    while ((Get-Date) -lt $dlUia) {
        $hit = & $findHit $acts $dones
        if ($hit -and ($dones | Where-Object { $hit.name -like "*$_" })) {
            return 'ALREADY'
        }
        if ($hit) { break }
        Start-Sleep -Seconds 5
    }
    if (-not $hit) { return 'NOTFOUND' }

    Log ("UIA {0}: clicking button '{1}'" -f $a.name, $hit.name)
    try {
        ($hit.el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    } catch {
        return 'UNVERIFIED'
    }
    Start-Sleep -Seconds 4

    # verify: claim button gone (popup dismissed) or a done-state button
    $hit2 = & $findHit $acts $dones
    if (-not $hit2) { return 'OK' }
    if ($dones | Where-Object { $hit2.name -like "*$_" }) { return 'OK' }
    return 'UNVERIFIED'
}

# ──────────────────────────────────────────────
#  Panel click path (Trae credits center). The claim button does NOT live
#  in the GTM popup (suppressed for debug-launched instances AND consumed
#  by the morning launch before the user ever opens the IDE) - it sits in
#  a dropdown panel anchored under the title-bar credits entry icon and is
#  ALWAYS available on the user's own instance. UIA is useless here (Trae
#  ships with renderer accessibility fully disabled: the whole web tree
#  collapses to ~13 framework elements no matter what flags we pass), so
#  this path is screen-grab + pixel detection + coordinate click:
#    1. foreground the user's window (ALT trick, same as clickcard)
#    2. white-button visible -> panel already open, click it directly
#    3. otherwise click the green credits entry icon, wait, re-scan
#    4. click the white button, then verify via pixel diff on its region
#  Any failure returns NOTFOUND/UNVERIFIED and the stamp is NOT set, so
#  the passive watch retries later.
# ──────────────────────────────────────────────
function Find-PanelButton($rect) {
    # Scan the top-right dropdown area for the WHITE solid claim button
    # (white fill >200, dark label text). Row-level: per row merge white
    # runs across gaps <= 60 (text strokes are dark), wide rows (>=120px)
    # aggregate into blocks >= 10 rows tall. Returns screen coords + bbox.
    try { Add-Type -AssemblyName System.Drawing } catch {}
    $w = $rect.R - $rect.L; $wh = $rect.B - $rect.T
    if ($w -le 0 -or $wh -le 0) { return $null }
    $bmp = New-Object System.Drawing.Bitmap($w, $wh)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($rect.L, $rect.T, 0, 0, (New-Object System.Drawing.Size($w, $wh)))
    $g.Dispose()
    $x0 = [Math]::Max(0, $w - 620); $x1 = $w - 30
    $y0 = 150; $y1 = [Math]::Min(430, $wh - 10)
    $blocks = @(); $blk = $null
    for ($y = $y0; $y -lt $y1; $y++) {
        $xs = New-Object System.Collections.Generic.List[int]
        for ($x = $x0; $x -lt $x1; $x++) {
            $p = $bmp.GetPixel($x, $y)
            $m = [Math]::Min($p.R, [Math]::Min($p.G, $p.B))
            if ($m -gt 200) { $xs.Add($x) }
        }
        if ($xs.Count -eq 0) { $blk = $null; continue }
        $bestA = -1; $bestB = -1
        $sa = $xs[0]; $prev = $xs[0]
        for ($i = 1; $i -lt $xs.Count; $i++) {
            if ($xs[$i] - $prev -le 60) { $prev = $xs[$i] }
            else {
                if (($prev - $sa) -gt ($bestB - $bestA)) { $bestA = $sa; $bestB = $prev }
                $sa = $xs[$i]; $prev = $xs[$i]
            }
        }
        if (($prev - $sa) -gt ($bestB - $bestA)) { $bestA = $sa; $bestB = $prev }
        $bw = $bestB - $bestA + 1
        if ($bw -ge 120) {
            if ($blk -and ($y - $blk.lastY) -le 8) {
                $blk.lastY = $y; $blk.a = [Math]::Min($blk.a, $bestA); $blk.b = [Math]::Max($blk.b, $bestB); $blk.rows++
            } else {
                $blk = @{ topY = $y; lastY = $y; a = $bestA; b = $bestB; rows = 1 }
                $blocks += $blk
            }
        } else { $blk = $null }
    }
    $bmp.Dispose()
    foreach ($b2 in $blocks) {
        if ($b2.rows -ge 10) {
            return @{
                x = $rect.L + [int](($b2.a + $b2.b) / 2)
                y = $rect.T + [int](($b2.topY + $b2.lastY) / 2)
                a = $rect.L + $b2.a; b = $rect.L + $b2.b
                top = $rect.T + $b2.topY; bot = $rect.T + $b2.lastY
            }
        }
    }
    return $null
}

function Find-EntryIcon($rect) {
    # The credits entry sits in the title bar's right side: a small GREEN
    # cluster (~96x34 at y 14-48 on 2163x1350). Tiny badges (online dots)
    # are filtered out by requiring per-row green runs >= 20 px.
    try { Add-Type -AssemblyName System.Drawing } catch {}
    $w = $rect.R - $rect.L; $wh = $rect.B - $rect.T
    if ($w -le 0 -or $wh -le 0) { return $null }
    $bmp = New-Object System.Drawing.Bitmap($w, $wh)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($rect.L, $rect.T, 0, 0, (New-Object System.Drawing.Size($w, $wh)))
    $g.Dispose()
    $x0 = [Math]::Max(0, $w - 500); $x1 = $w - 60
    $y0 = 8; $y1 = [Math]::Min(70, $wh - 5)
    $n = 0; $minx = $w; $maxx = -1; $miny = $wh; $maxy = -1
    for ($y = $y0; $y -lt $y1; $y++) {
        $xs = New-Object System.Collections.Generic.List[int]
        for ($x = $x0; $x -lt $x1; $x++) {
            $p = $bmp.GetPixel($x, $y)
            if (($p.G -gt 80) -and (($p.G - $p.R) -gt 40) -and (($p.G - $p.B) -gt 30)) { $xs.Add($x) }
        }
        if ($xs.Count -eq 0) { continue }
        # merge runs across gaps <= 40, keep runs >= 20 px
        $segs = New-Object System.Collections.Generic.List[object]
        $s0 = $xs[0]; $prev = $xs[0]
        for ($i = 1; $i -lt $xs.Count; $i++) {
            if ($xs[$i] - $prev -le 40) { $prev = $xs[$i] }
            else { $segs.Add(@{ a = $s0; b = $prev }); $s0 = $xs[$i]; $prev = $xs[$i] }
        }
        $segs.Add(@{ a = $s0; b = $prev })
        foreach ($s in $segs) {
            if (($s.b - $s.a + 1) -lt 20) { continue }
            for ($x = $s.a; $x -le $s.b; $x++) {
                $n++
                if ($x -lt $minx) { $minx = $x }; if ($x -gt $maxx) { $maxx = $x }
                if ($y -lt $miny) { $miny = $y }; if ($y -gt $maxy) { $maxy = $y }
            }
        }
    }
    $bmp.Dispose()
    if ($n -lt 60 -or $maxx -lt 0) { return $null }
    if (($maxx - $minx) -lt 40) { return $null }
    return @{
        x = $rect.L + [int](($minx + $maxx) / 2)
        y = $rect.T + [int](($miny + $maxy) / 2)
    }
}

function Invoke-PanelSignin($a) {
    # Returns 'OK' / 'UNVERIFIED' / 'NOTFOUND'.
    if (-not ('WinCard' -as [type])) { return 'NOTFOUND' }
    [WinCard]::SetProcessDPIAware() | Out-Null
    $script:panelBest = 0; $script:panelRect = $null; $script:panelHwnd = [IntPtr]::Zero
    $script:panelPids = @{}
    foreach ($p in (Get-Process -Name $a.process -ErrorAction SilentlyContinue)) { $script:panelPids[$p.Id] = $true }
    if ($script:panelPids.Count -eq 0) { return 'NOTFOUND' }
    $script:panelTitle = if ($a.winTitle) { $a.winTitle } else { $a.process }
    # lightweight callback only (no cmdlets) or enumeration silently breaks
    $cb = {
        param($h, $l)
        if ([WinCard]::IsWindowVisible($h)) {
            $wpid = 0
            [WinCard]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
            if ($script:panelPids.ContainsKey([int]$wpid)) {
                $t = New-Object System.Text.StringBuilder 256
                [WinCard]::GetWindowText($h, $t, 256) | Out-Null
                if ($t.ToString() -match $script:panelTitle) {
                    $r = New-Object WinCard+RECT
                    [WinCard]::GetWindowRect($h, [ref]$r) | Out-Null
                    $area = ($r.R - $r.L) * ($r.B - $r.T)
                    if (($r.R - $r.L) -ge 600 -and ($r.B - $r.T) -ge 400 -and $area -gt $script:panelBest) {
                        $script:panelBest = $area
                        $script:panelRect = @{ L = $r.L; T = $r.T; R = $r.R; B = $r.B }
                        $script:panelHwnd = $h
                    }
                }
            }
        }
        return $true
    }
    [WinCard]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
    if (-not $script:panelRect) {
        Log ("PANEL {0}: main window (title ~{1}) not found among visible top windows" -f $a.name, $script:panelTitle)
        return 'NOTFOUND'
    }
    if ([WinCard]::IsIconic($script:panelHwnd)) {
        Log ("PANEL {0}: main window is minimized, skipping" -f $a.name)
        return 'NOTFOUND'
    }

    # foreground via the ALT trick (bypasses focus restrictions; doing it
    # BEFORE any panel interaction means a dropdown never loses focus to us)
    [WinCard]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
    [WinCard]::SetForegroundWindow($script:panelHwnd) | Out-Null
    [WinCard]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 800

    $rect = $script:panelRect
    $btn = Find-PanelButton $rect
    if (-not $btn) {
        $icon = Find-EntryIcon $rect
        if ($icon) {
            Log ("PANEL {0}: opening credits entry at ({1},{2})" -f $a.name, $icon.x, $icon.y)
            [WinCard]::SetCursorPos([int]$icon.x, [int]$icon.y) | Out-Null
            Start-Sleep -Milliseconds 150
            [WinCard]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 60
            [WinCard]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 2500
            $btn = Find-PanelButton $rect
            if (-not $btn) {
                Log ("PANEL {0}: entry clicked but no white claim button appeared" -f $a.name)
            }
        } else {
            Log ("PANEL {0}: no white button and no green entry icon (window covered or foreground refused)" -f $a.name)
        }
    }
    if (-not $btn) { return 'NOTFOUND' }
    Log ("PANEL {0}: white claim button at ({1},{2})" -f $a.name, $btn.x, $btn.y)

    # remember pre-click pixels of the button region for the diff check
    try { Add-Type -AssemblyName System.Drawing } catch {}
    $rw = $btn.b - $btn.a; $rh = $btn.bot - $btn.top
    if ($rw -le 0 -or $rh -le 0) { return 'NOTFOUND' }
    $pre = New-Object System.Drawing.Bitmap($rw, $rh)
    $gpre = [System.Drawing.Graphics]::FromImage($pre)
    $gpre.CopyFromScreen($btn.a, $btn.top, 0, 0, (New-Object System.Drawing.Size($rw, $rh)))
    $gpre.Dispose()

    [WinCard]::SetCursorPos([int]$btn.x, [int]$btn.y) | Out-Null
    Start-Sleep -Milliseconds 150
    [WinCard]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 60
    [WinCard]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Seconds 4

    $post = New-Object System.Drawing.Bitmap($rw, $rh)
    $gpost = [System.Drawing.Graphics]::FromImage($post)
    $gpost.CopyFromScreen($btn.a, $btn.top, 0, 0, (New-Object System.Drawing.Size($rw, $rh)))
    $gpost.Dispose()
    $changed = 0; $total = 0
    for ($yy = 0; $yy -lt $rh; $yy += 3) {
        for ($xx = 0; $xx -lt $rw; $xx += 3) {
            $pa = $pre.GetPixel($xx, $yy); $pb = $post.GetPixel($xx, $yy)
            $total++
            $d = [Math]::Abs($pa.R - $pb.R) + [Math]::Abs($pa.G - $pb.G) + [Math]::Abs($pa.B - $pb.B)
            if ($d -gt 60) { $changed++ }
        }
    }
    $pre.Dispose(); $post.Dispose()
    $btn2 = Find-PanelButton $rect
    if (-not $btn2) {
        Log ("PANEL {0}: button gone after click" -f $a.name)
        return 'OK'
    }
    $ratio = if ($total -gt 0) { $changed / $total } else { 0 }
    Log ("PANEL {0}: post-click diff ratio={1:P1}" -f $a.name, $ratio)
    if ($ratio -gt 0.12) { return 'OK' }
    return 'UNVERIFIED'
}

foreach ($a in $Cfg.apps) {
    if ($Only -and $a.name -ne $Only) { continue }

    $safe = ($a.name -replace '[\\/:*?"<>|\s]', '_')
    $appStamp = Join-Path $LogDir ("lastrun_{0}.txt" -f $safe)

    # Pending re-check: "PENDING <date> <n>" means a NOTFOUND conclusion was
    # recorded today for an app with notfoundRecheck configured, with n of
    # those re-checks already spent. The watch task relaunches such apps
    # (bounded by notfoundRecheck) instead of locking the day as handled.
    $pending = 0
    if (Test-Path $appStamp) {
        $lastRaw = (Get-Content $appStamp -Raw -ErrorAction SilentlyContinue).Trim()
        if ($lastRaw -match '^PENDING (\d{4}-\d{2}-\d{2}) (\d+)$' -and $Matches[1] -eq $Today) {
            $pending = [int]$Matches[2]
        }
    }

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

    # ── API path (Trae credits): claim via the official HTTP API using the
    #    local login envelope decrypted by trae_api.js. Needs no GUI, no
    #    window and no running process at all (works in passive watch, works
    #    while minimized) and checked_in from the server is the authoritative
    #    state. OK/ALREADY locks the day; BUSY retries on the next watch run;
    #    NOAUTH/NOLOGIN/ERROR fall through to the GUI fallback channels
    #    (panel) so a bad token never falsely locks the day. Token refresh
    #    self-heals: opening Trae once rewrites storage.json. ──
    if ($a.api) {
        $apiJs = Join-Path $Root 'trae_api.js'
        if (Test-Path $apiJs) {
            Log ("API {0}: claiming via HTTP (no GUI needed)" -f $a.name)
            $apiOut = (& $Node $apiJs auto 2>&1 | Out-String).Trim()
            $apiLines = @($apiOut -split "`r?`n" | Where-Object { $_.Trim() })
            foreach ($aln in $apiLines) { Log ("API {0}: {1}" -f $a.name, $aln.Trim()) }
            $apiLine = if ($apiLines.Count) { $apiLines[-1].Trim() } else { '' }
            if ($apiLine -match '^(OK|ALREADY)$') {
                Log ("RESULT {0}: {1} [api]" -f $a.name, $apiLine)
                $results += ($a.name + ": " + $apiLine + " [api]")
                if (-not $Only) {
                    Set-Content -Path $appStamp -Value $Today -Encoding UTF8
                    Log ("stamp {0}: {1} recorded" -f $a.name, $Today)
                }
                continue
            }
            if ($apiLine -match '^BUSY') {
                # server rate-limited (9074): do not lock the day, the watch
                # task retries every 10 min; the GUI path would hit the same
                # server-side limit, so no point falling through
                Log ("RESULT {0}: BUSY [api] (rate limited, will re-check)" -f $a.name)
                $results += ($a.name + ": BUSY [api]")
                continue
            }
            # NOAUTH / NOLOGIN / ERROR - let the panel path try (the user's
            # GUI session may still work when the token envelope is stale)
            Log ("API {0}: non-terminal verdict '{1}', falling back to GUI channels" -f $a.name, $apiLine)
        } else {
            Log ("API {0}: trae_api.js missing, using GUI channels" -f $a.name)
        }
    }

    # ── Passive watch mode: never launch anything, EXCEPT apps parked in the
    #    pending NOTFOUND re-check state (bounded by their notfoundRecheck). ──
    if ($Passive -and $procs.Count -eq 0) {
        if ($pending -gt 0 -and -not ($a.clickcard -or $a.uia -or $a.panel)) {
            Log ("RECHECK {0}: pending notfound re-check, launching" -f $a.name)
        } else {
            Log ("SKIP {0}: passive watch, app not running" -f $a.name)
            continue
        }
    }

    # ── Card/panel/UIA apps only render their card or popup in a NORMALLY
    #    launched instance: debug ones get it suppressed (Tuanjie card, Trae
    #    and Doubao popups - nine straight NOTFOUNDs 12-12..12-20 proved it).
    #    So when the app is not running we launch it PLAIN (no debug port)
    #    and let the pixel/UIA/panel click paths take over on the very
    #    instance that actually shows the UI, closing it afterwards. ──
    if (($a.clickcard -or $a.uia -or $a.panel) -and $procs.Count -eq 0) {
        # never pop windows over a fullscreen app (game/video): a foreground
        # window covering the whole screen means the user is busy - skip
        # without stamping so a later, quieter trigger retries
        $sw0 = [WinCard]::GetSystemMetrics(0); $sh0 = [WinCard]::GetSystemMetrics(1)
        $fg = [WinCard]::GetForegroundWindow()
        if ($fg -ne [IntPtr]::Zero) {
            $fr = New-Object WinCard+RECT
            [WinCard]::GetWindowRect($fg, [ref]$fr) | Out-Null
            if (($fr.R - $fr.L) -ge $sw0 -and ($fr.B - $fr.T) -ge $sh0) {
                Log ("SKIP {0}: fullscreen app in foreground, plain launch deferred" -f $a.name)
                $results += ("SKIP  " + $a.name + " (fullscreen)")
                continue
            }
        }
        if (-not $a.launchPlain) {
            Log ("SKIP {0}: not running - card/panel/uia apps are only handled on the user's own instance" -f $a.name)
            $results += ("SKIP  " + $a.name + " (not running)")
            continue
        }
        if (-not (Test-Path $a.exe)) {
            Log ("FAIL {0}: exe not found {1}" -f $a.name, $a.exe)
            $results += ("FAIL  " + $a.name + " (exe missing)")
            continue
        }
        # remember which pids existed BEFORE the launch: some apps keep
        # resident processes we must never kill (Trae's float window
        # 智能模型路由服务 is one of them), and some plain launches never
        # produce a main window (Trae's launch request is swallowed by the
        # resident service) - the pid diff is the only safe kill set.
        $script:plainBefore = @{}
        foreach ($pp in (Get-Process -Name $a.process -ErrorAction SilentlyContinue)) { $script:plainBefore[$pp.Id] = $true }
        $wd = Split-Path -Parent $a.exe
        if ($wd) { Start-Process -FilePath $a.exe -WorkingDirectory $wd -ErrorAction SilentlyContinue | Out-Null }
        else { Start-Process -FilePath $a.exe -ErrorAction SilentlyContinue | Out-Null }
        $started = $true
        Log ("START {0} (plain launch, no debug port)" -f $a.name)
        $dl0 = (Get-Date).AddSeconds([Math]::Max(10, [int]$a.waitSeconds))
        while ((Get-Date) -lt $dl0) {
            Start-Sleep -Seconds 3
            $procs = @(Get-Process -Name $a.process -ErrorAction SilentlyContinue)
            if ($procs.Count -gt 0) { break }
        }
        if ($procs.Count -eq 0) {
            Log ("FAIL {0}: plain launch produced no process" -f $a.name)
            $results += ("FAIL  " + $a.name + " (no process)")
            continue
        }
        Start-Sleep -Seconds 10   # give the main window a moment to render
    }

    # ── Coordinate-click path: the user's own instance is running (no debug
    #    port). Find the card button by pixel color and click it. ──
    if ($a.clickcard -and $procs.Count -gt 0 -and -not (Test-CdpPort $port)) {
        # the card may take a while to appear on a freshly plain-launched
        # instance - poll for window + green button instead of a single shot
        $rect = $null; $btn = $null
        $dlC = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $dlC) {
            $rect = Get-CardWindowRect $a.process
            $btn = if ($rect) { Find-GreenButton $rect } else { $null }
            if ($btn) { break }
            Start-Sleep -Seconds 6
        }
        if ($btn) {
            Log ("CARD {0}: green button found at ({1},{2}) run={3}px" -f $a.name, $btn.x, $btn.y, $btn.w)
            Invoke-CardClick $rect $btn.x $btn.y
            Start-Sleep -Seconds 4
            $btn2 = Find-GreenButton $rect
            if ($btn2) {
                # a click can be swallowed while the window is still coming
                # up - retry once before declaring UNVERIFIED
                Log ("CARD {0}: button still there, clicking again" -f $a.name)
                Invoke-CardClick $rect $btn2.x $btn2.y
                Start-Sleep -Seconds 4
                $btn2 = Find-GreenButton $rect
            }
            if (-not $btn2) {
                Log ("RESULT {0}: OK clicked signin card (button gone)" -f $a.name)
                $results += ($a.name + ": OK [card]")
                if (-not $Only) {
                    Set-Content -Path $appStamp -Value $Today -Encoding UTF8
                    Log ("stamp {0}: {1} recorded" -f $a.name, $Today)
                }
            } else {
                Log ("RESULT {0}: CLICKED [card] UNVERIFIED (button still there)" -f $a.name)
                $results += ($a.name + ": UNVERIFIED [card]")
                Log ("stamp {0}: NOT set, a later trigger will retry" -f $a.name)
            }
        } else {
            if (-not $rect) {
                Log ("RESULT {0}: NOTFOUND (main window not open - the card only exists while the user's window is up)" -f $a.name)
            } else {
                Log ("RESULT {0}: NOTFOUND (no green signin button in card area)" -f $a.name)
            }
            $results += ($a.name + ": NOTFOUND [card]")
            # No stamp: the card only appears in user-launched instances, so a
            # later trigger (logon / 10:05) should re-check instead of locking
            # the day as handled.
            Log ("stamp {0}: NOT set (clickcard app, will re-check)" -f $a.name)
        }
        if ($started -and -not $a.keepRunning) { Close-PlainInstance $a.process $a.name }
        continue
    }

    # ── UIA click path: popup apps whose card never renders in debug
    #    instances (Trae). Clicks the real button inside the user's own
    #    running window, no debug port involved. ──
    if ($a.uia -and $procs.Count -gt 0 -and -not (Test-CdpPort $port)) {
        $uiaVerdict = 'NOTFOUND'
        for ($ui = 0; $ui -lt 3; $ui++) {
            $uiaVerdict = Invoke-UiaSignin $a
            if ($uiaVerdict -ne 'NOTFOUND') { break }
            Start-Sleep -Seconds 10
        }
        Log ("RESULT {0}: {1} [uia]" -f $a.name, $uiaVerdict)
        $results += ($a.name + ": " + $uiaVerdict + " [uia]")
        if (($uiaVerdict -eq 'OK' -or $uiaVerdict -eq 'ALREADY') -and -not $Only) {
            Set-Content -Path $appStamp -Value $Today -Encoding UTF8
            Log ("stamp {0}: {1} recorded" -f $a.name, $Today)
        } else {
            Log ("stamp {0}: NOT set (uia, will re-check)" -f $a.name)
        }
        if ($started -and -not $a.keepRunning) { Close-PlainInstance $a.process $a.name }
        continue
    }

    # ── Panel click path (Trae credits center): the claim button is always
    #    present in the dropdown panel on the user's own instance - no GTM
    #    popup needed, no debug port involved. ──
    if ($a.panel -and $procs.Count -gt 0 -and -not (Test-CdpPort $port)) {
        $panelVerdict = 'NOTFOUND'
        for ($pi = 0; $pi -lt 3; $pi++) {
            $panelVerdict = Invoke-PanelSignin $a
            if ($panelVerdict -ne 'NOTFOUND') { break }
            Start-Sleep -Seconds 8
        }
        Log ("RESULT {0}: {1} [panel]" -f $a.name, $panelVerdict)
        $results += ($a.name + ": " + $panelVerdict + " [panel]")
        if (($panelVerdict -eq 'OK' -or $panelVerdict -eq 'ALREADY') -and -not $Only) {
            Set-Content -Path $appStamp -Value $Today -Encoding UTF8
            Log ("stamp {0}: {1} recorded" -f $a.name, $Today)
        } else {
            Log ("stamp {0}: NOT set (panel, will re-check)" -f $a.name)
        }
        if ($started -and -not $a.keepRunning) { Close-PlainInstance $a.process $a.name }
        continue
    }

    if ($procs.Count -gt 0) {
        if (-not (Test-CdpPort $port)) {
            if ($Passive) {
                Log ("SKIP {0}: passive watch, app running without debug port (not a clickcard app)" -f $a.name)
                $results += ("SKIP  " + $a.name + " (passive, no debug port)")
                continue
            }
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
        # spawned WebView2 child inherits it. WorkingDirectory is REQUIRED:
        # without it Tuanjie only starts the pet windows and never opens the
        # main window (where the signin card lives).
        if ($a.webview2) { $env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS = "--remote-debugging-port={0}" -f $port }
        $wd = Split-Path -Parent $a.exe
        if ($wd) { Start-Process -FilePath $a.exe -ArgumentList ("--remote-debugging-port={0}" -f $port) -WorkingDirectory $wd -ErrorAction SilentlyContinue | Out-Null }
        else { Start-Process -FilePath $a.exe -ArgumentList ("--remote-debugging-port={0}" -f $port) -ErrorAction SilentlyContinue | Out-Null }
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
        # a re-run to verify the claim landed). NOTFOUND for apps with
        # notfoundRecheck first goes to PENDING so the watch task relaunches
        # them later the same day (popup may show up late, e.g. slow network
        # after boot) before the day is locked as handled.
        if (-not $Only) {
            $isNF = $out -match 'NOTFOUND'
            # NOTFOUND locks the day only for apps whose popup reliably shows
            # in tool-launched instances. clickcard/uia apps render their card
            # only in user-opened windows, so their NOTFOUND must not stamp.
            $concl = ($out -match '\bOK\b|ALREADY') -or ($isNF -and (-not $a.clickcard) -and (-not $a.uia) -and (-not $a.panel))
            if ($concl) {
                $maxRe = 0
                if ($a.notfoundRecheck) { $maxRe = [int]$a.notfoundRecheck }
                if ($isNF -and $maxRe -gt 0 -and $pending -lt $maxRe) {
                    Set-Content -Path $appStamp -Value ("PENDING {0} {1}" -f $Today, ($pending + 1)) -Encoding UTF8
                    Log ("stamp {0}: PENDING {1}/{2} recorded (will re-check today)" -f $a.name, ($pending + 1), $maxRe)
                } else {
                    Set-Content -Path $appStamp -Value $Today -Encoding UTF8
                    Log ("stamp {0}: {1} recorded" -f $a.name, $Today)
                }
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
if ($LockStream) { $LockStream.Dispose() }
