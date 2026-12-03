param(
  [string]$Title = '',
  [int]$ProcId = 0,
  [string]$Mode = 'list',
  [string]$Match = '',
  [int]$Id = -1,
  [string]$Out = '',
  [double]$Scale = 2.0
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Storage.StorageFile, Windows.Foundation, ContentType = WindowsRuntime]
if (-not ('MoVision' -as [type])) {
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class MoVision {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, IntPtr e);
  public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
}
[MoVision]::SetProcessDPIAware() | Out-Null
$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
function Await($op, $type) { $t = $asTask.MakeGenericMethod($type).Invoke($null, @($op)); $t.Wait(-1) | Out-Null; return $t.Result }
function Emit($obj) {
  $json = $obj | ConvertTo-Json -Compress -Depth 5
  if ($Out) { Set-Content -Path $Out -Value $json -Encoding UTF8 }
  Write-Output $json
}

# ---------- locate window ----------
$proc = $null
if ($ProcId -gt 0) { $proc = Get-Process -Id $ProcId -ErrorAction SilentlyContinue }
elseif ($Title) {
  $proc = Get-Process | Where-Object { $_.MainWindowTitle -and $_.MainWindowTitle -like "*$Title*" } | Select-Object -First 1
  if (-not $proc) { $proc = Get-Process | Where-Object { $_.ProcessName -like "*$Title*" } | Select-Object -First 1 }
}
if (-not $proc) { Emit @{ ok = $false; error = 'window not found' }; exit 1 }
$script:bestH = [IntPtr]::Zero; $script:bestA = 0
$cb = [MoVision+EnumProc]{
  param($h, $l)
  [uint32]$pp = 0
  [MoVision]::GetWindowThreadProcessId($h, [ref]$pp) | Out-Null
  if ($pp -eq $proc.Id -and [MoVision]::IsWindowVisible($h)) {
    $rr = New-Object MoVision+RECT
    [MoVision]::GetWindowRect($h, [ref]$rr) | Out-Null
    $a = ($rr.Right - $rr.Left) * ($rr.Bottom - $rr.Top)
    if ($a -gt $script:bestA) { $script:bestA = $a; $script:bestH = $h }
  }
  return $true
}
[MoVision]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
if ($script:bestH -eq [IntPtr]::Zero) { Emit @{ ok = $false; error = 'no visible window for this process (minimised to tray?)' }; exit 1 }
[MoVision]::ShowWindow($script:bestH, 9) | Out-Null
[MoVision]::SetForegroundWindow($script:bestH) | Out-Null
Start-Sleep -Milliseconds 600
$rect = New-Object MoVision+RECT
[MoVision]::GetWindowRect($script:bestH, [ref]$rect) | Out-Null
$w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
if ($w -le 0 -or $h -le 0) { Emit @{ ok = $false; error = 'bad rect' }; exit 1 }

# ---------- capture ----------
$src = New-Object System.Drawing.Bitmap $w, $h
$g = [System.Drawing.Graphics]::FromImage($src)
$g.CopyFromScreen($rect.Left, $rect.Top, 0, 0, (New-Object System.Drawing.Size $w, $h))
$g.Dispose()
$items = @()

