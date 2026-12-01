<#
.SYNOPSIS
    gun.ps1 - light gun emulation for House of the Dead: Scarlet Dawn (mouse -> gun sensor board).

.DESCRIPTION
    The game talks to its gun sensor board itself over COM1 (38400 baud, GunSensor.cpp):
      reset byte 0x04            -> board replies 2 bytes [x, NOT x]
      text commands "S P2", "S Fn" -> board replies 75 8A
      poll byte 0x08 every frame -> board replies 11 bytes:
          0-1 P1 X (10 bit, big endian), 2-3 P1 Y, 4-5 P2 X, 6-7 P2 Y,
          8 buttons (bit5 P1 trigger, bit7 P1 off-screen, bit4 P2 trigger, bit6 P2 off-screen),
          9 unused, 10 checksum = NOT(sum of bytes 0..9)

    This script injects a small stub into the game process and redirects only the gun sensor's
    serial calls (open / configure / write / read) to it. The stub answers like the board and
    returns the packet this script keeps updating from the mouse. No driver, no virtual COM port.
    The stub's poll path also runs one pending UObject::ProcessEvent request per frame on the game
    thread (used by crosshair.ps1).

    It must patch the game before the gun sensor is created, i.e. while the game is still suspended:
    launcher.ps1 starts the game suspended, runs this script, waits for the named event
    "PsAm_GunReady_<pid>" and only then resumes the game. The stub address is published in the
    named shared memory "PsAm_GunInfo_<pid>" (u64) for crosshair.ps1.

    Mouse: aim inside the game window, left = shoot, right = reload (shot pointing off-screen).
    -ReloadKey adds a keyboard key that reloads like the right mouse button.
    The script stops when the game exits.

    Requires Windows PowerShell 5.1 (Windows 10 / 11).
#>
param(
    # Process id of the (suspended) game.
    [Parameter(Mandatory = $true)][int]$GamePid,
    # Keyboard key that also reloads (System.Windows.Forms.Keys name; empty = none).
    [string]$ReloadKey = '',
    # Log file. Default: logs\gun.log next to this script.
    [string]$LogFile = '',
    [int]$PollMs = 4
)

$ErrorActionPreference = 'Stop'

# Folder of this script. Taken from $MyInvocation in the script body: Windows PowerShell 5.1 leaves
# the automatic script-root variable empty inside param() defaults when started with powershell.exe -File.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $LogFile) { $LogFile = Join-Path $ScriptDir 'logs\gun.log' }

# Window title, so each script's window is easy to spot.
try { $Host.UI.RawUI.WindowTitle = 'HOTD SD - gun.ps1' } catch {}

# What this script does, shown at the top of its window.
Write-Host 'gun.ps1 - light gun emulation with the mouse.' -ForegroundColor Cyan
Write-Host 'Patches the game so it reads the gun from this script instead of the serial gun board.' -ForegroundColor Cyan
Write-Host 'Mouse: aim, left = shoot, right = reload (aim off screen).' -ForegroundColor Cyan
if ($ReloadKey) { Write-Host "Reload key: $ReloadKey" -ForegroundColor Cyan }
Write-Host ''

