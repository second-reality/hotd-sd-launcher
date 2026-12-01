<#
.SYNOPSIS
    render.ps1 - sets the rendering resolution and VSync of House of the Dead: Scarlet Dawn.

.DESCRIPTION
    Keeps console variables of the game at the chosen values while the game runs:
      r.ScreenPercentage            the game runs at the desktop resolution (fullscreen is a
                                    desktop-size window) and renders its 3D scene at this
                                    percentage of it, then scales the picture to the window;
                                    menus and text stay at the desktop resolution
      r.VSync                       0 = off (the game's default, with a 60 fps cap), 1 = on
    For each variable:
      - the game registers it at startup and stores its IConsoleVariable* (see $Vars),
      - the value lives where the variable's AsVariableFloat() / AsVariableInt() (vtable +0x40 /
        +0x38) points: that function is "lea rax, [rcx+N] / ret", so the value is at object + N
        (TConsoleVariableData: game thread value, then render thread value),
      - both values are written, and written again whenever the game changes them (its
        scalability and user settings set them during startup).

    Started by launcher.ps1 once the game runs; it stops when the game exits.

    Requires Windows PowerShell 5.1 (Windows 10 / 11).
#>
param(
    # Process id of the running game.
    [Parameter(Mandatory = $true)][int]$GamePid,
    # Rendering resolution in percent of the window size (100 = native).
    [ValidateRange(10, 400)][int]$Percent = 100,
    # Turn VSync on (the game's default is off).
    [switch]$VSync,
    # Log file. Default: logs\render.log next to this script.
    [string]$LogFile = ''
)

$ErrorActionPreference = 'Stop'

# Folder of this script. Taken from $MyInvocation in the script body: Windows PowerShell 5.1 leaves
# the automatic script-root variable empty inside param() defaults when started with powershell.exe -File.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $LogFile) { $LogFile = Join-Path $ScriptDir 'logs\render.log' }

# Window title, so each script's window is easy to spot.
try { $Host.UI.RawUI.WindowTitle = 'HOTD SD - render.ps1' } catch {}

# What this script does, shown at the top of its window.
Write-Host 'render.ps1 - rendering resolution.' -ForegroundColor Cyan
Write-Host "Keeps the game rendering its 3D scene at $Percent % of the screen resolution, VSync $(if ($VSync) { 'on' } else { 'off' })." -ForegroundColor Cyan
Write-Host ''

# Start the log right away, so a failure anywhere (even before the main try block) is recorded.
New-Item -ItemType Directory -Force -Path (Split-Path $LogFile) | Out-Null
Set-Content -LiteralPath $LogFile -Value ''
trap {
    Add-Content -LiteralPath $LogFile -Value ('{0:HH:mm:ss.fff} FATAL: {1} (line {2})' -f (Get-Date), $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    break
}

# Console variables to keep: where the game stores their IConsoleVariable* (set when registered),
# the vtable slot of their AsVariableFloat / AsVariableInt, and the wanted value (4 bytes).
$Vars = @(
    [pscustomobject]@{ Name = 'r.ScreenPercentage'; Ptr = 0x143092FE0; Slot = 0x40; Float = $true
                       Value = [BitConverter]::GetBytes([float]$Percent); Addr = 0; Sets = 0 }
    [pscustomobject]@{ Name = 'r.VSync';            Ptr = 0x1430931A8; Slot = 0x38; Float = $false
                       Value = [BitConverter]::GetBytes([int]$(if ($VSync) { 1 } else { 0 })); Addr = 0; Sets = 0 }
)

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PsAmRender {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);

    static IntPtr Process = IntPtr.Zero;
    public static void Open(int pid) {
        // PROCESS_VM_OPERATION | PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_QUERY_INFORMATION | SYNCHRONIZE
        Process = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400 | 0x00100000, false, pid);
        if (Process == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "OpenProcess failed");
    }
    // null when the memory cannot be read
    public static byte[] Read(long addr, int n) {
        byte[] b = new byte[n]; IntPtr done;
        return ReadProcessMemory(Process, new IntPtr(addr), b, new IntPtr(n), out done) ? b : null;
    }
    public static bool Write(long addr, byte[] b) {
        IntPtr done;
        return WriteProcessMemory(Process, new IntPtr(addr), b, new IntPtr(b.Length), out done);
    }
    public static bool HasExited() { return Process == IntPtr.Zero || WaitForSingleObject(Process, 0) == 0; }
}
'@

