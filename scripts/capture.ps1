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
  public static List<IntPtr> Handles = new List<IntPtr>();
  public static bool Collect(IntPtr h, IntPtr l) {
    int len = GetWindowTextLength(h);
    if (len > 0) {
      StringBuilder sb = new StringBuilder(len + 1);
      GetWindowText(h, sb, sb.Capacity);
      uint pid; GetWindowThreadProcessId(h, out pid);
      Titles.Add(pid + "|" + h.ToInt64() + "|" + (IsWindowVisible(h) ? "v" : "h") + "|" + sb.ToString());
      Handles.Add(h);
    }
    return true;
  }
}
"@

try { [W32]::SetProcessDPIAware() | Out-Null } catch { Log "SetProcessDPIAware failed: $($_.Exception.Message)" }

$sizes = @(@(1440,813), @(1920,1080), @(1366,768), @(1280,720))

function Get-ScreenBounds {
  $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  return @($b.Width, $b.Height)
}
$sb = Get-ScreenBounds
Log "desktop resolution = $($sb[0])x$($sb[1])"

Log "launching: $ExePath"
$stdout = Join-Path $OutDir 'app-stdout.txt'
$stderr = Join-Path $OutDir 'app-stderr.txt'
$proc = Start-Process -FilePath $ExePath -ArgumentList @('--disable-gpu','--remote-debugging-port=9222','--disable-features=CalculateNativeWinOcclusion') -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
Log "started pid=$($proc.Id)"

# wait for a visible ANJZ window
$hwnd = [IntPtr]::Zero
$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline -and $hwnd -eq [IntPtr]::Zero) {
  Start-Sleep -Seconds 2
  $proc.Refresh()
  if ($proc.HasExited) { Log "process exited early, code=$($proc.ExitCode)"; break }
  if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { $hwnd = $proc.MainWindowHandle; Log "main window handle from process: $($hwnd)" ; break }
  [W32]::Titles.Clear(); [W32]::Handles.Clear()
  [W32]::EnumWindows([W32+EnumProc]{ param($h,$l) return [W32]::Collect($h,$l) }, [IntPtr]::Zero) | Out-Null
  foreach ($t in [W32]::Titles) {
    $parts = $t.Split('|')
    if ($parts[3] -match 'ANJZ') { $hwnd = [IntPtr][int64]$parts[1]; Log "found window by title: $t"; break }
  }
}

[W32]::Titles.Clear(); [W32]::Handles.Clear()
[W32]::EnumWindows([W32+EnumProc]{ param($h,$l) return [W32]::Collect($h,$l) }, [IntPtr]::Zero) | Out-Null
Log "visible top-level windows:"
foreach ($t in [W32]::Titles) { if ($t.Split('|')[2] -eq 'v') { Log "  $t" } }

if ($hwnd -eq [IntPtr]::Zero) {
  Log "NO APP WINDOW FOUND - capturing desktop only"
} else {
  Log "settling $SettleSeconds s before capture"
  Start-Sleep -Seconds $SettleSeconds
  [W32]::ShowWindow($hwnd, 9) | Out-Null   # SW_RESTORE
  [W32]::SetForegroundWindow($hwnd) | Out-Null
  Start-Sleep -Seconds 2
}

function Test-Blank([System.Drawing.Bitmap]$bmp) {
  $seen = New-Object 'System.Collections.Generic.HashSet[int]'
  $stepX = [Math]::Max(1, [int]($bmp.Width / 24))
  $stepY = [Math]::Max(1, [int]($bmp.Height / 24))
  for ($x = 0; $x -lt $bmp.Width; $x += $stepX) {
    for ($y = 0; $y -lt $bmp.Height; $y += $stepY) {
      [void]$seen.Add($bmp.GetPixel($x, $y).ToArgb())
    }
  }
  return ($seen.Count -le 3)
}

