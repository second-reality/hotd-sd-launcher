<#
.SYNOPSIS
    crosshair.ps1 - show / hide the cross in House of the Dead: Scarlet Dawn (key H).

.DESCRIPTION
    The small cross is the game's mouse cursor: its player controller (MouseShoot_C) turns on
    APlayerController.bShowMouseCursor with the Crosshairs shape. A few weapons also draw an
    in-game sight (ST_WeaponParamter.bDrawSight in the weapon DataTable).

    The toggle key (default S) switches both, inside the game (no Windows cursor change):
      - clears / restores the bShowMouseCursor bit of the live MouseShoot_C object,
      - clears / restores bDrawSight in every weapon row (originals are remembered),
      - asks the game to call its own BP_GameUIManager.SetSightVisibility(PlayerId, visible)
        through the stub injected by gun.ps1 (skipped if the gun stub is not there),
      - posts a mouse move + X2 button message to the game window so Unreal re-evaluates the
        cursor immediately.
    Objects are found by walking Unreal's object array (GUObjectArray 0x1431D2C60) and name
    table (GNames 0x1431C99E0) with ReadProcessMemory. While hidden, the change is re-applied
    every 2 seconds. The script stops when the game exits.

    Requires Windows PowerShell 5.1 (Windows 10 / 11).
#>
param(
    # Process id of the running game.
    [Parameter(Mandatory = $true)][int]$GamePid,
    # Start with the cross hidden.
    [switch]$Hidden,
    # Key that shows / hides the cross (System.Windows.Forms.Keys name).
    [string]$ToggleKey = 'S',
    [int]$Players = 2,
    # Log file. Default: logs\crosshair.log next to this script.
    [string]$LogFile = '',
    [int]$PollMs = 15
)

$ErrorActionPreference = 'Stop'

# Folder of this script. Taken from $MyInvocation in the script body: Windows PowerShell 5.1 leaves
# the automatic script-root variable empty inside param() defaults when started with powershell.exe -File.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $LogFile) { $LogFile = Join-Path $ScriptDir 'logs\crosshair.log' }

# Window title, so each script's window is easy to spot.
try { $Host.UI.RawUI.WindowTitle = 'HOTD SD - crosshair.ps1' } catch {}

# What this script does, shown at the top of its window.
Write-Host 'crosshair.ps1 - shows / hides the in-game cross.' -ForegroundColor Cyan
Write-Host "Press $ToggleKey to toggle; the original setting is restored when the game exits." -ForegroundColor Cyan
Write-Host ''

# Start the log right away, so a failure anywhere (even before the main try block) is recorded.
New-Item -ItemType Directory -Force -Path (Split-Path $LogFile) | Out-Null
Set-Content -LiteralPath $LogFile -Value ''
trap {
    Add-Content -LiteralPath $LogFile -Value ('{0:HH:mm:ss.fff} FATAL: {1} (line {2})' -f (Get-Date), $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    break
}

Add-Type -AssemblyName System.Windows.Forms
$VK_SIGHT = 0
try { $VK_SIGHT = [int][System.Windows.Forms.Keys]$ToggleKey } catch {}
if ($VK_SIGHT -le 0 -or $VK_SIGHT -gt 0xFE) { throw "unknown key '$ToggleKey'" }
$maxPlayer = $Players

# gun.ps1 stub data (request a ProcessEvent call on the game thread)
$STUB_REQ    = 0x230
$STUB_DONE   = 0x234
$STUB_OBJ    = 0x240
$STUB_FUNC   = 0x248
$STUB_PARAMS = 0x250
$STUB_PARAMS_SIZE = 0x40

# ---------------------------------------------------------------------------
# Native helpers
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.Core
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PsAmMem {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);

    public static IntPtr Process = IntPtr.Zero;
    public static void Open(int pid) {
        // VM_OPERATION | VM_READ | VM_WRITE | QUERY_INFORMATION | SYNCHRONIZE
        Process = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400 | 0x00100000, false, pid);
        if (Process == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "OpenProcess failed");
    }
    public static bool HasExited() { return Process == IntPtr.Zero || WaitForSingleObject(Process, 0) == 0; }
    public static byte[] TryRead(long addr, int n) {
        var b = new byte[n]; IntPtr done;
        return (ReadProcessMemory(Process, new IntPtr(addr), b, new IntPtr(n), out done) && done.ToInt64() == n) ? b : null;
    }
    public static bool WriteRaw(long addr, byte[] b) {
        IntPtr done; return WriteProcessMemory(Process, new IntPtr(addr), b, new IntPtr(b.Length), out done);
    }
}

