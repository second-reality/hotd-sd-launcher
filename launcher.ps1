<#
.SYNOPSIS
    launcher.ps1 - starts House of the Dead: Scarlet Dawn with keyboard / mouse support.

.DESCRIPTION
    Main entry point. Shows a settings window (game location, rendering resolution, VSync,
    language, key mapping), saved to settings.json next to this script.
    "Launch game" then starts the other scripts, each in its own PowerShell window:
      1. amdaemon.ps1   replacement for amdaemon.exe; waits for its "PsAm_DaemonReady" event
      2. the game       created suspended
      3. gun.ps1        patches the suspended game; waits for its "PsAm_GunReady_<pid>" event
      4. language.ps1   patches the suspended game; waits for its "PsAm_LanguageReady_<pid>" event
      5. crosshair.ps1  the cross show / hide key
      6. resumes the game
      7. render.ps1     keeps the rendering resolution and VSync at the chosen values
    Then waits for the game to exit and stops whatever is still running.
    Logs: logs\launcher.log, logs\amdaemon.log, logs\gun.log, logs\language.log, logs\render.log,
          logs\crosshair.log

    Requires Windows PowerShell 5.1 (Windows 10 / 11).
#>
$ErrorActionPreference = 'Stop'

# Folder of this script. Taken from $MyInvocation in the script body: Windows PowerShell 5.1 leaves
# the automatic script-root variable empty inside param() defaults when started with powershell.exe -File.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$Title        = 'House of the Dead: Scarlet Dawn Launcher'
$SettingsFile = Join-Path $ScriptDir 'settings.json'
$LogDir       = Join-Path $ScriptDir 'logs'
$LogFile      = Join-Path $LogDir 'launcher.log'
$GameExeName  = 'Hodzero-Win64-Shipping.exe'

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
trap {
    [void][System.Windows.Forms.MessageBox]::Show("Unexpected error:`n$($_.Exception.Message)", $Title, 'OK', 'Error')
    exit 1
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PsAmLaunch {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessW(string app, System.Text.StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit,
        uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

    public static IntPtr Process = IntPtr.Zero, Thread = IntPtr.Zero;
    public static int Pid;

    // Creates the game suspended, so gun.ps1 can patch it before it runs.
    public static void StartSuspended(string exe, string args, string dir) {
        STARTUPINFO si = new STARTUPINFO(); si.cb = Marshal.SizeOf(si);
        PROCESS_INFORMATION pi;
        var cmd = new System.Text.StringBuilder("\"" + exe + "\" " + args);
        if (!CreateProcessW(exe, cmd, IntPtr.Zero, IntPtr.Zero, false, 0x4 /*CREATE_SUSPENDED*/, IntPtr.Zero, dir, ref si, out pi))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "CreateProcess failed");
        Process = pi.hProcess; Thread = pi.hThread; Pid = pi.dwProcessId;
    }
    public static void Resume() { ResumeThread(Thread); }
    public static void Kill() { if (Process != IntPtr.Zero) TerminateProcess(Process, 1); }
    // true when the game has exited (waits up to ms)
    public static bool WaitExit(uint ms) { return Process == IntPtr.Zero || WaitForSingleObject(Process, ms) == 0; }

    // Own taskbar identity, so the taskbar shows the window icon instead of grouping the window
    // under powershell.exe. Must be set before any window is shown.
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vKey);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int pid);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    // The game window has the focus and the key is down.
    public static bool KeyDownInGame(int vk) {
        if ((GetAsyncKeyState(vk) & 0x8000) == 0) return false;
        int pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid);
        return pid == Pid;
    }
    // Asks the focused game window to close, like Alt+F4.
    public static void CloseGameWindow() {
        IntPtr w = GetForegroundWindow();
        int pid; GetWindowThreadProcessId(w, out pid);
        if (pid == Pid) PostMessage(w, 0x0010 /*WM_CLOSE*/, IntPtr.Zero, IntPtr.Zero);
    }
}