# Start the log right away, so a failure anywhere (even before the main try block) is recorded.
New-Item -ItemType Directory -Force -Path (Split-Path $LogFile) | Out-Null
Set-Content -LiteralPath $LogFile -Value ''
trap {
    Add-Content -LiteralPath $LogFile -Value ('{0:HH:mm:ss.fff} FATAL: {1} (line {2})' -f (Get-Date), $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    break
}

$VK_LBUTTON = 0x01       # mouse left  = P1 trigger
$VK_RBUTTON = 0x02       # mouse right = P1 reload (trigger while pointing off-screen)
# optional keyboard key for reload (0 = none)
Add-Type -AssemblyName System.Windows.Forms
function ConvertTo-Vk([string]$keyName) {
    if (-not $keyName) { return 0 }
    $vk = 0
    try { $vk = [int][System.Windows.Forms.Keys]$keyName } catch {}
    if ($vk -le 0 -or $vk -gt 0xFE) { throw "unknown key '$keyName'" }
    return $vk
}
$VK_RELOAD_KEY = ConvertTo-Vk $ReloadKey

# ---------------------------------------------------------------------------
# Stub and patch sites (Hodzero-Win64-Shipping.exe, image base 0x140000000, no ASLR)
# ---------------------------------------------------------------------------
# Machine code: open/configure -> 'mov al,1; ret' (+0x00); write -> remember first byte, return
# length (+0x10); read -> reply by last command (+0x40): 0x04 reset -> 00 FF, 0x08 poll -> 11-byte
# packet from +0x210 (and run a pending ProcessEvent(OBJ, FUNC, PARAMS) when REQ != DONE),
# anything else -> 75 8A.
$STUB_HEX    = 'B001C3000000000000000000000000000FB6028805E70100004489C0C300000000000000000000000000000000000000000000000000000000000000000000000FB605B90100003C0874353C04740B66C702758AB802000000C366C70200FFB802000000C3000000000000000000000000000000000000000000000000000000488B05890100004889028B058701000040894207FF05860100008B05900100003B058E01000074318905860100004883EC28488B0D870100004885C97417488B15830100004C8D0584010000488B01FF90F80100004883C428B80B000000C3'
$STUB_SIZE   = 0x1000
$DATA_PACKET = 0x210
$DATA_POLLS  = 0x220
$IMAGE_BASE  = 0x140000000
# Only the gun sensor's own call sites are redirected (the LED controller keeps its real port).
$PATCHES = @(
    @{ Site = 0x1401E16B7; Old = 0x1401E4670; Stub = 0x00; Name = 'open COM1' }
    @{ Site = 0x1401E16E2; Old = 0x1401E4510; Stub = 0x00; Name = 'configure port' }
    @{ Site = 0x1401E1F6E; Old = 0x1401E47C0; Stub = 0x10; Name = 'write command' }
    @{ Site = 0x1401E1F9C; Old = 0x1401E4770; Stub = 0x40; Name = 'read command reply' }
    @{ Site = 0x1401E271E; Old = 0x1401E47C0; Stub = 0x10; Name = 'write position poll' }
    @{ Site = 0x1401E285B; Old = 0x1401E4770; Stub = 0x40; Name = 'read position packet' }
)

# ---------------------------------------------------------------------------
# Native helpers
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.Core
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PsAmGun {
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vKey);
    public static bool IsDown(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }

    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hwnd, out RECT r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr hwnd, ref POINT p);
    // Work in real screen pixels, like the game (Unreal is DPI-aware). Without this, Windows display
    // scaling can report the cursor and the game window in different units.
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    public static void MakeDpiAware() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4) /*PER_MONITOR_AWARE_V2*/)) return; }
        catch (EntryPointNotFoundException) { }   // Windows 10 before 1703
        SetProcessDPIAware();
    }

    // "WxH at (x,y)": client area size and its top-left corner on the screen (for the log).
    public static string ClientInfo(IntPtr hwnd) {
        RECT r; POINT o = new POINT();
        if (hwnd == IntPtr.Zero || !GetClientRect(hwnd, out r) || !ClientToScreen(hwnd, ref o)) return "unknown";
        return (r.Right - r.Left) + "x" + (r.Bottom - r.Top) + " at (" + o.X + "," + o.Y + ")";
    }

    // Cursor position relative to the window client area, as fractions (0..1 inside the window).
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO mi);

    // Cursor position relative to the monitor showing the window, as fractions (0..1 on it).
    public static bool CursorOnMonitor(IntPtr hwnd, out double nx, out double ny) {
        nx = -1; ny = -1;
        POINT p;
        if (hwnd == IntPtr.Zero || !GetCursorPos(out p)) return false;
        MONITORINFO mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(mi);
        if (!GetMonitorInfo(MonitorFromWindow(hwnd, 2 /*MONITOR_DEFAULTTONEAREST*/), ref mi)) return false;
        RECT r = mi.rcMonitor;
        int w = r.Right - r.Left, h = r.Bottom - r.Top;
        if (w <= 0 || h <= 0) return false;
        nx = (double)(p.X - r.Left) / w; ny = (double)(p.Y - r.Top) / h;
        return nx >= 0 && nx < 1 && ny >= 0 && ny < 1;
    }


    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, UIntPtr n, uint type, uint prot);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool VirtualProtectEx(IntPtr h, IntPtr a, UIntPtr n, uint prot, out uint old);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool FlushInstructionCache(IntPtr h, IntPtr a, UIntPtr n);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);

    public static IntPtr Process = IntPtr.Zero;

    public static void Open(int pid) {
        // VM_OPERATION | VM_READ | VM_WRITE | QUERY_INFORMATION | SYNCHRONIZE
        Process = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400 | 0x00100000, false, pid);
        if (Process == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "OpenProcess failed");
    }
    public static bool HasExited() { return Process == IntPtr.Zero || WaitForSingleObject(Process, 0) == 0; }

    public static byte[] Read(long addr, int n) {
        var b = new byte[n]; IntPtr done;
        if (!ReadProcessMemory(Process, new IntPtr(addr), b, new IntPtr(n), out done) || done.ToInt64() != n)
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "ReadProcessMemory failed at 0x" + addr.ToString("X"));
        return b;
    }
    // Write to memory we allocated ourselves (already writable).
    public static bool WriteRaw(long addr, byte[] b) {
        IntPtr done; return WriteProcessMemory(Process, new IntPtr(addr), b, new IntPtr(b.Length), out done);
    }
    // Write into the game's code.
    public static void Patch(long addr, byte[] b) {
        uint old;
        if (!VirtualProtectEx(Process, new IntPtr(addr), new UIntPtr((uint)b.Length), 0x40, out old))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "VirtualProtectEx failed");
        IntPtr done;
        bool ok = WriteProcessMemory(Process, new IntPtr(addr), b, new IntPtr(b.Length), out done);
        uint tmp; VirtualProtectEx(Process, new IntPtr(addr), new UIntPtr((uint)b.Length), old, out tmp);
        if (!ok) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "WriteProcessMemory failed");
        FlushInstructionCache(Process, new IntPtr(addr), new UIntPtr((uint)b.Length));
    }
    // Allocate RWX memory within +-2 GB of 'near' so rel32 calls can reach it.
    public static long AllocNear(long near, int size) {
        for (long d = 0x1000000; d < 0x70000000; d += 0x100000) {
            foreach (long a in new long[] { near + 0x4000000 + d, near - d }) {
                IntPtr p = VirtualAllocEx(Process, new IntPtr(a), new UIntPtr((uint)size), 0x3000, 0x40);
                if (p != IntPtr.Zero) return p.ToInt64();
            }
        }
        throw new Exception("No free memory near 0x" + near.ToString("X"));
    }
}
'@

