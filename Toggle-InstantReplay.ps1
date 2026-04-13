#Requires -Version 5.1
<#
.SYNOPSIS
  Toggles AMD Software "Instant Replay" via UI Automation (no official AMD API).

.DESCRIPTION
  Launches or focuses AMD Software: Adrenalin Edition, opens Record & Stream (top bar),
  then the Settings sub-tab in the second row (Record / Live Stream / ... / Settings),
  then flips the Instant Replay switch. Adrenalin exposes these as Buttons, not TabItems.

.PARAMETER LaunchExe
  Full path to RadeonSoftware.exe or cnext.exe if not in default locations.

.PARAMETER NoLaunch
  Do not start AMD Software if it is not running.

.PARAMETER TimeoutSec
  Seconds to wait for the main window after launch.

.PARAMETER DumpTree
  After navigating to Record & Stream -> Settings, prints ControlType | Name (useful debug).

.PARAMETER DelayAfterTopTabMs
  Pause after clicking the top "Record & Stream" tab so the sub-tab row can render (default 600).

.PARAMETER DelayAfterSettingsMs
  Pause after clicking the "Settings" sub-tab (Record/Live Stream row) before searching for the toggle (default 350).

.EXAMPLE
  powershell.exe -ExecutionPolicy Bypass -File "C:\Users\Admin\Desktop\Hacks\Toggle-InstantReplay.ps1" -DumpTree -Verbose

Desktop shortcut Target:
  powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Users\Admin\Desktop\Hacks\Toggle-InstantReplay.ps1"
#>
[CmdletBinding()]
param(
    [string] $LaunchExe,
    [switch] $NoLaunch,
    [int] $TimeoutSec = 45,
    [switch] $DumpTree,
    [ValidateRange(0, 10000)]
    [int] $DelayAfterTopTabMs = 600,
    [ValidateRange(0, 10000)]
    [int] $DelayAfterSettingsMs = 350
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class NativeWin {
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public const int SW_RESTORE = 9;
    public const int SW_SHOW = 5;
}

public static class AmdAdrenalinWin {
    private delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    private static string GetTitle(IntPtr hWnd) {
        var sb = new StringBuilder(2048);
        if (GetWindowText(hWnd, sb, 2048) <= 0) return "";
        return sb.ToString();
    }

    private static bool IsExcludedOverlay(string t) {
        if (string.IsNullOrWhiteSpace(t)) return true;
        var x = t.ToLowerInvariant();
        if (x.Contains("dvr overlay")) return true;
        if (x.Contains("amd dvr") && x.Contains("overlay")) return true;
        if (x.Contains("in-game overlay") || x.Contains("in game overlay")) return true;
        if (x == "amd dvr" || x.StartsWith("amd dvr ")) return true;
        return false;
    }

    private static int ScoreTitle(string t) {
        int s = 0;
        var x = t.ToLowerInvariant();
        if (x.Contains("adrenalin")) s += 200;
        if (x.Contains("amd software")) s += 150;
        if (x.Contains("radeon software")) s += 120;
        s += Math.Min(t.Length, 300) / 5;
        return s;
    }

    /// <summary>Returns HWND and title for the best Adrenalin main window for this PID (skips DVR/overlay HWNDs).</summary>
    public static Tuple<IntPtr, string> PickBestForProcess(uint pid) {
        IntPtr bestHwnd = IntPtr.Zero;
        int bestScore = -1;
        long bestArea = -1;
        string bestTitle = "";

        EnumWindows((hWnd, extra) => {
            uint wp;
            GetWindowThreadProcessId(hWnd, out wp);
            if (wp != pid || !IsWindowVisible(hWnd)) return true;
            string title = GetTitle(hWnd);
            if (string.IsNullOrWhiteSpace(title)) return true;
            if (IsExcludedOverlay(title)) return true;

            int sc = ScoreTitle(title);
            RECT r;
            long area = 0;
            if (GetWindowRect(hWnd, out r))
                area = (long)(r.Right - r.Left) * (r.Bottom - r.Top);

            if (sc > bestScore || (sc == bestScore && area > bestArea)) {
                bestScore = sc;
                bestArea = area;
                bestHwnd = hWnd;
                bestTitle = title;
            }
            return true;
        }, IntPtr.Zero);

        if (bestHwnd == IntPtr.Zero) return Tuple.Create(IntPtr.Zero, "");
        return Tuple.Create(bestHwnd, bestTitle);
    }
}
"@

$defaultLaunchPaths = @(
    "${env:ProgramFiles}\AMD\CNext\CNext\RadeonSoftware.exe",
    "${env:ProgramFiles}\AMD\CNext\CNext\cnext.exe",
    "${env:ProgramFiles(x86)}\AMD\CNext\CNext\RadeonSoftware.exe",
    "${env:ProgramFiles(x86)}\AMD\CNext\CNext\cnext.exe"
)

function Resolve-LaunchPath {
    if ($LaunchExe -and (Test-Path -LiteralPath $LaunchExe)) { return (Resolve-Path -LiteralPath $LaunchExe).Path }
    foreach ($p in $defaultLaunchPaths) {
        if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path }
    }
    return $null
}