// Removes "Pin to taskbar" from the window's taskbar menu (System.AppUserModel.PreventPinning):
// pinning would pin powershell.exe, not the launcher.
public static class PsAmTaskbar {
    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore {
        void GetCount(out uint count);
        void GetAt(uint index, out PropertyKey key);
        void GetValue(ref PropertyKey key, out PropVariant value);
        void SetValue(ref PropertyKey key, ref PropVariant value);
        void Commit();
    }
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct PropertyKey { public Guid fmtid; public uint pid; }
    // PROPVARIANT holding a VT_BOOL (24 bytes on x64).
    [StructLayout(LayoutKind.Explicit)]
    struct PropVariant {
        [FieldOffset(0)] public ushort vt;
        [FieldOffset(8)] public short boolVal;
        [FieldOffset(16)] public long pad;
    }
    [DllImport("shell32.dll")]
    static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);

    public static void PreventPinning(IntPtr hwnd) {
        Guid iid = typeof(IPropertyStore).GUID;
        IPropertyStore store;
        Marshal.ThrowExceptionForHR(SHGetPropertyStoreForWindow(hwnd, ref iid, out store));
        try {
            PropertyKey key = new PropertyKey();
            key.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); key.pid = 9;
            PropVariant v = new PropVariant();
            v.vt = 11; v.boolVal = -1;   // VT_BOOL, VARIANT_TRUE
            store.SetValue(ref key, ref v);
            store.Commit();
        } finally {
            Marshal.ReleaseComObject(store);
        }
    }
}
'@

# =============================================================================================
# Settings (defaults, overridden by settings.json)
# =============================================================================================
# Languages of the game (language.ps1 -Language codes).
$Languages = [ordered]@{
    'en' = 'English'
    'it' = 'Italian'
    'es' = 'Spanish'
    'pt' = 'Portuguese'
    'fr' = 'French'
    'tr' = 'Turkish'
}

# Real pixel sizes on high-DPI screens (also makes the settings window crisp). Must come before
# reading the screen size, otherwise Windows reports a scaled-down desktop.
[void][PsAmLaunch]::SetProcessDPIAware()
$screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds

# Rendering resolution (render.ps1 -Percent): percent of the screen resolution, in steps of 5.
$RenderMin = 25
$RenderMax = 200

# Key mapping. Action id (amdaemon.ps1 -Keys / crosshair.ps1), label, default keys
# (System.Windows.Forms.Keys names).
$KeyActions = @(
    @('Reload',       'Reload',               'R'),
    @('P1Start',      'Player 1 start',       'Return'),
    @('Coin',         'Insert coin',          'C'),
    @('ChangeWeapon', 'Change weapon',        'W'),
    @('GunSpecial',   'Gun special button',   'E'),
    @('Crosshair',    'Show / hide crosshair', 'S'),
    @('Exit',         'Exit game',            'Escape'))

# Default game executable: next to the launcher folder, if it is there.
$DefaultGamePath = ''
# (Split-Path returns an empty string for a drive root such as Z:\, skip those.)
foreach ($root in @((Split-Path $ScriptDir -Parent), $ScriptDir) | Where-Object { $_ }) {
    $p = Join-Path $root "App\Hodzero\WindowsNoEditor\Hodzero\Binaries\Win64\$GameExeName"
    if (-not $DefaultGamePath -and (Test-Path -LiteralPath $p -PathType Leaf)) { $DefaultGamePath = $p }
}

$Settings = [ordered]@{
    GamePath          = $DefaultGamePath
    RenderScale       = 100
    VSync             = $false
    Language          = 'en'
    CrosshairHidden   = $false
    HideScriptWindows = $false
    KeyMapping        = [ordered]@{}
}
foreach ($a in $KeyActions) { $Settings.KeyMapping[$a[0]] = $a[2] }

# Keys that cannot be mapped: the gun buttons (mouse left / right), modifiers, F11 / F12
# (amdaemon.ps1 debug keys).
$ReservedKeys = 'None', 'LButton', 'RButton', 'ShiftKey', 'ControlKey', 'Menu', 'LShiftKey', 'RShiftKey',
                'LControlKey', 'RControlKey', 'LMenu', 'RMenu', 'LWin', 'RWin', 'Apps', 'F11', 'F12'
function Test-KeyName([string]$name) {
    $vk = 0
    try { $vk = [int][System.Windows.Forms.Keys]$name } catch {}
    $vk -gt 0 -and $vk -le 0xFE -and $ReservedKeys -notcontains $name
}

