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