function Get-AmdMainWindowElement {
    param([int] $TimeoutSec)
    $amdNames = @('cnext', 'RadeonSoftware', 'radeonsoftware', 'AMDRSSrcExt')
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $procs = @()
        foreach ($n in $amdNames) {
            $procs += Get-Process -Name $n -ErrorAction SilentlyContinue
        }
        $procs = $procs | Sort-Object -Property Id -Unique

        foreach ($proc in $procs) {
            try {
                $pair = [AmdAdrenalinWin]::PickBestForProcess([uint32]$proc.Id)
                $hwnd = $pair.Item1
                $wtitle = $pair.Item2
                if ($hwnd -eq [IntPtr]::Zero -or [string]::IsNullOrWhiteSpace($wtitle)) { continue }

                [void][NativeWin]::ShowWindow($hwnd, [NativeWin]::SW_RESTORE)
                [void][NativeWin]::ShowWindow($hwnd, [NativeWin]::SW_SHOW)
                [void][NativeWin]::SetForegroundWindow($hwnd)
                $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
                if ($null -eq $root) { continue }

                return @{
                    Element     = $root
                    Process     = $proc
                    Hwnd        = $hwnd
                    WindowTitle = $wtitle
                }
            } catch { }
        }
        Start-Sleep -Milliseconds 400
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Get-Descendants {
    param([System.Windows.Automation.AutomationElement] $Root)
    $trueCond = [System.Windows.Automation.Condition]::TrueCondition
    return $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $trueCond)
}

function Test-IsNavClickableType {
    param([System.Windows.Automation.AutomationElement] $El)
    $t = $El.Current.ControlType
    return (
        $t -eq [System.Windows.Automation.ControlType]::Button -or
        $t -eq [System.Windows.Automation.ControlType]::TabItem -or
        $t -eq [System.Windows.Automation.ControlType]::ListItem -or
        $t -eq [System.Windows.Automation.ControlType]::Custom
    )
}

function Find-NavItemByExactName {
    param(
        [System.Windows.Automation.AutomationElement] $Root,
        [string] $Name,
        $AllElements = $null
    )
    if ($null -eq $AllElements) {
        $AllElements = @(Get-Descendants -Root $Root)
    }
    $escaped = [regex]::Escape($Name)
    $rx = [regex]::new('^\s*' + $escaped + '\s*$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    foreach ($el in $AllElements) {
        if (-not (Test-IsNavClickableType -El $el)) { continue }
        if ($rx.IsMatch($el.Current.Name)) { return $el }
    }
    return $null
}

