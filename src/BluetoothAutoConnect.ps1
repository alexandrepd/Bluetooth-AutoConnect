#Requires -Version 5.1
<#
.SYNOPSIS
    Reconnects an already-paired Bluetooth audio device (e.g. AirPods) on Windows.

.DESCRIPTION
    Uses KSPROPERTY_ONESHOT_RECONNECT on the device's Bluetooth audio KS filter,
    the same mechanism used by Settings > Bluetooth > "Connect". No admin required.

    On first run (empty DeviceName) it lists the paired Bluetooth audio devices
    and saves the one you choose to config\settings.json.

.PARAMETER Setup
    Lists paired Bluetooth audio devices and saves the chosen one, then exits.

.PARAMETER Connect
    Attempts to connect the configured device once, then exits.

.PARAMETER Watch
    Monitors activity and retries connections until stopped with Ctrl+C.

.PARAMETER Stop
    Requests graceful shutdown of the monitor in the current Windows session.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$ConfigPath,
    [switch]$Setup,
    [switch]$Connect,
    [switch]$Watch,
    [switch]$Stop
)

$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot '..\config\settings.json' }

$nativePath = Join-Path $PSScriptRoot 'BluetoothNative.cs'
if (-not (Test-Path -LiteralPath $nativePath -PathType Leaf)) { throw "Required native source not found: $nativePath" }
$nativeSource = Get-Content -LiteralPath $nativePath -Raw -Encoding UTF8

# Loaded CLR types cannot be replaced. Isolate each native source version.
$hasher = [System.Security.Cryptography.SHA256]::Create()
try {
    $sourceHash = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($nativeSource))).Replace('-', '')
}
finally { $hasher.Dispose() }
$nativeNamespace = "BtAutoConnect.V$sourceHash"
$btAudioType = "$nativeNamespace.BtAudio" -as [type]
if ($null -eq $btAudioType) {
    Add-Type -TypeDefinition $nativeSource.Replace('namespace BtAutoConnect', "namespace $nativeNamespace")
    $btAudioType = "$nativeNamespace.BtAudio" -as [type]
}
$userActivityType = "$nativeNamespace.UserActivity" -as [type]

function Read-Settings([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "Config file not found: $Path" }
    $settings = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($name in 'CheckIntervalSeconds', 'ActiveWithinSeconds', 'RetryIntervalSeconds', 'MaxRetryAttempts') {
        $value = $settings.$name
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1 -or $value -gt [int]::MaxValue) {
            throw "$name must be a positive 32-bit integer in $Path"
        }
    }
    if ($settings.LogEnabled -isnot [bool]) { throw "LogEnabled must be true or false in $Path" }
    if ($settings.CheckIntervalSeconds -gt 2147483) { throw 'CheckIntervalSeconds must not exceed 2147483.' }
    $settings
}

# "X Hands-Free" is the call/microphone profile of the same headset "X".
function Get-DeviceKey([string]$Name) { $Name -replace ' Hands-Free$', '' }

function Select-Device {
    $devices = @($btAudioType::GetEndpoints() |
        Where-Object { $_.IsBluetooth -and $_.DeviceName } |
        ForEach-Object { Get-DeviceKey $_.DeviceName } | Sort-Object -Unique)
    if ($devices.Count -eq 0) { throw 'No paired Bluetooth audio devices found. Pair one in Windows Settings first.' }

    Write-Host "`nPaired Bluetooth audio devices:"
    for ($i = 0; $i -lt $devices.Count; $i++) { Write-Host ("  [{0}] {1}" -f ($i + 1), $devices[$i]) }
    do { $n = (Read-Host "Choose a device (1-$($devices.Count))") -as [int] }
    until ($n -ge 1 -and $n -le $devices.Count)
    $devices[$n - 1]
}

function Save-DeviceName([string]$Path, [string]$Name) {
    $settings = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($settings.PSObject.Properties['DeviceName']) { $settings.DeviceName = $Name }
    else { $settings | Add-Member -NotePropertyName DeviceName -NotePropertyValue $Name }
    # UTF-8 keeps typographic characters such as the apostrophe in "Alexandre's AirPods Pro".
    $settings | ConvertTo-Json | Set-Content -LiteralPath $Path -Encoding UTF8
    Write-Host "Saved: $Name"
}

