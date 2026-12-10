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
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$ConfigPath,
    [switch]$Setup,
    [switch]$Connect
)

$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot '..\config\settings.json' }

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace BtAutoConnect
{
    [StructLayout(LayoutKind.Sequential)]
    public struct PropertyKey
    {
        public Guid FormatId;
        public int PropertyId;
        public PropertyKey(Guid formatId, int propertyId) { FormatId = formatId; PropertyId = propertyId; }
    }

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    public struct PropVariant
    {
        [FieldOffset(0)] public ushort VarType;
        [FieldOffset(8)] public IntPtr Pointer;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct KsPropertyHeader
    {
        public Guid Set;
        public int Id;
        public int Flags;
    }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    class MMDeviceEnumeratorCom { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    }

    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection
    {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int Item(int index, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object instance);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }

    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore
    {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetAt(int index, out PropertyKey key);
        [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
    }

    [ComImport, Guid("2A07407E-6497-4A18-9787-32F79BD0D98F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDeviceTopology
    {
        [PreserveSig] int GetConnectorCount(out int count);
        [PreserveSig] int GetConnector(int index, out IConnector connector);
    }

    [ComImport, Guid("9C2C4058-23F5-41DE-877A-DF3AF236A09E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IConnector
    {
        [PreserveSig] int GetConnectorType(out int type);
        [PreserveSig] int GetDataFlow(out int flow);
        [PreserveSig] int ConnectTo(IntPtr other);
        [PreserveSig] int Disconnect();
        [PreserveSig] int IsConnected(out int connected);
        [PreserveSig] int GetConnectedTo(out IntPtr other);
        [PreserveSig] int GetConnectorIdConnectedTo([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetDeviceIdConnectedTo([MarshalAs(UnmanagedType.LPWStr)] out string id);
    }

    [ComImport, Guid("28F54685-06FD-11D2-B27A-00A0C9223196"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IKsControl
    {
        [PreserveSig] int KsProperty(ref KsPropertyHeader property, int propertyLength, IntPtr data, int dataLength, out int bytesReturned);
    }

    public class AudioEndpoint
    {
        public string EndpointName;   // e.g. "Headphones" (user-renamable)
        public string DeviceName;     // e.g. "Alexandre's AirPods Pro"
        public string Flow;           // Render / Capture
        public string State;          // Active / Unplugged / ...
        public string FilterId;       // KS filter the endpoint is connected to
        public bool IsBluetooth;
    }

    public static class BtAudio
    {
        const int DEVICE_STATE_ACTIVE = 1;
        const int DEVICE_STATE_UNPLUGGED = 8;
        const int CLSCTX_ALL = 23;
        static readonly Guid KSPROPSETID_BtAudio = new Guid("7FA06C40-B8F6-4C7E-8556-E8C33A12E54D");
        const int KSPROPERTY_ONESHOT_RECONNECT = 0;
        const int KSPROPERTY_TYPE_GET = 1;

        static readonly PropertyKey PKEY_Device_FriendlyName = new PropertyKey(new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"), 14);
        static readonly PropertyKey PKEY_DeviceInterface_FriendlyName = new PropertyKey(new Guid("026E516E-B814-414B-83CD-856D6FEF4822"), 2);

        [DllImport("ole32.dll")]
        static extern int PropVariantClear(ref PropVariant value);

        static IMMDeviceEnumerator CreateEnumerator()
        {
            return (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
        }

        static string ReadString(IPropertyStore store, PropertyKey key)
        {
            PropVariant value;
            if (store.GetValue(ref key, out value) < 0) return null;
            string result = value.VarType == 31 ? Marshal.PtrToStringUni(value.Pointer) : null; // VT_LPWSTR
            PropVariantClear(ref value);
            return result;
        }

        static string StateName(int state)
        {
            switch (state)
            {
                case 1: return "Active";
                case 2: return "Disabled";
                case 4: return "NotPresent";
                case 8: return "Unplugged";
                default: return state.ToString();
            }
        }

        public static List<AudioEndpoint> GetEndpoints()
        {
            var result = new List<AudioEndpoint>();
            var enumerator = CreateEnumerator();
            string[] flows = { "Render", "Capture" };

            for (int flow = 0; flow < 2; flow++)
            {
                IMMDeviceCollection collection;
                if (enumerator.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE | DEVICE_STATE_UNPLUGGED, out collection) < 0) continue;

                int count;
                collection.GetCount(out count);
                for (int i = 0; i < count; i++)
                {
                    IMMDevice device;
                    if (collection.Item(i, out device) < 0) continue;

                    var endpoint = new AudioEndpoint { Flow = flows[flow] };
                    int state;
                    device.GetState(out state);
                    endpoint.State = StateName(state);

                    IPropertyStore store;
                    if (device.OpenPropertyStore(0, out store) >= 0)
                    {
                        endpoint.EndpointName = ReadString(store, PKEY_Device_FriendlyName);
                        endpoint.DeviceName = ReadString(store, PKEY_DeviceInterface_FriendlyName);
                    }

                    try
                    {
                        Guid iid = typeof(IDeviceTopology).GUID;
                        object instance;
                        if (device.Activate(ref iid, CLSCTX_ALL, IntPtr.Zero, out instance) >= 0)
                        {
                            IConnector connector;
                            string filterId;
                            if (((IDeviceTopology)instance).GetConnector(0, out connector) >= 0 &&
                                connector.GetDeviceIdConnectedTo(out filterId) >= 0)
                            {
                                endpoint.FilterId = filterId;
                                endpoint.IsBluetooth = filterId.IndexOf("BTH", StringComparison.OrdinalIgnoreCase) >= 0;
                            }
                        }
                    }
                    catch (COMException) { }

                    result.Add(endpoint);
                }
            }
            return result;
        }

        // Returns the HRESULT of the reconnect request (0 = request accepted).
        public static int Reconnect(string filterId)
        {
            var enumerator = CreateEnumerator();
            IMMDevice filter;
            int hr = enumerator.GetDevice(filterId, out filter);
            if (hr < 0) return hr;

            Guid iid = typeof(IKsControl).GUID;
            object instance;
            hr = filter.Activate(ref iid, CLSCTX_ALL, IntPtr.Zero, out instance);
            if (hr < 0) return hr;

            var property = new KsPropertyHeader { Set = KSPROPSETID_BtAudio, Id = KSPROPERTY_ONESHOT_RECONNECT, Flags = KSPROPERTY_TYPE_GET };
            int bytesReturned;
            return ((IKsControl)instance).KsProperty(ref property, Marshal.SizeOf(typeof(KsPropertyHeader)), IntPtr.Zero, 0, out bytesReturned);
        }
    }
}
'@

function Read-Settings([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "Config file not found: $Path" }
    $settings = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($name in 'CheckIntervalSeconds', 'ActiveWithinSeconds', 'RetryIntervalSeconds', 'MaxRetryAttempts') {
        $value = $settings.$name -as [int]
        if ($null -eq $value -or $value -lt 1) { throw "$name must be a positive integer in $Path" }
    }
    $settings
}

# "X Hands-Free" is the call/microphone profile of the same headset "X".
function Get-DeviceKey([string]$Name) { $Name -replace ' Hands-Free$', '' }

function Select-Device {
    $devices = @([BtAutoConnect.BtAudio]::GetEndpoints() |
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
    [BtAutoConnect.BtAudio]::GetEndpoints() | Where-Object {
        $_.IsBluetooth -and $_.DeviceName -and (Get-DeviceKey $_.DeviceName) -eq $DeviceName
    }
}

function Test-DeviceConnected([string]$DeviceName) {
    [bool](Get-DeviceEndpoints $DeviceName | Where-Object State -eq 'Active')
}

# Requests a reconnect and waits for an audio endpoint to become active.
function Connect-Device([string]$DeviceName, [int]$TimeoutSeconds = 10) {
    $endpoints = @(Get-DeviceEndpoints $DeviceName)
    if ($endpoints.Count -eq 0) { throw "Paired device '$DeviceName' was not found. Run with -Setup to choose again." }
    if ($endpoints | Where-Object State -eq 'Active') { return 'AlreadyConnected' }

    # Render (stereo) filters first; one accepted request is enough.
    $filters = $endpoints | Sort-Object { $_.Flow -ne 'Render' } | Select-Object -ExpandProperty FilterId -Unique
    $accepted = $false
    $failures = @()
    foreach ($filterId in $filters) {
        $hr = [BtAutoConnect.BtAudio]::Reconnect($filterId)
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
        Start-Sleep -Milliseconds 500
        if (Test-DeviceConnected $DeviceName) { return 'Connected' }
    }
    Write-Warning "Windows accepted the reconnect request, but no audio endpoint became active within $TimeoutSeconds seconds. Check that the headphones are on and nearby; disconnect them from the Mac and retry. This timeout does not identify the cause."
    'TimedOut'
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

Write-Host "Configured device: $($settings.DeviceName)"
Write-Host 'Background mode is coming in Phase 2. Use -Connect to test, or -Setup to change the device.'