function Save-WindowShot([IntPtr]$h, [string]$name) {
  $r = New-Object W32+RECT
  [W32]::GetWindowRect($h, [ref]$r) | Out-Null
  $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
  if ($w -le 0 -or $hh -le 0) { Log "$name : bad window rect ${w}x${hh}"; return $false }
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList $w, $hh
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $hdc = $g.GetHdc()
  $ok = [W32]::PrintWindow($h, $hdc, 2)
  $g.ReleaseHdc($hdc); $g.Dispose()
  $blank = Test-Blank $bmp
  if ($ok -and -not $blank) {
    $path = Join-Path $OutDir "$name.png"
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    Log "$name : PrintWindow ok, ${w}x${hh} -> $path"
    $bmp.Dispose()
    return $true
  }
  Log "$name : PrintWindow ok=$ok blank=$blank - trying CopyFromScreen"
  $bmp.Dispose()
  $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $cw = [Math]::Min($w, $scr.Width - $r.Left); $ch = [Math]::Min($hh, $scr.Height - $r.Top)
  if ($cw -le 0 -or $ch -le 0) { Log "$name : window is off-screen, cannot CopyFromScreen"; return $false }
  $bmp2 = New-Object -TypeName System.Drawing.Bitmap -ArgumentList $cw, $ch
  $g2 = [System.Drawing.Graphics]::FromImage($bmp2)
  try { $g2.CopyFromScreen($r.Left, $r.Top, 0, 0, ([System.Drawing.Size]::new($cw, $ch))) } catch { Log "$name : CopyFromScreen failed: $($_.Exception.Message)" }
  $g2.Dispose()
  $blank2 = Test-Blank $bmp2
  if (-not $blank2) {
    $path = Join-Path $OutDir "$name.png"
    $bmp2.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    Log "$name : CopyFromScreen ok ${cw}x${ch} -> $path"
    $bmp2.Dispose()
    return $true
  }
  Log "$name : CopyFromScreen also blank"
  $bmp2.Dispose()
  return $false
}

function Save-DesktopShot([string]$name) {
  $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList $scr.Width, $scr.Height
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try { $g.CopyFromScreen($scr.X, $scr.Y, 0, 0, ([System.Drawing.Size]::new($scr.Width, $scr.Height))) } catch { Log "$name : desktop copy failed: $($_.Exception.Message)" }
  $g.Dispose()
  $blank = Test-Blank $bmp
  $path = Join-Path $OutDir "$name.png"
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  Log "$name : desktop $($scr.Width)x$($scr.Height) blank=$blank -> $path"
  $bmp.Dispose()
}

if ($hwnd -ne [IntPtr]::Zero) {
  foreach ($s in $sizes) {
    $w = [int]$s[0]; $h = [int]$s[1]
    $tag = "${w}x${h}"
    # resize so the CLIENT area is exactly w x h
    [W32]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, $w, $h, 0x0040) | Out-Null
    Start-Sleep -Milliseconds 900
    $cr = New-Object W32+RECT
    [W32]::GetClientRect($hwnd, [ref]$cr) | Out-Null
    $cw = $cr.Right - $cr.Left; $ch = $cr.Bottom - $cr.Top
    $dw = $w - $cw; $dh = $h - $ch
    if ($dw -ne 0 -or $dh -ne 0) {
      [W32]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, ($w + $dw), ($h + $dh), 0x0040) | Out-Null
      Start-Sleep -Milliseconds 900
      [W32]::GetClientRect($hwnd, [ref]$cr) | Out-Null
      $cw = $cr.Right - $cr.Left; $ch = $cr.Bottom - $cr.Top
    }
    Log "$tag : requested client ${w}x${h}, actual client ${cw}x${ch}"
    Start-Sleep -Milliseconds 1200
    Save-WindowShot $hwnd "win-$tag" | Out-Null
    Save-DesktopShot "desktop-$tag"
  }
}

Log "app still running: $(-not $proc.HasExited)"
try {
  $proc.Refresh()
  "process: id=$($proc.Id) exited=$($proc.HasExited) title='$($proc.MainWindowTitle)'"
} catch {}