# Whether a value read from settings.json is one the settings window offers.
function Test-SettingValue([string]$name, $value) {
    switch ($name) {
        'GamePath'          { return $value -is [string] }
        'RenderScale'       { return ($value -is [int] -or $value -is [long]) -and $value -ge $RenderMin -and $value -le $RenderMax -and $value % 5 -eq 0 }
        'Language'          { return $Languages.Contains([string]$value) }
        'CrosshairHidden'   { return $value -is [bool] }
        'VSync'             { return $value -is [bool] }
        'HideScriptWindows' { return $value -is [bool] }
        default             { return $value -is [string] -and (Test-KeyName $value) }   # KeyMapping entries
    }
}

# Copy values from the parsed JSON into $target. Missing entries, and values the settings window
# does not offer, keep their default.
function Merge-Settings($target, $source) {
    foreach ($k in @($target.Keys)) {
        $p = $source.PSObject.Properties[$k]
        if (-not $p -or $null -eq $p.Value) { continue }
        if ($target[$k] -is [System.Collections.IDictionary]) {
            if ($p.Value -is [System.Management.Automation.PSCustomObject]) { Merge-Settings $target[$k] $p.Value }
        } elseif (Test-SettingValue $k $p.Value) {
            $target[$k] = $p.Value
        }
    }
}

if (Test-Path -LiteralPath $SettingsFile) {
    try {
        Merge-Settings $Settings ([System.IO.File]::ReadAllText($SettingsFile) | ConvertFrom-Json)
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show("Could not read settings.json, using defaults.`n$($_.Exception.Message)",
            $Title, 'OK', 'Warning')
    }
}
if (-not $Settings.GamePath) { $Settings.GamePath = $DefaultGamePath }

function Save-Settings {
    $json = $Settings | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($SettingsFile, $json, (New-Object System.Text.UTF8Encoding $false))
}

# Folders derived from the game executable (...\WindowsNoEditor\Hodzero\Binaries\Win64\exe).
# Returns $null when the executable is not deep enough in a folder tree to be the game's.
function Get-GamePaths([string]$exe) {
    $noEditor = $exe
    for ($i = 0; $i -lt 4; $i++) {
        $noEditor = Split-Path $noEditor -Parent
        if (-not $noEditor) { return $null }
    }
    if (-not (Split-Path $noEditor -Parent)) { return $null }
    [pscustomobject]@{
        Exe    = $exe
        Config = Join-Path $noEditor 'AMDaemon\config.json'
        AppDir = Split-Path $noEditor -Parent     # App\Hodzero, where the original StartApp.bat runs
    }
}

# Returns the problems with the current settings (empty when all is fine).
function Test-Settings {
    $exe = [string]$Settings.GamePath
    if (-not $exe) { return "Select the game executable $GameExeName (in App\Hodzero\WindowsNoEditor\Hodzero\Binaries\Win64)." }
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return "Game executable not found:`n$exe" }
    $paths = Get-GamePaths $exe
    if (-not $paths -or -not (Test-Path -LiteralPath $paths.Config -PathType Leaf)) {
        $where = $(if ($paths) { $paths.Config } else { 'WindowsNoEditor\AMDaemon\config.json' })
        return "amdaemon config not found:`n$where`n`nSelect $GameExeName inside the game's WindowsNoEditor folder."
    }
    $used = @()
    foreach ($a in $KeyActions) {
        $used += [string]$Settings.KeyMapping[$a[0]]
    }
    $dups = @($used | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { Get-KeyLabel $_.Name })
    if ($dups.Count) { return "Key mapping: each key can only be used once ($($dups -join ', '))." }
}

# Display name of a key (System.Windows.Forms.Keys name).
function Get-KeyLabel([string]$name) {
    switch -regex ($name) {
        '^$'          { return '' }
        '^D(\d)$'     { return $Matches[1] }
        '^Return$'    { return 'Enter' }
        default       { return $name }
    }
}

