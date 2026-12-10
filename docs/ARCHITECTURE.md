# Bluetooth-AutoConnect: implementation guide

This guide documents the implementation in
[BluetoothAutoConnect.ps1](../src/BluetoothAutoConnect.ps1),
[BluetoothNative.cs](../src/BluetoothNative.cs),
[install.ps1](../scripts/install.ps1), and
[uninstall.ps1](../scripts/uninstall.ps1).
For installation commands, see the [README](../README.md).

## Contents

- [Purpose and boundaries](#purpose-and-boundaries)
- [Files and responsibilities](#files-and-responsibilities)
- [Execution modes](#execution-modes)
- [What connected actually means](#what-connected-actually-means)
- [Device selection](#device-selection)
- [Monitoring and retry flow](#monitoring-and-retry-flow)
- [Why PowerShell loads a separate C# file](#why-powershell-loads-a-separate-c-file)
- [C# structures and interop attributes](#c-structures-and-interop-attributes)
- [Detecting user activity](#detecting-user-activity)
- [Discovering audio endpoints with COM](#discovering-audio-endpoints-with-com)
- [Requesting a Bluetooth reconnection](#requesting-a-bluetooth-reconnection)
- [Lifetime and resource cleanup](#lifetime-and-resource-cleanup)
- [Startup installation](#startup-installation)
- [Graceful shutdown and uninstallation](#graceful-shutdown-and-uninstallation)
- [Configuration and logging](#configuration-and-logging)
- [Troubleshooting](#troubleshooting)
- [Validation and release checklist](#validation-and-release-checklist)
- [Official API references](#official-api-references)

## Purpose and boundaries

The application reconnects a previously paired Bluetooth audio device while
the current Windows session is active. The initial hardware target is Windows 11
with AirPods Pro 2, shared with a Mac.

It does not pair devices, scan for nearby radios, read Apple's in-ear sensors,
change the default Windows sound output, or disconnect another computer.
It is a user-session PowerShell process, not a Windows service, driver, tray
application, or continuously running installer.

The desired effect is similar to manually clicking **Connect** in Bluetooth
settings. The implementation uses a documented driver request; it does not
automate that button or assume knowledge of Settings' internal implementation.

```mermaid
flowchart LR
    Config["settings.json"] --> Monitor["PowerShell monitoring and retries"]
    Input["Windows desktop and last input"] --> Native["C# helpers loaded at runtime"]
    Monitor <--> Native
    Native <--> Audio["Windows audio APIs and Bluetooth driver"]
    Audio <--> Headphones["Previously paired headphones"]
    Monitor --> Logs["Local rotating log"]
```

## Files and responsibilities

| File | Responsibility |
| --- | --- |
| [src/BluetoothAutoConnect.ps1](../src/BluetoothAutoConnect.ps1) | Selection, configuration/native-source loading, single connection attempts, monitoring, stop requests, and logs. |
| [src/BluetoothNative.cs](../src/BluetoothNative.cs) | Win32 activity detection, native structures and COM declarations, endpoint discovery, and the reconnect API call. |
| [config/settings.json](../config/settings.json) | Selected device and timing/logging preferences. |
| [scripts/install.ps1](../scripts/install.ps1) | Validate prerequisites and configure startup for the current user. |
| [scripts/uninstall.ps1](../scripts/uninstall.ps1) | Stop the monitor and remove recognized startup artifacts. |
| [README.md](../README.md) | Quick start and daily commands. |
| [LICENSE](../LICENSE) | MIT license for the project, including its generated launcher. |
| This guide | Detailed behavior, interop explanation, and validation boundaries. |

No separate C# project, database, external Bluetooth executable, package restore,
or .NET SDK installation is used.

## Execution modes

Run commands from the repository root using Windows PowerShell 5.1.
Only one of `-Setup`, `-Connect`, `-Watch`, and `-Stop` may be specified.
Parameters use one hyphen and are case-insensitive.

| Invocation | Behavior |
| --- | --- |
| `.\src\BluetoothAutoConnect.ps1` | Load settings; ask for a device if the name is blank; otherwise show the saved device and usage. Does not start monitoring. |
| `.\src\BluetoothAutoConnect.ps1 -Setup` | List recognized audio devices, ask for a selection, save it, and exit. |
| `.\src\BluetoothAutoConnect.ps1 -Connect` | Make one connection attempt, without the activity gate or monitor retry budget. |
| `.\src\BluetoothAutoConnect.ps1 -Connect -Verbose` | Also show each attempted filter's HRESULT and identifier. |
| `.\src\BluetoothAutoConnect.ps1 -Watch` | Run the monitoring loop until stopped. |
| `.\src\BluetoothAutoConnect.ps1 -Stop` | Signal the monitor in the current Windows session and wait for shutdown. Does not require a valid settings file. |

`-ConfigPath` selects another JSON file. Its default is resolved relative to the
main script, not the terminal's working directory. Settings are read on startup,
not hot-reloaded; restart the monitor after changing them.

### PowerShell function map

| Function | Role |
| --- | --- |
| `Read-Settings` | Load JSON and validate interval, retry-count, and logging types/ranges. |
| `Get-DeviceKey` | Remove the trailing ` Hands-Free` profile suffix. |
| `Select-Device` | Enumerate, normalize, deduplicate, display, and read a device choice. |
| `Save-DeviceName` | Preserve other settings while saving the name as UTF-8. |
| `Get-DeviceEndpoints` | Filter native endpoint results by Bluetooth classification and normalized exact name. |
| `Test-DeviceConnected` | Return true if any matching endpoint is `Active`. |
| `Connect-Device` | Request reconnection and wait for an active endpoint, or report failure/cancellation. |
| `Write-Log` | Write timestamped entries and rotate the log. |
| `Test-UserActive` | Call the C# desktop/input helper. |
| `Watch-Device` | Own the single-instance lock, maintain retry state, and respond to stop signals. |
| `Stop-Monitor` | Signal the named stop event and wait for the instance lock to be released. |

## What connected actually means

These are different concepts:

| Concept | Meaning | What this application knows |
| --- | --- | --- |
| Paired | Windows has an established relationship with the device. | The device is expected to be paired already; selection uses existing Windows audio endpoints, not a separate pairing database query. |
| Available | Powered on, reachable, and willing to accept a connection now. | Not established by discovery. There is no independent radio-availability check. |
| Bluetooth link connected | One or more Bluetooth profiles have a live connection. | Not queried independently through a Bluetooth link-state API. |
| Audio endpoint active | Windows exposes an enabled, active playback or recording endpoint. | This is the application's connection-success criterion. |
| Default output / playing sound | Windows or an application routes sound to a particular output. | Not changed or verified by this script. |

`Connected` means that at least one matching endpoint became `Active`;
`AlreadyConnected` means one was active before requesting reconnection.
Either a playback (`Render`) or recording (`Capture`) endpoint qualifies.
This does not prove both profiles are connected or that audio is actually playing.

The speaker/headphone tray indicator and fallback to laptop speakers are
managed by Windows. The script does not maintain its own tray icon or select
the default audio endpoint.

## Device selection

The native helper enumerates active and unplugged playback and recording
endpoints. PowerShell keeps endpoints classified as Bluetooth and having a
device name.

The displayed name comes from `PKEY_DeviceInterface_FriendlyName`. The endpoint
label, from `PKEY_Device_FriendlyName`, may be a user-renamed label such as
`Headphones`; it is not the saved matching key.

For selection and matching, `Get-DeviceKey` strips the exact trailing
` Hands-Free` suffix. Thus a headset and its call profile normally appear as
one choice. Names are deduplicated and sorted before the numbered list is shown.
The selected normalized name is saved to JSON in UTF-8, preserving characters
such as typographic apostrophes.

Matching is case-insensitive equality after normalization, not substring
matching. Renaming a device can therefore require another `-Setup`.

Limitations:

- Disabled and not-present endpoints are excluded by the enumeration mask.
- This is not a complete list of all paired Bluetooth devices.
- Bluetooth classification currently checks for `BTH` in the topology filter ID.
  This is a practical identifier heuristic, not a radio capability query.
- Two physical devices with the same normalized friendly name cannot be
  distinguished by this configuration. No MAC address or stable device ID is saved.
- Only the stated English suffix is normalized; other driver naming schemes
  can produce separate choices.

## Monitoring and retry flow

The monitor samples activity; it does not subscribe to unlock events or Bluetooth
arrival events.

The state consists of:

- `wasActive`: whether the previous sample was active.
- `attempts`: attempts already made in the current activity window.
- `nextAttempt`: the UTC time before which another attempt is not allowed.

Starting while active counts as an inactive-to-active transition. Any observed
transition from inactive to active resets the counter and makes a check due
immediately.

```mermaid
flowchart TD
    Start["Acquire session mutex and create stop event"] --> Sample{"Stop requested?"}
    Sample -->|Yes| Cleanup["Log shutdown and release handles"]
    Sample -->|No| Activity["Sample desktop and last input"]
    Activity --> Transition{"Inactive to active?"}
    Transition -->|Yes| Reset["Reset attempt count and due time"]
    Transition -->|No| Gate
    Reset --> Gate{"Active, budget remains, and retry is due?"}
    Gate -->|No| Wait["Save activity state and wait"]
    Gate -->|Yes| Connected{"Matching endpoint already active?"}
    Connected -->|Yes| Later["Schedule another connection-state check"]
    Later --> Wait
    Connected -->|No| Recheck{"Still active immediately before request?"}
    Recheck -->|No| Wait
    Recheck -->|Yes| Attempt["Count attempt and request reconnection"]
    Attempt --> Result{"Connection confirmed?"}
    Result -->|Yes| Pause["Close this retry window"]
    Result -->|No or error| Budget["Keep remaining budget, if any"]
    Pause --> Retry["Set next due time after attempt finishes"]
    Budget --> Retry
    Retry --> Wait
    Wait --> Sample
```

### Timing and retry details

With the recommended settings:

- Activity is sampled approximately every 5 seconds while no connection attempt
  is running.
- Input within the last 60 seconds is considered active.
- After a failed attempt finishes, at least 15 seconds must pass before the
  next attempt is eligible. Sampling may add delay.
- There are at most 5 `Connect-Device` calls per observed activity window.
- A call can try several unique topology filters if earlier requests are
  rejected. The retry budget counts the call, not each filter-level request.
- After a successful call, the counter is set to the limit to pause further
  attempts until the next activity transition.

If a device is already active at the initial state check, no request is made
and no attempt is consumed. The monitor continues checking. If that device later
disconnects while the user remains active and budget remains, it can attempt
reconnection without a new unlock.

The normal interval uses an interruptible wait, not busy polling.
Actual timing also depends on driver calls, operating-system scheduling, and
enumeration time. The 10-second confirmation window is not a timeout on the
native driver's synchronous request itself.

### Why the reported test worked

Putting the headphones away caused their endpoint to stop being active.
Windows switched its own output back to the laptop.
The monitor observed an inactive/locked session and subsequently an active one,
which reopened its retry window. With the headphones reachable again, a driver
request succeeded and an endpoint became active.

This observation is consistent with the implementation, but it does not prove
in-ear detection. If the headphones are put on after all retries have stopped
while Windows remains continuously active, no new retry window opens just
because the headphones became available.

Also, unlock is not login: an existing monitor can resume after unlock without
the installed startup entry having run again.

## Why PowerShell loads a separate C# file

Windows PowerShell 5.1 has no built-in cmdlet that performs this particular
Bluetooth audio reconnection. Calling `Get-PnpDevice`, for example, would not
connect an audio profile.

PowerShell handles configuration, user interaction, scheduling, and logs.
C# supplies small typed wrappers for:

1. Win32 desktop and last-input functions in `user32.dll`.
2. Windows Core Audio COM interfaces.
3. The Kernel Streaming `IKsControl` reconnection request.

The C# lives in [BluetoothNative.cs](../src/BluetoothNative.cs), separate from
the orchestration, to make its structures, interfaces, and API calls easier
to study. The script reads this file as UTF-8 relative to `$PSScriptRoot` and
fails explicitly if it is missing. Keep both source files together.

`Add-Type` compiles that C# source at runtime using the Windows PowerShell/.NET
Framework environment. There is no separate C# build command, SDK installation,
downloaded library, or project DLL to distribute. This is still real compilation:
the application is not literally independent of C# or .NET. Compiler/runtime
implementation details can involve temporary files; the project does not ship
a precompiled helper binary.

### Suggested reading order

1. In `BluetoothAutoConnect.ps1`, read the final mode dispatch, then
   `Watch-Device`, `Connect-Device`, and the small selection/logging functions.
2. In `BluetoothNative.cs`, read `AudioEndpoint` to understand what PowerShell receives.
3. Read `UserActivity.IsActive` for the desktop and input checks.
4. Read `BtAudio.GetEndpoints` alongside the COM-interface table below.
5. Read `BtAudio.Reconnect`, then the structures and interface declarations
   it passes to Windows.
6. Read `install.ps1` and `uninstall.ps1` for the startup and cleanup lifecycle.

The separation changes the organization, not the connection algorithm. Editing
the C# file requires no manual build; its changed contents are loaded on the next
script execution. A monitor already running continues using its loaded version
until stopped and restarted.

### Reusing native types safely

CLR types cannot be unloaded or redefined individually in a running PowerShell
process. Recompiling changed C# under the same type names caused the earlier
`TYPE_ALREADY_EXISTS` error.

The script now:

1. Computes SHA-256 over the native source read from `BluetoothNative.cs`.
2. Uses `BtAutoConnect.V<hash>` as its namespace.
3. Looks up that namespace's `BtAudio` type.
4. Calls `Add-Type` only if that source version is not already loaded.
5. Keeps the resulting `Type` objects in `$btAudioType` and `$userActivityType`.

Running unchanged code reuses the loaded types. Updating the native source
loads a different namespace. The hash is a version identity, not a signature
or a security verification. Old versions stay loaded until PowerShell exits.

## C# structures and interop attributes

The declarations match native data layouts and COM interfaces. Their layout and
method ordering are functional requirements, not cosmetic style choices.

### Data structures

| Type | Native purpose and fields |
| --- | --- |
| `LastInputInfo` | `Size` supplies the structure size; `Time` receives the last input tick count. Used by `GetLastInputInfo`. |
| `PropertyKey` | A property-set GUID plus integer property ID, identifying a Windows property-store value. |
| `PropVariant` | A partial representation of the native tagged union: the type tag is at offset 0 and the value pointer at offset 8. The implementation reserves 24 bytes and only reads `VT_LPWSTR` strings. It is not a general-purpose PROPVARIANT implementation. |
| `KsPropertyHeader` | The property-set GUID, property identifier, and GET/SET flags supplied to `KsProperty`. Its current fields produce a 24-byte header. |
| `AudioEndpoint` | A managed result object: endpoint label, device name, flow, state, topology filter ID, and Bluetooth classification. No live COM handle is returned to PowerShell. |

### Attributes and supporting APIs

| Declaration | Why it is present |
| --- | --- |
| `[DllImport(...)]` | P/Invoke binding to an existing native Windows DLL. |
| `SetLastError = true` | Allows the managed code to retrieve the native error associated with a failed call. Not every API updates last error on every failure. |
| `[StructLayout(LayoutKind.Sequential)]` | Preserve native field order and alignment. |
| `[StructLayout(LayoutKind.Explicit)]` / `[FieldOffset]` | Match selected fields of a native union by byte offset. |
| `[ComImport]` / `[Guid(...)]` | Identify Windows COM classes and interfaces rather than implementing them in C#. |
| `InterfaceIsIUnknown` | Use the native IUnknown/vtable calling convention. |
| `[PreserveSig]` | Keep HRESULTs as return values so the code can inspect or explicitly throw for them. |
| `[MarshalAs(UnmanagedType.LPWStr)]` | Marshal Unicode strings. |
| `[MarshalAs(UnmanagedType.IUnknown)]` | Receive a COM object requested by an interface GUID. |
| `IntPtr` | Represent a native handle or pointer; `IntPtr.Zero` is a null pointer. |
| `Marshal.ThrowExceptionForHR` | Convert a failing HRESULT into a managed exception. |
| `Marshal.ReleaseComObject` | Release the explicitly acquired COM reference during cleanup. |
| `PropVariantClear` | Free storage owned by a returned property value. |

Some COM methods are declared but never called. For example, `IConnector`
includes `ConnectTo` and `Disconnect`, but the application calls neither.
Preceding interface slots must retain their native order so later calls such as
`GetDeviceIdConnectedTo` reach the correct vtable entry.
Do not delete or reorder these declarations because they look unused.

## Detecting user activity

`UserActivity.IsActive(seconds)` performs two checks:

1. **Desktop accessibility**
   - `OpenInputDesktop` requests the input desktop with
     `DESKTOP_SWITCHDESKTOP` access (`0x0100`).
   - `SwitchDesktop` tests whether that desktop can be activated.
   - Access denied (`5`) is treated as inactive.
   - Other failures are surfaced as `Win32Exception`.
   - The opened desktop handle is closed in `finally`.
2. **Recent input**
   - `GetLastInputInfo` returns the last input timestamp for the calling session.
   - `Environment.TickCount` supplies the current tick count.
   - An unchecked unsigned subtraction handles the normal 32-bit tick rollover.
   - The result must be strictly less than the configured inactivity threshold.

No keystrokes, mouse positions, or input contents are recorded. Only the time of
the most recent input is inspected.

This is a desktop-access heuristic, not a subscription to session-lock events.
`SwitchDesktop` is a real desktop activation API, not a pure lock-state query;
here it is called with the input desktop's handle. Microsoft documents that it
does not set last error for every failure. Secure desktops, Remote Desktop,
and organizational policies therefore need their own validation; this project
does not claim complete session-state detection for every environment.

The activity guard applies to `-Watch`. A user-requested `-Connect` runs without
this guard.

## Discovering audio endpoints with COM

COM is the Windows component interface used by Core Audio. The script does not
implement an audio driver; it asks existing Windows components for information.

### Interfaces in the call chain

| COM declaration | How it is used |
| --- | --- |
| `MMDeviceEnumeratorCom` | Instantiate the Windows MMDevice enumerator COM class. |
| `IMMDeviceEnumerator` | Enumerate endpoints and later resolve a topology filter by its ID. |
| `IMMDeviceCollection` | Read the number of endpoints and retrieve each endpoint. |
| `IMMDevice` | Read endpoint state, open its property store, and activate interfaces. |
| `IPropertyStore` | Read the endpoint and device-interface friendly names. |
| `IDeviceTopology` | Obtain connector 0 for an endpoint. |
| `IConnector` | Obtain the device ID of the filter on the other side of that connector. |
| `IKsControl` | Send a Kernel Streaming property request to the resolved filter. |

`GetEndpoints()` enumerates both flows:

- `0` / `Render`: playback.
- `1` / `Capture`: recording.

The state mask is `Active | Unplugged`, or `1 | 8`. Although `StateName` also
knows `Disabled` (`2`) and `NotPresent` (`4`), those states are not requested.

`ReadString` queries the property store, checks for `VT_LPWSTR` (`31`), copies
the Unicode string into managed memory, and clears the native value.
A failed property read or unsupported value type yields no string; it does
not fabricate a device name.

The topology lookup uses connector 0 and `CLSCTX_ALL` (`23`) when activating
COM interfaces. These assumptions work on the validated setup but do not
guarantee compatibility with every driver topology.

Enumeration and topology HRESULT failures are surfaced rather than silently
treated as an empty device list. Because enumeration traverses all selected
endpoints before PowerShell filters them, an error in another endpoint can
also prevent a check from completing.

## Requesting a Bluetooth reconnection

```mermaid
sequenceDiagram
    participant PS as PowerShell
    participant MM as Windows audio COM
    participant KS as Bluetooth audio filter
    PS->>MM: Enumerate matching endpoints
    MM-->>PS: Names, states, filter IDs
    alt An endpoint is already active
        PS-->>PS: AlreadyConnected
    else No endpoint is active
        PS->>MM: GetDevice(filterId)
        PS->>MM: Activate(IKsControl)
        PS->>KS: KsProperty(GET, ONESHOT_RECONNECT)
        KS-->>PS: HRESULT for the request
        alt Request accepted
            loop Confirmation window, check about every 500 ms
                PS->>MM: Enumerate matching endpoint states
                MM-->>PS: Active or not active
            end
            PS-->>PS: Connected, TimedOut, or Cancelled
        else Every filter request rejected
            PS-->>PS: Error with HRESULT codes
        end
    end
```

### The native request

`BtAudio.Reconnect(filterId)`:

1. Creates an MMDevice enumerator.
2. Resolves the topology filter with `GetDevice(filterId)`.
3. Activates the filter's `IKsControl` interface.
4. Sends a `KsPropertyHeader` with:
   - Set: `KSPROPSETID_BtAudio`,
     `7FA06C40-B8F6-4C7E-8556-E8C33A12E54D`.
   - ID: `KSPROPERTY_ONESHOT_RECONNECT` (`0`).
   - Flags: `KSPROPERTY_TYPE_GET` (`1`).
   - No property-value buffer (`IntPtr.Zero`, length `0`).
5. Returns the HRESULT and releases acquired COM references.

Although this changes the connection's behavior, the documented operation is
a **GET** property request, not SET. No audio samples are sent.
The driver performs the actual Bluetooth operation.

### Acceptance is not success

An HRESULT is a signed 32-bit status code, displayed in hexadecimal for
diagnosis. Negative values indicate failure; a nonnegative result means the
request was accepted at this API boundary.

Microsoft explicitly states that a successful `KSPROPERTY_ONESHOT_RECONNECT`
request does **not** establish that the Bluetooth connection succeeded.
Consequently, `Connect-Device`:

1. Gets endpoints for the configured normalized name.
2. Returns `AlreadyConnected` if any endpoint is already active.
3. Deduplicates filter IDs and tries playback filters before recording filters.
4. Stops sending filter requests as soon as one is accepted.
5. Polls endpoint state roughly every 500 ms for up to 10 seconds after the
   request returns.

| Outcome | Meaning |
| --- | --- |
| `AlreadyConnected` | A matching endpoint was already active; no request was needed. |
| `Connected` | A matching endpoint became active during confirmation. |
| `TimedOut` | The request was accepted but no matching endpoint became active within the confirmation window. The cause remains unknown. |
| `Cancelled` | The monitor's cooperative stop signal was observed before another request or during confirmation. |
| Exception with HRESULTs | All attempted filter requests were rejected. |
| Device-not-found exception | No enumerated Bluetooth endpoint matched the saved name. |

The native `KsProperty` call is synchronous. The code cannot interrupt it while
it is blocked. Neither the 10-second confirmation deadline nor `-Stop` supplies
a cancellation mechanism to that native call.

## Lifetime and resource cleanup

Polling must not leave one set of COM references behind on every iteration.

`GetEndpoints` uses nested `try/finally` blocks to release connectors, topology
instances, property stores, endpoint devices, collections, and the enumerator.
`Reconnect` releases its activated interface, filter, and enumerator.
Returned strings are managed copies, and returned endpoint objects contain no
live COM interfaces.

The activity helper closes the opened desktop handle. The SHA-256 object is
disposed after deriving the namespace. The monitor and stop command release
their event/mutex handles even when an exception occurs.

This bounds retained operating-system resources for normal repeated checks.
It is not a measured memory/CPU guarantee; no long-duration resource benchmark
has been completed.

## Startup installation

The installer validates Windows PowerShell 5.1, the PowerShell/C#/configuration files,
and the PowerShell/Windows Script Host executables. It invokes the main script
without a monitoring flag to validate settings and select a device if blank.

It does not launch a monitor immediately.

```mermaid
flowchart TD
    Install["Run install.ps1"] --> Validate["Validate files, settings, and saved selection"]
    Validate --> Ownership["Check ownership of startup value and launcher"]
    Ownership --> Candidate["Generate temporary VBScript launcher"]
    Candidate --> Probe["cscript /Check: verify VBScript engine"]
    Probe -->|Failure| Error["Report error and remove temporary candidate"]
    Probe -->|Success| Save["Save launcher and HKCU Run value"]
    Save --> Login["Next Windows login"]
    Login --> WSH["wscript.exe launches the saved launcher"]
    WSH --> PS["Start hidden Windows PowerShell"]
    PS --> Watch["Run the main script with -Watch"]
    PS -->|Unhandled error| Log["Write startup-error.log"]
```

### Why a VBScript launcher exists

Directly launching a console program at login can show a console window.
The generated launcher uses `WScript.Shell.Run(command, 0, False)`:

- `0`: request a hidden window.
- `False`: do not keep the script host waiting for the monitor process.

The monitor remains an ordinary user process. No service, scheduled task,
administrator token, or extra application is installed.

VBScript is deprecated and can be absent or blocked. The installer invokes
`cscript.exe //NoLogo //E:VBScript <candidate> /Check` to validate the engine
without starting the monitor. It does not download or enable components.
The manual `-Watch` command works independently of this launcher.

The launcher is written in UTF-16 (`-Encoding Unicode`) for Windows Script Host.
Its generated PowerShell command escapes apostrophes in paths; the VBScript
string also doubles embedded double quotes.

### PowerShell startup flags

| Flag | Reason |
| --- | --- |
| `-NoProfile` | Avoid depending on the user's shell profile. |
| `-NonInteractive` | Fail rather than wait for invisible user input. |
| `-ExecutionPolicy Bypass` | Process-local execution-policy preference; does not change stored policy or defeat higher-priority organizational restrictions. |
| `-WindowStyle Hidden` | Also request a hidden PowerShell window. |
| `-Command` | Invoke the main script with explicit paths inside a startup error handler. |

The generated command catches unhandled PowerShell errors and overwrites
`startup-error.log` with the latest failure. Script-host failures before
PowerShell starts are outside that handler.

### Persistent artifacts

| Location | Created/used for | Uninstall behavior |
| --- | --- | --- |
| `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, value `Bluetooth-AutoConnect` | Start the launcher for this user at login. | Remove only if it matches the expected project command. |
| `%LOCALAPPDATA%\Bluetooth-AutoConnect\launcher.vbs` | Hidden process launcher pointing to this checkout. | Remove only if its ownership marker is recognized. |
| `%LOCALAPPDATA%\Bluetooth-AutoConnect\log.txt` | Normal monitor log. | Preserve. |
| `%LOCALAPPDATA%\Bluetooth-AutoConnect\log.txt.1` | One rotated normal-log backup. | Preserve. |
| `%LOCALAPPDATA%\Bluetooth-AutoConnect\startup-error.log` | Last unhandled startup/process error caught by the launcher command. | Preserve. |
| `config\settings.json` | Saved choice and preferences. | Preserve. |

Temporary candidate launchers are removed in `finally`. The installed launcher
points to the repository; the application is not copied to another installation
directory. Moving/deleting the checkout requires reinstallation or uninstallation.

Ownership checks protect against accidentally replacing an unrelated startup
value or launcher. They are not cryptographic integrity checks.
Keep the checkout, configuration, and generated launcher writable only by
trusted users: the startup command executes code from those paths.

## Graceful shutdown and uninstallation

Two named kernel objects coordinate processes within the current Windows session:

| Name | Type and purpose |
| --- | --- |
| `Local\Bluetooth-AutoConnect.Watch` | Mutex: one monitor owns it for its entire lifetime. |
| `Local\Bluetooth-AutoConnect.Stop` | Manual-reset event: a stop request wakes the monitor. |

The `Local\` prefix scopes the names to the Windows session rather than all
machine sessions. They are not persistent disk files or registry values.
The monitor resets the stop event after acquiring its instance mutex.

```mermaid
sequenceDiagram
    participant Caller as Stop command or uninstaller
    participant Event as Session stop event
    participant Watch as Monitor
    participant Mutex as Instance mutex
    Caller->>Event: Set()
    Event-->>Watch: Wake polling/confirmation wait
    Watch->>Watch: Leave loop and log shutdown
    Watch->>Mutex: Release ownership
    Caller->>Mutex: Wait up to 20 seconds
    Mutex-->>Caller: Ownership acquired, shutdown confirmed
    Caller->>Mutex: Release and dispose
```

`-Stop` does not search for or kill processes by name. If no stop event exists,
it checks the instance mutex:

- Free mutex: report that no monitor is running.
- Owned mutex without a stop event: report an older monitor that must be stopped
  in its own console with Ctrl+C.

A mutex abandoned by an exited owner is treated as acquired; the monitor can
recover without deleting files. There is no forced-kill fallback.

The uninstaller checks artifact ownership, requests graceful shutdown, and only
then removes the startup entry and launcher. If shutdown times out, it fails
before removing them. It never removes pairings, configuration, logs, or source.
It affects the current session's monitor, not monitors in other Windows sessions.

## Configuration and logging

### Recommended portable configuration

This is a portable template, not necessarily the saved contents of an existing
checkout. Run `-Setup` to save a real name.

```json
{
  "DeviceName": "",
  "CheckIntervalSeconds": 5,
  "ActiveWithinSeconds": 60,
  "RetryIntervalSeconds": 15,
  "MaxRetryAttempts": 5,
  "LogEnabled": true
}
```

Numeric fields must be JSON whole numbers from `1` to `2147483647`.
`CheckIntervalSeconds` is further limited to `2147483` because the event wait
accepts milliseconds as a signed 32-bit integer. Quoted numbers, fractions,
zero, negatives, and out-of-range values are rejected.
`LogEnabled` must be a JSON boolean, not the string `"true"`.
Device selection is the supported way to populate `DeviceName`; it does not
use a stable hardware identifier or a full JSON-schema validator.

The JSON file is updated by selection, not continuously by the monitor.
It is a normal tracked repository file. Before publishing, keep the distributed
template generic and avoid committing a personal selection unnecessarily.

### Normal logs

When enabled, entries include an ISO 8601 local timestamp and event text:

```text
<timestamp> Monitoring started: <configured device>
<timestamp> User active; connection attempts enabled.
<timestamp> Connection attempt 1/5
<timestamp> Connection result: Connected
<timestamp> Attempts paused until the next inactive-to-active transition.
<timestamp> Monitoring stopped.
```

This is an illustrative sequence, not captured hardware-test output.
The pause message can follow success or exhaustion of the budget.

Before appending, a log at or above 1 MiB is moved to `log.txt.1`, replacing the
previous backup. An individual appended entry can take the current file above
the threshold until the next write; this is rotation, not an exact byte quota.
The startup-error file stores only the latest caught unhandled error.

Logs can contain device names, topology identifiers in diagnostic output,
and local paths in errors. Review them before sharing publicly.
No network service, telemetry endpoint, database, or cloud account is used by
the application. Windows itself still performs the Bluetooth communication.

## Troubleshooting

| Symptom | Explanation / next step |
| --- | --- |
| `Config file not found: --connect` on an older version | Use `-Connect`. Current versions disable positional binding to avoid treating this typo as a config path. |
| `TYPE_ALREADY_EXISTS` | Current code isolates native helpers by source hash. Update the checkout; if running an older copy, open a fresh PowerShell process. |
| Only the `Monitoring...` message is visible | Expected. There is no tray UI or progress animation. Inspect the normal log. |
| `AlreadyConnected` | A matching endpoint is active. No reconnection is attempted; this is not proof of default-output selection. |
| `TimedOut` | Driver accepted the request but audio did not become active. Check power/range; disconnect from the Mac to isolate a conflict; compare with Windows' manual Connect. |
| HRESULT error | Run `-Connect -Verbose` and retain the exact code. Do not assume every rejected request means the device is out of range. |
| Device missing from the list | Pair it first, ensure its audio endpoint is enabled, and check driver naming. The list excludes disabled/not-present endpoints. |
| Wrong name or no match after rename | Stop the monitor, run `-Setup`, and restart it. |
| Headphones become available but nothing happens | The activity window may have ended. Return from inactivity, restart monitoring, or request `-Connect` explicitly. |
| Nothing after unlock | Unlock does not execute the Run startup value. A monitor must already be running. Short transitions may also fall between samples. |
| No hidden startup | Verify installation, the checkout's path, Windows' startup-app settings, Script Host availability, and `startup-error.log`. |
| Script execution is blocked | Follow the README for local scripts; organizational policy may intentionally block execution. Do not disable managed protections. |
| `-Stop` times out | A synchronous driver call may still be blocked. Retry later; the application does not forcibly kill unrelated processes. |

## Validation and release checklist

### Evidence available

During development, isolated checks were executed on Windows PowerShell 5.1:

- Parsing and compilation of the native helpers.
- Repeated read-only audio enumeration and an activity-helper call.
- Same-process type reuse and loading an updated native source version.
- Loading the extracted C# file, explicit missing-source failures, and repeat
  installation/uninstallation with that file as a required dependency.
- Simulated retry limits, activity transitions, success pauses, error handling,
  retry spacing, configuration failures, and log rotation.
- Installation/uninstallation using a simulated registry and temporary paths,
  including paths with spaces/apostrophes and conflicting artifacts.
- A real VBScript-engine `/Check`, without starting a Bluetooth monitor.
- Graceful stop and restart with isolated session-object names and a 60-second
  polling interval.

These were development-time checks, not a committed automated regression suite
or a full Windows/driver compatibility certification.

The user also reported the following hardware behavior on Windows with AirPods:

1. Putting the headphones in the case removed their active output, and Windows
   fell back to the laptop speakers.
2. After locking/unlocking Windows and putting the headphones on, the connection
   sound was heard after a short delay.
3. The Windows tray subsequently showed the headphones as active.

This validates the reported reconnection scenario. It does **not** independently
prove that startup ran after a fresh login: locking/unlocking leaves an existing
user process running. The repository does not contain a captured log from that
hardware test.

### Before declaring the first stable release

- [ ] Sign out and sign back in, or restart Windows. Confirm a new monitor starts
  through the installed entry, without a console window.
- [ ] Confirm only one monitor is running and `-Stop` ends it.
- [ ] Leave headphones unavailable through the retry limit; confirm attempts
  stop and only resume after an observed inactive-to-active transition.
- [ ] Verify no new requests start while locked or idle. A request already
  inside the driver cannot be cancelled by locking.
- [ ] Run uninstallation twice; verify the startup value and launcher are gone
  and that pairings/configuration remain intact.
- [ ] Keep the published configuration generic (`DeviceName` blank), without
  overwriting a user's local selection.
- [ ] Commit and review the implementation and documentation on the feature
  branch, merge into `main`, and publish a version when the checks pass.

No further architecture is required for the initial use case. Remote Desktop,
other headset/driver combinations, long-duration resource measurements, and
future Windows versions without VBScript remain outside the verified coverage.

## Official API references

- [KSPROPERTY_ONESHOT_RECONNECT](https://learn.microsoft.com/en-us/windows-hardware/drivers/audio/ksproperty-oneshot-reconnect)
- [IKsControl](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ks/nn-ks-ikscontrol)
- [Audio endpoint state constants](https://learn.microsoft.com/en-us/windows/win32/coreaudio/device-state-xxx-constants)
- [IMMDeviceEnumerator](https://learn.microsoft.com/en-us/windows/win32/api/mmdeviceapi/nn-mmdeviceapi-immdeviceenumerator)
- [IDeviceTopology](https://learn.microsoft.com/en-us/windows/win32/api/devicetopology/nn-devicetopology-idevicetopology)
- [IConnector](https://learn.microsoft.com/en-us/windows/win32/api/devicetopology/nn-devicetopology-iconnector)
- [GetLastInputInfo](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getlastinputinfo)
- [OpenInputDesktop](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openinputdesktop)
- [SwitchDesktop](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-switchdesktop)
- [Run and RunOnce registry keys](https://learn.microsoft.com/en-us/windows/win32/setupapi/run-and-runonce-registry-keys)
- [Deprecated Windows features, including VBScript](https://learn.microsoft.com/en-us/windows/whats-new/deprecated-features)
- [Add-Type](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/add-type?view=powershell-5.1)