# ---------- pass 1: OCR (normal + inverted, 2x upscale) ----------
$engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
function OcrLines([System.Drawing.Bitmap]$bmp2x) {
  $tmp = Join-Path $env:TEMP ('mov-' + [guid]::NewGuid().ToString('N') + '.png')
  $bmp2x.Save($tmp, [System.Drawing.Imaging.ImageFormat]::Png)
  $f = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($tmp)) ([Windows.Storage.StorageFile])
  $s = Await ($f.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
  $d = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($s)) ([Windows.Graphics.Imaging.BitmapDecoder])
  $b = Await ($d.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
  $r = Await ($engine.RecognizeAsync($b)) ([Windows.Media.Ocr.OcrResult])
  Remove-Item $tmp -ErrorAction SilentlyContinue
  return $r.Lines
}
$bigW = [int]($w * $Scale); $bigH = [int]($h * $Scale)
$big = New-Object System.Drawing.Bitmap $bigW, $bigH
$g2 = [System.Drawing.Graphics]::FromImage($big)
$g2.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
$g2.DrawImage($src, 0, 0, $bigW, $bigH)
$g2.Dispose()
$inv = New-Object System.Drawing.Bitmap $bigW, $bigH
$gi = [System.Drawing.Graphics]::FromImage($inv)
$ia = New-Object System.Drawing.Imaging.ImageAttributes
$cm = New-Object System.Drawing.Imaging.ColorMatrix
$cm.Matrix00 = -1; $cm.Matrix11 = -1; $cm.Matrix22 = -1; $cm.Matrix33 = 1; $cm.Matrix44 = 1
$cm.Matrix40 = 1; $cm.Matrix41 = 1; $cm.Matrix42 = 1
$ia.SetColorMatrix($cm)
$rcAll = New-Object System.Drawing.Rectangle 0, 0, $bigW, $bigH
$gi.DrawImage($big, $rcAll, 0, 0, $bigW, $bigH, [System.Drawing.GraphicsUnit]::Pixel, $ia)
$gi.Dispose(); $ia.Dispose()
$lines = @(OcrLines $big) + @(OcrLines $inv)
$big.Dispose(); $inv.Dispose()
$seen = @{}
foreach ($ln in $lines) {
  $txt = ($ln.Text -replace '\s+', '')
  if (-not $txt) { continue }
  $minX = 999999; $minY = 999999; $maxX = 0; $maxY = 0
  foreach ($wd in $ln.Words) {
    $b = $wd.BoundingRect
    if ($b.X -lt $minX) { $minX = $b.X }
    if ($b.Y -lt $minY) { $minY = $b.Y }
    if (($b.X + $b.Width) -gt $maxX) { $maxX = $b.X + $b.Width }
    if (($b.Y + $b.Height) -gt $maxY) { $maxY = $b.Y + $b.Height }
  }
  $x = [int]($rect.Left + $minX / $Scale); $y = [int]($rect.Top + $minY / $Scale)
  $iw = [int](($maxX - $minX) / $Scale); $ih = [int](($maxY - $minY) / $Scale)
  $items += [pscustomobject]@{ kind = 'text'; text = $txt; x = $x; y = $y; w = $iw; h = $ih; cx = [int]($x + $iw / 2); cy = [int]($y + $ih / 2) }
}

# ---------- pass 2: saturated colour blobs (buttons without readable text) ----------
$Down = 4
$dw = [int]($w / $Down); $dh = [int]($h / $Down)
$small = New-Object System.Drawing.Bitmap $dw, $dh
$gs = [System.Drawing.Graphics]::FromImage($small)
$gs.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
$gs.DrawImage($src, 0, 0, $dw, $dh)
$gs.Dispose(); $src.Dispose()
$mask = New-Object 'bool[,]' $dw, $dh
for ($yy = 0; $yy -lt $dh; $yy++) {
  for ($xx = 0; $xx -lt $dw; $xx++) {
    $c = $small.GetPixel($xx, $yy)
    $mx = [Math]::Max($c.R, [Math]::Max($c.G, $c.B)); $mn = [Math]::Min($c.R, [Math]::Min($c.G, $c.B))
    if (($mx - $mn) -gt 70 -and (($c.R + $c.G + $c.B) / 3) -gt 60 -and $mx -gt 120) { $mask[$xx, $yy] = $true }
  }
}
$small.Dispose()
$visited = New-Object 'bool[,]' $dw, $dh
$shapes = @()
for ($yy = 0; $yy -lt $dh; $yy++) {
  for ($xx = 0; $xx -lt $dw; $xx++) {
    if (-not $mask[$xx, $yy] -or $visited[$xx, $yy]) { continue }
    $q = New-Object System.Collections.Queue
    $q.Enqueue(@($xx, $yy)); $visited[$xx, $yy] = $true
    $minX = $xx; $maxX = $xx; $minY = $yy; $maxY = $yy; $cnt = 0
    while ($q.Count -gt 0) {
      $p = $q.Dequeue(); $px = $p[0]; $py = $p[1]; $cnt++
      if ($px -lt $minX) { $minX = $px }; if ($px -gt $maxX) { $maxX = $px }
      if ($py -lt $minY) { $minY = $py }; if ($py -gt $maxY) { $maxY = $py }
      for ($dy2 = -1; $dy2 -le 1; $dy2++) {
        for ($dx2 = -1; $dx2 -le 1; $dx2++) {
          $nx = $px + $dx2; $ny = $py + $dy2
          if ($nx -ge 0 -and $nx -lt $dw -and $ny -ge 0 -and $ny -lt $dh -and $mask[$nx, $ny] -and -not $visited[$nx, $ny]) {
            $visited[$nx, $ny] = $true; $q.Enqueue(@($nx, $ny))
          }
        }
      }
    }
    $bw = ($maxX - $minX + 1) * $Down; $bh = ($maxY - $minY + 1) * $Down
    $fill = $cnt / [Math]::Max(1, (($maxX - $minX + 1) * ($maxY - $minY + 1)))
    if ($bw -ge 60 -and $bh -ge 16 -and $bw -le [int]($w * 0.95) -and $fill -gt 0.55 -and ($bw / $bh) -lt 10) {
      $bx = [int]($rect.Left + $minX * $Down); $by = [int]($rect.Top + $minY * $Down)
      $shapes += [pscustomobject]@{ kind = 'shape'; text = ''; x = $bx; y = $by; w = [int]$bw; h = [int]$bh; cx = [int]($bx + $bw / 2); cy = [int]($by + $bh / 2) }
    }
  }
}
# 同一行被正/反色两遍各读一次 → 按位置归并，保留最长的那条
$merged = @{}
foreach ($it in @($items)) {
  $k = [int]($it.x / 6) * 10000 + [int]($it.y / 6)
  if (-not $merged.ContainsKey($k) -or $merged[$k].text.Length -lt $it.text.Length) { $merged[$k] = $it }
}
$items = @($merged.Values) + @($shapes)
$items = $items | Sort-Object -Property @{ Expression = { $_.y } }, @{ Expression = { $_.x } }
$idx = 0
$final = @()
foreach ($it in $items) { $it | Add-Member -NotePropertyName id -NotePropertyValue $idx -Force; $final += $it; $idx++ }

