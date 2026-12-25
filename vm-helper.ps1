$ErrorActionPreference = 'Stop'

$is64 = [Environment]::Is64BitProcess
$dllName = if ($is64) { 'VoicemeeterRemote64.dll' } else { 'VoicemeeterRemote.dll' }
$dllPath = $null
foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
  if (-not $root) { continue }
  $candidate = Join-Path (Join-Path (Join-Path $root 'VB') 'Voicemeeter') $dllName
  if (Test-Path -LiteralPath $candidate) { $dllPath = $candidate; break }
}

function Write-Reply([string]$id, $obj) {
  $json = $obj | ConvertTo-Json -Compress -Depth 6
  [Console]::Out.WriteLine($id + ' ' + $json)
  [Console]::Out.Flush()
}

if (-not $dllPath) {
  [Console]::Out.WriteLine('READY')
  [Console]::Out.Flush()
  while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    $line = $line.Trim()
    if ($line -eq '') { continue }
    $id = $line.Split(' ')[0]
    Write-Reply $id @{ ok = $false; error = 'Voicemeeter is not installed on this PC' }
  }
  exit 0
}

$dllLiteral = $dllPath.Replace('"', '""')
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class VmVr {
  const string DLL = @"$dllLiteral";
  [DllImport(DLL)] public static extern int VBVMR_Login();
  [DllImport(DLL)] public static extern int VBVMR_Logout();
  [DllImport(DLL)] public static extern int VBVMR_GetVoicemeeterType(out int type);
  [DllImport(DLL)] public static extern int VBVMR_GetVoicemeeterVersion(out int version);
  [DllImport(DLL)] public static extern int VBVMR_IsParametersDirty();
  [DllImport(DLL, CharSet = CharSet.Ansi)] public static extern int VBVMR_GetParameterFloat(string name, out float value);
  [DllImport(DLL, CharSet = CharSet.Ansi)] public static extern int VBVMR_SetParameterFloat(string name, float value);
  [DllImport(DLL, EntryPoint = "VBVMR_GetParameterStringW", CharSet = CharSet.Ansi)]
  static extern int GetStrW(string name, [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder value);
  [DllImport(DLL, EntryPoint = "VBVMR_SetParameterStringW", CharSet = CharSet.Ansi)]
  static extern int SetStrW(string name, [MarshalAs(UnmanagedType.LPWStr)] string value);
  [DllImport(DLL)] public static extern int VBVMR_Input_GetDeviceNumber();
  [DllImport(DLL)] public static extern int VBVMR_Output_GetDeviceNumber();
  [DllImport(DLL, EntryPoint = "VBVMR_Input_GetDeviceDescW", CharSet = CharSet.Ansi)]
  static extern int InDescW(int index, out int type, [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder id);
  [DllImport(DLL, EntryPoint = "VBVMR_Output_GetDeviceDescW", CharSet = CharSet.Ansi)]
  static extern int OutDescW(int index, out int type, [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder id);
  public static string GetString(string name) {
    try {
      var sb = new StringBuilder(512);
      if (GetStrW(name, sb) != 0) return "";
      return sb.ToString().Trim();
    } catch { return ""; }
  }
  public static int SetString(string name, string value) {
    try { return SetStrW(name, value ?? ""); } catch { return -1; }
  }
  public static string[] InDesc(int index) {
    try {
      int type;
      var name = new StringBuilder(512);
      var id = new StringBuilder(512);
      if (InDescW(index, out type, name, id) != 0) return null;
      return new string[] { type.ToString(), name.ToString(), id.ToString() };
    } catch { return null; }
  }
  public static string[] OutDesc(int index) {
    try {
      int type;
      var name = new StringBuilder(512);
      var id = new StringBuilder(512);
      if (OutDescW(index, out type, name, id) != 0) return null;
      return new string[] { type.ToString(), name.ToString(), id.ToString() };
    } catch { return null; }
  }
}
"@

# Per-application audio sessions (volume / mute / peak meter) on the Voicemeeter virtual input devices.
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;

public static class VmApps {
  [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
  class MMDeviceEnumeratorComObject { }

  [StructLayout(LayoutKind.Sequential)]
  struct PROPERTYKEY { public Guid fmtid; public int pid; }

  [StructLayout(LayoutKind.Sequential)]
  struct PROPVARIANT { public ushort vt; public ushort r1; public ushort r2; public ushort r3; public IntPtr p1; public IntPtr p2; }

  [DllImport("ole32.dll")]
  static extern int PropVariantClear(ref PROPVARIANT pvar);

  [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceEnumerator {
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr client);
    [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr client);
  }

  [Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceCollection {
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int Item(int index, out IMMDevice device);
  }

  [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDevice {
    [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
    [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetState(out int state);
  }

  [Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IPropertyStore {
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int GetAt(int index, out PROPERTYKEY key);
    [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT value);
    [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT value);
    [PreserveSig] int Commit();
  }

  [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionManager2 {
    [PreserveSig] int GetAudioSessionControl(ref Guid audioSessionGuid, int streamFlags, out IntPtr sessionControl);
    [PreserveSig] int GetSimpleAudioVolume(ref Guid audioSessionGuid, int streamFlags, out IntPtr audioVolume);
    [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator sessionEnum);
    [PreserveSig] int RegisterSessionNotification(IntPtr notification);
    [PreserveSig] int UnregisterSessionNotification(IntPtr notification);
    [PreserveSig] int RegisterDuckNotification([MarshalAs(UnmanagedType.LPWStr)] string sessionID, IntPtr notification);
    [PreserveSig] int UnregisterDuckNotification(IntPtr notification);
  }

  [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionEnumerator {
    [PreserveSig] int GetCount(out int sessionCount);
    [PreserveSig] int GetSession(int index, out IAudioSessionControl2 session);
  }

  // Flattened on purpose: IAudioSessionControl2 derives from IAudioSessionControl, and inheriting the
  // managed interface broke the vtable slots under the RCW (AccessViolationException on GetProcessId).
  [Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionControl2 {
    [PreserveSig] int GetState(out int state);
    [PreserveSig] int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    [PreserveSig] int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string value, ref Guid eventContext);
    [PreserveSig] int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string path);
    [PreserveSig] int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string value, ref Guid eventContext);
    [PreserveSig] int GetGroupingParam(out Guid groupingId);
    [PreserveSig] int SetGroupingParam(ref Guid groupingId, ref Guid eventContext);
    [PreserveSig] int RegisterAudioSessionNotification(IntPtr newNotifications);
    [PreserveSig] int UnregisterAudioSessionNotification(IntPtr newNotifications);
    [PreserveSig] int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetProcessId(out int pid);
    [PreserveSig] int IsSystemSoundsSession();
    [PreserveSig] int SetDuckingPreference([MarshalAs(UnmanagedType.Bool)] bool optOut);
  }

  [Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface ISimpleAudioVolume {
    [PreserveSig] int SetMasterVolume(float level, ref Guid eventContext);
    [PreserveSig] int GetMasterVolume(out float level);
    [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid eventContext);
    [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
  }

  [Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioMeterInformation {
    [PreserveSig] int GetPeakValue(out float peak);
    [PreserveSig] int GetMeteringChannelCount(out int count);
    [PreserveSig] int GetChannelsPeakValues(int channelCount, [Out] float[] peakValues);
    [PreserveSig] int QueryHardwareSupport(out int mask);
  }

  public class AppSession {
    public int virtualIndex;
    public int pid;
    public string name = "";
    public string process = "";
    public string exe = "";
    public float volume = 1f;
    public bool mute = false;
    public float level = 0f;
    public int state = 0;
    public string icon = "";
  }

  static readonly Dictionary<string, string> descCache = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
  static readonly Dictionary<string, string> iconCache = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
  static readonly Dictionary<int, string> windowCache = new Dictionary<int, string>();
  // "vi:pid" -> last UtcNow ticks when the app's peak meter showed sound.
  static readonly Dictionary<string, long> lastHeard = new Dictionary<string, long>();

  static string FriendlyName(IMMDevice dev) {
    IPropertyStore store;
    if (dev.OpenPropertyStore(0, out store) != 0 || store == null) return "";
    try {
      PROPERTYKEY key;
      key.fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0");
      key.pid = 14;
      PROPVARIANT pv;
      if (store.GetValue(ref key, out pv) != 0) return "";
      try {
        if (pv.vt == 31 && pv.p1 != IntPtr.Zero) return Marshal.PtrToStringUni(pv.p1);
        if (pv.vt == 8 && pv.p1 != IntPtr.Zero) return Marshal.PtrToStringBSTR(pv.p1);
        return "";
      } finally {
        PropVariantClear(ref pv);
      }
    } finally {
      Marshal.ReleaseComObject(store);
    }
  }

  // Only the three Voicemeeter virtual inputs; "Voicemeeter In 1..5" are Potato's insert channels.
  static int VirtualIndex(string friendly) {
    string f = (friendly ?? "").TrimStart().ToLowerInvariant();
    if (f.StartsWith("voicemeeter vaio3 input")) return 2;
    if (f.StartsWith("voicemeeter aux input")) return 1;
    if (f.StartsWith("voicemeeter input")) return 0;
    return -1;
  }

  static string Describe(string exe) {
    if (string.IsNullOrEmpty(exe)) return "";
    string cached;
    if (descCache.TryGetValue(exe, out cached)) return cached;
    string d = "";
    try { d = (FileVersionInfo.GetVersionInfo(exe).FileDescription ?? "").Trim(); } catch { }
    descCache[exe] = d;
    return d;
  }

  static string IconFor(string exe) {
    if (string.IsNullOrEmpty(exe)) return "";
    string cached;
    if (iconCache.TryGetValue(exe, out cached)) return cached;
    string b64 = "";
    try {
      using (Icon icon = Icon.ExtractAssociatedIcon(exe)) {
        if (icon != null) {
          using (Bitmap bmp = icon.ToBitmap())
          using (MemoryStream ms = new MemoryStream()) {
            bmp.Save(ms, System.Drawing.Imaging.ImageFormat.Png);
            b64 = Convert.ToBase64String(ms.ToArray());
          }
        }
      }
    } catch { }
    iconCache[exe] = b64;
    return b64;
  }

  public static List<AppSession> List() {
    var result = new List<AppSession>();
    var merged = new Dictionary<string, AppSession>();
    try {
      var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
      IMMDeviceCollection devices;
      if (enumerator.EnumAudioEndpoints(0, 1, out devices) != 0 || devices == null) return result;
      int count;
      devices.GetCount(out count);
      for (int d = 0; d < count; d++) {
        IMMDevice dev;
        if (devices.Item(d, out dev) != 0 || dev == null) continue;
        int vi = VirtualIndex(FriendlyName(dev));
        if (vi < 0) continue;
        Guid iid = typeof(IAudioSessionManager2).GUID;
        object obj;
        if (dev.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0 || obj == null) continue;
        var mgr = obj as IAudioSessionManager2;
        if (mgr == null) continue;
        IAudioSessionEnumerator sessions;
        if (mgr.GetSessionEnumerator(out sessions) != 0 || sessions == null) continue;
        int sc;
        sessions.GetCount(out sc);
        for (int s = 0; s < sc; s++) {
          try {
            IAudioSessionControl2 ctl;
            if (sessions.GetSession(s, out ctl) != 0 || ctl == null) continue;
            int state;
            if (ctl.GetState(out state) != 0 || state == 2) continue;
            if (ctl.IsSystemSoundsSession() == 0) continue;
            int pid;
            if (ctl.GetProcessId(out pid) != 0 || pid <= 0) continue;
            float vol = 1f;
            bool mute = false;
            var sav = ctl as ISimpleAudioVolume;
            if (sav != null) { sav.GetMasterVolume(out vol); sav.GetMute(out mute); }
            float level = 0f;
            var meter = ctl as IAudioMeterInformation;
            if (meter != null) { try { meter.GetPeakValue(out level); } catch { level = 0f; } }
            string key = vi + ":" + pid;
            AppSession existing;
            if (merged.TryGetValue(key, out existing)) {
              if (level > existing.level) existing.level = level;
              if (!mute) existing.mute = false;
              if (state == 0) existing.state = 0;
              continue;
            }
            var item = new AppSession();
            item.virtualIndex = vi;
            item.pid = pid;
            item.state = state;
            item.volume = vol;
            item.mute = mute;
            item.level = level;
            try {
              Process p = Process.GetProcessById(pid);
              item.process = p.ProcessName;
              try { item.exe = p.MainModule.FileName ?? ""; } catch { }
              string name = Describe(item.exe);
              if (string.IsNullOrEmpty(name)) {
                string win;
                if (!windowCache.TryGetValue(pid, out win) || string.IsNullOrEmpty(win)) {
                  try { win = p.MainWindowTitle ?? ""; } catch { win = ""; }
                  if (!string.IsNullOrEmpty(win)) windowCache[pid] = win;
                }
                name = win;
              }
              if (string.IsNullOrEmpty(name)) name = item.process;
              item.name = name;
              item.icon = IconFor(item.exe);
            } catch { }
            if (string.IsNullOrEmpty(item.name)) item.name = "App " + pid;
            merged[key] = item;
            result.Add(item);
          } catch { continue; }
        }
      }
    } catch { }
    // Only apps that are actually producing sound: the session peak meter is pre-volume and
    // pre-mute, so an app still shows while it plays even when muted or turned down, and a stream
    // that is merely open but silent (e.g. emulators) is hidden. A short grace window keeps the
    // row from flickering during brief silences between tracks or quiet passages.
    long now = DateTime.UtcNow.Ticks;
    long grace = 5 * TimeSpan.TicksPerSecond;
    var audible = new List<AppSession>();
    foreach (var item in result) {
      string key = item.virtualIndex + ":" + item.pid;
      long heard;
      bool playing = item.state == 1 && item.level > 0.0005f;
      if (playing) lastHeard[key] = now;
      else if (lastHeard.TryGetValue(key, out heard) && now - heard < grace) playing = true;
      if (playing) audible.Add(item);
    }
    foreach (var stale in new List<string>(lastHeard.Keys)) {
      if (now - lastHeard[stale] > TimeSpan.TicksPerHour) lastHeard.Remove(stale);
    }
    result = audible;
    result.Sort(delegate(AppSession a, AppSession b) {
      int c = a.virtualIndex.CompareTo(b.virtualIndex);
      if (c != 0) return c;
      return string.Compare(a.name, b.name, StringComparison.OrdinalIgnoreCase);
    });
    return result;
  }

  public static int Set(int virtualIndex, int pid, double volume01, int mute) {
    int updated = 0;
    try {
      var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
      IMMDeviceCollection devices;
      if (enumerator.EnumAudioEndpoints(0, 1, out devices) != 0 || devices == null) return 0;
      int count;
      devices.GetCount(out count);
      for (int d = 0; d < count; d++) {
        IMMDevice dev;
        if (devices.Item(d, out dev) != 0 || dev == null) continue;
        if (VirtualIndex(FriendlyName(dev)) != virtualIndex) continue;
        Guid iid = typeof(IAudioSessionManager2).GUID;
        object obj;
        if (dev.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0 || obj == null) continue;
        var mgr = obj as IAudioSessionManager2;
        if (mgr == null) continue;
        IAudioSessionEnumerator sessions;
        if (mgr.GetSessionEnumerator(out sessions) != 0 || sessions == null) continue;
        int sc;
        sessions.GetCount(out sc);
        for (int s = 0; s < sc; s++) {
          try {
            IAudioSessionControl2 ctl;
            if (sessions.GetSession(s, out ctl) != 0 || ctl == null) continue;
            int spid;
            if (ctl.GetProcessId(out spid) != 0 || spid != pid) continue;
            var sav = ctl as ISimpleAudioVolume;
            if (sav == null) continue;
            Guid ctx = Guid.Empty;
            if (volume01 >= 0) {
              float v = (float)Math.Max(0.0, Math.Min(1.0, volume01));
              sav.SetMasterVolume(v, ref ctx);
            }
            if (mute >= 0) sav.SetMute(mute != 0, ref ctx);
            updated++;
          } catch { continue; }
        }
      }
    } catch { }
    return updated;
  }
}
"@

$script:loggedIn = $false

function Resolve-Vm {
  if ($script:loggedIn) {
    $t = 0
    if ([VmVr]::VBVMR_GetVoicemeeterType([ref]$t) -eq 0 -and $t -ge 1 -and $t -le 3) { return @{ running = $true; type = $t } }
    $script:loggedIn = $false
  }
  $rv = [VmVr]::VBVMR_Login()
  if ($rv -eq 0) {
    $script:loggedIn = $true
  } elseif ($rv -eq 1) {
    return @{ running = $false; error = '' }
  } elseif ($rv -eq -2) {
    return @{ running = $false; error = 'Voicemeeter is in exclusive mode. Close its System Settings window and try again.' }
  } else {
    return @{ running = $false; error = "Voicemeeter did not answer (code $rv)" }
  }
  $t = 0
  if ([VmVr]::VBVMR_GetVoicemeeterType([ref]$t) -ne 0 -or $t -lt 1 -or $t -gt 3) { return @{ running = $false; error = '' } }
  return @{ running = $true; type = $t }
}

function Get-ChannelCounts($type) {
  switch ($type) {
    1 { return @{ strips = 3; buses = 2 } }
    2 { return @{ strips = 5; buses = 5 } }
    default { return @{ strips = 8; buses = 8 } }
  }
}

function Update-VmCache {
  # IsParametersDirty refreshes the remote API's cached parameter table; it returns 1 when the cache changed.
  for ($i = 0; $i -lt 5; $i++) {
    try { if ([VmVr]::VBVMR_IsParametersDirty() -ne 1) { break } } catch { break }
  }
}

function F([string]$name) {
  $v = 0.0
  [void][VmVr]::VBVMR_GetParameterFloat($name, [ref]$v)
  return [double]$v
}
function B([string]$name) {
  return ((F $name) -ge 0.5)
}
function R1([string]$name) {
  return [Math]::Round((F $name), 1)
}

$script:StripSuffixes = @(
  'Comp', 'Gate', 'Denoiser', 'EQGain1', 'EQGain2', 'EQGain3', 'Audibility', 'Mode', 'Karaoke',
  'Pan_x', 'Pan_y', 'Color_x', 'Color_y',
  'Reverb', 'Delay', 'Fx1', 'Fx2',
  'Comp.GainIn', 'Comp.Ratio', 'Comp.Threshold', 'Comp.Attack', 'Comp.Release', 'Comp.Knee', 'Comp.GainOut', 'Comp.MakeUp',
  'Gate.Threshold', 'Gate.Damping', 'Gate.BPSidechain', 'Gate.Attack', 'Gate.Hold', 'Gate.Release',
  'Denoiser.Threshold', 'Denoiser.Bypass', 'Denoiser.Learn'
)
$script:StripBools = @('Mute', 'Solo', 'Mono', 'MC', 'EQ.on', 'EQ.AB', 'A1', 'A2', 'A3', 'A4', 'A5', 'B1', 'B2', 'B3', 'PostReverb', 'PostDelay', 'PostFx1', 'PostFx2', 'VAIO')
$script:StripOnlyBools = @('Solo', 'MC', 'A1', 'A2', 'A3', 'A4', 'A5', 'B1', 'B2', 'B3', 'PostReverb', 'PostDelay', 'PostFx1', 'PostFx2')
$script:BusModes = @('normal', 'amix', 'bmix', 'repeat', 'composite', 'tvmix', 'upmix21', 'upmix41', 'upmix61', 'centeronly', 'lfeonly', 'rearonly', 'leftonly', 'rightonly')
$script:BusFloats = @('ReturnReverb', 'ReturnDelay', 'ReturnFx1', 'ReturnFx2', 'Limit')
$script:BusBools = @('Mute', 'EQ.on', 'EQ.AB', 'Sel', 'Monitor', 'VAIO')
$script:BusOnlyBools = @('Sel', 'Monitor')

$script:Ranges = @{
  'Gain' = @(-60, 12)
  'Mono' = @(0, 2)
  'Mute' = @(0, 1); 'Solo' = @(0, 1); 'MC' = @(0, 1)
  'A1' = @(0, 1); 'A2' = @(0, 1); 'A3' = @(0, 1); 'A4' = @(0, 1); 'A5' = @(0, 1)
  'B1' = @(0, 1); 'B2' = @(0, 1); 'B3' = @(0, 1)
  'EQ.on' = @(0, 1); 'EQ.AB' = @(0, 1)
  'Comp' = @(0, 10); 'Gate' = @(0, 10); 'Denoiser' = @(0, 10)
  'Audibility' = @(0, 10); 'Mode' = @(0, 15); 'Karaoke' = @(0, 4)
  'Pan_x' = @(-0.5, 0.5); 'Pan_y' = @(0, 1); 'Color_x' = @(-0.5, 0.5); 'Color_y' = @(0, 1)
  'Reverb' = @(0, 10); 'Delay' = @(0, 10); 'Fx1' = @(0, 10); 'Fx2' = @(0, 10)
  'PostReverb' = @(0, 1); 'PostDelay' = @(0, 1); 'PostFx1' = @(0, 1); 'PostFx2' = @(0, 1)
  'EQGain1' = @(-12, 12); 'EQGain2' = @(-12, 12); 'EQGain3' = @(-12, 12)
  'Comp.GainIn' = @(-24, 24); 'Comp.Ratio' = @(1, 8); 'Comp.Threshold' = @(-40, 3); 'Comp.Attack' = @(0, 200); 'Comp.Release' = @(0, 5000); 'Comp.Knee' = @(0, 1); 'Comp.GainOut' = @(-24, 24); 'Comp.MakeUp' = @(0, 1)
  'Gate.Threshold' = @(-60, -10); 'Gate.Damping' = @(-60, -10); 'Gate.BPSidechain' = @(100, 4000); 'Gate.Attack' = @(0, 1000); 'Gate.Hold' = @(0, 5000); 'Gate.Release' = @(0, 5000)
  'Denoiser.Threshold' = @(0, 10); 'Denoiser.Bypass' = @(0, 1); 'Denoiser.Learn' = @(0, 1)
  'ReturnReverb' = @(0, 10); 'ReturnDelay' = @(0, 10); 'ReturnFx1' = @(0, 10); 'ReturnFx2' = @(0, 10)
  'Limit' = @(-20, 12); 'Sel' = @(0, 1); 'Monitor' = @(0, 1); 'VAIO' = @(0, 1)
  'mode.normal' = @(0, 1); 'mode.amix' = @(0, 1); 'mode.bmix' = @(0, 1); 'mode.repeat' = @(0, 1); 'mode.composite' = @(0, 1)
  'mode.tvmix' = @(0, 1); 'mode.upmix21' = @(0, 1); 'mode.upmix41' = @(0, 1); 'mode.upmix61' = @(0, 1)
  'mode.centeronly' = @(0, 1); 'mode.lfeonly' = @(0, 1); 'mode.rearonly' = @(0, 1); 'mode.leftonly' = @(0, 1); 'mode.rightonly' = @(0, 1)
}

function Get-StripSnapshot([int]$i, [int]$physicalCount) {
  $p = "Strip[$i]"
  $obj = [ordered]@{
    index = $i
    label = [VmVr]::GetString("$p.Label")
    device = [VmVr]::GetString("$p.device.name")
    physical = ($i -lt $physicalCount)
    gain = R1 "$p.Gain"
  }
  foreach ($b in $script:StripBools) { $obj[$b] = (B "$p.$b") }
  foreach ($s in $script:StripSuffixes) {
    if ($s -match '^mode\.') { continue }
    $obj[$s] = R1 "$p.$s"
  }
  if ($obj['physical']) {
    $obj['mono'] = $obj['Mono']
  }
  return $obj
}

function Get-BusSnapshot([int]$i) {
  $p = "Bus[$i]"
  $obj = [ordered]@{
    index = $i
    label = [VmVr]::GetString("$p.Label")
    device = [VmVr]::GetString("$p.device.name")
    gain = R1 "$p.Gain"
    mute = (B "$p.Mute")
    mono = [int][Math]::Round((F "$p.Mono"), 0)
    eqon = (B "$p.EQ.on")
    eqab = (B "$p.EQ.AB")
  }
  $mode = 'normal'
  foreach ($m in $script:BusModes) {
    if (B "$p.mode.$m") { $mode = $m; break }
  }
  $obj['mode'] = $mode
  foreach ($s in $script:BusFloats) { $obj[$s] = R1 "$p.$s" }
  $obj['sel'] = (B "$p.Sel")
  $obj['monitor'] = (B "$p.Monitor")
  return $obj
}

function Get-DeviceList([string]$kind) {
  $list = @()
  $count = if ($kind -eq 'input') { [VmVr]::VBVMR_Input_GetDeviceNumber() } else { [VmVr]::VBVMR_Output_GetDeviceNumber() }
  if ($count -lt 0) { $count = 0 }
  if ($count -gt 200) { $count = 200 }
  for ($i = 0; $i -lt $count; $i++) {
    $d = if ($kind -eq 'input') { [VmVr]::InDesc($i) } else { [VmVr]::OutDesc($i) }
    if ($null -eq $d) { continue }
    $type = 0
    [void][int]::TryParse($d[0], [ref]$type)
    # VBVMR_DEVTYPE: 1 MME, 3 WDM, 4 KS, 5 ASIO (2 is not defined).
    $driver = switch ($type) { 1 { 'mme' } 3 { 'wdm' } 4 { 'ks' } 5 { 'asio' } default { "type$type" } }
    $list += [ordered]@{
      type = $type
      driver = $driver
      name = $d[1]
      id = $d[2]
    }
  }
  return $list
}

function Resolve-FloatParam([string]$name) {
  $m = [regex]::Match($name, '^(Strip|Bus)\[(\d+)\]\.(.+)$')
  if ($m.Success) {
    return @{ kind = $m.Groups[1].Value; index = [int]$m.Groups[2].Value; suffix = $m.Groups[3].Value }
  }
  $m2 = [regex]::Match($name, '^Fx\.(Reverb|Delay)\.(On|AB)$')
  if ($m2.Success) {
    return @{ kind = 'fx'; index = 0; suffix = $m2.Groups[1].Value + '.' + $m2.Groups[2].Value }
  }
  return $null
}

$script:FxRanges = @{ 'Reverb.On' = @(0, 1); 'Reverb.AB' = @(0, 1); 'Delay.On' = @(0, 1); 'Delay.AB' = @(0, 1) }

function Set-FloatParam([string]$name, [double]$value) {
  if ([string]::IsNullOrWhiteSpace($name)) { return @{ ok = $false; error = 'Missing parameter name' } }
  $p = Resolve-FloatParam $name
  if ($null -eq $p) { return @{ ok = $false; error = 'That setting is not supported' } }
  $range = $null
  if ($p.kind -eq 'fx') {
    $range = $script:FxRanges[$p.suffix]
    if ($null -eq $range) { return @{ ok = $false; error = 'That setting is not supported' } }
  } else {
    $suffix = $p.suffix
    if ($suffix -like 'mode.*') {
      $modeName = $suffix.Substring(5)
      if ($script:BusModes -notcontains $modeName) { return @{ ok = $false; error = 'Unknown bus mode' } }
    }
    $range = $script:Ranges[$suffix]
    if ($null -eq $range) { return @{ ok = $false; error = 'That setting is not supported' } }
    if ($p.kind -eq 'Strip' -and ($script:BusOnlyBools -contains $suffix -or $script:BusFloats -contains $suffix -or $suffix -like 'mode.*')) {
      return @{ ok = $false; error = 'That setting belongs to an output bus' }
    }
    if ($p.kind -eq 'Bus' -and ($script:StripOnlyBools -contains $suffix -or $script:StripSuffixes -contains $suffix)) {
      return @{ ok = $false; error = 'That setting belongs to an input strip' }
    }
    if ($p.kind -eq 'Strip' -and $suffix -eq 'Mono') { $range = @(0, 1) }
  }
  if ([double]::IsNaN($value) -or $value -lt $range[0] -or $value -gt $range[1]) {
    return @{ ok = $false; error = ("Value for {0} must be between {1} and {2}" -f $name, $range[0], $range[1]) }
  }
  $vm = Resolve-Vm
  if (-not $vm.running) {
    return @{ ok = $false; error = $(if ($vm.error) { $vm.error } else { 'Voicemeeter is not running on the PC' }) }
  }
  if ($p.kind -ne 'fx') {
    $counts = Get-ChannelCounts $vm.type
    $limit = if ($p.kind -eq 'Strip') { $counts.strips } else { $counts.buses }
    if ($p.index -lt 0 -or $p.index -ge $limit) { return @{ ok = $false; error = 'Channel index out of range' } }
  }
  $rv = [VmVr]::VBVMR_SetParameterFloat($name, [single]$value)
  if ($rv -eq 0) { return @{ ok = $true } }
  return @{ ok = $false; error = "Voicemeeter refused the change (code $rv)" }
}

function Set-TextParam([string]$name, [string]$value) {
  if ([string]::IsNullOrWhiteSpace($name)) { return @{ ok = $false; error = 'Missing parameter name' } }
  $m = [regex]::Match($name, '^(Strip|Bus)\[(\d+)\]\.(Label|device\.(wdm|ks|mme|asio))$')
  if (-not $m.Success) { return @{ ok = $false; error = 'That setting is not supported' } }
  $kind = $m.Groups[1].Value
  $index = [int]$m.Groups[2].Value
  $isLabel = ($m.Groups[3].Value -eq 'Label')
  $driver = if ($isLabel) { '' } else { $m.Groups[4].Value }
  if ($null -eq $value) { $value = '' }
  if ($value.Length -gt 128) { return @{ ok = $false; error = 'Text is too long' } }
  $vm = Resolve-Vm
  if (-not $vm.running) {
    return @{ ok = $false; error = $(if ($vm.error) { $vm.error } else { 'Voicemeeter is not running on the PC' }) }
  }
  $counts = Get-ChannelCounts $vm.type
  $limit = if ($kind -eq 'Strip') { $counts.strips } else { $counts.buses }
  if ($index -lt 0 -or $index -ge $limit) { return @{ ok = $false; error = 'Channel index out of range' } }
  if (-not $isLabel) {
    if ($kind -eq 'Strip' -and ($index -ge ($counts.strips - 3))) { return @{ ok = $false; error = 'Virtual inputs have no audio device' } }
    if ($kind -eq 'Strip' -and $driver -eq 'asio') { return @{ ok = $false; error = 'ASIO is not supported on inputs' } }
    if ($kind -eq 'Bus' -and $driver -eq 'asio' -and $index -ne 0) { return @{ ok = $false; error = 'ASIO output is only available on bus A1' } }
  }
  $param = if ($isLabel) { "$kind[$index].Label" } else { "$kind[$index].device.$driver" }
  $rv = [VmVr]::SetString($param, $value)
  if ($rv -eq 0) { return @{ ok = $true } }
  return @{ ok = $false; error = "Voicemeeter refused the change (code $rv)" }
}

function Get-AppList {
  $list = @()
  foreach ($a in [VmApps]::List()) {
    $list += [ordered]@{
      virtual = $a.virtualIndex
      pid = $a.pid
      name = $a.name
      process = $a.process
      exe = $a.exe
      volume = [Math]::Round([double]$a.volume * 100, 1)
      mute = $a.mute
      level = [Math]::Round([double]$a.level, 3)
      state = $a.state
      icon = $a.icon
    }
  }
  return $list
}

function Set-AppVolume([int]$virtual, [int]$appPid, [double]$volumePct, [int]$mute) {
  if ($virtual -lt 0 -or $virtual -gt 2) { return @{ ok = $false; error = 'Unknown virtual input' } }
  if ($appPid -le 0) { return @{ ok = $false; error = 'Invalid app' } }
  if ($volumePct -ne -1 -and ($volumePct -lt 0 -or $volumePct -gt 100 -or [double]::IsNaN($volumePct))) {
    return @{ ok = $false; error = 'Volume must be between 0 and 100' }
  }
  if ($mute -ne -1 -and $mute -ne 0 -and $mute -ne 1) { return @{ ok = $false; error = 'Invalid mute value' } }
  $vol01 = if ($volumePct -ge 0) { $volumePct / 100.0 } else { -1.0 }
  $n = [VmApps]::Set($virtual, $appPid, $vol01, $mute)
  if ($n -gt 0) { return @{ ok = $true } }
  return @{ ok = $false; error = 'That app is no longer playing audio' }
}

[Console]::Out.WriteLine('READY')
[Console]::Out.Flush()

while ($true) {
  $line = [Console]::In.ReadLine()
  if ($null -eq $line) { break }
  $line = $line.Trim()
  if ($line -eq '') { continue }
  $parts = $line.Split(' ', 4, [StringSplitOptions]::None)
  $id = $parts[0]
  $reply = $null
  try {
    $cmd = if ($parts.Length -gt 1) { $parts[1] } else { '' }
    switch ($cmd) {
      'S' {
        $vm = Resolve-Vm
        if ($vm.running) {
          Update-VmCache
          $counts = Get-ChannelCounts $vm.type
          $physicalCount = switch ($vm.type) { 1 { 2 } 2 { 3 } default { 5 } }
          $raw = 0
          [void][VmVr]::VBVMR_GetVoicemeeterVersion([ref]$raw)
          $version = '{0}.{1}.{2}.{3}' -f (($raw -shr 24) -band 0xFF), (($raw -shr 16) -band 0xFF), (($raw -shr 8) -band 0xFF), ($raw -band 0xFF)
          $strips = @()
          for ($i = 0; $i -lt $counts.strips; $i++) { $strips += (Get-StripSnapshot $i $physicalCount) }
          $buses = @()
          for ($i = 0; $i -lt $counts.buses; $i++) { $buses += (Get-BusSnapshot $i) }
          $reply = [ordered]@{
            ok = $true
            running = $true
            type = [int]$vm.type
            version = $version
            strips = $strips
            buses = $buses
            fx = [ordered]@{
              reverbOn = (B 'Fx.Reverb.On')
              reverbAB = (B 'Fx.Reverb.AB')
              delayOn = (B 'Fx.Delay.On')
              delayAB = (B 'Fx.Delay.AB')
            }
          }
        } else {
          $reply = [ordered]@{ ok = $true; running = $false }
          if ($vm.error) { $reply['error'] = $vm.error }
        }
      }
      'P' {
        $param = if ($parts.Length -gt 2) { $parts[2] } else { '' }
        $value = 0.0
        $okValue = [double]::TryParse($(if ($parts.Length -gt 3) { $parts[3] } else { '' }), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)
        if (-not $okValue) {
          $reply = @{ ok = $false; error = 'Invalid value' }
        } else {
          $reply = Set-FloatParam $param $value
        }
      }
      'T' {
        $param = ''
        $value = ''
        try {
          if ($parts.Length -gt 2) { $param = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[2])) }
          if ($parts.Length -gt 3) { $value = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[3])) }
        } catch {
          Write-Reply $id @{ ok = $false; error = 'Invalid text command' }
          continue
        }
        $reply = Set-TextParam $param $value
      }
      'D' {
        $vm = Resolve-Vm
        if (-not $vm.running) {
          $reply = @{ ok = $false; error = $(if ($vm.error) { $vm.error } else { 'Voicemeeter is not running on the PC' }) }
        } else {
          $reply = [ordered]@{
            ok = $true
            running = $true
            type = [int]$vm.type
            inputs = (Get-DeviceList 'input')
            outputs = (Get-DeviceList 'output')
          }
        }
      }
      'V' {
        $reply = [ordered]@{ ok = $true; apps = @(Get-AppList) }
      }
      'W' {
        $tok = @()
        if ($parts.Length -gt 2) { $tok = (($parts[2..($parts.Length - 1)]) -join ' ').Split(' ', [StringSplitOptions]::RemoveEmptyEntries) }
        $vi = 0; $apid = 0; $volPct = -1.0; $muteV = -1
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $okArgs = $tok.Length -ge 4
        if ($okArgs) {
          $okArgs = [int]::TryParse($tok[0], [ref]$vi) -and [int]::TryParse($tok[1], [ref]$apid) -and
            [double]::TryParse($tok[2], [Globalization.NumberStyles]::Float, $inv, [ref]$volPct) -and
            [int]::TryParse($tok[3], [ref]$muteV)
        }
        if (-not $okArgs) {
          $reply = @{ ok = $false; error = 'Invalid app volume command' }
        } else {
          $reply = Set-AppVolume $vi $apid $volPct $muteV
        }
      }
      default {
        $reply = @{ ok = $false; error = 'Unknown command' }
      }
    }
  } catch {
    $reply = @{ ok = $false; error = $_.Exception.Message }
  }
  if ($null -eq $reply) { $reply = @{ ok = $false; error = 'No reply' } }
  Write-Reply $id $reply
}
