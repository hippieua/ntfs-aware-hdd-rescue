<#
draw-map.ps1 - renders the disk read map as a PNG from the state files of image-hdd.ps1
(<Name>.map.bin, <Name>.used.bin, <Name>.log). It changes nothing, it only reads them.

Output: <Dir>\<Name>.map.png (or <Name>.map.<HHmmss>.png if the previous picture is locked by a viewer),
plus per-state block counts on stdout.

Requirements: Windows, PowerShell 7 (uses System.Drawing). No elevation needed.

Usage:
    pwsh -File draw-map.ps1 -Dir C:\recovery\state -Name disk
#>
param([string]$Dir = $PSScriptRoot, [string]$Name = 'disk')
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$m = [IO.File]::ReadAllBytes("$Dir\$Name.map.bin"); $u = [IO.File]::ReadAllBytes("$Dir\$Name.used.bin")
$N = $m.Length; $CH = 4MB

# What was postponed during the first pass is reconstructed from the log.
# NOTE: these patterns must match the log lines written by image-hdd.ps1.
$post = [bool[]]::new($N)
# Get-Content opens the file without blocking writers (ReadLines locked the log and stopped the disk read).
foreach ($line in (Get-Content -LiteralPath "$Dir\$Name.log")) {
    if ($line -match 'at offset (\d+) .*postponing the next ([\d\s,.]+) MiB') {
        $i = [int][math]::Floor([long]$Matches[1] / $CH); $k = [int](([long]($Matches[2] -replace '[^\d]', '')) * 1MB / $CH)
        for ($j = $i + 1; $j -le [math]::Min($i + $k, $N - 1); $j++) { $post[$j] = $true }
    } elseif ($line -match 'hung on the block at offset (\d+)\. Postponing the zone') {
        $i = [int][math]::Floor([long]$Matches[1] / $CH)
        for ($j = $i + 1; $j -le [math]::Min($i + 512, $N - 1); $j++) { $post[$j] = $true }
    }
}

$W = 800; $Z = 2; $rows = [int][math]::Ceiling($N / $W); $top = 70; $left = 90
$bw = $left + $W * $Z + 20; $bh = $top + $rows * $Z + 20
$bmp = [System.Drawing.Bitmap]::new($bw, $bh); $g = [System.Drawing.Graphics]::FromImage($bmp); $g.Clear([System.Drawing.Color]::FromArgb(24, 24, 28))
function RGB($r, $gg, $b) { [System.Drawing.Color]::FromArgb($r, $gg, $b).ToArgb() }
$col = @{ 0 = (RGB 52 54 62); 1 = (RGB 90 110 160); 2 = (RGB 38 120 54); 3 = (RGB 230 190 40); 4 = (RGB 235 50 50); 5 = (RGB 240 130 30); 6 = (RGB 150 220 120); 7 = (RGB 230 60 230); 9 = (RGB 60 200 255) }
$bd = $bmp.LockBits([System.Drawing.Rectangle]::new(0, 0, $bw, $bh), 'ReadWrite', 'Format32bppArgb')
$px = [int[]]::new($bw * $bh); [Runtime.InteropServices.Marshal]::Copy($bd.Scan0, $px, 0, $px.Length)
$cnt = @{}
for ($i = 0; $i -lt $N; $i++) {
    $st = [int]$m[$i]
    if ($st -eq 2 -and $post[$i] -and $u[$i] -eq 1) { $st = 9 }
    if ($u[$i] -eq 1) { $cnt[$st]++ }
    $v = $col[$st]; $x = $left + ($i % $W) * $Z; $y = $top + ([int][math]::Floor($i / $W)) * $Z; $o = $y * $bw + $x
    $px[$o] = $v; $px[$o + 1] = $v; $px[$o + $bw] = $v; $px[$o + $bw + 1] = $v
}
[Runtime.InteropServices.Marshal]::Copy($px, 0, $bd.Scan0, $px.Length); $bmp.UnlockBits($bd)
$f = [System.Drawing.Font]::new('Segoe UI', 11); $fs = [System.Drawing.Font]::new('Segoe UI', 9); $wb = [System.Drawing.Brushes]::Gainsboro
$g.DrawString("$Name - read map as of $(Get-Date -Format 'dd.MM HH:mm'). One square = 4 MiB, one row = 3.2 GiB, left to right and top to bottom", $f, $wb, 10, 8)
$leg = @(@(2, 'read on the first attempt'), @(9, 'read by repeated passes'), @(3, 'postponed'), @(5, 'hole'), @(4, 'failure'), @(7, 'hang'), @(0, 'free space (not read)')); $x = 10
foreach ($e in $leg) {
    $b = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb($col[$e[0]])); $g.FillRectangle($b, $x, 40, 14, 14)
    $t = "$($e[1])"; if ($e[0] -ne 0) { $t += " {0:N1} GiB" -f ([long]$cnt[$e[0]] * $CH / 1GB) }
    $g.DrawString($t, $fs, $wb, $x + 18, 38); $x += 30 + [int]$g.MeasureString($t, $fs).Width
}
for ($gb = 0; $gb -le 1863; $gb += 200) { $y = $top + [int]($gb * 256 / $W) * $Z; $g.DrawString("$gb GiB", $fs, $wb, 10, $y - 7); $g.DrawLine([System.Drawing.Pens]::Gray, $left - 12, $y, $left - 3, $y) }
$g.Dispose(); $png = "$Dir\$Name.map.png"
try { $bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png) }
catch {
    # the previous picture is open in a viewer and locked - save next to it with a timestamp
    $png = "$Dir\$Name.map.$(Get-Date -Format 'HHmmss').png"; $bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png)
}
"saved $png"
$cnt.GetEnumerator() | Sort-Object Name | ForEach-Object { "{0}={1}" -f $_.Name, $_.Value }
$p = 0; for ($i = 0; $i -lt $N; $i++) { if ($post[$i] -and $u[$i] -eq 1) { $p++ } }; "postponed-by-log(used)=$p"
