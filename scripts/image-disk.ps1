<#
image-disk.ps1 - simple sector-by-sector disk image that skips unreadable areas (similar to ddrescue).

The source disk is only read. The script can be interrupted (Ctrl+C) and started again - it continues
from where it stopped. Pass 1 reads 4 MB blocks and skips the failing ones, pass 2 re-reads the failed
blocks in 64 KB pieces, pass 3 reads what is left in 4 KB pieces. Unreadable ranges stay zero-filled in
the image and are listed in <Name>.bad.txt.

Requirements: Windows, PowerShell 7, run as administrator. The source disk must be attached over USB.
-OutDir must be a path with a drive letter and enough free space for the whole image.

Usage:
    pwsh -File image-disk.ps1 -Serial <SERIAL> -Size 128035676160 -OutDir D:\images -Name disk
    (serial and size: Get-Disk | Format-Table Number, FriendlyName, SerialNumber, Size, BusType)
#>
param(
    [Parameter(Mandatory)][string]$Serial,   # serial number of the source disk
    [Parameter(Mandatory)][long]  $Size,     # exact size of the source disk in bytes
    [string]$OutDir   = $PSScriptRoot,       # folder for the image and the state files
    [string]$Name     = 'disk'
)
$ErrorActionPreference = 'Stop'
$img   = Join-Path $OutDir "$Name.img"
$state = Join-Path $OutDir "$Name.state.json"
$log   = Join-Path $OutDir "$Name.log"
$badF  = Join-Path $OutDir "$Name.bad.txt"

function Log($m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Write-Host $line
    Add-Content -LiteralPath $log -Value $line -Encoding utf8
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class RawDisk {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle h, long dist, out long newPos, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, byte[] buf, uint n, out uint read, IntPtr ov);

    // Open the device read-only. null on error, the code is returned in err.
    public static SafeFileHandle Open(string path, out int err) {
        SafeFileHandle h = CreateFileW(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
        err = h.IsInvalid ? Marshal.GetLastWin32Error() : 0;
        return h.IsInvalid ? null : h;
    }
    // Read count bytes at the given offset. 0 = success, otherwise a Win32 error code (-1 = short read).
    public static int Read(SafeFileHandle h, long offset, byte[] buf, int count) {
        long np;
        if (!SetFilePointerEx(h, offset, out np, 0u)) return Marshal.GetLastWin32Error();
        uint got;
        if (!ReadFile(h, buf, (uint)count, out got, IntPtr.Zero)) {
            int e = Marshal.GetLastWin32Error();
            return e == 0 ? -2 : e;
        }
        return got == (uint)count ? 0 : -1;
    }
}
'@

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Administrator rights are required.' }

function Find-Src {
    $d = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $Serial -and $_.Size -eq $Size -and $_.BusType -eq 'USB' }
    if (@($d).Count -eq 1) { return $d }
    return $null
}

$script:h = $null
function Open-Src {
    # Wait for the disk for up to 5 minutes (in case the USB link reconnects).
    if ($script:h) { try { $script:h.Dispose() } catch {}; $script:h = $null }
    for ($i = 0; $i -lt 60; $i++) {
        $d = Find-Src
        if ($d) {
            $e = 0
            $hh = [RawDisk]::Open("\\.\PhysicalDrive$($d.Number)", [ref]$e)
            if ($hh) { $script:h = $hh; return }
            Log "Could not open PhysicalDrive$($d.Number), error $e"
        } elseif ($i -eq 0) { Log 'Disk not found, waiting for it to reconnect...' }
        Start-Sleep -Seconds 5
    }
    throw 'The source disk has been unavailable for more than 5 minutes. The state is saved; run the script again after reconnecting the disk.'
}

# Reads a block; on error reopens the disk and tries again. Returns $true on success.
function Read-Block([long]$off, [byte[]]$buf, [int]$cnt, [int]$tries) {
    for ($t = 0; $t -lt $tries; $t++) {
        $e = [RawDisk]::Read($script:h, $off, $buf, $cnt)
        if ($e -eq 0) { return $true }
        $script:lastErr = $e
        # 23 = CRC, 1117 = I/O error: this is a bad area, the disk is still there - no need to reopen it
        if ($e -ne 23 -and $e -ne 1117) { Open-Src }
    }
    return $false
}