# =============================================================================================
# Settings window
# =============================================================================================
function Show-SettingsWindow {
    [System.Windows.Forms.Application]::EnableVisualStyles()
    # High-DPI screens: the layout is auto-sized, fixed sizes go through Px.
    $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero); $scale = $g.DpiX / 96; $g.Dispose()
    function Px([int]$v) { [int]($v * $scale) }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Font = [System.Drawing.SystemFonts]::MessageBoxFont
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.StartPosition = 'CenterScreen'
    $form.AutoSize = $true
    $form.AutoSizeMode = 'GrowAndShrink'
    $form.Padding = New-Object System.Windows.Forms.Padding (Px 10)

    # Rows of: label | control | extra.
    $table = New-Object System.Windows.Forms.TableLayoutPanel
    $table.AutoSize = $true
    $table.AutoSizeMode = 'GrowAndShrink'
    $table.ColumnCount = 3
    $table.RowCount = 0
    $table.Location = New-Object System.Drawing.Point (Px 10), (Px 10)
    $form.Controls.Add($table)

    function New-Label([string]$text) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text
        $l.AutoSize = $true
        $l.Anchor = 'Left'
        $l
    }
    function New-Hint([string]$text) {
        $l = New-Label $text
        $l.ForeColor = [System.Drawing.SystemColors]::GrayText
        $l
    }
    # A row; extra controls are placed right after the control, in the same cell.
    function Add-Row([string]$label, [object[]]$controls) {
        $row = $table.RowCount
        $table.RowCount++
        $table.Controls.Add((New-Label $label), 0, $row)
        $p = New-Object System.Windows.Forms.FlowLayoutPanel
        $p.AutoSize = $true
        $p.AutoSizeMode = 'GrowAndShrink'
        $p.WrapContents = $false
        $p.Margin = New-Object System.Windows.Forms.Padding 0
        $p.Anchor = 'Left'
        foreach ($c in $controls) { $c.Anchor = 'Left'; $p.Controls.Add($c) }
        $table.Controls.Add($p, 1, $row)
        $table.SetColumnSpan($p, 2)
    }
    function Add-Header([string]$text) {
        $l = New-Label $text
        $l.Font = New-Object System.Drawing.Font $form.Font, ([System.Drawing.FontStyle]::Bold)
        $l.Margin = New-Object System.Windows.Forms.Padding 0, (Px 12), 0, (Px 3)
        $row = $table.RowCount
        $table.RowCount++
        $table.Controls.Add($l, 0, $row)
        $table.SetColumnSpan($l, 3)
    }
    function New-Combo([string[]]$items) {
        $c = New-Object System.Windows.Forms.ComboBox
        $c.DropDownStyle = 'DropDownList'
        [void]$c.Items.AddRange($items)
        $c.Width = Px 220
        $c
    }
    function New-Check([string]$text, [bool]$checked) {
        $c = New-Object System.Windows.Forms.CheckBox
        $c.Text = $text
        $c.AutoSize = $true
        $c.Checked = $checked
        $c
    }

    # --- Game ----------------------------------------------------------------------------------
    Add-Header 'Game'
    $tbPath = New-Object System.Windows.Forms.TextBox
    $tbPath.Width = Px 440
    $tbPath.Text = [string]$Settings.GamePath
    $btBrowse = New-Object System.Windows.Forms.Button
    $btBrowse.Text = 'Browse...'
    $btBrowse.AutoSize = $true
    $btBrowse.Add_Click({
        $d = New-Object System.Windows.Forms.OpenFileDialog
        $d.Title = "Select $GameExeName"
        $d.Filter = "House of the Dead: Scarlet Dawn ($GameExeName)|$GameExeName|Executables (*.exe)|*.exe"
        $cur = $tbPath.Text.Trim().Trim('"')
        $curDir = $(if ($cur) { Split-Path -Parent $cur } else { '' })
        if ($curDir -and (Test-Path -LiteralPath $curDir -PathType Container)) {
            $d.InitialDirectory = $curDir
        }
        if ($d.ShowDialog($form) -eq 'OK') { $tbPath.Text = $d.FileName }
    })
    Add-Row 'Game executable' @($tbPath, $btBrowse)
    Add-Row '' @(New-Hint "App\Hodzero\WindowsNoEditor\Hodzero\Binaries\Win64\$GameExeName")

    # --- Display -------------------------------------------------------------------------------
    Add-Header 'Display'
    # Rendering resolution: percent of the screen resolution (the 3D scene is scaled to the screen).
    $tbRender = New-Object System.Windows.Forms.TrackBar
    $tbRender.Minimum = $RenderMin / 5
    $tbRender.Maximum = $RenderMax / 5
    $tbRender.TickFrequency = 5          # a tick every 25 %
    $tbRender.SmallChange = 1
    $tbRender.LargeChange = 5
    $tbRender.Width = Px 260
    $tbRender.Value = [int]$Settings.RenderScale / 5
    $lbRender = New-Label ''
    $showRender = {
        $pc = $tbRender.Value * 5
        $lbRender.Text = '{0} %  ({1} x {2})' -f $pc, [int]($screen.Width * $pc / 100), [int]($screen.Height * $pc / 100)
    }
    & $showRender
    $tbRender.Add_ValueChanged($showRender)
    Add-Row 'Rendering resolution' @($tbRender, $lbRender)
    $ckVSync = New-Check 'On' ([bool]$Settings.VSync)
    Add-Row 'VSync' @($ckVSync)

    # --- Language ------------------------------------------------------------------------------
    Add-Header 'Language'
    $langKeys = @($Languages.Keys)
    $cbLang = New-Combo @($langKeys | ForEach-Object { $Languages[$_] })
    $cbLang.SelectedIndex = [Array]::IndexOf($langKeys, [string]$Settings.Language)
    Add-Row 'Language' @($cbLang)

    # --- Input: gun and key mapping -----------------------------------------------------------
    Add-Header 'Input'
    Add-Row 'Mouse' @(New-Hint 'Aim with the mouse, left button = shoot, right button = reload.')
    $ckCross = New-Check 'Start with the crosshair hidden' ([bool]$Settings.CrosshairHidden)
    Add-Row '' @($ckCross)

    Add-Row 'Key mapping' @()
    $keyBoxes = @{}
    foreach ($a in $KeyActions) {
        $id = $a[0]
        $current = [string]$Settings.KeyMapping[$id]
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.ReadOnly = $true
        $tb.BackColor = [System.Drawing.SystemColors]::Window
        $tb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $tb.Width = Px 120
        $tb.ContextMenu = New-Object System.Windows.Forms.ContextMenu   # no copy / paste menu on right click
        $tb.Tag = $current
        $tb.Text = Get-KeyLabel $tb.Tag
        # Click the box, then press the key.
        # All keys (Tab, Enter, Escape, arrows) are captured instead of moving in the dialog.
        $tb.Add_PreviewKeyDown({ param($s, $e) $e.IsInputKey = $true })
        $tb.Add_KeyDown({
            param($s, $e)
            $e.Handled = $true
            $e.SuppressKeyPress = $true
            $k = $e.KeyCode.ToString()
            if ($k -eq 'Enter') { $k = 'Return' }   # same key, one name (duplicate check)
            if (Test-KeyName $k) { $s.Tag = $k; $s.Text = Get-KeyLabel $k }
        })
        $tb.Add_Enter({ param($s, $e) $s.BackColor = [System.Drawing.Color]::LightYellow })
        $tb.Add_Leave({ param($s, $e) $s.BackColor = [System.Drawing.SystemColors]::Window })
        $keyBoxes[$id] = $tb
        $row = @($tb)
        if ($id -eq 'Exit') { $row += New-Hint 'Alt+F4 also works' }
        Add-Row ('    ' + $a[1]) $row
    }
    Add-Row '' @(New-Hint 'Click a box, then press the key to use.')

    # --- Advanced ------------------------------------------------------------------------------
    Add-Header 'Advanced'
    $ckHide = New-Check 'Hide' ([bool]$Settings.HideScriptWindows)
    Add-Row 'Background scripts visibility' @($ckHide)

    # --- Buttons -------------------------------------------------------------------------------
    $collect = {
        $Settings.GamePath          = $tbPath.Text.Trim().Trim('"')
        $Settings.RenderScale       = $tbRender.Value * 5
        $Settings.Language          = $langKeys[$cbLang.SelectedIndex]
        $Settings.CrosshairHidden   = $ckCross.Checked
        $Settings.VSync             = $ckVSync.Checked
        $Settings.HideScriptWindows = $ckHide.Checked
        foreach ($a in $KeyActions) {
            $Settings.KeyMapping[$a[0]] = [string]$keyBoxes[$a[0]].Tag
        }
    }
    # Save on every change (hooked once all controls exist, so building the window saves nothing).
    $save = { try { & $collect; Save-Settings } catch {} }
    $tbPath.Add_TextChanged($save)
    $tbRender.Add_ValueChanged($save)
    $cbLang.Add_SelectedIndexChanged($save)
    $ckCross.Add_CheckedChanged($save)
    $ckVSync.Add_CheckedChanged($save)
    $ckHide.Add_CheckedChanged($save)
    foreach ($tb in $keyBoxes.Values) { $tb.Add_TextChanged($save) }
    $script:LaunchRequested = $false

    $btLaunch = New-Object System.Windows.Forms.Button
    $btLaunch.Text = 'Launch game'
    $btLaunch.AutoSize = $true
    $btLaunch.Padding = New-Object System.Windows.Forms.Padding (Px 8), (Px 2), (Px 8), (Px 2)
    $btLaunch.Add_Click({
        & $collect
        $problem = Test-Settings
        if ($problem) {
            [void][System.Windows.Forms.MessageBox]::Show($form, $problem, $Title, 'OK', 'Warning')
            return
        }
        $script:LaunchRequested = $true
        $form.Close()
    })
    $buttons = New-Object System.Windows.Forms.FlowLayoutPanel
    $buttons.AutoSize = $true
    $buttons.AutoSizeMode = 'GrowAndShrink'
    $buttons.WrapContents = $false
    $buttons.Anchor = 'Right'
    $buttons.Margin = New-Object System.Windows.Forms.Padding 0, (Px 14), 0, 0
    $buttons.Controls.Add($btLaunch)
    $row = $table.RowCount
    $table.RowCount++
    $table.Controls.Add($buttons, 0, $row)
    $table.SetColumnSpan($buttons, 3)
    $form.AcceptButton = $btLaunch

    # Window and taskbar icon: icon.png next to this script (House of the Dead: Scarlet Dawn logo
    # by fixx1983), centered on a square transparent canvas. Optional, the default icon is kept
    # if missing.
    $iconFile = Join-Path $ScriptDir 'icon.png'
    if (Test-Path -LiteralPath $iconFile -PathType Leaf) {
        try {
            $logo = [System.Drawing.Image]::FromFile($iconFile)
            $bmp = New-Object System.Drawing.Bitmap 256, 256
            $gr = [System.Drawing.Graphics]::FromImage($bmp)
            $gr.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $h = [int](256 * $logo.Height / $logo.Width)
            $gr.DrawImage($logo, 0, [int]((256 - $h) / 2), 256, $h)
            $gr.Dispose(); $logo.Dispose()
            $form.Icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
        } catch {}
    }

    # Banner: banner.jpg next to this script (House of the Dead: Scarlet Dawn grid by hlebushek),
    # shown above the settings and scaled to their width. Only the middle half of its height is
    # shown (the logo is centered), to keep the window compact. Optional, skipped if missing.
    $bannerFile = Join-Path $ScriptDir 'banner.jpg'
    if (Test-Path -LiteralPath $bannerFile -PathType Leaf) {
        try {
            $src = [System.Drawing.Image]::FromFile($bannerFile)
            $crop = New-Object System.Drawing.Rectangle 0, ([int]($src.Height / 4)), $src.Width, ([int]($src.Height / 2))
            $img = New-Object System.Drawing.Bitmap $crop.Width, $crop.Height
            $gr = [System.Drawing.Graphics]::FromImage($img)
            $gr.DrawImage($src, (New-Object System.Drawing.Rectangle 0, 0, $crop.Width, $crop.Height), $crop,
                [System.Drawing.GraphicsUnit]::Pixel)
            $gr.Dispose(); $src.Dispose()
            $w = $table.PreferredSize.Width
            $pb = New-Object System.Windows.Forms.PictureBox
            $pb.Image = $img
            $pb.SizeMode = 'Zoom'
            $pb.Location = $table.Location
            $pb.Size = New-Object System.Drawing.Size $w, ([int]($w * $img.Height / $img.Width))
            $form.Controls.Add($pb)
            $table.Location = New-Object System.Drawing.Point $table.Left, ($pb.Bottom + (Px 6))
        } catch {}
    }

    # Before the window is shown, so its taskbar button never offers "Pin to taskbar".
    $form.Add_HandleCreated({ try { [PsAmTaskbar]::PreventPinning($form.Handle) } catch {} })

    [void]$form.ShowDialog()
    $form.Dispose()
}

