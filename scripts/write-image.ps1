<#
write-image.ps1 - writes a raw disk image to a physical disk, sector by sector.

  !!! WARNING: THIS SCRIPT ERASES THE TARGET DISK. !!!
  !!! Everything on the disk selected by -Serial / -Model is overwritten. !!!
  !!! Double-check the serial number and model before you run it. !!!

Requirements: Windows, PowerShell 7, elevated (Run as administrator) session.

The target disk is selected by serial number and then verified by model and size.
The script refuses to write if the target is disk 0, a boot or system disk, already
has partitions, is smaller than the image, or is outside the -MinSize/-MaxSize window.
The first 4 MiB chunk (with the partition table) is written last, and a sample of
chunks is read back and compared with the image afterwards.

Parameters:
  -Image              Path to the raw image file (mandatory).
  -Serial             Serial number of the target disk as reported by Get-Disk (mandatory).
  -Model              Model string that the disk's FriendlyName must contain (mandatory).
  -ExpectedImageSize  Optional: exact image size in bytes; checked only if given.
  -MinSize, -MaxSize  Optional: allowed target disk size window in bytes; checked only if given.
                      The disk must always be at least as large as the image.
  -Log                Log file (default: write-image.log next to the script).

Example (image of a 128 GB system disk restored to a new 1 TB SSD):
  pwsh -File .\write-image.ps1 -Image '\\nas\backup\system.img' -Serial 'ABC123456789' `
       -Model 'MySSD1TB' -MinSize 900GB -MaxSize 1100GB

Log markers: 'IMAGE WRITTEN.' on success, 'IMAGE WRITE ERROR: ...' on failure.
#>
param(
    [Parameter(Mandatory)][string]$Image,
    # Some USB-SATA bridges report the bridge's own serial number for every disk plugged into them,
    # so two different disks can show the same serial. That is why the model and size are checked below as well.
    [Parameter(Mandatory)][string]$Serial,
    [Parameter(Mandatory)][string]$Model,
    [long]$ExpectedImageSize = 0,   # 0 = do not check
    [long]$MinSize = 0,             # 0 = do not check
    [long]$MaxSize = 0,             # 0 = do not check
    [string]$Log = (Join-Path $PSScriptRoot 'write-image.log')
)
$ErrorActionPreference = 'Stop'
function Log($m) { $l = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m; Write-Host $l; Add-Content -LiteralPath $Log -Value $l -Encoding utf8 }
try {
    $d = @(Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $Serial })
    if ($d.Count -ne 1) { throw "Disks found with serial number ${Serial}: $($d.Count)" }
    $d = $d[0]
    if ($d.FriendlyName -notmatch [regex]::Escape($Model)) { throw "Disk model '$($d.FriendlyName)' does not look like $Model - refused." }
    if ($d.Number -eq 0 -or $d.IsBoot -or $d.IsSystem) { throw 'This is a system disk - refused.' }
    if (($MinSize -gt 0 -and $d.Size -lt $MinSize) -or ($MaxSize -gt 0 -and $d.Size -gt $MaxSize)) { throw "Unexpected disk size: $($d.Size)" }
    if (@(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue).Count -ne 0) { throw 'The disk already has partitions - refused, the disk must be empty.' }
    $len = (Get-Item -LiteralPath $Image).Length
    if ($ExpectedImageSize -gt 0 -and $len -ne $ExpectedImageSize) { throw "Unexpected image size: $len" }
    if ($d.Size -lt $len) { throw "The disk ($($d.Size) bytes) is smaller than the image ($len bytes) - refused." }
    Log "=== Writing image to disk $($d.Number) '$($d.FriendlyName)', $($d.Size) bytes ==="
    if ($d.IsOffline)  { Set-Disk -Number $d.Number -IsOffline $false }
    if ($d.IsReadOnly) { Set-Disk -Number $d.Number -IsReadOnly $false }
    $CH = 4MB; $buf = [byte[]]::new($CH); $first = [byte[]]::new($CH)
    $src = [IO.FileStream]::new($Image, 'Open', 'Read', 'ReadWrite', $CH, [IO.FileOptions]::SequentialScan)
    $dst = [IO.FileStream]::new("\\.\PhysicalDrive$($d.Number)", 'Open', 'ReadWrite', 'ReadWrite', $CH)
    try {
        # the first chunk (with the partition table) is written last: while it is missing, Windows does not mount the volumes and does not interfere with the write
        $n = $src.Read($first, 0, $CH); if ($n -ne $CH) { throw 'Failed to read the beginning of the image' }
        $pos = [long]$CH; $sw = [Diagnostics.Stopwatch]::StartNew(); $next = 15
        while ($pos -lt $len) {
            $want = [int][math]::Min([long]$CH, [long]($len - $pos)); $got = 0
            while ($got -lt $want) { $r = $src.Read($buf, $got, $want - $got); if ($r -le 0) { throw "Image ended unexpectedly at $pos" }; $got += $r }
            $dst.Position = $pos; $dst.Write($buf, 0, $want); $pos += $want
            if ($sw.Elapsed.TotalSeconds -ge $next) {
                $next += 30; $sp = $pos / 1MB / $sw.Elapsed.TotalSeconds
                Log ("{0,5:N1}%  {1:N1} / {2:N1} GiB  {3:N0} MiB/s  remaining {4:hh\:mm\:ss}" -f ($pos / $len * 100), ($pos / 1GB), ($len / 1GB), $sp, [TimeSpan]::FromSeconds(($len - $pos) / 1MB / $sp))
            }
        }
        $dst.Flush($true)
        $dst.Position = 0; $dst.Write($first, 0, $CH); $dst.Flush($true)
        # sample verification: every 256th chunk, including the first one
        $bad = 0; $chk = [byte[]]::new($CH)
        for ($p = [long]0; $p + $CH -le $len; $p += 256L * $CH) {
            $src.Position = $p; $a = 0; while ($a -lt $CH) { $a += $src.Read($buf, $a, $CH - $a) }
            $dst.Position = $p; $b = 0; while ($b -lt $CH) { $b += $dst.Read($chk, $b, $CH - $b) }
            if (-not [System.Linq.Enumerable]::SequenceEqual($buf, $chk)) { $bad++ }
        }
        Log "Sample verification: mismatched chunks $bad"
    } finally { $src.Dispose(); $dst.Dispose() }
    Update-HostStorageCache; Update-Disk -Number $d.Number -ErrorAction SilentlyContinue
    Start-Sleep 5
    Get-Partition -DiskNumber $d.Number | ForEach-Object { Log ("Partition {0}: offset {1}, size {2:N1} GiB, letter '{3}', active {4}" -f $_.PartitionNumber, $_.Offset, ($_.Size / 1GB), $_.DriveLetter, $_.IsActive) }
    Log 'IMAGE WRITTEN.'
} catch { Log "IMAGE WRITE ERROR: $($_.Exception.Message)" }
