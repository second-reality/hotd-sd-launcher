<#
.SYNOPSIS
    amdaemon.ps1 - PowerShell replacement for amdaemon.exe (House of the Dead: Scarlet Dawn).

.DESCRIPTION
    Plays the "server" side of the amdaemon IPC protocol (named shared memory + named mutexes),
    so the game boots, reads its buttons, keeps credits, saves its backup records and accepts
    play begin/end requests. It does not launch the game and has nothing to do with the gun or
    the crosshair (see launcher.ps1, gun.ps1, crosshair.ps1).

      1. Registry      amdipc_shm_daemon_table_150805   (8 bytes: server bits, client bits)
                       mutex daemon_table_150805_mtx
         Liveness      mutex daemon_live_150907_server<N>  (held while we run)

      2. Data list     amdipc_shm_daemon_140819_id<N>
                       part 0 = server -> client (0x183B0 bytes)
                       part 1 = client -> server (0x1800 bytes)
                       mutex amdipc_shdlmtx_daemon_140819_id<N>_<part>

      3. Inside part 0 (offsets reverse-engineered from Hodzero-Win64-Shipping.exe):
         +0x0008  u8    daemon ready (client Core::isReady mirrors this byte)
         +0x000C  u32   heartbeat: must keep changing, otherwise the game raises
                        error 4102 "Unexpected Game Program Failure" after ~300 frames
         +0x0018  u32   max_player
         +0x24C0  backup block: u32 ack, u8 result, u32 record status[64] (0 Valid, 1 DiffApp, 2 BrokenData)
         +0x34E0  USB I/O block
                    +0x000 u32 node count
                    +0x008 + node*0x80  node state
                           +0x0C u32 switch player count
                           +0x10 + player*8  u64 switch bits (bit = config "index")
                    +0x208 u32 change counter (client rebuilds nodes + input map when it changes)
         +0x36F0  input relation sets, 0xD82 bytes each: [system, player1, player2]
                    u16 count, then 0x36-byte entries:
                      wchar id[24]  ("start", "service", ...)
                      u16 deviceType (8 = usb_switch), u16 index, u8 node, i8 player (-1 = system)
         +0x13314 credit block: +0x00 u8 enabled, +0x04 u32 request ack, +0x08 u8 request result,
                    +0x46 u8 free play, +0x54 u32 coins per credit, +0x58 u32 game_cost[8],
                    +0x7C + player*12 { u32 credit, u32 coins toward next credit, u32 ? }
         +0x133F4 sequence block: u32 ack, u8 result, u32 PlayErrorId (0 = ok), ...,
                    +0x1A8 u8 test mode, +0x1AC u32 accounting mode, +0x1B0 + player*12 u8 playing

         Requests from the game (client part) all start with u32 counter, u32 task, then task data;
         the daemon answers by writing the result byte and copying the counter into the ack field.
         client part +0x003C  backup request: task 0 = setup {wchar appId[5], u32 count, {u32,u32 size}[64]}
         client part +0x0DF0  credit request: task 2 = pay {u32 player, u16 game cost index, u16 count}
         client part +0x0E34  sequence request: task 1 begin / 2 continue / 3 end play {u32 player, ...}

      4. Backup records live in their own mapping amdipc_shm_daemon_backup_140825:
         u32 count, u32 size[64], then the records back to back. They are saved to
         nvram.bin next to this script whenever the game asks to save, and on exit.

    Every mapping (which id lives on which switch bit) is read from AMDaemon\config.json.
    When the shared memory is published, the named event "PsAm_DaemonReady" is signalled
    (launcher.ps1 waits for it before starting the game).

    Keys (read globally, defaults, see -Keys): Enter = start, W = change weapon,
    E = gun special button, C = coin.
    F12 re-publishes the input map, F11 dumps both shared parts to logs\dump_part*.bin.

    Requires Windows PowerShell 5.1 (Windows 10 / 11).
#>
param(
    # Path to the original amdaemon config (input/switch mapping source).
    [Parameter(Mandatory = $true)][string]$ConfigPath,
    # Stop when this process (the launcher) exits. 0 = run until the window is closed.
    [int]$LauncherPid = 0,
    # Key mapping: Action=Key separated by commas. Key names are System.Windows.Forms.Keys names
    # (D1 = '1', ...). Actions: P1Start, Coin, ChangeWeapon, GunSpecial.
    # Missing actions keep their default; an empty key leaves the action unmapped.
    [string]$Keys = '',
    # Log file. Default: logs\amdaemon.log next to this script.
    [string]$LogFile = '',
    [int]$PollMs = 4
)

$ErrorActionPreference = 'Stop'

# Folder of this script. Taken from $MyInvocation in the script body: Windows PowerShell 5.1 leaves
# the automatic script-root variable empty inside param() defaults when started with powershell.exe -File.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $LogFile) { $LogFile = Join-Path $ScriptDir 'logs\amdaemon.log' }

# Window title, so each script's window is easy to spot.
try { $Host.UI.RawUI.WindowTitle = 'HOTD SD - amdaemon.ps1' } catch {}