function Get-DeviceEndpoints([string]$DeviceName) {
    $btAudioType::GetEndpoints() | Where-Object {
        $_.IsBluetooth -and $_.DeviceName -and (Get-DeviceKey $_.DeviceName) -eq $DeviceName
    }
}

function Test-DeviceConnected([string]$DeviceName) {
    [bool](Get-DeviceEndpoints $DeviceName | Where-Object State -eq 'Active')
}

# Requests a reconnect and waits for an audio endpoint to become active.
function Connect-Device([string]$DeviceName, [int]$TimeoutSeconds = 10, [System.Threading.WaitHandle]$StopSignal) {
    $endpoints = @(Get-DeviceEndpoints $DeviceName)
    if ($endpoints.Count -eq 0) { throw "Paired device '$DeviceName' was not found. Run with -Setup to choose again." }
    if ($endpoints | Where-Object State -eq 'Active') { return 'AlreadyConnected' }

    # Render (stereo) filters first; one accepted request is enough.
    $filters = $endpoints | Sort-Object { $_.Flow -ne 'Render' } | Select-Object -ExpandProperty FilterId -Unique
    $accepted = $false
    $failures = @()
    foreach ($filterId in $filters) {
        if ($StopSignal -and $StopSignal.WaitOne(0)) { return 'Cancelled' }
        $hr = $btAudioType::Reconnect($filterId)
        $code = '0x{0:X8}' -f $hr
        Write-Verbose ("Reconnect request HRESULT {0} for {1}" -f $code, $filterId)
        if ($hr -ge 0) {
            $accepted = $true
            break
        }
        $failures += $code
    }
    if (-not $accepted) {
        throw "Windows rejected all reconnect requests (HRESULT: $($failures -join ', ')). Run with -Connect -Verbose for details."
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ($StopSignal) {
            if ($StopSignal.WaitOne(500)) { return 'Cancelled' }
        }
        else { Start-Sleep -Milliseconds 500 }
        if (Test-DeviceConnected $DeviceName) { return 'Connected' }
    }
    Write-Warning "Windows accepted the reconnect request, but no audio endpoint became active within $TimeoutSeconds seconds. Check that the headphones are on and nearby; disconnect them from the Mac and retry. This timeout does not identify the cause."
    'TimedOut'
}

function Write-Log([string]$Message) {
    if (-not $settings.LogEnabled) { return }
    $directory = Join-Path $env:LOCALAPPDATA 'Bluetooth-AutoConnect'
    $null = New-Item -ItemType Directory -Path $directory -Force
    $path = Join-Path $directory 'log.txt'
    if ((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).Length -ge 1MB) {
        Move-Item -LiteralPath $path -Destination "$path.1" -Force
    }
    Add-Content -LiteralPath $path -Encoding UTF8 -Value ("{0:o} {1}" -f [DateTime]::Now, $Message)
}

function Test-UserActive {
    $userActivityType::IsActive($settings.ActiveWithinSeconds)
}