if ($Mode -eq 'list') {
  Emit @{ ok = $true; rect = @($rect.Left, $rect.Top, $w, $h); items = $final }
  exit 0
}

# ---------- click mode ----------
$target = $null
if ($Id -ge 0) { $target = $final | Where-Object { $_.id -eq $Id } | Select-Object -First 1 }
elseif ($Match) { $target = $final | Where-Object { $_.text -like "*$Match*" } | Select-Object -First 1 }
if (-not $target) { Emit @{ ok = $false; error = 'target not found'; available = ($final | ForEach-Object { @{ id = $_.id; kind = $_.kind; text = $_.text } }) }; exit 1 }

$rw = [Math]::Max(24, $target.w); $rh = [Math]::Max(16, $target.h)
$before = New-Object System.Drawing.Bitmap $rw, $rh
$gb = [System.Drawing.Graphics]::FromImage($before)
$gb.CopyFromScreen($target.x, $target.y, 0, 0, (New-Object System.Drawing.Size $rw, $rh))
$gb.Dispose()
[MoVision]::SetCursorPos($target.cx, $target.cy) | Out-Null
Start-Sleep -Milliseconds 150
[MoVision]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
Start-Sleep -Milliseconds 90
[MoVision]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
Start-Sleep -Milliseconds 1200
$after = New-Object System.Drawing.Bitmap $rw, $rh
$ga = [System.Drawing.Graphics]::FromImage($after)
$ga.CopyFromScreen($target.x, $target.y, 0, 0, (New-Object System.Drawing.Size $rw, $rh))
$ga.Dispose()
$diff = 0; $tot = 0
for ($yy = 0; $yy -lt $rh; $yy += 2) {
  for ($xx = 0; $xx -lt $rw; $xx += 2) {
    $tot++
    $c1 = $before.GetPixel($xx, $yy); $c2 = $after.GetPixel($xx, $yy)
    if (([Math]::Abs($c1.R - $c2.R) + [Math]::Abs($c1.G - $c2.G) + [Math]::Abs($c1.B - $c2.B)) -gt 40) { $diff++ }
  }
}
$before.Dispose(); $after.Dispose()
Emit @{ ok = $true; id = $target.id; kind = $target.kind; text = $target.text; at = @($target.cx, $target.cy); changedPct = [Math]::Round(100 * $diff / [Math]::Max(1, $tot), 1) }
exit 0