# What this script does, shown at the top of its window.
Write-Host 'amdaemon.ps1 - replacement for the arcade system daemon (amdaemon.exe).' -ForegroundColor Cyan
Write-Host 'Lets the game boot, and handles buttons, credits, save data and game start / end.' -ForegroundColor Cyan

# Start the log right away, so a failure anywhere (even before the main try block) is recorded.
New-Item -ItemType Directory -Force -Path (Split-Path $LogFile) | Out-Null
Set-Content -LiteralPath $LogFile -Value ''
trap {
    Add-Content -LiteralPath $LogFile -Value ('{0:HH:mm:ss.fff} FATAL: {1} (line {2})' -f (Get-Date), $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    break
}

# ---------------------------------------------------------------------------
# Key bindings: virtual-key code -> input id from config.json
#   Set = 'system' for system inputs, or 0 / 1 for player 1 / player 2.
# ---------------------------------------------------------------------------
# Action -> config.json input (Set = 'system', or 0 / 1 for player 1 / player 2), default keys.
$KeyActions = [ordered]@{
    P1Start      = @{ Set = 0;        Id = 'start';       Keys = 'Return' }
    ChangeWeapon = @{ Set = 0;        Id = 'gun_select';  Keys = 'W' }    # button on the P1 gun
    GunSpecial   = @{ Set = 0;        Id = 'gun_special'; Keys = 'E' }    # button on the P1 gun
    Coin         = @{ Set = $null;    Id = $null;         Keys = 'C' }    # handled by this script
}
Add-Type -AssemblyName System.Windows.Forms
foreach ($pair in ($Keys -split ',')) {
    if (-not $pair.Trim()) { continue }
    $name, $value = $pair.Split('=', 2)
    $name = $name.Trim()
    if (-not $KeyActions.Contains($name)) { throw "-Keys: unknown action '$name'" }
    $KeyActions[$name].Keys = ([string]$value).Trim()
}
function ConvertTo-Vk([string]$keyName) {
    $vk = 0
    try { $vk = [int][System.Windows.Forms.Keys]$keyName.Trim() } catch {}
    if ($vk -le 0 -or $vk -gt 0xFE) { throw "-Keys: unknown key '$keyName'" }
    return $vk
}
$KeyBindings = @()
$VK_COIN = @()
foreach ($action in $KeyActions.Keys) {
    $a = $KeyActions[$action]
    if (-not $a.Keys) { continue }
    $vk = ConvertTo-Vk $a.Keys
    if ($action -eq 'Coin') { $VK_COIN += $vk; continue }
    $KeyBindings += @{ Vk = $vk; Label = $a.Keys; Set = $a.Set; Id = $a.Id }
}
$VK_F12 = 0x7B
$VK_F11 = 0x7A
Write-Host ('Keys: ' + (@($KeyActions.Keys | ForEach-Object { '{0} = {1}' -f $_, $KeyActions[$_].Keys }) -join ', ')) -ForegroundColor Cyan
Write-Host ''

# ---------------------------------------------------------------------------
# Native helpers
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.Core
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PsAmKeys {
    [DllImport("user32.dll")]
    static extern short GetAsyncKeyState(int vKey);
    public static bool IsDown(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }
}
'@

function Write-Log([string]$msg) {
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $msg
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

function Lock-Mutex([System.Threading.Mutex]$m, [int]$timeoutMs = -1) {
    try { return $m.WaitOne($timeoutMs) }
    catch [System.Threading.AbandonedMutexException] { return $true }   # previous owner died: we own it now
}

function Align8([int]$v) { return ($v + 7) -band -8 }

# ---------------------------------------------------------------------------
# amdipc SharedMemory: mapping "amdipc_shm_<name>", 8-byte header
#   +0 u32 magic 0x15F90CE2, +4 u32 data size, data follows at +8
# ---------------------------------------------------------------------------
$SHM_MAGIC = [uint32]0x15F90CE2

function Open-AmShm([string]$name, [int]$dataSize) {
    $mapName = "amdipc_shm_$name"
    $total = $dataSize + 8
    $createMtx = New-Object System.Threading.Mutex($false, "amdipc_shmmtx_$name")
    [void](Lock-Mutex $createMtx)
    try {
        $created = $false
        try {
            $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($mapName)
        } catch {
            $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($mapName, [long]$total)
            $created = $true
        }
        $acc = $mmf.CreateViewAccessor(0, [long]$total)
        if ($created) {
            $acc.Write([long]0, $SHM_MAGIC)
            $acc.Write([long]4, [uint32]$dataSize)
        } else {
            $magic = $acc.ReadUInt32(0); $size = $acc.ReadUInt32(4)
            if ($magic -ne $SHM_MAGIC -or $size -ne $dataSize) {
                throw ("{0} exists with unexpected header (magic 0x{1:X8}, size 0x{2:X}); is another amdaemon running?" -f $mapName, $magic, $size)
            }
        }
        Write-Log ("{0} {1} (data 0x{2:X} bytes)" -f ($(if ($created) { 'created' } else { 'opened ' })), $mapName, $dataSize)
        return [pscustomobject]@{ Mmf = $mmf; Acc = $acc; Created = $created; CreateMtx = $createMtx }
    } finally {
        $createMtx.ReleaseMutex()
    }
}

# ---------------------------------------------------------------------------
# config.json -> relation sets
# ---------------------------------------------------------------------------
$DeviceTypes = @{
    'none' = 0; 'pushsw' = 1
    'jvs_switch' = 2; 'jvs_analog' = 3; 'jvs_rotary' = 4
    'can_switch' = 5; 'can_analog' = 6; 'can_rotary' = 7
    'usb_switch' = 8; 'usb_analog' = 9; 'usb_rotary' = 10
}

if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "config.json not found: $ConfigPath" }
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

$maxPlayer = [int]$config.common.max_player

$creditEnabled = [bool]$config.credit.enable
$maxCredit     = [int]$config.credit.max_credit
$creditCommon  = [bool]$config.credit.config.coin_chute_type_common   # one shared credit pool
$gameCosts     = @($config.credit.config.game_cost | ForEach-Object { [int]$_ })
$usbNodes = @($config.usb_io.node)

function Convert-Relation($entry) {
    if ($entry.type -ne 'usb_switch') { throw "Only usb_switch inputs are supported for now (got '$($entry.type)' for '$($entry.id)')" }
    [pscustomobject]@{
        Id     = [string]$entry.id
        Type   = $DeviceTypes[$entry.type]
        Node   = [int]$entry.usb_node
        Player = [int]$entry.usb_player      # -1 = node-level (test switch)
        Index  = [int]$entry.index
    }
}

$relationSets = @()
$relationSets += , @($config.input.system | ForEach-Object { Convert-Relation $_ })
foreach ($p in $config.input.players) { $relationSets += , @($p | ForEach-Object { Convert-Relation $_ }) }

# Resolve key bindings to (node, usbPlayer, bit)
foreach ($b in $KeyBindings) {
    $setIndex = if ($b.Set -eq 'system') { 0 } else { [int]$b.Set + 1 }
    $rel = $relationSets[$setIndex] | Where-Object { $_.Id -eq $b.Id } | Select-Object -First 1
    if (-not $rel) { throw "Input id '$($b.Id)' not found in config set '$($b.Set)'" }
    if ($rel.Player -lt 0) { throw "Input '$($b.Id)' is a node-level switch; not supported yet" }
    $b.Node = $rel.Node; $b.UsbPlayer = $rel.Player; $b.Bit = $rel.Index
}

# ---------------------------------------------------------------------------
# Layout constants (see header)
# ---------------------------------------------------------------------------
$TABLE_NAME    = 'daemon_table_150805'
$LIVE_PREFIX   = 'daemon_live_150907_server'
$DL_PREFIX     = 'daemon_140819_id'
$DL_MAGIC      = [uint64]0x26F3AC709266D503
$PART_SIZES    = @(0x183B0, 0x1800)

$OFF_READY        = 0x08
$OFF_HEARTBEAT    = 0x0C
$OFF_MAX_PLAYER   = 0x18
$OFF_USBIO        = 0x34E0
$USBIO_NODE_STRIDE = 0x80
$USBIO_CHANGE     = 0x208
$OFF_RELATIONS    = 0x36F0
$RELATION_SET_SIZE = 0xD82
$RELATION_ENTRY_SIZE = 0x36
$RELATION_MAX     = 64

$OFF_CREDIT        = 0x13314
$CREDIT_ACK        = 0x04
$CREDIT_RESULT     = 0x08
$CREDIT_FREEPLAY   = 0x46
$CREDIT_PER_COIN   = 0x54
$CREDIT_GAME_COST  = 0x58
$CREDIT_PLAYERS    = 0x7C
$CREDIT_PLAYER_SIZE = 12
$CLIENT_CREDIT_REQ = 0xDF0
$CREDIT_TASK_PAY   = 2

$OFF_BACKUP        = 0x24C0
$BACKUP_ACK        = 0x00
$BACKUP_RESULT     = 0x04
$BACKUP_STATUS     = 0x08
$CLIENT_BACKUP_REQ = 0x3C
$BACKUP_TASK_SETUP = 0
$BACKUP_SHM_NAME   = 'daemon_backup_140825'
$BACKUP_HEADER     = 0x108
$BACKUP_MAX        = 64
$STATUS_VALID      = 0
$STATUS_BROKEN     = 2

$OFF_SEQUENCE      = 0x133F4
$SEQ_ACK           = 0x00
$SEQ_RESULT        = 0x04
$SEQ_ERROR         = 0x08
$SEQ_PLAYING       = 0x1B0
$SEQ_PLAYER_SIZE   = 12
$CLIENT_SEQ_REQ    = 0xE34
$SEQ_TASKS         = @{ 0 = 'task0'; 1 = 'begin play'; 2 = 'continue play'; 3 = 'end play' }

# Client-part blocks (one per amdaemon controller), used to report what the game is asking for.
$CLIENT_BLOCKS = @{
    0x030 = 'error';    0x03C = 'backup';   0x254 = 'ctrl@0x254'; 0x25C = 'ctrl@0x25C'
    0x268 = 'ctrl@0x268'; 0x270 = 'ctrl@0x270'; 0x2B0 = 'ctrl@0x2B0'; 0x490 = 'usbio'
    0xDF0 = 'credit';   0xE34 = 'sequence'; 0xE68 = 'ctrl@0xE68'; 0xEAC = 'ctrl@0xEAC'
    0xFBC = 'ctrl@0xFBC'; 0x17C8 = 'ctrl@0x17C8'; 0x17E4 = 'ctrl@0x17E4'
}

# ---------------------------------------------------------------------------
# Startup

Write-Log "amdaemon.ps1 starting (config: $ConfigPath)"
Write-Log ("max_player={0}, usb nodes={1}" -f $maxPlayer, $usbNodes.Count)

$table = $null; $live = $null; $dl = $null; $slot = -1
$tableMtx = New-Object System.Threading.Mutex($false, "${TABLE_NAME}_mtx")
$partMtx = @()

try {
    # --- 1. registry: claim a server slot -----------------------------------
    $table = Open-AmShm $TABLE_NAME 8
    $tacc = $table.Acc
    [void](Lock-Mutex $tableMtx)
    try {
        $serverBits = $tacc.ReadUInt32(8)
        $clientBits = $tacc.ReadUInt32(12)
        # drop stale server bits (owner process gone -> its live mutex is free)
        for ($i = 0; $i -lt 32; $i++) {
            if ($serverBits -band ([uint32]1 -shl $i)) {
                $m = New-Object System.Threading.Mutex($false, "$LIVE_PREFIX$i")
                if (Lock-Mutex $m 0) {
                    $serverBits = $serverBits -band ([uint32]::MaxValue -bxor ([uint32]1 -shl $i))
                    $m.ReleaseMutex()
                    Write-Log "cleared stale server slot $i"
                }
                $m.Dispose()
            }
        }
        # prefer a slot where a client is already waiting, else the first free one
        for ($i = 0; $i -lt 32 -and $slot -lt 0; $i++) {
            $bit = [uint32]1 -shl $i
            if (-not ($serverBits -band $bit) -and ($clientBits -band $bit)) { $slot = $i }
        }
        for ($i = 0; $i -lt 32 -and $slot -lt 0; $i++) {
            if (-not ($serverBits -band ([uint32]1 -shl $i))) { $slot = $i }
        }
        if ($slot -lt 0) { throw 'No free daemon slot' }

        $live = New-Object System.Threading.Mutex($false, "$LIVE_PREFIX$slot")
        if (-not (Lock-Mutex $live 0)) { throw "Slot $slot is held by another daemon" }
        $serverBits = $serverBits -bor ([uint32]1 -shl $slot)
        $tacc.Write([long]8, [uint32]$serverBits)
        Write-Log ("claimed server slot {0} (server bits 0x{1:X8}, client bits 0x{2:X8})" -f $slot, $serverBits, $clientBits)
    } finally {
        $tableMtx.ReleaseMutex()
    }

    # --- 2. shared data list --------------------------------------------------
    $dlName   = "$DL_PREFIX$slot"
    $hdrSize  = ($dlName.Length * 2 + 0x17) -band -8   # descriptor: 16-byte head + UTF-16 name, 8-aligned
    $part0Off = $hdrSize + (Align8 (4 * $PART_SIZES.Count))
    $part1Off = $part0Off + (Align8 $PART_SIZES[0])
    $dataSize = $part1Off + (Align8 $PART_SIZES[1])

    $dl = Open-AmShm $dlName $dataSize
    $acc = $dl.Acc
    $base = 8                                    # data starts after the amdipc_shm header
    $P0 = $base + $part0Off
    if ($dl.Created) {
        $acc.Write([long]$base, $DL_MAGIC)
        $acc.Write([long]($base + 8), [uint32]$PART_SIZES.Count)
        $acc.Write([long]($base + 12), [uint32]$dlName.Length)
        for ($i = 0; $i -lt $dlName.Length; $i++) { $acc.Write([long]($base + 16 + 2 * $i), [uint16][char]$dlName[$i]) }
        for ($i = 0; $i -lt $PART_SIZES.Count; $i++) { $acc.Write([long]($base + $hdrSize + 4 * $i), [uint32]$PART_SIZES[$i]) }
    } else {
        if ($acc.ReadUInt64($base) -ne $DL_MAGIC) { throw "$dlName has an unexpected descriptor" }
    }
    for ($i = 0; $i -lt $PART_SIZES.Count; $i++) {
        $partMtx += New-Object System.Threading.Mutex($false, "amdipc_shdlmtx_${dlName}_$i")
    }

    # --- 3. publish server state (part 0) -------------------------------------
    function Publish-ServerState([int]$changeCounter) {
        [void](Lock-Mutex $partMtx[0])
        try {
            $acc.Write([long]($P0 + $OFF_MAX_PLAYER), [uint32]$maxPlayer)
            $acc.Write([long]($P0 + $OFF_READY), [byte]1)

            $S = $P0 + $OFF_USBIO
            $acc.Write([long]$S, [uint32]$usbNodes.Count)
            for ($n = 0; $n -lt $usbNodes.Count; $n++) {
                $players = [int]$usbNodes[$n].required_function.switch_input.player
                $acc.Write([long]($S + 8 + $n * $USBIO_NODE_STRIDE + 0x0C), [uint32]$players)
            }

            for ($s = 0; $s -lt $relationSets.Count; $s++) {
                $setBase = $P0 + $OFF_RELATIONS + $s * $RELATION_SET_SIZE
                $rels = $relationSets[$s]
                if ($rels.Count -gt $RELATION_MAX) { throw "Too many inputs in set $s" }
                $acc.Write([long]$setBase, [uint16]$rels.Count)
                for ($r = 0; $r -lt $rels.Count; $r++) {
                    $e = $setBase + 2 + $r * $RELATION_ENTRY_SIZE
                    $id = $rels[$r].Id
                    for ($c = 0; $c -lt 24; $c++) {
                        $ch = if ($c -lt $id.Length) { [uint16][char]$id[$c] } else { [uint16]0 }
                        $acc.Write([long]($e + 2 * $c), $ch)
                    }
                    $acc.Write([long]($e + 0x30), [uint16]$rels[$r].Type)
                    $acc.Write([long]($e + 0x32), [uint16]$rels[$r].Index)
                    $acc.Write([long]($e + 0x34), [byte]$rels[$r].Node)
                    $acc.Write([long]($e + 0x35), [sbyte]$rels[$r].Player)
                }
            }

            $C = $P0 + $OFF_CREDIT
            $acc.Write([long]$C, [byte]([int]$creditEnabled))
            $acc.Write([long]($C + $CREDIT_FREEPLAY), [byte]0)
            $acc.Write([long]($C + $CREDIT_PER_COIN), [uint32]1)
            for ($i = 0; $i -lt 8; $i++) {
                $cost = if ($i -lt $gameCosts.Count) { $gameCosts[$i] } else { -1 }
                $acc.Write([long]($C + $CREDIT_GAME_COST + 4 * $i), [int32]$cost)
            }

            # last: bump the change counter so the client rebuilds its node list and input map
            $acc.Write([long]($S + $USBIO_CHANGE), [uint32]$changeCounter)
        } finally {
            $partMtx[0].ReleaseMutex()
        }
    }

    # --- credits ------------------------------------------------------------
    $credits = @(0) * $maxPlayer
    function Write-Credits {
        [void](Lock-Mutex $partMtx[0])
        try {
            for ($p = 0; $p -lt $maxPlayer; $p++) {
                $v = if ($creditCommon) { $credits[0] } else { $credits[$p] }
                $acc.Write([long]($P0 + $OFF_CREDIT + $CREDIT_PLAYERS + $p * $CREDIT_PLAYER_SIZE), [uint32]$v)
            }
        } finally { $partMtx[0].ReleaseMutex() }
    }

    # Answer pending credit requests from the game (pay game cost, ...)
    function Invoke-CreditRequests {
        $R = $P1 + $CLIENT_CREDIT_REQ
        $C = $P0 + $OFF_CREDIT
        # cheap check first: nothing to do unless the game's counter is ahead of our ack
        if ($acc.ReadUInt32($R) -le $acc.ReadUInt32($C + $CREDIT_ACK)) { return }
        [void](Lock-Mutex $partMtx[1])
        try {
            $counter = $acc.ReadUInt32($R)
            $task    = $acc.ReadUInt32($R + 4)
            $player  = $acc.ReadUInt32($R + 8)
            $costIdx = $acc.ReadUInt16($R + 12)
            $count   = $acc.ReadUInt16($R + 14)
            $raw = (0..0x3F | ForEach-Object { '{0:X2}' -f $acc.ReadByte($R + $_) }) -join ' '
        } finally { $partMtx[1].ReleaseMutex() }


        $ok = $true
        if ($task -eq $CREDIT_TASK_PAY) {
            $unit = if ($costIdx -lt $gameCosts.Count) { $gameCosts[$costIdx] } else { -1 }
            if ($unit -lt 0) { $unit = 0 }
            $cost = $unit * [Math]::Max(1, [int]$count)
            $slotIdx = if ($creditCommon) { 0 } elseif ($player -lt $maxPlayer) { $player } else { 0 }
            if ($credits[$slotIdx] -ge $cost) {
                $credits[$slotIdx] -= $cost
                Write-Credits
                Write-Log ("credit: player {0} paid {1} (cost index {2} x{3}) -> {4} left" -f ($player + 1), $cost, $costIdx, $count, $credits[$slotIdx])
            } else {
                $ok = $false
                Write-Log ("credit: player {0} cannot pay {1}, only {2}" -f ($player + 1), $cost, $credits[$slotIdx])
            }
        } else {
            Write-Log "credit: unhandled task $task (acked)"
        }
        Write-Log "credit request #$counter raw: $raw"

        [void](Lock-Mutex $partMtx[0])
        try {
            $acc.Write([long]($C + $CREDIT_RESULT), [byte]([int]$ok))
            $acc.Write([long]($C + $CREDIT_ACK), [uint32]$counter)
        } finally { $partMtx[0].ReleaseMutex() }
    }

    # --- backup -------------------------------------------------------------
    $backup = $null            # amdipc shm holding the records
    $backupSizes = @()
    $backupFile = $null

    function Save-Backup {
        if (-not $backup -or -not $backupFile) { return }
        $total = [int]($backupSizes | Measure-Object -Sum).Sum
        $vs = $backup.Mmf.CreateViewStream([long](8 + $BACKUP_HEADER), [long][Math]::Max(1, $total))
        try {
            $data = New-Object byte[] $total
            [void]$vs.Read($data, 0, $total)
        } finally { $vs.Dispose() }
        $ms = New-Object System.IO.MemoryStream
        $bw = New-Object System.IO.BinaryWriter($ms)
        $bw.Write([uint32]$backupSizes.Count)
        foreach ($sz in $backupSizes) { $bw.Write([uint32]$sz) }
        $bw.Write($data)
        $bw.Flush()
        [System.IO.File]::WriteAllBytes($backupFile, $ms.ToArray())
        $bw.Dispose()
    }

    # Returns the record statuses (one per record)
    function Initialize-Backup([string]$appId, [int[]]$sizes) {
        $total = [int]($sizes | Measure-Object -Sum).Sum
        $script:backupSizes = $sizes
        $script:backupFile = Join-Path $script:ScriptDir 'nvram.bin'
        if (-not $backup) { $script:backup = Open-AmShm $BACKUP_SHM_NAME ($BACKUP_HEADER + $total) }
        $bacc = $backup.Acc
        $bacc.Write([long]8, [uint32]$sizes.Count)
        for ($i = 0; $i -lt $BACKUP_MAX; $i++) {
            $sz = if ($i -lt $sizes.Count) { $sizes[$i] } else { 0 }
            $bacc.Write([long](12 + 4 * $i), [uint32]$sz)
        }

        # restore saved records if the layout matches
        $statuses = @($STATUS_BROKEN) * $sizes.Count
        $data = New-Object byte[] $total
        if (Test-Path -LiteralPath $backupFile) {
            $bytes = [System.IO.File]::ReadAllBytes($backupFile)
            $savedCount = [BitConverter]::ToUInt32($bytes, 0)
            $match = ($savedCount -eq $sizes.Count) -and ($bytes.Length -eq 4 + 4 * $savedCount + $total)
            for ($i = 0; $match -and $i -lt $savedCount; $i++) {
                if ([BitConverter]::ToUInt32($bytes, 4 + 4 * $i) -ne $sizes[$i]) { $match = $false }
            }
            if ($match) {
                [Array]::Copy($bytes, 4 + 4 * $savedCount, $data, 0, $total)
                $statuses = @($STATUS_VALID) * $sizes.Count
                Write-Log "backup: restored $($sizes.Count) records from $backupFile"
            } else {
                Write-Log "backup: $backupFile does not match the game's record layout, starting fresh"
            }
        } else {
            Write-Log "backup: no saved records yet ($backupFile), starting fresh"
        }
        $vs = $backup.Mmf.CreateViewStream([long](8 + $BACKUP_HEADER), [long][Math]::Max(1, $total))
        try { $vs.Write($data, 0, $total) } finally { $vs.Dispose() }
        return , $statuses
    }

    function Invoke-BackupRequests {
        $R = $P1 + $CLIENT_BACKUP_REQ
        $B = $P0 + $OFF_BACKUP
        if ($acc.ReadUInt32($R) -le $acc.ReadUInt32($B + $BACKUP_ACK)) { return }
        [void](Lock-Mutex $partMtx[1])
        try {
            $counter = $acc.ReadUInt32($R)
            $task    = $acc.ReadUInt32($R + 4)
            $appId   = -join (0..3 | ForEach-Object { [char]$acc.ReadUInt16($R + 8 + 2 * $_) } | Where-Object { [int]$_ -ne 0 })
            $count   = [Math]::Min($acc.ReadUInt32($R + 0x14), $BACKUP_MAX)
            $sizes   = @(for ($i = 0; $i -lt $count; $i++) { [int]$acc.ReadUInt32($R + 0x18 + 8 * $i + 4) })
        } finally { $partMtx[1].ReleaseMutex() }

        $ok = $true
        $statuses = $null
        try {
            if ($task -eq $BACKUP_TASK_SETUP) {
                Write-Log ("backup: setup app '{0}', {1} records, sizes [{2}]" -f $appId, $count, ($sizes -join ','))
                $statuses = Initialize-Backup $appId $sizes
            } else {
                Save-Backup
                Write-Log "backup: task $task -> records saved to $backupFile"
            }
        } catch {
            $ok = $false
            Write-Log "backup: task $task failed: $($_.Exception.Message)"
        }

        [void](Lock-Mutex $partMtx[0])
        try {
            if ($statuses) {
                for ($i = 0; $i -lt $BACKUP_MAX; $i++) {
                    $st = if ($i -lt $statuses.Count) { $statuses[$i] } else { 0 }
                    $acc.Write([long]($B + $BACKUP_STATUS + 4 * $i), [uint32]$st)
                }
            }
            $acc.Write([long]($B + $BACKUP_RESULT), [byte]([int]$ok))
            $acc.Write([long]($B + $BACKUP_ACK), [uint32]$counter)
        } finally { $partMtx[0].ReleaseMutex() }
    }

    # --- play sequence (begin / continue / end play) ---------------------------
    function Invoke-SequenceRequests {
        $R = $P1 + $CLIENT_SEQ_REQ
        $Q = $P0 + $OFF_SEQUENCE
        if ($acc.ReadUInt32($R) -le $acc.ReadUInt32($Q + $SEQ_ACK)) { return }
        [void](Lock-Mutex $partMtx[1])
        try {
            $counter = $acc.ReadUInt32($R)
            $task    = $acc.ReadUInt32($R + 4)
            $player  = $acc.ReadUInt32($R + 8)
            $raw = (0..0x33 | ForEach-Object { '{0:X2}' -f $acc.ReadByte($R + $_) }) -join ' '
        } finally { $partMtx[1].ReleaseMutex() }

        [void](Lock-Mutex $partMtx[0])
        try {
            if ($player -lt $maxPlayer) {
                $flag = $Q + $SEQ_PLAYING + $player * $SEQ_PLAYER_SIZE
                if ($task -eq 1) { $acc.Write([long]$flag, [byte]1) }
                elseif ($task -eq 3) { $acc.Write([long]$flag, [byte]0) }
            }
            $acc.Write([long]($Q + $SEQ_ERROR), [uint32]0)
            $acc.Write([long]($Q + $SEQ_RESULT), [byte]1)
            $acc.Write([long]($Q + $SEQ_ACK), [uint32]$counter)
        } finally { $partMtx[0].ReleaseMutex() }
        $name = if ($SEQ_TASKS.ContainsKey([int]$task)) { $SEQ_TASKS[[int]$task] } else { "task $task" }
        Write-Log ("sequence: {0} for player {1} -> ok (request #{2}, raw: {3})" -f $name, ($player + 1), $counter, $raw)
    }

    Write-Credits
    Write-Log ("credits: enabled={0}, shared pool={1}, max={2}, game_cost=[{3}]; coin key(s): {4}" -f $creditEnabled, $creditCommon, $maxCredit, ($gameCosts -join ','), $KeyActions.Coin.Keys)

    $changeCounter = 1
    Publish-ServerState $changeCounter
    Write-Log ("published input map: {0} system, {1} player sets" -f $relationSets[0].Count, ($relationSets.Count - 1))
    foreach ($b in $KeyBindings) {
        Write-Log ("  key '{0}' -> {1}/{2} (usb node {3}, player {4}, bit {5})" -f $b.Label, $b.Set, $b.Id, $b.Node, $b.UsbPlayer, $b.Bit)
    }
    # tell the launcher the shared memory is ready
    $readyEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'PsAm_DaemonReady')
    [void]$readyEvent.Set()
    # set by launcher.ps1 once the game has exited
    $stopEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'PsAm_DaemonStop')
    Write-Log 'running - close this window (or exit the game) to stop'

    # --- 4. main loop ---------------------------------------------------------
    $S = $P0 + $OFF_USBIO
    $lastBits = @{}
    $lastClient = $false
    $f12Down = $false
    $coinDown = $false
    $f11Down = $false
    $lastClientHash = ''
    $lastCounters = @{}
    $P1 = $base + $part1Off
    function Read-Part([int]$offset, [int]$size) {
        $buf = New-Object byte[] $size
        $vs = $dl.Mmf.CreateViewStream([long]$offset, [long]$size)
        try { [void]$vs.Read($buf, 0, $size) } finally { $vs.Dispose() }
        return ,$buf
    }
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextSlowTick = 0

    $heartbeat = [uint32]0

    while ($true) {
        if ($stopEvent.WaitOne(0)) { Write-Log 'game exited (launcher asked to stop) - stopping'; break }

        # heartbeat (aligned u32 write, atomic - no lock needed)
        $heartbeat = [uint32](($heartbeat + 1) -band 0x7FFFFFFF)
        $acc.Write([long]($P0 + $OFF_HEARTBEAT), $heartbeat)

        # gather switch bits per (node, player)
        $bits = @{}
        foreach ($b in $KeyBindings) {
            $k = "$($b.Node),$($b.UsbPlayer)"
            if (-not $bits.ContainsKey($k)) { $bits[$k] = [uint64]0 }
            if ([PsAmKeys]::IsDown($b.Vk)) { $bits[$k] = $bits[$k] -bor ([uint64]1 -shl $b.Bit) }
        }
        $changed = $false
        foreach ($k in $bits.Keys) { if ($lastBits[$k] -ne $bits[$k]) { $changed = $true } }
        if ($changed) {
            [void](Lock-Mutex $partMtx[0])
            try {
                foreach ($k in $bits.Keys) {
                    $node, $player = $k.Split(',') | ForEach-Object { [int]$_ }
                    $acc.Write([long]($S + 8 + $node * $USBIO_NODE_STRIDE + 0x10 + 8 * $player), [uint64]$bits[$k])
                }
            } finally { $partMtx[0].ReleaseMutex() }
            foreach ($b in $KeyBindings) {
                $k = "$($b.Node),$($b.UsbPlayer)"; $mask = [uint64]1 -shl $b.Bit
                $was = ([uint64]$lastBits[$k] -band $mask) -ne 0; $is = ($bits[$k] -band $mask) -ne 0
                if ($was -ne $is) { Write-Log ("{0}/{1} {2}" -f $b.Set, $b.Id, $(if ($is) { 'DOWN' } else { 'up' })) }
            }
            $lastBits = $bits
        }

        # coin key(s)
        $coin = $false
        foreach ($vk in $VK_COIN) { if ([PsAmKeys]::IsDown($vk)) { $coin = $true } }
        if ($coin -and -not $coinDown) {
            if ($credits[0] -lt $maxCredit) { $credits[0]++ }
            Write-Credits
            Write-Log "coin inserted -> credits $($credits[0])"
        }
        $coinDown = $coin

        Invoke-CreditRequests
        Invoke-BackupRequests
        Invoke-SequenceRequests

        # F12: republish the input map
        $f12 = [PsAmKeys]::IsDown($VK_F12)
        if ($f12 -and -not $f12Down) {
            $changeCounter++
            Publish-ServerState $changeCounter
            Write-Log "input map republished (change counter $changeCounter)"
        }
        $f12Down = $f12

        # F11: dump both parts
        $f11 = [PsAmKeys]::IsDown($VK_F11)
        if ($f11 -and -not $f11Down) {
            [System.IO.File]::WriteAllBytes((Join-Path (Split-Path $LogFile) 'dump_part0.bin'), (Read-Part $P0 $PART_SIZES[0]))
            [System.IO.File]::WriteAllBytes((Join-Path (Split-Path $LogFile) 'dump_part1.bin'), (Read-Part $P1 $PART_SIZES[1]))
            Write-Log ("dumped parts (table: server 0x{0:X8}, client 0x{1:X8})" -f $tacc.ReadUInt32(8), $tacc.ReadUInt32(12))
        }
        $f11Down = $f11

        # slow tick: client presence + parent process
        if ($sw.ElapsedMilliseconds -ge $nextSlowTick) {
            $nextSlowTick = $sw.ElapsedMilliseconds + 1000
            $client = ($tacc.ReadUInt32(12) -band ([uint32]1 -shl $slot)) -ne 0
            $part1 = Read-Part $P1 $PART_SIZES[1]
            $h = [BitConverter]::ToString($sha.ComputeHash($part1))
            if ($h -ne $lastClientHash) {
                if ($lastClientHash -eq '') { Write-Log 'game shared part: baseline taken' }
                $lastClientHash = $h
            }
            # report request counters moving in each controller block (tells which request the game sent)
            foreach ($off in $CLIENT_BLOCKS.Keys) {
                $cnt = [BitConverter]::ToUInt32($part1, $off)
                if ($lastCounters.ContainsKey($off) -and $lastCounters[$off] -ne $cnt) {
                    $task = [BitConverter]::ToUInt32($part1, $off + 4)
                    Write-Log ("game request on '{0}' block (client+0x{1:X}): counter {2} -> {3}, task {4}" -f $CLIENT_BLOCKS[$off], $off, $lastCounters[$off], $cnt, $task)
                }
                $lastCounters[$off] = $cnt
            }
            if ($client -ne $lastClient) {
                Write-Log $(if ($client) { "game client connected on slot $slot" } else { 'game client not connected' })
                $lastClient = $client
            }
            if ($LauncherPid -and $null -eq (Get-Process -Id $LauncherPid -ErrorAction SilentlyContinue)) {
                Write-Log 'launcher exited - stopping'; break
            }
        }

        Start-Sleep -Milliseconds $PollMs
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    if (-not $LauncherPid) { Write-Log 'Press Enter to close.'; [void](Read-Host) }
}
finally {
    if ($table -and $slot -ge 0) {
        [void](Lock-Mutex $tableMtx)
        try {
            $sb = $table.Acc.ReadUInt32(8) -band ([uint32]::MaxValue -bxor ([uint32]1 -shl $slot))
            $table.Acc.Write([long]8, [uint32]$sb)
        } finally { $tableMtx.ReleaseMutex() }
    }
    if ($live) { try { $live.ReleaseMutex() } catch {} ; $live.Dispose() }
    if ($backup) { try { Save-Backup } catch { Write-Log "backup: save on exit failed: $($_.Exception.Message)" } }
    foreach ($o in @($backup, $dl, $table)) { if ($o) { $o.Acc.Dispose(); $o.Mmf.Dispose(); $o.CreateMtx.Dispose() } }
    foreach ($m in $partMtx) { $m.Dispose() }
    $tableMtx.Dispose()
    if ($readyEvent) { $readyEvent.Dispose() }
    if ($stopEvent) { $stopEvent.Dispose() }
}