# The console is hidden while the settings window is shown (hotd_sd_launcher.bat starts it hidden).
$console = [PsAmLaunch]::GetConsoleWindow()
if ($console -ne [IntPtr]::Zero) { [void][PsAmLaunch]::ShowWindow($console, 0) }    # SW_HIDE
[void][PsAmLaunch]::SetCurrentProcessExplicitAppUserModelID('PsAm.HotdSdLauncher')
[void](Show-SettingsWindow)
if (-not $script:LaunchRequested) { exit 0 }
# Launching: this window now reports progress; shown unless script windows are hidden
# (errors are also reported in message boxes).
if ($console -ne [IntPtr]::Zero -and -not $Settings.HideScriptWindows) { [void][PsAmLaunch]::ShowWindow($console, 5) }   # SW_SHOW

# =============================================================================================
# Launch
# =============================================================================================
# Window title, so each script's window is easy to spot.
try { $Host.UI.RawUI.WindowTitle = 'HOTD SD - launcher.ps1' } catch {}

# What this script does, shown at the top of its window.
Write-Host 'launcher.ps1 - starts House of the Dead: Scarlet Dawn with keyboard / mouse.' -ForegroundColor Cyan
Write-Host 'Starts amdaemon.ps1, then the game (paused), gun.ps1, language.ps1 and crosshair.ps1, then lets the game run, then render.ps1.' -ForegroundColor Cyan
Write-Host 'When the game exits, it stops the other scripts. Keep this window open while playing.' -ForegroundColor Cyan
Write-Host ''