function Watch-Device {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\Bluetooth-AutoConnect.Watch')
    $ownsMutex = $false
    $stopSignal = $null
    try {
        try { $ownsMutex = $mutex.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
        if (-not $ownsMutex) { throw 'A Bluetooth-AutoConnect monitor is already running in this session.' }
        $stopSignal = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'Local\Bluetooth-AutoConnect.Stop')
        $null = $stopSignal.Reset()
        Write-Log "Monitoring started: $($settings.DeviceName)"
        $wasActive = $false
        $attempts = 0
        $nextAttempt = [DateTime]::MinValue
        while (-not $stopSignal.WaitOne(0)) {
            $active = Test-UserActive
            if ($active -and -not $wasActive) {
                $attempts = 0
                $nextAttempt = [DateTime]::MinValue
                Write-Log 'User active; connection attempts enabled.'
            }
            if ($active -and $attempts -lt $settings.MaxRetryAttempts -and [DateTime]::UtcNow -ge $nextAttempt) {
                if (-not (Test-DeviceConnected $settings.DeviceName)) {
                    # Check again immediately before requesting a connection.
                    if (Test-UserActive) {
                        $attempts++
                        Write-Log "Connection attempt $attempts/$($settings.MaxRetryAttempts)"
                        try {
                            $result = Connect-Device $settings.DeviceName -StopSignal $stopSignal
                            Write-Log "Connection result: $result"
                            if ($result -eq 'Connected' -or $result -eq 'AlreadyConnected') {
                                $attempts = $settings.MaxRetryAttempts
                            }
                        }
                        catch {
                            Write-Log "Connection error: $($_.Exception.Message)"
                            Write-Warning $_.Exception.Message
                        }
                        $nextAttempt = [DateTime]::UtcNow.AddSeconds($settings.RetryIntervalSeconds)
                        if ($attempts -ge $settings.MaxRetryAttempts) {
                            Write-Log 'Attempts paused until the next inactive-to-active transition.'
                        }
                    }
                }
                else {
                    $nextAttempt = [DateTime]::UtcNow.AddSeconds($settings.CheckIntervalSeconds)
                }
            }
            $wasActive = $active
            $null = $stopSignal.WaitOne([int]($settings.CheckIntervalSeconds * 1000))
        }
    }
    catch {
        if ($ownsMutex) { Write-Log "Monitoring error: $($_.Exception.Message)" }
        throw
    }
    finally {
        if ($stopSignal) { $stopSignal.Dispose() }
        try {
            if ($ownsMutex) { Write-Log 'Monitoring stopped.' }
        }
        finally {
            if ($ownsMutex) { $mutex.ReleaseMutex() }
            $mutex.Dispose()
        }
    }
}

function Stop-Monitor {
    try { $signal = [System.Threading.EventWaitHandle]::OpenExisting('Local\Bluetooth-AutoConnect.Stop') }
    catch [System.Threading.WaitHandleCannotBeOpenedException] {
        $probe = New-Object System.Threading.Mutex($false, 'Local\Bluetooth-AutoConnect.Watch')
        $available = $false
        try {
            try { $available = $probe.WaitOne(0) }
            catch [System.Threading.AbandonedMutexException] { $available = $true }
            if (-not $available) { throw 'An older monitor is running. Stop it with Ctrl+C in its PowerShell window first.' }
        }
        finally {
            if ($available) { $probe.ReleaseMutex() }
            $probe.Dispose()
        }
        Write-Host 'No monitor is running in this session.'
        return
    }
    $mutex = $null
    $acquired = $false
    try {
        $null = $signal.Set()
        $mutex = New-Object System.Threading.Mutex($false, 'Local\Bluetooth-AutoConnect.Watch')
        try { $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(20)) }
        catch [System.Threading.AbandonedMutexException] { $acquired = $true }
        if (-not $acquired) { throw 'Monitor did not stop within 20 seconds. A native connection request may still be running; retry -Stop later.' }
        Write-Host 'Monitor stopped.'
    }
    finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
        $signal.Dispose()
    }
}

if (([int]$Setup.IsPresent + [int]$Connect.IsPresent + [int]$Watch.IsPresent + [int]$Stop.IsPresent) -gt 1) {
    throw 'Use only one of -Setup, -Connect, -Watch or -Stop.'
}
if ($Stop) {
    Stop-Monitor
    return
}
$settings = Read-Settings $ConfigPath

if ($Setup -or [string]::IsNullOrWhiteSpace($settings.DeviceName)) {
    Save-DeviceName $ConfigPath (Select-Device)
    $settings = Read-Settings $ConfigPath
    if ($Setup) { return }
}

if ($Connect) {
    Write-Host "Connecting to '$($settings.DeviceName)'..."
    Write-Host "Result: $(Connect-Device $settings.DeviceName)"
    return
}

if ($Watch) {
    Write-Host "Monitoring '$($settings.DeviceName)'. Press Ctrl+C to stop, or use -Stop from another window."
    Watch-Device
    return
}

Write-Host "Configured device: $($settings.DeviceName)"
Write-Host 'Use -Watch to monitor, -Connect to test, or -Setup to change the device.'
