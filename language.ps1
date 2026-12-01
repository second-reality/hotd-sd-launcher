<#
.SYNOPSIS
    language.ps1 - sets the language of House of the Dead: Scarlet Dawn.

.DESCRIPTION
    The game ignores -LANGUAGE: at boot its BPF_Localization Blueprint applies the operator setting
    AppCulture (EGameSettingAppCulture, saved in nvram.bin: record 1, offset 0x1D). This script
    patches the game's AppCulture getter (UGameSetting, 0x1401D3BF0) so it returns the chosen
    language instead. Its first instruction
      0x1401D3BF0  48 83 EC 38   sub rsp, 0x38
    is replaced by
                   B0 nn C3 90   mov al, nn / ret
    It is the only reader of the saved byte; nvram.bin is not changed.

    It must patch the game before it boots, i.e. while the game is still suspended: launcher.ps1
    starts the game suspended, runs this script, waits for the named event
    "PsAm_LanguageReady_<pid>" and only then resumes the game. The window then stays open (with
    the result) until the game exits.

    Requires Windows PowerShell 5.1 (Windows 10 / 11).
#>
param(
    # Process id of the (suspended) game.
    [Parameter(Mandatory = $true)][int]$GamePid,
    # Language code: en, it, es, pt, fr, tr.
    [string]$Language = 'en',
    # Log file. Default: logs\language.log next to this script.
    [string]$LogFile = ''
)

$ErrorActionPreference = 'Stop'

# Folder of this script. Taken from $MyInvocation in the script body: Windows PowerShell 5.1 leaves
# the automatic script-root variable empty inside param() defaults when started with powershell.exe -File.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $LogFile) { $LogFile = Join-Path $ScriptDir 'logs\language.log' }

# Window title, so each script's window is easy to spot.
try { $Host.UI.RawUI.WindowTitle = 'HOTD SD - language.ps1' } catch {}

# What this script does, shown at the top of its window.
Write-Host 'language.ps1 - sets the game language.' -ForegroundColor Cyan
Write-Host 'Patches the game so it uses the chosen language instead of its operator setting.' -ForegroundColor Cyan
Write-Host ''

# Start the log right away, so a failure anywhere (even before the main try block) is recorded.
New-Item -ItemType Directory -Force -Path (Split-Path $LogFile) | Out-Null
Set-Content -LiteralPath $LogFile -Value ''
trap {
    Add-Content -LiteralPath $LogFile -Value ('{0:HH:mm:ss.fff} FATAL: {1} (line {2})' -f (Get-Date), $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    break
}

# Language code -> name and EGameSettingAppCulture value.
$Languages = @{
    'en' = @{ Name = 'English';    Value = 0 }
    'it' = @{ Name = 'Italian';    Value = 1 }
    'es' = @{ Name = 'Spanish';    Value = 2 }
    'pt' = @{ Name = 'Portuguese'; Value = 3 }
    'fr' = @{ Name = 'French';     Value = 4 }
    'tr' = @{ Name = 'Turkish';    Value = 5 }
}

$PATCH_SITE = 0x1401D3BF0
$ORIGINAL   = [byte[]](0x48, 0x83, 0xEC, 0x38)

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PsAmLang {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteProcessMemory(IntPtr h, IntPtr a, byte[] b, IntPtr n, out IntPtr done);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool VirtualProtectEx(IntPtr h, IntPtr a, UIntPtr n, uint prot, out uint old);
    [DllImport("kernel32.dll")] static extern bool FlushInstructionCache(IntPtr h, IntPtr a, UIntPtr n);

    // Replaces code in the game when it still holds the expected bytes; false otherwise.
    public static bool Patch(int pid, long addr, byte[] expected, byte[] code) {
        // PROCESS_VM_OPERATION | PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_QUERY_INFORMATION
        IntPtr h = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400, false, pid);
        if (h == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "OpenProcess failed");
        try {
            IntPtr a = new IntPtr(addr), done;
            byte[] cur = new byte[expected.Length];
            if (!ReadProcessMemory(h, a, cur, new IntPtr(cur.Length), out done))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "ReadProcessMemory failed");
            for (int i = 0; i < cur.Length; i++) if (cur[i] != expected[i]) return false;
            uint old;
            if (!VirtualProtectEx(h, a, new UIntPtr((uint)code.Length), 0x40 /*PAGE_EXECUTE_READWRITE*/, out old))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "VirtualProtectEx failed");
            bool ok = WriteProcessMemory(h, a, code, new IntPtr(code.Length), out done);
            VirtualProtectEx(h, a, new UIntPtr((uint)code.Length), old, out old);
            FlushInstructionCache(h, a, new UIntPtr((uint)code.Length));
            if (!ok) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "WriteProcessMemory failed");
            return true;
        } finally {
            CloseHandle(h);
        }
    }
}
'@

function Write-Log([string]$msg) {
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $msg
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

Write-Log "language.ps1 starting (game pid $GamePid, language '$Language')"
# set when done (also on failure), so the launcher does not wait for nothing
$readyEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, "PsAm_LanguageReady_$GamePid")
try {
    $lang = $Languages[$Language]
    if (-not $lang) { throw "unknown language '$Language' (expected: $(@($Languages.Keys | Sort-Object) -join ', '))" }
    $code = [byte[]](0xB0, [byte]$lang.Value, 0xC3, 0x90)
    if ([PsAmLang]::Patch($GamePid, $PATCH_SITE, $ORIGINAL, $code)) {
        Write-Log ("language set to {0} (AppCulture {1})" -f $lang.Name, $lang.Value)
    } else {
        Write-Log ("unexpected game code at 0x{0:X} (different game version?): language not changed" -f $PATCH_SITE)
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
finally {
    [void]$readyEvent.Set()
    $readyEvent.Dispose()
}

# Keep the window (and its result) visible while the game runs, like the other scripts.
try {
    $game = [System.Diagnostics.Process]::GetProcessById($GamePid)
    $game.WaitForExit()
    Write-Log 'game exited - stopping'
} catch {}
