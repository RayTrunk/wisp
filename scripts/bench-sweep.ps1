# The -Sweep part of scripts\bench.ps1, which dot-sources this file after its
# shared helpers. Run scripts\bench.ps1 -Sweep, not this file.

if (-not $bin) { throw 'Run scripts\bench.ps1 -Sweep instead.' }

Add-Type @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class SweepNative {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int Size; public RECT Monitor, Work; public int Flags; }
    public class Screen { public RECT Bounds, Work; public int Dpi; public bool Primary; }
    [DllImport("user32.dll")] static extern IntPtr SetProcessDpiAwarenessContext(IntPtr v);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr v);
    // Physical pixels on every screen, like Wisp.
    public static void Aware() {
        SetProcessDpiAwarenessContext(new IntPtr(-4));
        SetThreadDpiAwarenessContext(new IntPtr(-4));
    }
    delegate bool MonitorProc(IntPtr m, IntPtr dc, ref RECT r, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr dc, IntPtr clip, MonitorProc f, IntPtr l);
    [DllImport("user32.dll")] static extern bool GetMonitorInfoW(IntPtr m, ref MONITORINFO i);
    [DllImport("shcore.dll")] static extern int GetDpiForMonitor(IntPtr m, int type, out uint x, out uint y);
    public static List<Screen> Screens() {
        var list = new List<Screen>();
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr m, IntPtr dc, ref RECT r, IntPtr l) => {
            var info = new MONITORINFO(); info.Size = Marshal.SizeOf(info);
            GetMonitorInfoW(m, ref info);
            uint x, y; GetDpiForMonitor(m, 0, out x, out y);
            list.Add(new Screen { Bounds = info.Monitor, Work = info.Work, Dpi = (int)x, Primary = (info.Flags & 1) == 1 });
            return true;
        }, IntPtr.Zero);
        return list;
    }
    public delegate bool WindowProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(WindowProc f, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int a, out RECT r, int n);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int a, out int v, int n);
    static string ClassOf(IntPtr h) { var s = new StringBuilder(128); GetClassNameW(h, s, 128); return s.ToString(); }
    // The first window of the process with this class, or zero.
    public static IntPtr Find(int pid, string cls) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p == pid && ClassOf(h) == cls) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
    // Whether the window is on screen: visible and not cloaked.
    public static bool Shown(IntPtr h) {
        if (h == IntPtr.Zero || !IsWindowVisible(h)) return false;
        int cloaked; return DwmGetWindowAttribute(h, 14, out cloaked, 4) != 0 || cloaked == 0;
    }
    public static RECT Rect(IntPtr h) { RECT r; GetWindowRect(h, out r); return r; }
    // What the window shows, without the invisible resize borders.
    public static RECT Frame(IntPtr h) {
        RECT r;
        if (DwmGetWindowAttribute(h, 9, out r, 16) != 0) GetWindowRect(h, out r);
        return r;
    }
    [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
    public static bool Post(IntPtr h, uint m) { return PostMessageW(h, m, IntPtr.Zero, IntPtr.Zero); }
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    public static int[] Cursor() { POINT p; GetCursorPos(out p); return new[] { p.X, p.Y }; }
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h);
    // The foreground window's class and place, never its title: Wisp keeps
    // the dock down over a window that covers the screen.
    public static string Foreground() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return "none";
        var s = new StringBuilder(64); GetClassNameW(h, s, 64);
        RECT r; GetWindowRect(h, out r);
        return String.Format("{0} at {1},{2},{3},{4}{5}", s, r.Left, r.Top, r.Right, r.Bottom, IsZoomed(h) ? ", maximized" : "");
    }
}
"@
[SweepNative]::Aware()
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# Saves a part of the screen, in physical pixels, as a PNG.
function Save-Screen([int]$left, [int]$top, [int]$right, [int]$bottom, [string]$path) {
    $bitmap = New-Object System.Drawing.Bitmap ($right - $left), ($bottom - $top)
    try {
        $g = [System.Drawing.Graphics]::FromImage($bitmap)
        try { $g.CopyFromScreen($left, $top, 0, 0, $bitmap.Size) } finally { $g.Dispose() }
        $bitmap.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally {
        $bitmap.Dispose()
    }
}

$sweepOut = Join-Path $out 'sweep'
$sweepData = Join-Path $out 'sweep-data'
$sweepConfig = Join-Path $sweepData 'wisp-nightly\config.toml'
$sweepZip = Join-Path $out 'sweep.zip'
$WM_APP_RELOAD = 0x8006
$launcherClass = 'Wisp.Nightly.Launcher'
# How long the dock and the work area must stay put to count as settled, and
# the longest wait for that.
$SettleMs = 600
$SettleTimeoutMs = 5000
# The longest wait for an autohide dock to show or hide. It waits for the
# pointer to rest (STILL_POLLS) or stay away (HIDE_AFTER) for a few 100 ms
# polls first, see src\dock.rs.
$RevealTimeoutMs = 3000
# Wisp rounds each length to whole pixels on its own, so allow one pixel.
$Tolerance = 1

# Every config line the sweep doesn't vary. A config without dock keys reads
# as one from before the dock, which turns the dock off, so they're all here.
$fixed = @(
    'hide_taskbar = true'
    'dock_screen = "main"'
    'dock_dodge_windows = false'
    'file_search = false'
    'check_for_updates = false'
    'show_recent = false'
)
$defaults = [ordered]@{ dock = $true; position = 'bottom'; autohide = $false; icon = 32; margin = 9 }

# --- Cases --------------------------------------------------------------------

function New-Case([string]$name, [string]$kind, $settings, [string[]]$lines, $expect) {
    $s = [ordered]@{}
    foreach ($k in $defaults.Keys) { $s[$k] = $defaults[$k] }
    foreach ($k in $settings.Keys) { $s[$k] = $settings[$k] }
    $config = @($fixed) + @(
        "dock = $(if ($s.dock) { 'true' } else { 'false' })"
        "position = `"$($s.position)`""
        "dock_autohide = $(if ($s.autohide) { 'true' } else { 'false' })"
    )
    # A case that writes its own value for a key leaves it out here.
    if (-not ($lines -match '^dock_icon_size')) { $config += "dock_icon_size = $($s.icon)" }
    if (-not ($lines -match '^dock_margin')) { $config += "dock_margin = $($s.margin)" }
    $config += $lines
    # What the dock should look like: the settings, unless the case says
    # what a bad value should turn into.
    $e = [ordered]@{}
    foreach ($k in $s.Keys) { $e[$k] = $s[$k] }
    if ($expect) { foreach ($k in $expect.Keys) { $e[$k] = $expect[$k] } }
    [pscustomobject]@{ name = $name; kind = $kind; config = $config; expect = $e; screen = $null }
}

$cases = New-Object System.Collections.Generic.List[object]
# Every position x autohide x app icon size x gap, ordered so the dock is
# rebuilt only when the position changes.
foreach ($position in 'bottom', 'center') {
    foreach ($autohide in $false, $true) {
        foreach ($icon in 24, 32, 40) {
            foreach ($margin in 0, 9, 24) {
                $name = "$position, autohide $(if ($autohide) { 'on' } else { 'off' }), icons $icon, gap $margin"
                $cases.Add((New-Case $name 'setting' @{ position = $position; autohide = $autohide; icon = $icon; margin = $margin } @() $null))
            }
        }
    }
}
# Looks, for someone to compare in the screenshots.
foreach ($look in @(
        @('light, acrylic', 'theme = "light"', 'backdrop = "acrylic"'),
        @('light, mica', 'theme = "light"', 'backdrop = "mica"'),
        @('light, solid', 'theme = "light"', 'backdrop = "solid"'),
        @('dark, acrylic', 'theme = "dark"', 'backdrop = "acrylic"'),
        @('dark, mica', 'theme = "dark"', 'backdrop = "mica"'),
        @('dark, solid', 'theme = "dark"', 'backdrop = "solid"'),
        @('dock color #1E3A8AC0', 'theme = "dark"', 'dock_color = "#1E3A8AC0"'),
        @('no search button', 'dock_search_button = false'))) {
    $cases.Add((New-Case "look: $($look[0])" 'look' @{} $look[1..($look.Count - 1)] $null))
}
# Turning the dock off removes it from either window, and gives its space back.
$cases.Add((New-Case 'dock off, launcher at the bottom' 'setting' @{ dock = $false } @() $null))
$cases.Add((New-Case 'dock on again' 'setting' @{} @() $null))
$cases.Add((New-Case 'dock off, launcher in the center' 'setting' @{ dock = $false; position = 'center' } @() $null))
# Values Wisp must clamp or ignore. "kept" cases first set a valid config that
# differs from the defaults, then break the file: Wisp keeps the last config.
$cases.Add((New-Case 'bad value: dock_icon_size = 100' 'bad' @{} @('dock_icon_size = 100') @{ icon = 40 }))
$cases.Add((New-Case 'bad value: dock_icon_size = 10' 'bad' @{} @('dock_icon_size = 10') @{ icon = 24 }))
$cases.Add((New-Case 'bad value: dock_margin = 99' 'bad' @{} @('dock_margin = 99') @{ margin = 24 }))
$cases.Add((New-Case 'bad value: dock_color = "red"' 'bad' @{} @('dock_color = "red"') $null))
$cases.Add((New-Case 'bad value: unknown key' 'bad' @{} @('dock_size_that_does_not_exist = 3') $null))
$kept = @{ icon = 40; margin = 24 }
$cases.Add((New-Case 'before the broken files: icons 40, gap 24' 'setting' $kept @() $null))
$cases.Add((New-Case 'bad value: dock_margin = -1 (keeps the last config)' 'bad' $kept @('dock_margin = -1') $null))
$cases.Add((New-Case 'bad value: dock_icon_size = "big" (keeps the last config)' 'bad' $kept @('dock_icon_size = "big"') $null))
$cases.Add((New-Case 'bad value: broken TOML (keeps the last config)' 'bad' $kept @('dock_icon_size = [') $null))
# With dock_screen = "pointer", the dock follows the pointer to each screen.
$screens = @([SweepNative]::Screens() | Sort-Object { -[int]$_.Primary }, { $_.Bounds.Left })
for ($i = 0; $i -lt $screens.Count; $i++) {
    $case = New-Case "screen $($i + 1) of $($screens.Count), dock_screen = pointer" 'screen' @{ autohide = $true } @('dock_screen = "pointer"') $null
    $case.config = @($case.config | Where-Object { $_ -ne 'dock_screen = "main"' })
    $case.screen = $i
    $cases.Add($case)
}

# --- Expectations -------------------------------------------------------------

# Rust's round(): halves away from zero.
function Round-Px([double]$v) { [int][Math]::Round($v, [MidpointRounding]::AwayFromZero) }

# Lengths from src\dock\logic.rs and src\dock\space.rs, in pixels at this DPI.
function Get-Expected($e, [int]$dpi) {
    $scale = [Math]::Min([Math]::Max([int]$e.icon, 24), 40) / 32
    $margin = [Math]::Min([Math]::Max([int]$e.margin, 0), 24)
    $k = $dpi / 96
    $reserved = 56 * $scale + $(if ($margin -gt 0) { 2 * $margin * $scale } else { 0 })
    @{ height = Round-Px (56 * $scale * $k); gap = Round-Px ($margin * $scale * $k); reserved = Round-Px ($reserved * $k) }
}

# --- Helpers ------------------------------------------------------------------

$script:taskbarSeen = 0
$script:wispPid = 0
$script:form = $null

function Write-SweepConfig([string[]]$lines) {
    [IO.File]::WriteAllText($sweepConfig, (($lines -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))
}

# Waits while answering the helper window and watching Explorer's taskbar.
function Wait-Pump([int]$ms) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt $ms) {
        [System.Windows.Forms.Application]::DoEvents()
        if ([BenchNative]::TaskbarVisible()) { $script:taskbarSeen++ }
        Start-Sleep -Milliseconds 25
    }
}

# Wisp draws the dock on the launcher's window when the launcher opens at the
# bottom, and in a window of its own otherwise.
function Get-DockClass([string]$position, [bool]$own) {
    if (($position -eq 'bottom') -eq $own) { $launcherClass } else { 'Wisp.Dock' }
}

# The dock's window for this position if it's on screen, or zero. With -Other,
# the window the other position uses, which should be hidden.
function Get-DockWindow([string]$position, [switch]$Other) {
    $h = [SweepNative]::Find($script:wispPid, (Get-DockClass $position (-not $Other)))
    if ([SweepNative]::Shown($h)) { $h } else { [IntPtr]::Zero }
}

function Format-Rect($r) { "$($r.Left),$($r.Top),$($r.Right),$($r.Bottom)" }

# Both dock windows (or 'hidden') and every work area, as one string.
function Get-Layout {
    $docks = foreach ($cls in $launcherClass, 'Wisp.Dock') {
        $h = [SweepNative]::Find($script:wispPid, $cls)
        if ([SweepNative]::Shown($h)) { Format-Rect ([SweepNative]::Rect($h)) } else { 'hidden' }
    }
    $work = @([SweepNative]::Screens() | ForEach-Object { Format-Rect $_.Work }) -join ' '
    "$($docks -join ' ') | $work"
}

# Waits until the dock and the work areas stop moving.
function Wait-Settled {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $last = Get-Layout
    $since = 0
    while ($watch.ElapsedMilliseconds -lt $SettleTimeoutMs) {
        Wait-Pump 50
        $now = Get-Layout
        if ($now -ne $last) { $last = $now; $since = $watch.ElapsedMilliseconds }
        elseif ($watch.ElapsedMilliseconds - $since -ge $SettleMs) { return }
    }
}

# Waits up to $RevealTimeoutMs until a dock is shown or every dock is hidden,
# then until nothing moves. An autohide dock waits for the pointer to rest on
# the edge, and to stay away, for a few polls first.
function Wait-Dock([string]$position, [bool]$shown) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt $RevealTimeoutMs) {
        $any = (Get-DockWindow $position) -ne [IntPtr]::Zero -or (Get-DockWindow $position -Other) -ne [IntPtr]::Zero
        if ($any -eq $shown) { break }
        Wait-Pump 50
    }
    Wait-Settled
}

function Move-Pointer([int]$x, [int]$y) {
    [SweepNative]::SetCursorPos($x, $y) | Out-Null
}

# A point away from every screen's bottom edge, where an autohide dock rests.
function Move-PointerAway($screen) {
    Move-Pointer ([int](($screen.Bounds.Left + $screen.Bounds.Right) / 2)) ([int](($screen.Bounds.Top + $screen.Bounds.Bottom) / 2))
}

# The bottom edge reveals the dock; its left end is clear of the dock's icons.
function Move-PointerToEdge($screen) {
    Move-Pointer ($screen.Bounds.Left + 5) ($screen.Bounds.Bottom - 1)
}

function Get-SafeName([string]$name) { ($name -replace '[^A-Za-z0-9]+', '-').Trim('-').ToLowerInvariant() }

# --- Plan ---------------------------------------------------------------------

Push-Location $repo
try {
    $branchCommit = (git rev-parse --short HEAD)
    $branchName = (git branch --show-current)
    $dirty = [bool](git status --porcelain --untracked-files=no)
} finally {
    Pop-Location
}
$others = Get-OtherWisps
# The user's own configs, to show they're untouched.
$ownConfigs = @('wisp', 'wisp-nightly' | ForEach-Object { Join-Path $env:APPDATA "$_\config.toml" } | Where-Object { Test-Path -LiteralPath $_ })
$primary = $screens | Where-Object Primary | Select-Object -First 1

Write-Host ''
Write-Host 'scripts\bench.ps1 -Sweep will:'
if (-not $NoBuild) {
    Write-Host "  - build your checkout ($branchName at $branchCommit$(if ($dirty) { ' with uncommitted changes' })) with nightly,perf-trace"
}
foreach ($p in $others) {
    Write-Host "  - quit $($p.Path) (PID $($p.Id)) first and start it again at the end"
}
Write-Host "  - start the nightly wisp.exe with its own APPDATA ($sweepData) and hide_taskbar = true; the taskbar comes back at the end"
Write-Host "  - go through $($cases.Count) configs: position x autohide x app icon size x gap, themes, bad values, and each screen"
Write-Host '  - move the pointer to the bottom edge of the screens to reveal the dock, and put it back at the end'
Write-Host "  - open a window titled 'Wisp bench sweep' and maximize it, to check maximized windows stay above the dock"
Write-Host "  - leave your own config alone, and check that it's byte for byte the same at the end"
Write-Host "  - write $sweepOut\summary.md and the screenshots in $sweepZip"
Write-Host '    (they show only the dock, but with the icons of your open apps and notification area: look through them before you attach the zip)'
Write-Host ''
Write-Host "It takes about $([Math]::Ceiling($cases.Count * 4 / 60) + $(if ($NoBuild) { 0 } else { 3 })) minutes. Don't use the keyboard or mouse meanwhile."
if (-not $Yes) {
    $answer = Read-Host 'Start? [y/N]'
    if ($answer -notmatch '^(y|yes|j|ja)$') { Write-Host 'Nothing done.'; return }
}

# --- Run ----------------------------------------------------------------------

$results = New-Object System.Collections.Generic.List[object]
$quitOthers = @()
$hashes = @{}
foreach ($file in $ownConfigs) { $hashes[$file] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash }
$cursor = [SweepNative]::Cursor()
$exe = Join-Path $bin 'branch\wisp.exe'
$wisp = $null
$savedAppData = $env:APPDATA
$taskbarAtStart = [BenchNative]::TaskbarVisible()
try {
    New-Item -ItemType Directory -Force $out, $bin | Out-Null
    if (Test-Path -LiteralPath $sweepOut) { Remove-Item -LiteralPath $sweepOut -Recurse -Force }
    Remove-Item -LiteralPath $sweepZip -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $sweepOut, (Join-Path $sweepOut 'screens'), (Split-Path $sweepConfig) | Out-Null

    if (-not $NoBuild) {
        Write-Host 'Building branch...'
        New-Item -ItemType Directory -Force (Join-Path $bin 'branch') | Out-Null
        Push-Location $repo
        try {
            Build-Tree 'branch' 'nightly,perf-trace' @{ 'wisp.exe' = 'wisp.exe'; 'examples\launcher_demo.exe' = 'launcher_demo.exe' }
        } finally {
            Pop-Location
        }
    }
    if (-not (Test-Path -LiteralPath $exe)) { throw "Missing $exe. Run without -NoBuild." }

    foreach ($p in $others) {
        Write-Host "Quitting $($p.Path)..."
        $quitOthers += $p.Path
        Stop-Wisp $p.Path @{}
        if (-not $p.WaitForExit(10000)) { throw "$($p.Path) didn't quit. Quit it yourself and try again." }
    }
    if (-not [BenchNative]::TaskbarVisible()) {
        throw "Explorer's taskbar is hidden, so the sweep can't tell whether Wisp hides it. Show it and try again."
    }

    Write-SweepConfig $cases[0].config
    $env:APPDATA = $sweepData
    $wisp = Start-Process $exe -PassThru -RedirectStandardError (Join-Path $sweepOut 'wisp.log') -RedirectStandardOutput (Join-Path $sweepOut 'wisp.out')
    $env:APPDATA = $savedAppData
    $script:wispPid = $wisp.Id
    $launcher = [IntPtr]::Zero
    for ($t = 0; $t -lt 100 -and $launcher -eq [IntPtr]::Zero; $t++) {
        Wait-Pump 50
        $launcher = [SweepNative]::Find($wisp.Id, $launcherClass)
    }
    if ($launcher -eq [IntPtr]::Zero) { throw "The nightly wisp.exe showed no window within 5 s. See $sweepOut\wisp.log." }
    Wait-Pump 1500
    # Explorer's taskbar fades out as Wisp hides it; flashes count from here.
    $script:taskbarSeen = 0

    $script:form = New-Object System.Windows.Forms.Form
    $script:form.Text = 'Wisp bench sweep'
    $script:form.ShowInTaskbar = $false
    $script:form.StartPosition = 'Manual'

    for ($i = 0; $i -lt $cases.Count; $i++) {
        $case = $cases[$i]
        $e = $case.expect
        $checks = New-Object System.Collections.Generic.List[object]
        function Add-Check([string]$check, [bool]$ok, $expected, $measured) {
            $checks.Add([pscustomobject]@{ case = $case.name; kind = $case.kind; check = $check; result = $(if ($ok) { 'PASS' } else { 'FAIL' }); expected = "$expected"; measured = "$measured" })
        }
        $script:taskbarSeen = 0
        # The screen the dock should be on: the main one, or the one the
        # pointer goes to.
        $target = if ($null -ne $case.screen) { $screens[$case.screen] } else { $primary }

        Move-PointerAway $target
        Write-SweepConfig $case.config
        [SweepNative]::Post($launcher, $WM_APP_RELOAD) | Out-Null
        Wait-Pump 300
        Wait-Settled
        if ($e.autohide) {
            # A pointer move, so the dock notices the pointer is away.
            Move-Pointer ([SweepNative]::Cursor()[0] + 20) ([SweepNative]::Cursor()[1])
            Wait-Dock $e.position $false
            $resting = (Get-DockWindow $e.position) -eq [IntPtr]::Zero -and (Get-DockWindow $e.position -Other) -eq [IntPtr]::Zero
            Add-Check 'hidden at rest' $resting 'hidden' $(if ($resting) { 'hidden' } else { 'shown' })
            Move-PointerToEdge $target
            Wait-Dock $e.position $true
        }

        $h = Get-DockWindow $e.position
        $stray = Get-DockWindow $e.position -Other
        # Whatever shows a dock goes into the screenshot, wanted or not.
        $visible = @($h, $stray | Where-Object { $_ -ne [IntPtr]::Zero })
        if ($e.dock) {
            Add-Check 'dock shown' ($h -ne [IntPtr]::Zero) "shown ($(Get-DockClass $e.position $true))" $(if ($h -ne [IntPtr]::Zero) { 'shown' } else { "hidden; in front: $([SweepNative]::Foreground())" })
            Add-Check 'one dock' ($stray -eq [IntPtr]::Zero) "$(Get-DockClass $e.position $false) hidden" $(if ($stray -ne [IntPtr]::Zero) { 'shown at ' + (Format-Rect ([SweepNative]::Rect($stray))) } else { 'hidden' })
        } else {
            $shownAt = @($visible | ForEach-Object { Format-Rect ([SweepNative]::Rect($_)) }) -join ', '
            Add-Check 'no dock' ($visible.Count -eq 0) 'hidden' $(if ($visible.Count) { "shown at $shownAt" } else { 'hidden' })
            $h = [IntPtr]::Zero
        }
        # The screen as it is now, with its current work area.
        $now = @([SweepNative]::Screens() | Where-Object { $_.Bounds.Left -eq $target.Bounds.Left -and $_.Bounds.Top -eq $target.Bounds.Top })[0]
        $x = Get-Expected $e $now.Dpi
        if ($h -ne [IntPtr]::Zero) {
            $r = [SweepNative]::Rect($h)
            $height = $r.Bottom - $r.Top
            $gap = $now.Bounds.Bottom - $r.Bottom
            Add-Check 'height' ([Math]::Abs($height - $x.height) -le $Tolerance) "$($x.height) px" "$height px"
            Add-Check 'gap below' ([Math]::Abs($gap - $x.gap) -le $Tolerance) "$($x.gap) px" "$gap px"
            $inside = $r.Left -ge $now.Bounds.Left -and $r.Right -le $now.Bounds.Right -and $r.Top -ge $now.Bounds.Top
            Add-Check 'on its screen' $inside (Format-Rect $now.Bounds) (Format-Rect $r)
        }
        # Only the docks, with a margin: the rest of the screen is the user's.
        $shown = @($visible | ForEach-Object { [SweepNative]::Rect($_) })
        if ($shown.Count) {
            $pad = 16
            $left = [Math]::Max($now.Bounds.Left, ($shown | ForEach-Object Left | Measure-Object -Minimum).Minimum - $pad)
            $top = [Math]::Max($now.Bounds.Top, ($shown | ForEach-Object Top | Measure-Object -Minimum).Minimum - $pad)
            $right = [Math]::Min($now.Bounds.Right, ($shown | ForEach-Object Right | Measure-Object -Maximum).Maximum + $pad)
            $bottom = [Math]::Min($now.Bounds.Bottom, ($shown | ForEach-Object Bottom | Measure-Object -Maximum).Maximum + $pad)
            Save-Screen $left $top $right $bottom (Join-Path $sweepOut ("screens\{0:D2}-{1}.png" -f ($i + 1), (Get-SafeName $case.name)))
        }
        $reserved = $now.Bounds.Bottom - $now.Work.Bottom
        $wantReserved = if ($e.autohide -or -not $e.dock) { 0 } else { $x.reserved }
        Add-Check 'space kept' ([Math]::Abs($reserved - $wantReserved) -le $Tolerance) "$wantReserved px" "$reserved px"

        if (-not $e.autohide -and $h -ne [IntPtr]::Zero) {
            $script:form.WindowState = 'Normal'
            $script:form.SetBounds($now.Bounds.Left + 100, $now.Bounds.Top + 100, 600, 400)
            $script:form.Show()
            $script:form.WindowState = 'Maximized'
            Wait-Pump 400
            $frame = [SweepNative]::Frame($script:form.Handle)
            $dockTop = ([SweepNative]::Rect($h)).Top
            Add-Check 'maximized window above the dock' ($frame.Bottom -le $dockTop) "bottom <= $dockTop" "bottom $($frame.Bottom)"
            $script:form.Hide()
            Wait-Pump 200
        }
        Add-Check 'taskbar stayed hidden' ($script:taskbarSeen -eq 0) 'hidden' $(if ($script:taskbarSeen) { "visible in $($script:taskbarSeen) checks" } else { 'hidden' })
        Add-Check 'Wisp running' (-not $wisp.HasExited) 'running' $(if ($wisp.HasExited) { "exited with $($wisp.ExitCode)" } else { 'running' })

        $failed = @($checks | Where-Object result -eq 'FAIL')
        $results.AddRange($checks)
        $status = if ($failed.Count) { 'FAIL: ' + (($failed | ForEach-Object check) -join ', ') } else { 'PASS' }
        Write-Host ("{0,2}/{1} {2}: {3}" -f ($i + 1), $cases.Count, $case.name, $status)
        if ($wisp.HasExited) { throw "The nightly wisp.exe exited during '$($case.name)'. See $sweepOut\wisp.log." }
    }
} finally {
    $env:APPDATA = $savedAppData
    if ($script:form) { $script:form.Close(); $script:form.Dispose() }
    [SweepNative]::SetCursorPos($cursor[0], $cursor[1]) | Out-Null
    if ($wisp) {
        Stop-Wisp $exe @{ APPDATA = $sweepData }
        if (-not $wisp.WaitForExit(10000)) { $wisp.Kill(); $wisp.WaitForExit(5000) | Out-Null }
    }
    if ($taskbarAtStart) {
        $back = $false
        for ($t = 0; $t -lt 60 -and -not $back; $t++) {
            $back = [BenchNative]::TaskbarVisible()
            if (-not $back) { Start-Sleep -Milliseconds 50 }
        }
        if (-not $back) { Write-Warning "Explorer's taskbar didn't come back. Run $exe --quit with APPDATA=$sweepData, or restart Explorer." }
    }
    foreach ($path in $quitOthers) {
        Write-Host "Starting $path again..."
        Start-Process $path
    }
}

# --- Summary ------------------------------------------------------------------

$untouched = @($ownConfigs | Where-Object { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash -ne $hashes[$_] }).Count -eq 0
$results | ConvertTo-Csv @csvOptions | Set-Content -LiteralPath (Join-Path $sweepOut 'geometry.csv') -Encoding UTF8

# In the order they ran; Group-Object sorts by name.
$order = @{}
for ($i = 0; $i -lt $cases.Count; $i++) { $order[$cases[$i].name] = $i }
$byCase = @($results | Group-Object case | Sort-Object { $order[$_.Name] })
$failedCases = @($byCase | Where-Object { $_.Group.result -contains 'FAIL' })
$failures = @($results | Where-Object result -eq 'FAIL')
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()
$windows = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$screenText = @($screens | ForEach-Object { '{0}x{1} at {2}%{3}' -f ($_.Bounds.Right - $_.Bounds.Left), ($_.Bounds.Bottom - $_.Bounds.Top), [int]($_.Dpi * 100 / 96), $(if ($_.Primary) { ' (main)' } else { '' }) }) -join ', '

$summary = @()
$summary += "**Settings sweep** (``scripts\bench.ps1 -Sweep``): $branchName at ``$branchCommit``$(if ($dirty) { ' with uncommitted changes' }). $($byCase.Count) configs, $($byCase.Count - $failedCases.Count) passed, $($failedCases.Count) failed."
$summary += ''
$summary += "Machine: $cpu, Windows $($windows.DisplayVersion) build $($windows.CurrentBuild).$($windows.UBR), screens $screenText."
$summary += ''
$summary += "Checked in every config: one dock shows, in the window for the launcher's position (after the pointer reaches the bottom edge, with autohide), its height and the gap below it match the app icon size and gap at the screen's scale, it stays on its screen, the space kept for it matches (none with autohide or with the dock off), Explorer's taskbar stays hidden, and Wisp keeps running. With autohide, the dock is hidden while the pointer is away. Without it, a maximized window stays above the dock. Lengths may be off by $Tolerance px. Configs are applied the way Settings applies them, without restarting Wisp."
$summary += ''
if ($failures.Count) {
    $summary += '| Config | Check | Expected | Measured |'
    $summary += '| --- | --- | --- | --- |'
    foreach ($f in $failures) { $summary += "| $($f.case) | $($f.check) | $($f.expected) | $($f.measured) |" }
} else {
    $summary += 'Every check passed.'
}
$summary += ''
$summary += "Screenshots of every config, for someone to compare: ``sweep.zip``, attached. $(if ($untouched) { 'The configs in %APPDATA% were the same byte for byte afterwards.' } else { '**A config in %APPDATA% changed during the sweep.**' })"
$summary += ''
$summary += '<details><summary>All configs</summary>'
$summary += ''
$summary += '| Config | Result | Dock |'
$summary += '| --- | --- | --- |'
foreach ($g in $byCase) {
    $failedChecks = @($g.Group | Where-Object result -eq 'FAIL' | ForEach-Object check)
    $height = ($g.Group | Where-Object check -eq 'height' | Select-Object -First 1).measured
    $gap = ($g.Group | Where-Object check -eq 'gap below' | Select-Object -First 1).measured
    $kept = ($g.Group | Where-Object check -eq 'space kept' | Select-Object -First 1).measured
    $dock = if ($height) { "$height high, $gap gap, $kept kept" } else { '-' }
    $summary += "| $($g.Name) | $(if ($failedChecks.Count) { 'FAIL: ' + ($failedChecks -join ', ') } else { 'PASS' }) | $dock |"
}
$summary += ''
$summary += '</details>'

$summaryPath = Join-Path $sweepOut 'summary.md'
$summary | Set-Content -LiteralPath $summaryPath -Encoding UTF8
Compress-Archive -Path (Join-Path $sweepOut '*') -DestinationPath $sweepZip -Force
Write-Host ''
$summary | Write-Host
Write-Host ''
Write-Host "Saved to $summaryPath, with everything in $sweepZip."
# Dot-sourced, so exit here would only set $LASTEXITCODE: bench.ps1 exits.
$sweepFailed = $failedCases.Count -gt 0 -or -not $untouched