function Write-Log([string]$msg) {
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $msg
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

# Starts one of the helper scripts in its own Windows PowerShell 5.1 process.
function Start-Helper([string]$script, [string[]]$arguments) {
    $path = Join-Path $script:ScriptDir $script
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $path, ($arguments -join ' ')
    $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $argLine -WindowStyle $(if ($Settings.HideScriptWindows) { 'Hidden' } else { 'Normal' }) -PassThru
    [void]$p.Handle   # keep a handle open, so ExitCode stays readable after the process ends
    Write-Log "started $script (pid $($p.Id)) $($arguments -join ' ')"
    return $p
}

# Waits for a helper's named event. Returns $null when it was signalled, otherwise the reason
# (helper exited or timed out) followed by the last lines of the helper's log.
function Wait-Helper([System.Threading.EventWaitHandle]$ev, $proc, [string]$script, [int]$timeoutMs) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $ev.WaitOne(200)) {
        $why = $null
        if ($proc.HasExited) { $why = "$script exited (code $($proc.ExitCode))" }
        elseif ($sw.ElapsedMilliseconds -ge $timeoutMs) { $why = "$script did not become ready within $([int]($timeoutMs / 1000)) s" }
        if ($why) {
            $logName = [System.IO.Path]::ChangeExtension($script, '.log')
            $log = Join-Path $LogDir $logName
            $tail = '(no log written: PowerShell could not run the script at all)'
            if (Test-Path -LiteralPath $log) { $tail = (@(Get-Content -LiteralPath $log -Tail 8) -join "`r`n    ") }
            return "$why. Last lines of logs\$logName`:`r`n    $tail"
        }
    }
    return $null
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Set-Content -LiteralPath $LogFile -Value ''
Write-Log "launcher.ps1 starting (PowerShell $($PSVersionTable.PSVersion))"
Write-Log "settings: $(($Settings | ConvertTo-Json -Depth 5 -Compress))"