function Write-Log([string]$msg) {
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $msg
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

# 11-byte position packet for the stub (P2 is reported pointing off-screen).
function New-GunPacket([int]$x1, [int]$y1, [bool]$trigger, [bool]$onScreen) {
    $btn = 0x40                                    # P2 off-screen (bit 6 is active-low "on screen")
    if ($trigger) { $btn = $btn -bor 0x20 }       # P1 trigger
    if (-not $onScreen) { $btn = $btn -bor 0x80 } # P1 off-screen (bit 7 active-low)
    $p = [byte[]](($x1 -shr 8), ($x1 -band 0xFF), ($y1 -shr 8), ($y1 -band 0xFF), 1, 0xFF, 1, 0xFF, $btn, 0, 0)
    $sum = 0; for ($i = 0; $i -lt 10; $i++) { $sum += $p[$i] }
    $p[10] = [byte]((-bnot $sum) -band 0xFF)       # checksum = NOT(sum of bytes 0..9)
    return , $p
}

Write-Log "gun.ps1 starting (game pid $GamePid)"

$readyEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, "PsAm_GunReady_$GamePid")
$info = $null
$infoAcc = $null
$stubBase = 0

[PsAmGun]::MakeDpiAware()
try {
    [PsAmGun]::Open($GamePid)

    # --- inject ----------------------------------------------------------------
    try {
        $mz = [PsAmGun]::Read($IMAGE_BASE, 2)
        if ($mz[0] -ne 0x4D -or $mz[1] -ne 0x5A) { throw 'game image is not at the expected base address' }
        foreach ($g in $PATCHES) {   # verify every site before touching anything
            $b = [PsAmGun]::Read($g.Site, 5)
            $target = $g.Site + 5 + [BitConverter]::ToInt32($b, 1)
            if ($b[0] -ne 0xE8 -or $target -ne $g.Old) {
                throw ("unexpected code at 0x{0:X} ({1}); only the known Hodzero-Win64-Shipping.exe is supported" -f $g.Site, $g.Name)
            }
        }
        $stubBase = [PsAmGun]::AllocNear(0x1401E0000, $STUB_SIZE)
        $stub = New-Object byte[] $STUB_SIZE
        $code = [byte[]]($STUB_HEX -split '(..)' -ne '' | ForEach-Object { [Convert]::ToByte($_, 16) })
        [Array]::Copy($code, $stub, $code.Length)
        $pkt = New-GunPacket 512 512 $false $true
        [Array]::Copy($pkt, 0, $stub, $DATA_PACKET, $pkt.Length)
        if (-not [PsAmGun]::WriteRaw($stubBase, $stub)) { throw 'could not write the gun stub' }
        foreach ($g in $PATCHES) {
            $rel = [int](($stubBase + $g.Stub) - ($g.Site + 5))
            [PsAmGun]::Patch($g.Site, ([byte[]](,0xE8) + [BitConverter]::GetBytes($rel)))
            Write-Log ("redirected {0} at 0x{1:X}" -f $g.Name, $g.Site)
        }
        Write-Log ("stub injected at 0x{0:X}; mouse left = shoot, right = reload; reload key = '{1}'" -f $stubBase, $ReloadKey)
    } catch {
        Write-Log "injection failed ($($_.Exception.Message)); the game will run without gun emulation"
        $stubBase = 0
    }

    # publish the stub address for crosshair.ps1, then let the launcher resume the game
    $info = [System.IO.MemoryMappedFiles.MemoryMappedFile]::CreateOrOpen("PsAm_GunInfo_$GamePid", 16)
    $infoAcc = $info.CreateViewAccessor(0, 16)
    $infoAcc.Write([long]0, [long]$stubBase)
    [void]$readyEvent.Set()
    if (-not $stubBase) { return }

    # --- mouse -> gun packet -----------------------------------------------------
    $gameProc = [System.Diagnostics.Process]::GetProcessById($GamePid)
    $gameWnd = [IntPtr]::Zero
    $lastGun = ''
    $lastTrigger = $false
    $lastPolls = 0
    $lastArea = ''
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextSlowTick = 0
    while ($true) {
        $nx = 0.0; $ny = 0.0
        $inside = [PsAmGun]::CursorOnMonitor($gameWnd, [ref]$nx, [ref]$ny)
        $reload = [PsAmGun]::IsDown($VK_RBUTTON) -or ($VK_RELOAD_KEY -and [PsAmGun]::IsDown($VK_RELOAD_KEY))
        $trigger = [PsAmGun]::IsDown($VK_LBUTTON) -or $reload
        $onScreen = $inside -and -not $reload
        $gx = [int][Math]::Round([Math]::Min([Math]::Max($nx, 0), 1) * 1023)
        $gy = [int][Math]::Round([Math]::Min([Math]::Max($ny, 0), 1) * 1023)
        $key = "$gx,$gy,$trigger,$onScreen"
        if ($key -ne $lastGun) {
            [void][PsAmGun]::WriteRaw($stubBase + $DATA_PACKET, (New-GunPacket $gx $gy $trigger $onScreen))
            if ($trigger -ne $lastTrigger) { Write-Log ("trigger {0} at ({1},{2}){3}" -f $(if ($trigger) { 'DOWN' } else { 'up' }), $gx, $gy, $(if ($onScreen) { '' } else { ' off-screen' })) }
            $lastGun = $key; $lastTrigger = $trigger
        }

        if ($sw.ElapsedMilliseconds -ge $nextSlowTick) {
            $nextSlowTick = $sw.ElapsedMilliseconds + 1000
            if ([PsAmGun]::HasExited()) { Write-Log 'game exited - stopping'; break }
            # re-check every second: the first window can be a splash screen that later closes
            $gameProc.Refresh()
            $w = $gameProc.MainWindowHandle
            if ($w -ne [IntPtr]::Zero -and $w -ne $gameWnd) {
                $gameWnd = $w
                Write-Log ("tracking game window 0x{0:X} '{1}'" -f $w.ToInt64(), $gameProc.MainWindowTitle)
            }
            # log the game area whenever it moves or changes size (aiming maps the cursor to it)
            $area = [PsAmGun]::ClientInfo($gameWnd)
            if ($gameWnd -ne [IntPtr]::Zero -and $area -ne $lastArea) {
                $scr = [System.Windows.Forms.Screen]::FromHandle($gameWnd).Bounds
                Write-Log ("game window {0}, screen {1}x{2}; aiming over the whole screen" -f $area, $scr.Width, $scr.Height)
                $lastArea = $area
            }
            $polls = [BitConverter]::ToUInt32([PsAmGun]::Read($stubBase + $DATA_POLLS, 4), 0)
            if ($lastPolls -eq 0 -and $polls -gt 0) { Write-Log 'the game is polling the emulated gun board' }
            $lastPolls = $polls
        }
        Start-Sleep -Milliseconds $PollMs
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
finally {
    [void]$readyEvent.Set()      # never leave the launcher waiting
    if ($infoAcc) { $infoAcc.Dispose() }
    if ($info) { $info.Dispose() }
    $readyEvent.Dispose()
}
