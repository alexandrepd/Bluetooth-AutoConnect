using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace BtAutoConnect
{
    public static class UserActivity
    {
        [StructLayout(LayoutKind.Sequential)]
        struct LastInputInfo { public uint Size; public uint Time; }

        [DllImport("user32.dll", SetLastError = true)]
        static extern bool GetLastInputInfo(ref LastInputInfo info);
        [DllImport("user32.dll", SetLastError = true)]
        static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32.dll", SetLastError = true)]
        static extern bool SwitchDesktop(IntPtr desktop);
        [DllImport("user32.dll")]
        static extern bool CloseDesktop(IntPtr desktop);

        public static bool IsActive(int seconds)
        {
            IntPtr desktop = OpenInputDesktop(0, false, 0x0100);
            if (desktop == IntPtr.Zero)
            {
                int error = Marshal.GetLastWin32Error();
                if (error == 5) return false;
                throw new System.ComponentModel.Win32Exception(error);
            }
            try
            {
                if (!SwitchDesktop(desktop))
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 5) return false;
                    throw new System.ComponentModel.Win32Exception(error);
                }
            }
            finally { CloseDesktop(desktop); }

            var input = new LastInputInfo { Size = (uint)Marshal.SizeOf(typeof(LastInputInfo)) };
            if (!GetLastInputInfo(ref input))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            uint idleMilliseconds = unchecked((uint)Environment.TickCount - input.Time);
            return idleMilliseconds < (long)seconds * 1000;
        }
    }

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

            try
            {
                for (int flow = 0; flow < 2; flow++)
                {
                    IMMDeviceCollection collection = null;
                    try
                    {
                        Marshal.ThrowExceptionForHR(enumerator.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE | DEVICE_STATE_UNPLUGGED, out collection));

                        int count;
                        Marshal.ThrowExceptionForHR(collection.GetCount(out count));
                        for (int i = 0; i < count; i++)
                        {
                            IMMDevice device = null;
                            IPropertyStore store = null;
                            object instance = null;
                            IConnector connector = null;
                            try
                            {
                                Marshal.ThrowExceptionForHR(collection.Item(i, out device));
                                var endpoint = new AudioEndpoint { Flow = flows[flow] };
                                int state;
                                Marshal.ThrowExceptionForHR(device.GetState(out state));
                                endpoint.State = StateName(state);

                                Marshal.ThrowExceptionForHR(device.OpenPropertyStore(0, out store));
                                endpoint.EndpointName = ReadString(store, PKEY_Device_FriendlyName);
                                endpoint.DeviceName = ReadString(store, PKEY_DeviceInterface_FriendlyName);

                                Guid iid = typeof(IDeviceTopology).GUID;
                                Marshal.ThrowExceptionForHR(device.Activate(ref iid, CLSCTX_ALL, IntPtr.Zero, out instance));
                                string filterId;
                                Marshal.ThrowExceptionForHR(((IDeviceTopology)instance).GetConnector(0, out connector));
                                Marshal.ThrowExceptionForHR(connector.GetDeviceIdConnectedTo(out filterId));
                                endpoint.FilterId = filterId;
                                endpoint.IsBluetooth = filterId.IndexOf("BTH", StringComparison.OrdinalIgnoreCase) >= 0;
                                result.Add(endpoint);
                            }
                            finally
                            {
                                if (connector != null) Marshal.ReleaseComObject(connector);
                                if (instance != null) Marshal.ReleaseComObject(instance);
                                if (store != null) Marshal.ReleaseComObject(store);
                                if (device != null) Marshal.ReleaseComObject(device);
                            }
                        }
                    }
                    finally { if (collection != null) Marshal.ReleaseComObject(collection); }
                }
            }
            finally { Marshal.ReleaseComObject(enumerator); }
            return result;
        }

        // Returns the HRESULT of the reconnect request (0 = request accepted).
        public static int Reconnect(string filterId)
        {
            var enumerator = CreateEnumerator();
            IMMDevice filter = null;
            object instance = null;
            try
            {
                int hr = enumerator.GetDevice(filterId, out filter);
                if (hr < 0) return hr;

                Guid iid = typeof(IKsControl).GUID;
                hr = filter.Activate(ref iid, CLSCTX_ALL, IntPtr.Zero, out instance);
                if (hr < 0) return hr;

                var property = new KsPropertyHeader { Set = KSPROPSETID_BtAudio, Id = KSPROPERTY_ONESHOT_RECONNECT, Flags = KSPROPERTY_TYPE_GET };
                int bytesReturned;
                return ((IKsControl)instance).KsProperty(ref property, Marshal.SizeOf(typeof(KsPropertyHeader)), IntPtr.Zero, 0, out bytesReturned);
            }
            finally
            {
                if (instance != null) Marshal.ReleaseComObject(instance);
                if (filter != null) Marshal.ReleaseComObject(filter);
                Marshal.ReleaseComObject(enumerator);
            }
        }
    }
}
