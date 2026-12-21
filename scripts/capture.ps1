param(
  [Parameter(Mandatory=$true)][string]$ExePath,
  [string]$OutDir = "out/shots",
  [int]$SettleSeconds = 15
)

$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$logFile = Join-Path $OutDir 'capture-log.txt'
function Log([string]$m) {
  $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
  Write-Host $line
  Add-Content -Path $logFile -Value $line
}

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class W32 {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr hWnd);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder s, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public static List<string> Titles = new List<string>();
  public static bool Collect(IntPtr h, IntPtr l) {
    int len = GetWindowTextLength(h);
    if (len > 0) {
      StringBuilder sb = new StringBuilder(len + 1);
      GetWindowText(h, sb, sb.Capacity);
      uint pid; GetWindowThreadProcessId(h, out pid);
      Titles.Add(pid + "|" + h.ToInt64() + "|" + (IsWindowVisible(h) ? "v" : "h") + "|" + sb.ToString());
    }
    return true;
  }
}
"@

try { [W32]::SetProcessDPIAware() | Out-Null } catch { Log "SetProcessDPIAware failed: $($_.Exception.Message)" }

$sizes = @(@(1440,813), @(1920,1080), @(1366,768), @(1280,720))

Log ("desktop before = " + [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width + "x" + [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Height)

# ---- make the virtual display big enough for a 1920x1080 window ----
function Set-DisplaySize([int]$w, [int]$h) {
  try {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
public struct DEVMODE {
  [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
  public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra;
  public int dmFields; public int dmPositionX; public int dmPositionY; public int dmDisplayOrientation; public int dmDisplayFixedOutput;
  public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
  [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
  public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
  public int dmDisplayFlags; public int dmDisplayFrequency;
  public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType;
  public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight;
}
public class Disp {
  [DllImport("user32.dll", CharSet=CharSet.Ansi)] public static extern bool EnumDisplaySettings(string dev, int mode, ref DEVMODE dm);
  [DllImport("user32.dll", CharSet=CharSet.Ansi)] public static extern int ChangeDisplaySettings(ref DEVMODE dm, int flags);
}
"@ -ErrorAction Stop
  } catch { Log "DEVMODE type already loaded or failed: $($_.Exception.Message)" }
  try {
    $dm = New-Object -TypeName DEVMODE
    $dm.dmSize = [short][System.Runtime.InteropServices.Marshal]::SizeOf([type]'DEVMODE')
    if (-not [Disp]::EnumDisplaySettings($null, -1, [ref]$dm)) { Log "EnumDisplaySettings failed"; return $false }
    $dm.dmPelsWidth = $w
    $dm.dmPelsHeight = $h
    $dm.dmFields = 0x80000 -bor 0x100000
    $r = [Disp]::ChangeDisplaySettings([ref]$dm, 0)
    Log "ChangeDisplaySettings ${w}x${h} -> $r (0 = ok)"
    return ($r -eq 0)
  } catch { Log "display change threw: $($_.Exception.Message)"; return $false }
}

foreach ($target in @(@(1920,1080), @(1600,900), @(1440,900))) {
  if (Set-DisplaySize $target[0] $target[1]) { break }
}
Start-Sleep -Seconds 2
Log ("desktop after = " + [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width + "x" + [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Height)

Log "launching: $ExePath"
$stdout = Join-Path $OutDir 'app-stdout.txt'
$stderr = Join-Path $OutDir 'app-stderr.txt'
$proc = Start-Process -FilePath $ExePath -ArgumentList @('--disable-gpu','--remote-debugging-port=9222','--remote-allow-origins=*','--disable-features=CalculateNativeWinOcclusion') -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
Log "started pid=$($proc.Id)"

$hwnd = [IntPtr]::Zero
$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline -and $hwnd -eq [IntPtr]::Zero) {
  Start-Sleep -Seconds 2
  $proc.Refresh()
  if ($proc.HasExited) { Log "process exited early, code=$($proc.ExitCode)"; break }
  if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { $hwnd = $proc.MainWindowHandle; Log "window from process: $hwnd"; break }
  [W32]::Titles.Clear()
  [W32]::EnumWindows([W32+EnumProc]{ param($h,$l) return [W32]::Collect($h,$l) }, [IntPtr]::Zero) | Out-Null
  foreach ($t in [W32]::Titles) {
    $parts = $t.Split('|')
    if ($parts[3] -match 'ANJZ') { $hwnd = [IntPtr][int64]$parts[1]; Log "window by title: $t"; break }
  }
}

[W32]::Titles.Clear()
[W32]::EnumWindows([W32+EnumProc]{ param($h,$l) return [W32]::Collect($h,$l) }, [IntPtr]::Zero) | Out-Null
foreach ($t in [W32]::Titles) { if ($t.Split('|')[2] -eq 'v') { Log "window: $t" } }

function Get-BlackRatio([System.Drawing.Bitmap]$bmp) {
  $black = 0; $total = 0
  $sx = [Math]::Max(1, [int]($bmp.Width / 40)); $sy = [Math]::Max(1, [int]($bmp.Height / 40))
  for ($x = 0; $x -lt $bmp.Width; $x += $sx) {
    for ($y = 0; $y -lt $bmp.Height; $y += $sy) {
      $c = $bmp.GetPixel($x, $y)
      if ($c.R -lt 6 -and $c.G -lt 6 -and $c.B -lt 6) { $black++ }
      $total++
    }
  }
  if ($total -eq 0) { return 1.0 }
  return [Math]::Round($black / $total, 3)
}

function Save-WindowShot([IntPtr]$h, [string]$tag) {
  $r = New-Object W32+RECT
  [W32]::GetWindowRect($h, [ref]$r) | Out-Null
  $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
  if ($w -le 0 -or $hh -le 0) { Log "$tag : bad window rect ${w}x${hh}"; return }
  $best = $null; $bestRatio = 2.0; $bestTry = 0
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList $w, $hh
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $g.GetHdc()
    $ok = [W32]::PrintWindow($h, $hdc, 2)
    $g.ReleaseHdc($hdc); $g.Dispose()
    $ratio = Get-BlackRatio $bmp
    Log "$tag : PrintWindow try $attempt ok=$ok black=$ratio"
    if ($ratio -lt $bestRatio) {
      if ($best) { $best.Dispose() }
      $best = $bmp; $bestRatio = $ratio; $bestTry = $attempt
    } else { $bmp.Dispose() }
    if ($bestRatio -le 0.12) { break }
    Start-Sleep -Seconds 2
  }
  if ($best) {
    $path = Join-Path $OutDir "win-$tag.png"
    $best.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    Log "$tag : saved $path (${w}x${hh}, black=$bestRatio, try=$bestTry)"
    $best.Dispose()
  } else { Log "$tag : no usable PrintWindow frame" }
}

function Save-DesktopShot([string]$tag) {
  $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList $scr.Width, $scr.Height
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try { $g.CopyFromScreen($scr.X, $scr.Y, 0, 0, ([System.Drawing.Size]::new($scr.Width, $scr.Height))) } catch { Log "$tag : desktop copy failed: $($_.Exception.Message)" }
  $g.Dispose()
  $path = Join-Path $OutDir "desktop-$tag.png"
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  Log "$tag : desktop saved $path ($($scr.Width)x$($scr.Height), black=$(Get-BlackRatio $bmp))"
  $bmp.Dispose()
}

if ($hwnd -eq [IntPtr]::Zero) {
  Log "NO APP WINDOW FOUND"
} else {
  Log "settling $SettleSeconds s"
  Start-Sleep -Seconds $SettleSeconds
  [W32]::ShowWindow($hwnd, 9) | Out-Null
  [W32]::SetForegroundWindow($hwnd) | Out-Null
  Start-Sleep -Seconds 2
  foreach ($s in $sizes) {
    $w = [int]$s[0]; $h = [int]$s[1]
    $tag = "${w}x${h}"
    [W32]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, $w, $h, 0x0040) | Out-Null
    Start-Sleep -Milliseconds 1200
    $cr = New-Object W32+RECT
    [W32]::GetClientRect($hwnd, [ref]$cr) | Out-Null
    $cw = $cr.Right - $cr.Left; $ch = $cr.Bottom - $cr.Top
    $dw = $w - $cw; $dh = $h - $ch
    if ($dw -ne 0 -or $dh -ne 0) {
      [W32]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, ($w + $dw), ($h + $dh), 0x0040) | Out-Null
      Start-Sleep -Milliseconds 1200
      [W32]::GetClientRect($hwnd, [ref]$cr) | Out-Null
      $cw = $cr.Right - $cr.Left; $ch = $cr.Bottom - $cr.Top
    }
    Log "$tag : requested client ${w}x${h}, actual client ${cw}x${ch}"
    Start-Sleep -Milliseconds 1500
    Save-WindowShot $hwnd $tag
    Save-DesktopShot $tag
  }
  try { $proc.Refresh(); Log "app alive at end = $(-not $proc.HasExited)" } catch {}

  # the app is still running here: read its own UI through the DevTools protocol
  $cdp = Join-Path $PSScriptRoot 'cdp-shot.mjs'
  if (Test-Path $cdp) {
    Log "running cdp-shot.mjs while the app is alive"
    & node $cdp 9222 $OutDir 2>&1 | ForEach-Object { Log "cdp: $_" }
  } else { Log "cdp-shot.mjs not found at $cdp" }
}