public static class PsAmCross {
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vKey);
    public static bool IsDown(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }

    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern bool ScreenToClient(IntPtr hwnd, ref POINT p);
    // Work in real screen pixels, like the game (Unreal is DPI-aware). Without this, Windows display
    // scaling can report the cursor and the game window in different units.
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    public static void MakeDpiAware() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4) /*PER_MONITOR_AWARE_V2*/)) return; }
        catch (EntryPointNotFoundException) { }   // Windows 10 before 1703
        SetProcessDPIAware();
    }
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    // Makes Unreal re-evaluate the mouse cursor now: a mouse move plus an X2 ("side button 2") press/release,
    // posted as window messages. The game binds nothing to X2 and the gun trigger comes from the emulated board.
    public static void RefreshGameCursor(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return;
        POINT p; if (!GetCursorPos(out p) || !ScreenToClient(hwnd, ref p)) return;
        IntPtr pos = new IntPtr(((p.Y & 0xFFFF) << 16) | (p.X & 0xFFFF));
        PostMessage(hwnd, 0x0200 /*WM_MOUSEMOVE*/, IntPtr.Zero, pos);
        PostMessage(hwnd, 0x020B /*WM_XBUTTONDOWN*/, new IntPtr((2 << 16) | 0x0040 /*XBUTTON2, MK_XBUTTON2*/), pos);
        PostMessage(hwnd, 0x020C /*WM_XBUTTONUP*/, new IntPtr(2 << 16), pos);
    }
}

// Read-only walk of Unreal Engine 4.18 objects in the game (addresses from Hodzero-Win64-Shipping.exe).
public static class PsAmUE {
    const long GUObjectArray = 0x1431D2C60;   // FUObjectArray; objects at +0x10 (FUObjectItem[] 0x18 each), count at +0x1C
    const long GNamesPtr     = 0x1431C99E0;   // TNameEntryArray*: chunk pointers, 16384 FNameEntry* per chunk, text at +0x10
    static System.Collections.Generic.Dictionary<int, string> names = new System.Collections.Generic.Dictionary<int, string>();

    public static long U64(long a) { var b = PsAmMem.TryRead(a, 8); return b == null ? 0 : BitConverter.ToInt64(b, 0); }
    public static int I32(long a) { var b = PsAmMem.TryRead(a, 4); return b == null ? 0 : BitConverter.ToInt32(b, 0); }

