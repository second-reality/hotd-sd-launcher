# House of the Dead: Scarlet Dawn Launcher

Launcher with multiple settings and support for playing with mouse and keyboard
or a lightgun.

Only single player is supported.

**The game data is not included.** You need your own copy of HOTD SD (the folder containing
`App\Hodzero`).

The launcher is written in PowerShell only: no compiled program, nothing to install
on Windows 10 or 11.

<img src="launcher.png" alt="HOTD SD Launcher" width="487">

## Usage

Download the latest [release](https://github.com/second-reality/hotd-sd-launcher/releases/latest)
(select **Source code (zip)**), extract it and click on `hotd_sd_launcher.bat`.

The first time, select the game executable `Hodzero-Win64-Shipping.exe` (in
`App\Hodzero\WindowsNoEditor\Hodzero\Binaries\Win64`) with **Browse...**, unless it was found
automatically next to the launcher folder. Choose your settings, then click **Launch game**.

Settings are saved to `settings.json`, next to the scripts, and reloaded on the next start.

To use a gamepad or lightgun buttons (pedals, weapon, credit...), map them to keyboard keys
with [AntiMicroX](https://github.com/AntiMicroX/antimicrox) for a gamepad, or with your
lightgun software, then select these keys in the launcher key mapping.

## How it works

The arcade game expects SEGA's ALLS cabinet hardware. The launcher uses multiple
scripts, each running in its own window.

| Script | Role |
|---|---|
| `launcher.ps1` | Settings, starts/stops everything. |
| `amdaemon.ps1` | Replacement for the cabinet system daemon (`amdaemon.exe`): boot checks, buttons, credits, game start / end, and the cabinet backup memory, saved to `nvram.bin`. |
| `gun.ps1` | Light gun emulation: the game talks to its gun sensor board over a serial port; this script redirects those calls in the game to a small stub that answers with the mouse position. |
| `language.ps1` | Set correct language at runtime. |
| `crosshair.ps1` | Shows / hides the in-game crosshair. |
| `render.ps1` | Set rendering resolution and VSync. |

The game is started suspended, so the scripts can patch it in memory before it runs. Nothing is
written to the game folder or Windows registry.

## License

The launcher scripts are released under the [MIT License](LICENSE).

House of the Dead: Scarlet Dawn and all its assets are the property of SEGA.
This project is not affiliated with or endorsed by SEGA.
