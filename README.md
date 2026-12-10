# Bluetooth-AutoConnect

Automatically reconnects your paired Bluetooth headphones (e.g. AirPods Pro) to
Windows 11, so you don't have to open Bluetooth settings and click **Connect**.

It does the same thing as the **Connect** button in Settings, using a Windows
audio API (`KSPROPERTY_ONESHOT_RECONNECT`). No admin rights, no installs.

## Requirements
- Windows 11
- Windows PowerShell 5.1 (included with Windows)
- Headphones already **paired** with Windows

## Quick start
1. Allow local scripts for your user (one time, no admin):
   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```
2. Pick your device (the list appears automatically on the first run):
   ```powershell
   cd C:\path\to\Bluetooth-AutoConnect
   .\src\BluetoothAutoConnect.ps1
   ```
   ```text
   Paired Bluetooth audio devices:
     [1] Alexandre's AirPods Pro - Find My
     [2] Soundcore Life Q30
   Choose a device (1-2): 1
   Saved: Alexandre's AirPods Pro - Find My
   ```
3. Put the headphones on and test:
   ```powershell
   .\src\BluetoothAutoConnect.ps1 -Connect
   ```
   You should hear the Windows connection sound in the headphones.

## Commands
| Command | What it does |
|---|---|
| `.\src\BluetoothAutoConnect.ps1` | First run: choose the device. Afterwards: shows the configured device. |
| `.\src\BluetoothAutoConnect.ps1 -Setup` | Choose a different device. |
| `.\src\BluetoothAutoConnect.ps1 -Connect` | Try to connect once. Add `-Verbose` for details. |

Results of `-Connect`:
- `Connected`: connected successfully.
- `AlreadyConnected`: nothing to do.
- `TimedOut`: Windows accepted the request, but no audio endpoint became active
  within 10 seconds. This does not establish whether the headphones are available.
- An error with HRESULT codes: Windows rejected all reconnect requests.

Use **one hyphen** (`-Connect`), not `--connect`. For a failed connection, run:
```powershell
.\src\BluetoothAutoConnect.ps1 -Connect -Verbose
```
Keep the headphones on and nearby. To isolate a connection conflict, disconnect
them from the Mac and retry. If it still fails, check whether **Connect** in
Windows Bluetooth settings works, and retain the HRESULT output for diagnosis.

## Configuration
`config/settings.json`:

| Setting | Default | Meaning |
|---|---|---|
| `DeviceName` | `""` | Exact device name. Set by `-Setup`; empty means "ask on next run". |
| `CheckIntervalSeconds` | `5` | How often to check state. |
| `ActiveWithinSeconds` | `60` | Only connect if you used keyboard/mouse within this time. |
| `RetryIntervalSeconds` | `15` | Wait between attempts. |
| `MaxRetryAttempts` | `5` | Give up until you become active again. |
| `LogEnabled` | `true` | Write log to `%LOCALAPPDATA%\Bluetooth-AutoConnect\log.txt`. |

Only `DeviceName` is used today; the other settings are for the background mode (see Roadmap).

## How it works
1. Finds the Windows audio endpoints that belong to the chosen Bluetooth device.
2. If none is active, asks the Bluetooth audio driver to reconnect
   (`IKsControl` + `KSPROPERTY_ONESHOT_RECONNECT`), via inline `Add-Type`.
3. Waits up to 10 seconds for an endpoint to become active.

## Roadmap
- [x] Reconnect a paired device (no admin)
- [x] Choose the device from a list
- [ ] Background mode: connect when you unlock / return to the PC
- [ ] Auto start at login (`scripts\install.ps1`) and `scripts\uninstall.ps1`

## Known limitations
- Windows can't take the AirPods from a Mac that is actively playing audio.
- In-ear detection isn't supported; it connects when you're active on the PC.
- Only audio devices paired with Windows are listed. Pairings are never changed.

## License
[MIT](LICENSE)