# --- protection against writing to the source disk ---
$src = Find-Src
if (-not $src) { throw "Disk with serial number $Serial and size $Size was not found." }
Log "Source: disk $($src.Number) '$($src.FriendlyName)', $Size bytes"
if (-not $src.IsReadOnly) {
    try { Set-Disk -Number $src.Number -IsReadOnly $true; Log 'The disk has been switched to read-only mode.' }
    catch { Log "Could not enable read-only mode: $($_.Exception.Message)" }
}

# --- state ---
$CH = 4MB
$pos = [long]0
$bad = [System.Collections.Generic.List[long]]::new()
if ((Test-Path -LiteralPath $state) -and (Test-Path -LiteralPath $img)) {
    $s = Get-Content -LiteralPath $state -Raw | ConvertFrom-Json
    $pos = [long]$s.Pos
    foreach ($b in $s.Bad) { $bad.Add([long]$b) }
    Log "Resuming from $([math]::Round($pos/1GB,2)) GiB, bad blocks: $($bad.Count)"
}
function Save-State { @{ Pos = $pos; Bad = @($bad) } | ConvertTo-Json -Compress | Set-Content -LiteralPath $state -Encoding utf8 }

$free = (Get-Volume -DriveLetter $OutDir.Substring(0,1)).SizeRemaining
if (-not (Test-Path -LiteralPath $img) -and $free -lt $Size + 10GB) { throw 'Not enough free space for the image.' }

$out = [System.IO.FileStream]::new($img, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read, 1MB)
if ($out.Length -ne $Size) { $out.SetLength($Size) }
$buf = [byte[]]::new($CH)
Open-Src

try {
    # --- pass 1: 4 MB blocks, failing ones are skipped ---
    $sw = [Diagnostics.Stopwatch]::StartNew(); $startPos = $pos; $n = 0
    while ($pos -lt $Size) {
        $cnt = [int][math]::Min([long]$CH, [long]($Size - $pos))
        if (Read-Block $pos $buf $cnt 2) {
            $out.Position = $pos; $out.Write($buf, 0, $cnt)
        } else {
            $bad.Add($pos); Log "Read failure at offset $pos (error $script:lastErr), skipping 4 MiB"
        }
        $pos += $cnt; $n++
        if ($n % 128 -eq 0) {
            $out.Flush(); Save-State
            $speed = ($pos - $startPos) / 1MB / [math]::Max($sw.Elapsed.TotalSeconds, 1)
            $eta = [TimeSpan]::FromSeconds(($Size - $pos) / 1MB / [math]::Max($speed, 0.01))
            Log ("{0,5:N1}%  {1,6:N1} / {2:N1} GiB  {3,5:N0} MiB/s  remaining {4:hh\:mm\:ss}  bad blocks: {5}" -f (100*$pos/$Size), ($pos/1GB), ($Size/1GB), $speed, $eta, $bad.Count)
        }
    }
    $out.Flush(); Save-State
    Log "Pass 1 finished. Bad 4 MiB blocks: $($bad.Count)"

    # --- pass 2: bad blocks in 64 KB pieces; pass 3: the remainder in 4 KB pieces ---
    $final = [System.Collections.Generic.List[string]]::new()
    $badBytes = [long]0
    foreach ($b in @($bad)) {
        $end = [math]::Min([long]($b + $CH), [long]$Size)
        for ($o = $b; $o -lt $end; $o += 64KB) {
            $c = [int][math]::Min([long]64KB, [long]($end - $o))
            if (Read-Block $o $buf $c 1) { $out.Position = $o; $out.Write($buf, 0, $c); continue }
            for ($o2 = $o; $o2 -lt $o + $c; $o2 += 4KB) {
                $c2 = [int][math]::Min([long]4KB, [long]($o + $c - $o2))
                if (Read-Block $o2 $buf $c2 2) { $out.Position = $o2; $out.Write($buf, 0, $c2) }
                else { $final.Add("$o2`t$c2"); $badBytes += $c2 }
            }
        }
        $out.Flush()
        Log "Block $b re-processed, unreadable so far: $badBytes bytes"
    }
    Set-Content -LiteralPath $badF -Value (@("# offset`tlength (bytes); these ranges are filled with zeros in the image") + $final) -Encoding utf8
    Log "DONE. Image: $img. Unreadable ranges: $($final.Count) ($badBytes bytes). List: $badF"
}
finally {
    $out.Flush(); $out.Dispose(); Save-State
    if ($script:h) { $script:h.Dispose() }
}