function Find-TopNavRecordStream {
    param(
        [System.Windows.Automation.AutomationElement] $Root,
        $AllElements = $null
    )
    $patterns = @('Record & Stream', 'Recording & Streaming', 'Recording and Streaming')
    if ($null -eq $AllElements) {
        $AllElements = @(Get-Descendants -Root $Root)
    }
    $candidates = @()
    foreach ($pattern in $patterns) {
        $rx = [regex]::new([regex]::Escape($pattern), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        foreach ($el in $AllElements) {
            $name = $el.Current.Name
            if ([string]::IsNullOrEmpty($name)) { continue }
            if (-not $rx.IsMatch($name)) { continue }
            if (-not (Test-IsNavClickableType -El $el)) { continue }
            $candidates += $el
        }
        if ($candidates.Count -gt 0) { break }
    }
    if ($candidates.Count -eq 0) { return $null }
    $order = @(
        [System.Windows.Automation.ControlType]::Button,
        [System.Windows.Automation.ControlType]::TabItem,
        [System.Windows.Automation.ControlType]::ListItem,
        [System.Windows.Automation.ControlType]::Custom
    )
    foreach ($ct in $order) {
        $hit = $candidates | Where-Object { $_.Current.ControlType -eq $ct } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    return $candidates[0]
}

function Invoke-NavSelect {
    param([System.Windows.Automation.AutomationElement] $El)
    $sel = $null
    try { $sel = $El.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern) } catch { }
    if ($sel) {
        $sel.Select()
        return $true
    }
    return (Invoke-ElementAction -El $El)
}

function Select-SubTabSettingsViaSiblingOf {
    param(
        [System.Windows.Automation.AutomationElement] $Root,
        [string] $AnchorTabName,
        [string] $TargetTabName,
        $AllElements = $null
    )
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    $anchor = Find-NavItemByExactName -Root $Root -Name $AnchorTabName -AllElements $AllElements
    if (-not $anchor) { return $false }
    $parent = $walker.GetParent($anchor)
    if (-not $parent) { return $false }
    $escaped = [regex]::Escape($TargetTabName)
    $rx = [regex]::new('^\s*' + $escaped + '\s*$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $child = $walker.GetFirstChild($parent)
    $guard = 0
    while ($child -ne $null -and $guard -lt 64) {
        if ($rx.IsMatch($child.Current.Name)) {
            if (Test-IsNavClickableType -El $child) {
                return (Invoke-NavSelect -El $child)
            }
            $par = $walker.GetParent($child)
            if ($par -and (Test-IsNavClickableType -El $par)) {
                return (Invoke-NavSelect -El $par)
            }
        }
        $child = $walker.GetNextSibling($child)
        $guard++
    }
    return $false
}

function Try-SelectSettingsInRecordStreamStrip {
    param(
        [System.Windows.Automation.AutomationElement] $Root,
        $AllElements = $null
    )
    # Prefer sibling walk from sub-tab "Record" (second row).
    if (Select-SubTabSettingsViaSiblingOf -Root $Root -AnchorTabName 'Record' -TargetTabName 'Settings' -AllElements $AllElements) {
        return $true
    }
    # Same strip may be reached from another visible sub-tab label.
    foreach ($anchor in @('Live Stream', 'Scene Editor', 'Media')) {
        if (Select-SubTabSettingsViaSiblingOf -Root $Root -AnchorTabName $anchor -TargetTabName 'Settings' -AllElements $AllElements) {
            return $true
        }
    }
    return $false
}

function Invoke-ElementAction {
    param([System.Windows.Automation.AutomationElement] $El)
    try {
        $toggle = $El.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        if ($toggle) {
            $toggle.Toggle()
            return $true
        }
    } catch { }
    try {
        $invoke = $El.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        if ($invoke) {
            $invoke.Invoke()
            return $true
        }
    } catch { }
    return $false
}

function Test-IsInstantReplayMasterName {
    param([string] $Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name -notmatch 'Instant\s*Replay') { return $false }
    if ($Name -match 'Duration|Buffer|Slider|dropdown|MB|GIF|In-Game\s*Replay') { return $false }
    return $true
}

function Find-ToggleNearInstantReplay {
    param([System.Windows.Automation.AutomationElement] $Root)
    $all = Get-Descendants -Root $Root

    # Adrenalin 26.x: master switch is ControlType.CheckBox | Instant Replay (TogglePattern).
    foreach ($el in $all) {
        if ($el.Current.ControlType -ne [System.Windows.Automation.ControlType]::CheckBox) { continue }
        if (-not (Test-IsInstantReplayMasterName -Name $el.Current.Name)) { continue }
        try {
            $t = $el.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($t) {
                $t.Toggle()
                return $el
            }
        } catch { }
        if (Invoke-ElementAction -El $el) { return $el }
    }

    foreach ($el in $all) {
        if (-not (Test-IsInstantReplayMasterName -Name $el.Current.Name)) { continue }
        try {
            $t = $el.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($t) {
                $t.Toggle()
                return $el
            }
        } catch { }
    }

    foreach ($el in $all) {
        if (-not (Test-IsInstantReplayMasterName -Name $el.Current.Name)) { continue }
        if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Text) { continue }
        if (Invoke-ElementAction -El $el) { return $el }
    }

    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    foreach ($el in $all) {
        if (-not (Test-IsInstantReplayMasterName -Name $el.Current.Name)) { continue }
        $child = $walker.GetFirstChild($el)
        $guard = 0
        while ($child -ne $null -and $guard -lt 32) {
            try {
                $t = $child.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
                if ($t) {
                    $t.Toggle()
                    return $child
                }
            } catch { }
            if (Invoke-ElementAction -El $child) { return $child }
            $child = $walker.GetNextSibling($child)
            $guard++
        }
    }
    return $null
}

function Show-DumpTree {
    param([System.Windows.Automation.AutomationElement] $Root)
    $all = Get-Descendants -Root $Root
    foreach ($el in $all) {
        $n = $el.Current.Name
        if ([string]::IsNullOrEmpty($n)) { continue }
        $ct = $el.Current.ControlType.ProgrammaticName
        Write-Host ("{0} | {1}" -f $ct, $n)
    }
}

function Refresh-Root {
    param($Win)
    $h = $Win.Hwnd
    if (-not $h -or $h -eq [IntPtr]::Zero) {
        $h = $Win.Process.MainWindowHandle
    }
    return [System.Windows.Automation.AutomationElement]::FromHandle($h)
}

# --- main ---
$launchPath = Resolve-LaunchPath
if (-not $NoLaunch -and $launchPath) {
    Write-Verbose "Launching: $launchPath"
    Start-Process -FilePath $launchPath
} elseif (-not $NoLaunch -and -not $launchPath) {
    Write-Warning "AMD launcher not found in default paths. Open AMD Software manually or pass -LaunchExe."
}

$win = Get-AmdMainWindowElement -TimeoutSec $TimeoutSec
if (-not $win) {
    throw "Could not find AMD Software main window. Is it installed? Try opening it once manually, or use -LaunchExe."
}

$root = $win.Element
Write-Verbose ("Using window: {0} (pid {1}, hwnd {2})" -f $win.WindowTitle, $win.Process.Id, $win.Hwnd)

# One full UIA tree walk per UI state — avoids 3–5s delays from repeated FindAll(Descendants) per nav step.
$allUi = @(Get-Descendants -Root $root)
$nav = Find-TopNavRecordStream -Root $root -AllElements $allUi
if ($nav) {
    Write-Verbose ("Top bar: {0} ({1})" -f $nav.Current.Name, $nav.Current.ControlType.ProgrammaticName)
    if (-not (Invoke-NavSelect -El $nav)) {
        Write-Verbose "Top bar tab could not be activated; continuing."
    }
    Start-Sleep -Milliseconds $DelayAfterTopTabMs
    $root = Refresh-Root -Win $win
    $allUi = @(Get-Descendants -Root $root)
} else {
    Write-Verbose "Record & Stream top bar control not found."
}

$openedSettings = Try-SelectSettingsInRecordStreamStrip -Root $root -AllElements $allUi
if ($openedSettings) {
    Write-Verbose "Activated Settings sub-tab under Record & Stream."
    Start-Sleep -Milliseconds $DelayAfterSettingsMs
    $root = Refresh-Root -Win $win
} else {
    Write-Warning "Could not find Record & Stream sub-tab row (Record/Live Stream/.../Settings). Is Record & Stream selected?"
}

if ($DumpTree) {
    Write-Host "--- DumpTree (after navigation) ---"
    Show-DumpTree -Root $root
    return
}

if (-not $openedSettings) {
    throw "Did not reach Record & Stream -> Settings. Run with -DumpTree -Verbose and confirm a second row contains Record, Live Stream, ... Settings."
}

$toggled = Find-ToggleNearInstantReplay -Root $root
if (-not $toggled) {
    Write-Host "Instant Replay toggle not found on Settings page. Run with -DumpTree -Verbose."
    throw "Toggle control not found (UI may have changed)."
}

Write-Verbose "Instant Replay toggle invoked."
Write-Host "OK: Instant Replay toggle sent."