$helpers = @()
# Set when the game has exited: tells amdaemon.ps1 to save and stop (gun / crosshair watch the game themselves).
$stopEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'PsAm_DaemonStop')
[void]$stopEvent.Reset()
try {
    $paths = Get-GamePaths $Settings.GamePath
    if (Get-Process -Name 'amdaemon' -ErrorAction SilentlyContinue) { throw 'the original amdaemon.exe is running; close it first' }
    if (Get-Process -Name 'Hodzero-Win64-Shipping' -ErrorAction SilentlyContinue) { throw 'the game is already running; close it first' }

    # key mapping for amdaemon.ps1: Action=Key,... (no spaces: one command line argument)
    $daemonKeys = @($KeyActions | Where-Object { @('Reload', 'Crosshair', 'Exit') -notcontains $_[0] } |
        ForEach-Object { '{0}={1}' -f $_[0], $Settings.KeyMapping[$_[0]] }) -join ','
    $crossKey = [string]$Settings.KeyMapping['Crosshair']

    # game command line
    # fullscreen at the desktop resolution
    $gameArgLine = '-FullScreen -ResX={0} -ResY={1}' -f $screen.Width, $screen.Height

    # a stale "ready" event from an earlier run would let us start too early
    $ev = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'PsAm_DaemonReady')
    [void]$ev.Reset()

    # 1. daemon
    $daemon = Start-Helper 'amdaemon.ps1' @("-ConfigPath `"$($paths.Config)`"", "-LauncherPid $PID", "-Keys `"$daemonKeys`"")
    $helpers += $daemon
    $err = Wait-Helper $ev $daemon 'amdaemon.ps1' 20000
    $ev.Dispose()
    if ($err) { throw $err }
    Write-Log 'amdaemon ready'

    # 2. game, suspended
    [PsAmLaunch]::StartSuspended($paths.Exe, $gameArgLine, $paths.AppDir)
    $gamePid = [PsAmLaunch]::Pid
    Write-Log "game created suspended (pid $gamePid): $gameArgLine"

    # 3. gun, patches the game before it runs
    $gunArgs = @("-GamePid $gamePid")
    $gunArgs += "-ReloadKey $($Settings.KeyMapping['Reload'])"
    $gunEv = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, "PsAm_GunReady_$gamePid")
    $gun = Start-Helper 'gun.ps1' $gunArgs
    $helpers += $gun
    $err = Wait-Helper $gunEv $gun 'gun.ps1' 20000
    $gunEv.Dispose()
    if ($err) { Write-Log "WARNING: $err"; Write-Log 'starting the game without the gun' } else { Write-Log 'gun ready' }

    # 4. language, patches the game before it runs
    $langEv = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, "PsAm_LanguageReady_$gamePid")
    $langProc = Start-Helper 'language.ps1' @("-GamePid $gamePid", "-Language $($Settings.Language)")
    $helpers += $langProc
    $err = Wait-Helper $langEv $langProc 'language.ps1' 20000
    $langEv.Dispose()
    if ($err) { Write-Log "WARNING: $err"; Write-Log 'starting the game with its own language setting' } else { Write-Log 'language set' }

    # 5. crosshair (started before the game runs, so its window does not take focus from the game)
    $crossArgs = @("-GamePid $gamePid", "-ToggleKey $crossKey")
    if ($Settings.CrosshairHidden) { $crossArgs += '-Hidden' }
    $helpers += Start-Helper 'crosshair.ps1' $crossArgs

    # 6. go
    [PsAmLaunch]::Resume()
    Write-Log 'game resumed'

    # 7. rendering resolution and VSync (sets values the game creates once running)
    $renderArgs = @("-GamePid $gamePid", "-Percent $($Settings.RenderScale)")
    if ($Settings.VSync) { $renderArgs += '-VSync' }
    $helpers += Start-Helper 'render.ps1' $renderArgs

    # exit key: closes the game like Alt+F4 while its window has the focus; forced after 5 s
    $exitVk = [int][System.Windows.Forms.Keys]$Settings.KeyMapping['Exit']
    $forceAt = $null
    while (-not [PsAmLaunch]::WaitExit(50)) {
        if (-not $forceAt -and [PsAmLaunch]::KeyDownInGame($exitVk)) {
            Write-Log "exit key ($($Settings.KeyMapping['Exit'])) pressed: closing the game"
            [PsAmLaunch]::CloseGameWindow()
            $forceAt = (Get-Date).AddSeconds(5)
        }
        if ($forceAt -and (Get-Date) -ge $forceAt) {
            Write-Log 'the game did not close within 5 s: stopping it'
            [PsAmLaunch]::Kill()
            $forceAt = (Get-Date).AddSeconds(60)
        }
    }
    Write-Log 'game exited'
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    [PsAmLaunch]::Kill()
    [void][System.Windows.Forms.MessageBox]::Show("Launch failed:`n$($_.Exception.Message)", $Title, 'OK', 'Error')
}
finally {
    # ask amdaemon to stop; gun / crosshair stop by themselves when the game exits. Give them time to save.
    [void]$stopEvent.Set()
    $deadline = (Get-Date).AddSeconds(10)
    foreach ($h in $helpers) {
        $left = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
        if (-not $h.WaitForExit($left)) {
            Write-Log "stopping $($h.Id) (did not exit by itself)"
            try { $h.Kill() } catch {}
        }
    }
    $stopEvent.Dispose()
    Write-Log 'done'
}