    public static string Name(int idx) {
        if (idx <= 0) return idx == 0 ? "None" : "";
        string s;
        if (names.TryGetValue(idx, out s)) return s;
        long tbl = U64(GNamesPtr); if (tbl == 0) return "";
        long chunk = U64(tbl + (long)(idx >> 14) * 8); if (chunk == 0) return "";
        long entry = U64(chunk + (long)(idx & 0x3FFF) * 8); if (entry == 0) return "";
        int hdr = I32(entry);
        var b = PsAmMem.TryRead(entry + 0x10, 128); if (b == null) return "";
        if ((hdr & 1) != 0) { s = System.Text.Encoding.Unicode.GetString(b); int z = s.IndexOf('\0'); if (z >= 0) s = s.Substring(0, z); }
        else { int z = Array.IndexOf(b, (byte)0); s = System.Text.Encoding.ASCII.GetString(b, 0, z < 0 ? b.Length : z); }
        names[idx] = s;
        return s;
    }
    public static string ObjName(long obj) { return obj == 0 ? "" : Name(I32(obj + 0x18)); }
    public static string ClassName(long obj) { return obj == 0 ? "" : ObjName(U64(obj + 0x10)); }
    // FNames are case-insensitive; the table keeps the first spelling registered (e.g. "PlayerId" for "PlayerID").
    public static bool Same(string a, string b) { return string.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

    // Finds a live (non-default) instance of className and its function funcName. Returns { instance, function }.
    public static long[] Find(string className, string funcName) {
        long items = U64(GUObjectArray + 0x10); int num = I32(GUObjectArray + 0x1C);
        long inst = 0, func = 0;
        var classNames = new System.Collections.Generic.Dictionary<long, string>();
        const int batch = 4096;
        for (int i = 0; i < num && (inst == 0 || func == 0); i += batch) {
            int n = Math.Min(batch, num - i);
            var buf = PsAmMem.TryRead(items + (long)i * 0x18, n * 0x18); if (buf == null) continue;
            for (int k = 0; k < n; k++) {
                long obj = BitConverter.ToInt64(buf, k * 0x18); if (obj == 0) continue;
                var h = PsAmMem.TryRead(obj + 0x10, 0x18); if (h == null) continue;      // Class, Name, Outer
                long cls = BitConverter.ToInt64(h, 0); int nameIdx = BitConverter.ToInt32(h, 8); long outer = BitConverter.ToInt64(h, 0x10);
                string cn;
                if (!classNames.TryGetValue(cls, out cn)) { cn = ObjName(cls); classNames[cls] = cn; }
                if (inst == 0 && Same(cn, className)) { if (!Name(nameIdx).StartsWith("Default__", StringComparison.OrdinalIgnoreCase)) inst = obj; }
                else if (func == 0 && Same(cn, "Function") && Same(Name(nameIdx), funcName) && Same(ObjName(outer), className)) func = obj;
            }
        }
        return new long[] { inst, func };
    }
    // Offset of a parameter inside a UFunction's parameter block (UProperty::Offset_Internal +0x44).
    // Tries UStruct::Children (+0x38) / UField::Next (+0x28) first, then UStruct::PropertyLink (+0x58) / UProperty::PropertyLinkNext (+0x50).
    public static int ParamOffset(long func, string prop) {
        int n = 0;
        for (long p = U64(func + 0x38); p != 0 && n < 64; p = U64(p + 0x28), n++) if (Same(ObjName(p), prop)) return I32(p + 0x44);
        n = 0;
        for (long p = U64(func + 0x58); p != 0 && n < 64; p = U64(p + 0x50), n++) if (Same(ObjName(p), prop)) return I32(p + 0x44);
        return -1;
    }
    // All loaded UDataTable objects whose RowStruct is named structName (UDataTable::RowStruct +0x28).
    public static long[] FindDataTables(string structName) {
        long items = U64(GUObjectArray + 0x10); int num = I32(GUObjectArray + 0x1C);
        var found = new System.Collections.Generic.List<long>();
        var classNames = new System.Collections.Generic.Dictionary<long, string>();
        const int batch = 4096;
        for (int i = 0; i < num; i += batch) {
            int n = Math.Min(batch, num - i);
            var buf = PsAmMem.TryRead(items + (long)i * 0x18, n * 0x18); if (buf == null) continue;
            for (int k = 0; k < n; k++) {
                long obj = BitConverter.ToInt64(buf, k * 0x18); if (obj == 0) continue;
                long cls = U64(obj + 0x10);
                string cn;
                if (!classNames.TryGetValue(cls, out cn)) { cn = ObjName(cls); classNames[cls] = cn; }
                if (!Same(cn, "DataTable")) continue;
                if (ObjName(obj).StartsWith("Default__", StringComparison.OrdinalIgnoreCase)) continue;
                if (Same(ObjName(U64(obj + 0x28)), structName)) found.Add(obj);
            }
        }
        return found.ToArray();
    }
    // Bool field of a struct whose (user-defined, GUID-suffixed) name starts with prefix.
    // Returns { struct offset + byte offset, byte mask } or null. UBoolProperty: ByteOffset +0x71, ByteMask +0x72.
    public static int[] BoolField(long ustruct, string prefix) {
        int n = 0;
        for (long p = U64(ustruct + 0x38); p != 0 && n < 256; p = U64(p + 0x28), n++) {
            if (!ObjName(p).StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) continue;
            var b = PsAmMem.TryRead(p + 0x70, 4); if (b == null) return null;
            return new int[] { I32(p + 0x44) + b[1], b[2] };
        }
        return null;
    }
    // First live (non-default) instance of className.
    public static long FindInstance(string className) {
        long items = U64(GUObjectArray + 0x10); int num = I32(GUObjectArray + 0x1C);
        var classNames = new System.Collections.Generic.Dictionary<long, string>();
        const int batch = 4096;
        for (int i = 0; i < num; i += batch) {
            int n = Math.Min(batch, num - i);
            var buf = PsAmMem.TryRead(items + (long)i * 0x18, n * 0x18); if (buf == null) continue;
            for (int k = 0; k < n; k++) {
                long obj = BitConverter.ToInt64(buf, k * 0x18); if (obj == 0) continue;
                long cls = U64(obj + 0x10);
                string cn;
                if (!classNames.TryGetValue(cls, out cn)) { cn = ObjName(cls); classNames[cls] = cn; }
                if (Same(cn, className) && !ObjName(obj).StartsWith("Default__", StringComparison.OrdinalIgnoreCase)) return obj;
            }
        }
        return 0;
    }
    // Bool property of an object, searched through its class and super classes (UStruct::SuperStruct +0x30).
    // Returns { address, byte mask } or null.
    public static long[] BoolPropertyOf(long obj, string name) {
        int depth = 0;
        for (long cls = U64(obj + 0x10); cls != 0 && depth < 16; cls = U64(cls + 0x30), depth++) {
            var f = BoolField(cls, name);
            if (f != null) return new long[] { obj + f[0], f[1] };
        }
        return null;
    }

    // Row data pointers of a UDataTable (RowMap TMap<FName,uint8*> at +0x30: elements {FName, uint8*, hash} of 0x18 bytes).
    public static long[] Rows(long table) {
        long data = U64(table + 0x30); int num = I32(table + 0x38);
        var rows = new System.Collections.Generic.List<long>();
        if (data == 0 || num <= 0 || num > 10000) return rows.ToArray();
        var buf = PsAmMem.TryRead(data, num * 0x18); if (buf == null) return rows.ToArray();
        for (int i = 0; i < num; i++) {
            int nameIdx = BitConverter.ToInt32(buf, i * 0x18);
            long row = BitConverter.ToInt64(buf, i * 0x18 + 8);
            if (row > 0x10000 && nameIdx > 0 && Name(nameIdx).Length > 0 && PsAmMem.TryRead(row, 1) != null) rows.Add(row);
        }
        return rows.ToArray();
    }

    // Diagnostic dump of a UFunction: raw header and both property chains.
    public static string Describe(long func) {
        var sb = new System.Text.StringBuilder();
        var raw = PsAmMem.TryRead(func, 0xA0);
        if (raw != null) for (int i = 0; i < raw.Length; i += 8) sb.AppendFormat("+{0:X2}={1:X16} ", i, BitConverter.ToUInt64(raw, i));
        sb.Append("| Children:");
        int n = 0;
        for (long p = U64(func + 0x38); p != 0 && n < 16; p = U64(p + 0x28), n++)
            sb.AppendFormat(" [{0} {1} @{2:X} flags {3:X}]", ClassName(p), ObjName(p), I32(p + 0x44), U64(p + 0x38));
        sb.Append(" | PropertyLink:");
        n = 0;
        for (long p = U64(func + 0x58); p != 0 && n < 16; p = U64(p + 0x50), n++)
            sb.AppendFormat(" [{0} {1} @{2:X}]", ClassName(p), ObjName(p), I32(p + 0x44));
        return sb.ToString();
    }
}

'@

function Write-Log([string]$msg) {
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $msg
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

# Address of the stub injected by gun.ps1 (0 if not available).
function Get-StubBase {
    try {
        $m = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("PsAm_GunInfo_$GamePid")
        try { $a = $m.CreateViewAccessor(0, 16); try { return $a.ReadInt64(0) } finally { $a.Dispose() } } finally { $m.Dispose() }
    } catch { return 0 }
}

Write-Log "crosshair.ps1 starting (game pid $GamePid), $ToggleKey shows / hides the cross"

[PsAmCross]::MakeDpiAware()
try {
    [PsAmMem]::Open($GamePid)
    $gameProc = [System.Diagnostics.Process]::GetProcessById($GamePid)
    $gameWnd = [IntPtr]::Zero
    $stubBase = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextSlowTick = 0

    $sight = @{ Hidden = [bool]$Hidden; Obj = 0; Func = 0; OffPid = -1; OffVis = -1; NextScan = 0; NextHide = 0; KeyDown = $false; Req = 0
                Targets = $null; NextTableScan = 0; Original = @{}; Reported = $false }
    # The sight is a weapon property: ST_WeaponParamter.bDrawSight in the weapon DataTable rows.
    # Hiding clears that flag in every row (originals are remembered), so the game's own
    # BPC_GunTrigger.UpdateSightDisplay keeps the sight off; showing restores the original flags.
    function Get-SightFlagTargets {
        if ($sight.Targets) { return $sight.Targets }
        if ($sw.ElapsedMilliseconds -lt $sight.NextTableScan) { return $null }
        $sight.NextTableScan = $sw.ElapsedMilliseconds + 10000
        $targets = @()
        $tables = [PsAmUE]::FindDataTables('ST_WeaponParamter')
        foreach ($t in $tables) {
            $field = [PsAmUE]::BoolField([PsAmUE]::U64($t + 0x28), 'bDrawSight_')
            if (-not $field) { continue }
            foreach ($row in [PsAmUE]::Rows($t)) { $targets += [pscustomobject]@{ Addr = $row + $field[0]; Mask = $field[1] } }
        }
        if ($targets.Count -eq 0) { Write-Log "sight: weapon parameter table not found yet ($($tables.Count) tables)"; return $null }
        Write-Log ("sight: found {0} weapon parameter rows in {1} table(s)" -f $targets.Count, $tables.Count)
        $sight.Targets = $targets
        return $targets
    }
    function Set-SightFlags([bool]$hide) {
        $targets = Get-SightFlagTargets
        if (-not $targets) { return -1 }
        $changed = 0
        foreach ($t in $targets) {
            $cur = [PsAmMem]::TryRead($t.Addr, 1)
            if ($null -eq $cur) { continue }
            $key = [string]$t.Addr
            if ($hide) {
                if (-not $sight.Original.ContainsKey($key)) { $sight.Original[$key] = $cur[0] }
                $new = [byte]($cur[0] -band (-bnot $t.Mask) -band 0xFF)
            } else {
                if (-not $sight.Original.ContainsKey($key)) { continue }
                $new = [byte]$sight.Original[$key]
            }
            if ($new -ne $cur[0]) { [void][PsAmMem]::WriteRaw($t.Addr, [byte[]]@($new)); $changed++ }
        }
        if (-not $hide) { $sight.Original = @{} }
        return $changed
    }
    # The small cross is the game's mouse cursor: its player controller (MouseShoot_C) sets
    # APlayerController.bShowMouseCursor with the Crosshairs shape. Toggle that flag in the game.
    $cursor = @{ Ctrl = 0; Addr = 0; Mask = 0; NextScan = 0; Original = $null }
    function Set-CursorFlag([bool]$hide) {
        if (-not $cursor.Ctrl -or -not [PsAmUE]::Same([PsAmUE]::ClassName($cursor.Ctrl), 'MouseShoot_C')) {
            if ($sw.ElapsedMilliseconds -lt $cursor.NextScan) { return $false }
            $cursor.NextScan = $sw.ElapsedMilliseconds + 10000
            $cursor.Ctrl = [PsAmUE]::FindInstance('MouseShoot_C')
            if (-not $cursor.Ctrl) { Write-Log 'sight: player controller not found yet'; return $false }
            $f = [PsAmUE]::BoolPropertyOf($cursor.Ctrl, 'bShowMouseCursor')
            if (-not $f) { Write-Log 'sight: bShowMouseCursor not found'; $cursor.Ctrl = 0; return $false }
            $cursor.Addr = $f[0]; $cursor.Mask = [int]$f[1]
            Write-Log ("sight: found player controller 0x{0:X} (bShowMouseCursor at 0x{1:X} mask 0x{2:X})" -f $cursor.Ctrl, $cursor.Addr, $cursor.Mask)
        }
        $cur = [PsAmMem]::TryRead($cursor.Addr, 1)
        if ($null -eq $cur) { return $false }
        if ($null -eq $cursor.Original) { $cursor.Original = [byte]($cur[0] -band $cursor.Mask) }
        $new = if ($hide) { $cur[0] -band (-bnot $cursor.Mask) -band 0xFF } else { ($cur[0] -band (-bnot $cursor.Mask) -band 0xFF) -bor $cursor.Original }
        if ([byte]$new -ne $cur[0]) { [void][PsAmMem]::WriteRaw($cursor.Addr, [byte[]]@([byte]$new)) }
        if (-not $hide) { $cursor.Original = $null }
        return $true
    }
    function Find-SightTarget {
        if ($sight.Obj -and [PsAmUE]::Same([PsAmUE]::ClassName($sight.Obj), 'BP_GameUIManager_C')) { return $true }
        if ($sw.ElapsedMilliseconds -lt $sight.NextScan) { return $false }
        $sight.NextScan = $sw.ElapsedMilliseconds + 10000
        $r = [PsAmUE]::Find('BP_GameUIManager_C', 'SetSightVisibility')
        $sight.Obj = $r[0]; $sight.Func = $r[1]
        if (-not $sight.Obj -or -not $sight.Func) { Write-Log 'sight: game UI manager not found yet (only exists during gameplay)'; $sight.Obj = 0; return $false }
        $sight.OffPid = [PsAmUE]::ParamOffset($sight.Func, 'PlayerID')
        $sight.OffVis = [PsAmUE]::ParamOffset($sight.Func, 'bVisibility')
        if ($sight.OffPid -lt 0 -or $sight.OffVis -lt 0) {
            Write-Log ("sight: unexpected SetSightVisibility parameters (PlayerID @{0}, bVisibility @{1}); function dump: {2}" -f $sight.OffPid, $sight.OffVis, [PsAmUE]::Describe($sight.Func))
            $sight.Obj = 0; return $false
        }
        Write-Log ("sight: found BP_GameUIManager 0x{0:X}, SetSightVisibility 0x{1:X} (PlayerID @{2}, bVisibility @{3})" -f $sight.Obj, $sight.Func, $sight.OffPid, $sight.OffVis)
        return $true
    }
    # Asks the stub (game thread) to call BP_GameUIManager.SetSightVisibility(player, visible) for every player.
    function Set-SightVisibility([bool]$visible) {
        if (-not $stubBase -or -not (Find-SightTarget)) { return $false }
        for ($pl = 0; $pl -lt $maxPlayer; $pl++) {
            $params = New-Object byte[] $STUB_PARAMS_SIZE
            [Array]::Copy([BitConverter]::GetBytes([int]$pl), 0, $params, $sight.OffPid, 4)
            $params[$sight.OffVis] = [byte]([int]$visible)
            [void][PsAmMem]::WriteRaw($stubBase + $STUB_OBJ, [BitConverter]::GetBytes([long]$sight.Obj))
            [void][PsAmMem]::WriteRaw($stubBase + $STUB_FUNC, [BitConverter]::GetBytes([long]$sight.Func))
            [void][PsAmMem]::WriteRaw($stubBase + $STUB_PARAMS, $params)
            $sight.Req++
            [void][PsAmMem]::WriteRaw($stubBase + $STUB_REQ, [BitConverter]::GetBytes([int]$sight.Req))
            # the stub runs once per game frame; wait for it before queuing the next player
            for ($w = 0; $w -lt 50; $w++) {
                if ([PsAmUE]::I32($stubBase + $STUB_DONE) -eq $sight.Req) { break }
                Start-Sleep -Milliseconds 5
            }
        }
        return $true
    }
    while ($true) {
        # H: show / hide the cross
        $sightKey = [PsAmCross]::IsDown($VK_SIGHT)
        if ($sightKey -and -not $sight.KeyDown) {
            $sight.Hidden = -not $sight.Hidden
            $sight.NextScan = 0
            if ($sight.Hidden) {
                Write-Log 'sight: hide requested'
                $sight.NextHide = 0
            } else {
                $n = Set-SightFlags $false
                [void](Set-CursorFlag $false); $cursor.Logged = $false
                [PsAmCross]::RefreshGameCursor($gameWnd)
                $sent = Set-SightVisibility $true
                Write-Log ("sight: shown (restored {0} weapon flags{1})" -f [Math]::Max($n, 0), $(if ($sent) { '' } else { ', UI call not sent' }))
            }
        }
        $sight.KeyDown = $sightKey
        if ($sight.Hidden -and $sw.ElapsedMilliseconds -ge $sight.NextHide) {
            $sight.NextHide = $sw.ElapsedMilliseconds + 2000
            if ((Set-CursorFlag $true) -and -not $cursor.Logged) {
                [PsAmCross]::RefreshGameCursor($gameWnd)
                Write-Log 'sight: mouse cursor cross hidden'; $cursor.Logged = $true
            }
            $n = Set-SightFlags $true
            if ($n -gt 0) { Write-Log "sight: cleared the draw-sight flag of $n weapon rows" }
            elseif ($n -eq 0 -and $sight.Original.Count -gt 0 -and -not $sight.Reported) {
                $set = @($sight.Original.Values | Where-Object { $_ -ne 0 }).Count
                Write-Log "sight: $set of $($sight.Original.Count) weapon rows draw a sight"
                $sight.Reported = $true
            }
            $wasFound = [bool]$sight.Obj
            if ((Set-SightVisibility $false) -and -not $wasFound) { Write-Log 'sight: hidden' }
        }

        if ($sw.ElapsedMilliseconds -ge $nextSlowTick) {
            $nextSlowTick = $sw.ElapsedMilliseconds + 1000
            if ([PsAmMem]::HasExited()) { Write-Log 'game exited - stopping'; break }
            $gameProc.Refresh()
            $w = $gameProc.MainWindowHandle
            if ($w -ne [IntPtr]::Zero) { $gameWnd = $w }
            if (-not $stubBase) {
                $stubBase = Get-StubBase
                if ($stubBase) { Write-Log ("using the gun stub at 0x{0:X} for in-game UI calls" -f $stubBase) }
            }
        }
        Start-Sleep -Milliseconds $PollMs
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
finally {
    # leave the game as we found it
    if ($sight -and $sight.Hidden) {
        try { [void](Set-SightFlags $false); [void](Set-CursorFlag $false) } catch {}
    }
}