function Write-Log([string]$msg) {
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $msg
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

# Address of a variable's value (game thread copy; the render thread copy follows),
# 0 while the variable is not registered yet, -1 when the code is not the expected one.
function Find-ValueAddress($var) {
    $b = [PsAmRender]::Read($var.Ptr, 8)
    if ($null -eq $b) { return -1 }
    $obj = [BitConverter]::ToInt64($b, 0)
    if ($obj -eq 0) { return 0 }
    $b = [PsAmRender]::Read($obj, 8)
    if ($null -eq $b) { return 0 }
    $vtable = [BitConverter]::ToInt64($b, 0)
    $b = [PsAmRender]::Read($vtable + $var.Slot, 8)
    if ($null -eq $b) { return 0 }
    $fn = [BitConverter]::ToInt64($b, 0)
    $code = [PsAmRender]::Read($fn, 8)
    if ($null -eq $code) { return -1 }
    # lea rax, [rcx+disp8] / ret   or   lea rax, [rcx+disp32] / ret
    if ($code[0] -eq 0x48 -and $code[1] -eq 0x8D -and $code[2] -eq 0x41 -and $code[4] -eq 0xC3) { return $obj + $code[3] }
    if ($code[0] -eq 0x48 -and $code[1] -eq 0x8D -and $code[2] -eq 0x81 -and $code[7] -eq 0xC3) { return $obj + [BitConverter]::ToInt32($code, 3) }
    Write-Log ("{0}: unexpected accessor code at 0x{1:X}: {2}" -f $var.Name, $fn, (($code | ForEach-Object { '{0:X2}' -f $_ }) -join ' '))
    return -1
}

Write-Log "render.ps1 starting (game pid $GamePid, rendering at $Percent %, VSync $(if ($VSync) { 'on' } else { 'off' }))"
function Format-Value($var, [byte[]]$b, [int]$at) {
    if ($var.Float) { [BitConverter]::ToSingle($b, $at) } else { [BitConverter]::ToInt32($b, $at) }
}
try {
    [PsAmRender]::Open($GamePid)
    while (-not [PsAmRender]::HasExited()) {
        foreach ($v in $Vars) {
            if ($v.Addr -lt 0) { continue }
            if ($v.Addr -eq 0) {
                $v.Addr = Find-ValueAddress $v
                if ($v.Addr -lt 0) { Write-Log "$($v.Name) not found (different game version?): not changed"; continue }
                if ($v.Addr -gt 0) { Write-Log ("{0} value at 0x{1:X}" -f $v.Name, $v.Addr) }
            }
            if ($v.Addr -eq 0) { continue }
            $cur = [PsAmRender]::Read($v.Addr, 8)
            if ($null -eq $cur) { continue }
            $want = [byte[]]($v.Value + $v.Value)
            if ([BitConverter]::ToInt64($cur, 0) -ne [BitConverter]::ToInt64($want, 0)) {
                [void][PsAmRender]::Write($v.Addr, $want)
                $v.Sets++
                if ($v.Sets -le 5) {
                    Write-Log ("{0} {1} / {2} -> {3}" -f $v.Name, (Format-Value $v $cur 0), (Format-Value $v $cur 4), (Format-Value $v $want 0))
                }
            }
        }
        Start-Sleep -Milliseconds 500
    }
    Write-Log 'game exited - stopping'
}
catch {
    Write-Log "ERROR: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
