# Bluetooth-AutoConnect

Automatically reconnects your paired Bluetooth headphones (e.g. AirPods Pro) to
Windows 11, so you don't have to open Bluetooth settings and click **Connect**.

It asks the Windows audio driver to reconnect using the documented
`KSPROPERTY_ONESHOT_RECONNECT` property. No admin rights, SDK, or third-party
Bluetooth utility is required.

## Documentation
- [Architecture, execution flows, and C# interop explained](docs/ARCHITECTURE.md)
- [Validation status and pre-release checklist](docs/ARCHITECTURE.md#validation-and-release-checklist)

The technical guide explains the actual implementation, its limits, generated
files, troubleshooting, and what the reported hardware test does and does not prove.

The code is split for readability:
- [PowerShell orchestration](src/BluetoothAutoConnect.ps1): configuration, selection,
  retries, logging, and monitor lifecycle.
- [C# native helpers](src/BluetoothNative.cs): Windows activity detection, audio COM
  declarations, endpoint discovery, and the reconnect request. Loaded at runtime
  with `Add-Type`; no C# project or SDK is needed.

## Requirements
- Windows 11
- Windows PowerShell 5.1 (included with Windows)
- Headphones already **paired** with Windows
- For hidden startup only: Windows Script Host with the VBScript engine enabled
  (validated by the installer; not required for manual monitoring)

## Quick start
1. Allow local scripts for your user (one time, no admin):
   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```
2. Pick your device (`-Setup` also replaces a name saved in another checkout):
   ```powershell
   cd C:\path\to\Bluetooth-AutoConnect
   .\src\BluetoothAutoConnect.ps1 -Setup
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
| `.\src\BluetoothAutoConnect.ps1 -Watch` | Monitor activity and connect automatically. Stop with Ctrl+C. |
| `.\src\BluetoothAutoConnect.ps1 -Stop` | Gracefully stop the monitor in the current Windows session. |
| `.\scripts\install.ps1` | Configure hidden startup at the current user's next login. |
| `.\scripts\uninstall.ps1` | Stop the monitor and remove this project's startup entry and launcher. |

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
| `DeviceName` | `""` (portable template) | Exact device name. Set by `-Setup`; empty means "ask on next run". A checkout may already contain a saved selection. |
| `CheckIntervalSeconds` | `5` | How often to check state. |
| `ActiveWithinSeconds` | `60` | Only connect if you used keyboard/mouse within this time. |
| `RetryIntervalSeconds` | `15` | Wait between attempts. |
| `MaxRetryAttempts` | `5` | Give up until you become active again. |
| `LogEnabled` | `true` | Write log to `%LOCALAPPDATA%\Bluetooth-AutoConnect\log.txt`. |

Intervals and the retry limit are validated as positive 32-bit whole numbers;
`CheckIntervalSeconds` cannot exceed 2147483. `LogEnabled` must be a JSON boolean.
Use `-Setup` rather than editing the device name manually.

## Automatic monitoring (Phase 2)
After choosing the device, run:
```powershell
.\src\BluetoothAutoConnect.ps1 -Watch
```
The script can be run repeatedly in the same PowerShell window, including after
an update: native helpers are isolated by source version and reused when unchanged.
For manual monitoring, keep this PowerShell window open; press **Ctrl+C** to
stop, or run `-Stop` from another window. Only one monitor may run in the current
Windows session. For hidden startup, see Installation below.

- Attempts only while the input desktop is accessible and unlocked and input
  occurred within `ActiveWithinSeconds`.
- Starting the monitor while active, unlocking, or returning from inactivity
  opens a new retry window.
- Failed requests and timeouts count toward `MaxRetryAttempts`, with
  `RetryIntervalSeconds` between the end of one attempt and the next.
- A successful connection or reaching the retry limit pauses attempts until
  the next inactive-to-active transition. Already-connected devices are left alone.
- This is not in-ear detection: if you put the headphones on after retries have
  stopped while continuously using Windows, wait until inactive and return,
  restart the monitor, or use `-Connect`.
- A request already in progress cannot be cancelled by locking the PC.

Logs are in `%LOCALAPPDATA%\Bluetooth-AutoConnect\log.txt`. At 1 MiB the file
rotates to `log.txt.1` (one backup). Connection failures include their error
messages. Disabling logs does not suppress console warnings.

### Manual check
1. With the Mac disconnected from the headphones, run `-Watch` while using Windows.
2. Verify a connection, or at most `MaxRetryAttempts` failed attempts in the log.
3. Keep using Windows: after that window closes, verify no additional attempts.
4. Leave the PC idle for `ActiveWithinSeconds` plus `CheckIntervalSeconds`,
   then return: a new retry window should start.
5. Lock the PC: no new requests should start while locked. Unlock and check the log.
6. Run `-Stop` from another window, then run `-Watch` again to verify the monitor
   lock was released. Also check Ctrl+C.

## Installation: hidden startup at login
From the repository folder, in **Windows PowerShell 5.1**, run:
```powershell
.\scripts\install.ps1
```
No administrator rights are needed. If no device is configured, the installer
asks you to choose one. It does not start or restart a monitor immediately:
the hidden monitor starts at your **next Windows login**, not when unlocking.
Stop any manual monitor with Ctrl+C before logging out.

The installer creates only:
- The `Bluetooth-AutoConnect` value under
  `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`.
- `%LOCALAPPDATA%\Bluetooth-AutoConnect\launcher.vbs`.

The tiny launcher uses Windows Script Host (`wscript.exe`) to start PowerShell
with its window hidden, avoiding a console launcher window. It points to this
repository: **keep the folder in place**, or rerun installation after moving it.
No binaries are downloaded, redistributed, or compiled ahead of time.
The launcher is generated by this MIT-licensed project; Windows Script Host and
VBScript are Microsoft Windows components, not bundled third-party utilities.

**VBScript is deprecated and may be disabled or absent on newer Windows
installations.** The installer checks the engine without launching the monitor
and fails explicitly if unavailable. It never enables Windows components or
changes system policy. Manual `-Watch` does not require VBScript.

The launch command uses `-ExecutionPolicy Bypass` only for its child process;
it does not change your saved execution policy or override organizational policy.
Startup failures are written to
`%LOCALAPPDATA%\Bluetooth-AutoConnect\startup-error.log` (last error only),
even when normal logging is disabled. Normal monitor logs retain their size limit.

## Uninstall
```powershell
.\scripts\uninstall.ps1
```
Stops the monitor in the current session, then removes only the recognized
startup value and generated launcher. Configuration, logs, repository files,
execution policy and Bluetooth pairings are preserved. Running it again is safe.
Conflicting startup entries or unrecognized launchers are not overwritten or removed.

An older monitor that does not support `-Stop` must first be stopped with Ctrl+C.
Shutdown waits up to 20 seconds; if a native connection request is still blocked,
uninstallation fails explicitly and leaves startup files intact. Retry later.

### Installation check
1. Run installation twice: both runs should succeed without duplicate entries.
2. Log out and back in: verify a single monitor, no console window, and a new
   `Monitoring started` entry in the log.
3. Run `-Stop`: the hidden monitor should exit and log `Monitoring stopped`.
4. Run uninstall twice; verify the startup value and launcher are gone, while
   pairings and configuration remain unchanged.

## How it works
1. Finds the Windows audio endpoints that belong to the chosen Bluetooth device.
2. If none is active, asks the Bluetooth audio driver to reconnect
   (`IKsControl` + `KSPROPERTY_ONESHOT_RECONNECT`), using the C# source loaded by `Add-Type`.
3. Waits up to 10 seconds for an endpoint to become active.

## Roadmap
- [x] Reconnect a paired device (no admin)
- [x] Choose the device from a list
- [x] Activity-aware monitoring with bounded retries and logs (`-Watch`)
- [x] Hidden startup at login (`scripts\install.ps1`) and graceful uninstallation

## Known limitations
- Switching from an active Mac connection is not guaranteed. The monitor may
  compete with the Mac while you are active on Windows; it cannot detect your intent.
- In-ear detection isn't supported; monitoring uses Windows user activity.
- Activity is sampled at `CheckIntervalSeconds`; lock/unlock or inactivity
  transitions entirely between samples can be missed.
- Ctrl+C allows cleanup; forcibly terminating PowerShell cannot guarantee a final log entry.
- Only audio devices paired with Windows are listed. Pairings are never changed.

## Continuous integration

GitHub Actions checks PowerShell syntax and compiles the C# helper on Windows.
These checks do not verify Bluetooth hardware or audio reconnection.

## License
[MIT](LICENSE)
