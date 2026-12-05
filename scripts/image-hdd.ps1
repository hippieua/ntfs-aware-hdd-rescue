# image-hdd.ps1 - ddrescue-style imaging of a failing HDD on Windows.
#
# Purpose:
#   Copies a physical disk with bad sectors into a raw image file, reading the easy areas first
#   and the damaged ones last. Used NTFS areas are read before free space. Progress is kept in
#   a map file, so the script can be interrupted (Ctrl+C) and started again - it resumes from the map.
#
# Requirements:
#   Windows, PowerShell 7 (pwsh), run elevated (as Administrator). The source disk must be attached via USB.
#
# Usage example:
#   pwsh -File .\image-hdd.ps1 -Serial <SERIAL> -Size 2000398934016 -OutDir \\nas\share\images -Name mydisk -SkipFree
#   (serial number and exact size in bytes: Get-Disk | Format-List Number, FriendlyName, SerialNumber, Size, BusType)
#
# WARNING: the script only READS the source disk; it never writes sectors to it. The only change it
#   makes is setting the Windows "read-only" attribute on that disk (Set-Disk -IsReadOnly) as a safeguard.
#   Unreadable areas are left zero-filled in the image and listed in <Name>.bad.txt.
#
# Sizes in messages (GiB/MiB/KiB) are binary units.
#
# Order of work (first for used NTFS areas, then for free space):
#   1. forward in 4 MiB blocks without retries; on an error jump ahead (64 MiB, the step doubles up to 1 GiB)
#   2. what was skipped is read from the end towards the start until the first error
#   3. what is left between two errors is read once
#   4. bad blocks are split into 64 KiB and 4 KiB pieces (with a limit on the number of errors per block)
#
# Switches:
#   -SkipFree   do not read free space (used areas only)
#   -Scrape     read the "dead zones" that were left untried, and bad blocks with no error limit
#   -PlanOnly   only build the usage map and show the plan, do not read the disk
param(
    # Serial number of the source disk as reported by Get-Disk (required unless -TestSrc is used)
    [string]$Serial   = '',
    # Exact size of the source disk in bytes; must match Get-Disk
    [long]  $Size     = 0,
    # Folder for the image file, e.g. \\nas\share\images
    [string]$OutDir   = (Join-Path $PSScriptRoot 'image'),
    # Folder for the state files (map, usage map, log, bad list); keep it on a local disk
    [string]$StateDir = $PSScriptRoot,
    # Base name of the image and state files
    [string]$Name     = 'disk',
    [switch]$SkipFree,
    [switch]$Scrape,
    [switch]$PlanOnly,
    # For -Scrape: file with a list of block numbers (one per line) - process only these
    [string]$OnlyList,
    # For -Scrape: maximum number of read errors per block
    [int]   $ScrapeBudget = 100000,
    # Only for testing the script logic: a regular file instead of a disk, and a list of "bad" ranges "offset-length,..."
    [string]$TestSrc,
    [string]$TestBad,
    [int]   $ChunkSize = 4MB
)
$test = [bool]$TestSrc
$simBad = @()
if ($test) {
    $Size = (Get-Item -LiteralPath $TestSrc).Length
    if ($TestBad) { $simBad = @($TestBad.Split(',') | ForEach-Object { $a = $_.Split('-'); ,@([long]$a[0], [long]$a[1], $(if ($a.Count -gt 2) { [int]$a[2] } else { 23 })) }) }
}
$ErrorActionPreference = 'Stop'
if (-not $test -and (-not $Serial -or $Size -le 0)) { throw 'Specify the source disk: -Serial <SERIAL> (and -Size <bytes>). See: Get-Disk | Format-List Number, FriendlyName, SerialNumber, Size, BusType' }
# Disable console "Quick Edit": an accidental mouse click in the window used to pause the script.
try {
    Add-Type -Namespace W32 -Name Con -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);'
    $hc = [W32.Con]::GetStdHandle(-10); [uint32]$cm = 0
    if ([W32.Con]::GetConsoleMode($hc, [ref]$cm)) { [void][W32.Con]::SetConsoleMode($hc, [uint32](($cm -band [uint32]4294967231) -bor [uint32]128)) }
} catch {}
$img    = Join-Path $OutDir   "$Name.img"
$stateF = Join-Path $StateDir "$Name.map.bin"
$usedF  = Join-Path $StateDir "$Name.used.bin"
$log    = Join-Path $StateDir "$Name.log"
$badF   = Join-Path $StateDir "$Name.bad.txt"

# Strategy settings
$CH          = $ChunkSize   # block size
$SkipInit    = 16       # first jump, blocks (64 MiB)
$SkipMax     = 256      # maximum jump, blocks (1 GiB)
$SlowSec     = 8        # a read longer than this counts as a "weak zone" - jump as well
$CrawlSec    = 1.0      # a 4 MiB block takes longer than this (below ~4 MiB/s) - "slow zone"
$MaxConsec   = 24      # this many consecutive errors on the forward pass - stop
$HoleConsec  = 8        # this many consecutive errors between two errors - the zone is declared dead
$SplitBudget = 16       # maximum number of read errors while splitting one block
$MaxDrops    = 20       # this many USB disconnects of the disk per run - stop
$HangSkip    = 512      # jump after a disk hang/disconnect, blocks (2 GiB); doubles
$HangSkipMax = 8192     # maximum jump after a hang (32 GiB)

function Log($m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Write-Host $line
    # The log may be briefly locked by another program - that is no reason to stop reading the disk.
    for ($t = 0; $t -lt 20; $t++) {
        try { Add-Content -LiteralPath $log -Value $line -Encoding utf8 -ErrorAction Stop; return }
        catch { Start-Sleep -Milliseconds 250 }
    }
    Write-Host "(line not written to the log: file is busy)"
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public class OutputLostException : Exception { public OutputLostException(string m) : base(m) {} }

public static class RawDisk {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle h, long dist, out long newPos, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, byte[] buf, uint n, out uint read, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, ref long inBuf, uint inSize, byte[] outBuf, uint outSize, out uint ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool GetDiskFreeSpaceExW(string dir, out ulong freeToCaller, out ulong total, out ulong totalFree);
    [DllImport("kernel32.dll")]
    static extern uint SetThreadExecutionState(uint flags);

    // Open the device read-only. Returns null on failure, the error code is in err.
    public static SafeFileHandle Open(string path, out int err) {
        SafeFileHandle h = CreateFileW(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
        err = h.IsInvalid ? Marshal.GetLastWin32Error() : 0;
        return h.IsInvalid ? null : h;
    }
    // Read count bytes at offset. 0 = success, otherwise a Win32 error code (-1 = short read).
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
    public static long FreeBytes(string dir) {
        ulong a, b, c;
        return GetDiskFreeSpaceExW(dir, out a, out b, out c) ? (long)a : -1;
    }
    // Keep the computer from going to sleep while the script is running.
    public static void KeepAwake(bool on) { SetThreadExecutionState(on ? 0x80000001u : 0x80000000u); }

    // Marks in used[] (1 byte per disk block) the free blocks of an NTFS volume according to its bitmap.
    // used[] must be pre-filled with ones. Returns the number of clusters in the volume, -1 on failure.
    public static long MarkFree(string volPath, long partOffset, int clusterSize, long chunk, byte[] used, out int err) {
        err = 0;
        SafeFileHandle h = Open(volPath, out err);
        if (h == null) return -1;
        try {
            byte[] ob = new byte[16 + 4 * 1024 * 1024];
            long lcn = 0, total = -1;
            while (true) {
                uint ret;
                bool ok = DeviceIoControl(h, 0x0009006Fu, ref lcn, 8u, ob, (uint)ob.Length, out ret, IntPtr.Zero);
                int e = ok ? 0 : Marshal.GetLastWin32Error();
                if (!ok && e != 234) { err = e; return -1; }
                if (ret < 16) { err = -1; return -1; }
                long start = BitConverter.ToInt64(ob, 0);
                long cnt = BitConverter.ToInt64(ob, 8);
                if (total < 0) {
                    total = start + cnt;
                    long first = (partOffset + chunk - 1) / chunk;
                    long last = (partOffset + total * clusterSize) / chunk;   // exclusive
                    for (long i = first; i < last && i < used.LongLength; i++) used[i] = 0;
                }
                long bytesAvail = (long)ret - 16;
                for (long b = 0; b < bytesAvail; b++) {
                    byte v = ob[16 + b];
                    if (v == 0) continue;
                    for (int bit = 0; bit < 8; bit++) {
                        if (((v >> bit) & 1) == 0) continue;
                        long c = start + b * 8 + bit;
                        if (c >= total) break;
                        long off = partOffset + c * clusterSize;
                        long i1 = off / chunk, i2 = (off + clusterSize - 1) / chunk;
                        if (i1 < used.LongLength) used[i1] = 1;
                        if (i2 < used.LongLength) used[i2] = 1;
                    }
                }
                if (ok) break;
                lcn = start + bytesAvail * 8;
                if (lcn >= total) break;
            }
            return total;
        } finally { h.Dispose(); }
    }
}
'@

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $test) { throw 'Administrator rights are required.' }

function Find-Src {
    if ($test) { return [pscustomobject]@{ Number = -1; FriendlyName = 'TEST'; IsReadOnly = $true } }
    $d = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $Serial -and $_.Size -eq $Size -and $_.BusType -eq 'USB' }
    if (@($d).Count -eq 1) { return $d }
    return $null
}

# Block states
$S_FREE = 0; $S_USED = 1; $S_DONE = 2; $S_SKIP = 3; $S_BAD = 4; $S_HOLE = 5; $S_PART = 6; $S_DEAD = 7
$N = [int][math]::Ceiling($Size / $CH)

# --- source ---
$src = Find-Src
if (-not $src) { throw "USB disk with serial number $Serial and size $Size not found." }
Log "Source: disk $($src.Number) '$($src.FriendlyName)', $Size bytes, blocks: $N"
if (-not $src.IsReadOnly -and -not $PlanOnly) {
    try { Set-Disk -Number $src.Number -IsReadOnly $true; Log 'Disk switched to read-only mode.' }
    catch { Log "Could not enable read-only mode: $($_.Exception.Message)" }
}

# --- usage map ---
if (Test-Path -LiteralPath $usedF) {
    $used = [IO.File]::ReadAllBytes($usedF)
    if ($used.Length -ne $N) { throw "File $usedF does not match the disk." }
} else {
    $used = [byte[]]::new($N)
    for ($i = 0; $i -lt $N; $i++) { $used[$i] = 1 }
    if ($test) { for ($i = [int]($N / 2); $i -lt $N; $i++) { $used[$i] = 0 } }
    foreach ($p in $(if ($test) { @() } else { Get-Partition -DiskNumber $src.Number })) {
        $vol = $p | Get-Volume -ErrorAction SilentlyContinue
        $ap = @($p.AccessPaths | Where-Object { $_ -like '\\?\Volume*' })[0]
        if (-not $vol -or $vol.FileSystem -ne 'NTFS' -or -not $ap -or $p.Size -lt 1GB) {
            if ($p.Size -lt 1GB) {
                # Small service partition (boot loader): no user data, read it last.
                $first = [long][math]::Ceiling($p.Offset / $CH); $last = [long][math]::Floor(($p.Offset + $p.Size) / $CH)
                for ($i = [math]::Max($first, 1); $i -lt $last; $i++) { $used[$i] = 0 }
                Log "Partition $($p.PartitionNumber): service partition, reading it last (together with free space)."
            } else { Log "Partition $($p.PartitionNumber): reading it in full (usage map not used)." }
            continue
        }
        $tmp = [byte[]]$used.Clone()
        $e = 0
        $clusters = [RawDisk]::MarkFree($ap.TrimEnd('\'), [long]$p.Offset, [int]$vol.AllocationUnitSize, [long]$CH, $tmp, [ref]$e)
        if ($clusters -lt 0) { Log "Partition $($p.PartitionNumber): could not read the usage map (error $e), reading it in full."; continue }
        $used = $tmp
        Log "Partition $($p.PartitionNumber): usage map obtained, clusters: $clusters"
    }
    if (-not $PlanOnly) { [IO.File]::WriteAllBytes($usedF, $used) }
}
$usedCnt = 0; foreach ($b in $used) { $usedCnt += $b }
Log ("Used areas: {0:N1} GiB, free space: {1:N1} GiB" -f ($usedCnt * $CH / 1GB), (($N - $usedCnt) * $CH / 1GB))
if ($PlanOnly) { Log '-PlanOnly mode: the disk was not read.'; return }

# --- state map ---
$fine = @{}     # block number -> list of lines "offset<TAB>length<TAB>bad|untried"
if (Test-Path -LiteralPath $stateF) {
    $state = [IO.File]::ReadAllBytes($stateF)
    if ($state.Length -ne $N) { throw "File $stateF does not match the disk." }
    if (Test-Path -LiteralPath $badF) {
        foreach ($l in Get-Content -LiteralPath $badF) {
            if ($l -match '^(\d+)\t(\d+)\t(bad|untried)$') {
                $ci = [int][math]::Floor([long]$Matches[1] / $CH)
                if ($state[$ci] -ne $S_PART) { continue }
                if (-not $fine.ContainsKey($ci)) { $fine[$ci] = [System.Collections.Generic.List[string]]::new() }
                $fine[$ci].Add($l)
            }
        }
    }
    Log 'Resuming from the saved map.'
} else {
    $state = [byte[]]::new($N)
    for ($i = 0; $i -lt $N; $i++) { $state[$i] = $used[$i] }
}
# Blocks on which the disk hung earlier (error 1117 in the log) are not split, and the zone after the last of them is bypassed.
# NOTE: this pattern must match the "Read failure at offset ..." messages written by the passes below.
if (-not $Scrape -and (Test-Path -LiteralPath $log)) {
    $lastHang = -1
    foreach ($m in (Select-String -LiteralPath $log -Pattern 'Read failure at offset (\d+) \(error 1117')) {
        $ci = [int][math]::Floor([long]$m.Matches[0].Groups[1].Value / $CH)
        if ($ci -lt $N -and ($state[$ci] -eq $S_BAD -or $state[$ci] -le $S_USED)) { $state[$ci] = $S_DEAD; $lastHang = $ci }
    }
    if ($lastHang -ge 0) {
        $k = 0
        for ($i = $lastHang + 1; $i -lt [math]::Min($lastHang + 1 + $HangSkip, $N); $i++) { if ($state[$i] -le $S_USED) { $state[$i] = $S_SKIP; $k++ } }
        Log "From the log: the disk hung on the block at offset $([long]$lastHang * $CH). Postponing the zone after it: $k blocks."
    }
}
$retry = @{}      # partially read block -> its list of unread ranges; only these are re-read
$retryOld = @{}   # the same for blocks already processed: needed for rollback when writing the image fails
if ($Scrape) {
    $only = $null
    if ($OnlyList) {
        $only = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($l in Get-Content -LiteralPath $OnlyList) { if ($l -match '^\d+$') { [void]$only.Add([int]$l) } }
    }
    $k = 0
    for ($i = 0; $i -lt $N; $i++) {
        if ($only -and -not $only.Contains($i)) { continue }
        if ($state[$i] -eq $S_DEAD) { $state[$i] = $S_HOLE; $k++ }
        elseif ($state[$i] -eq $S_PART -and $fine.ContainsKey($i)) { $retry[$i] = $fine[$i]; $k++ }
    }
    $SplitBudget = $ScrapeBudget; $HoleConsec = 1000000; $MaxConsec = 1000000
    Log "-Scrape mode: blocks to reprocess: $k$(if ($only) { " (from a list of $($only.Count) blocks)" }), error limit per block: $SplitBudget"
}

$pending = [System.Collections.Generic.List[long]]::new()   # changes since the last checkpoint: block*16 + old state
function Set-St([int]$i, [int]$new) { $pending.Add([long]$i * 16 + $state[$i]); $state[$i] = [byte]$new }

function Write-Atomic([string]$path, [scriptblock]$writer) {
    $t = "$path.tmp"
    & $writer $t
    # The file may be briefly locked by an antivirus or the indexer - retry, and do not fail if that does not help:
    # the in-memory map is correct and will be written at the next checkpoint.
    for ($try = 0; $try -lt 10; $try++) {
        try {
            if (Test-Path -LiteralPath $path) { [IO.File]::Replace($t, $path, [NullString]::Value) } else { [IO.File]::Move($t, $path) }
            return
        } catch { Start-Sleep -Milliseconds 300 }
    }
    Log "Could not update $path (file is busy), will try at the next checkpoint."
}
function Save-State {
    Write-Atomic $stateF { param($t) [IO.File]::WriteAllBytes($t, $state) }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# offset`tlength (bytes)`tbad = could not be read, untried = not attempted; these ranges are zero-filled in the image")
    foreach ($k in ($fine.Keys | Sort-Object)) { $lines.AddRange($fine[$k]) }
    Write-Atomic $badF { param($t) [IO.File]::WriteAllLines($t, $lines) }
}
function Revert-Pending {
    for ($j = $pending.Count - 1; $j -ge 0; $j--) {
        $v = $pending[$j]; $i = [int][math]::Floor($v / 16); $state[$i] = [byte]($v % 16)
        if ($state[$i] -ne $S_PART) { $fine.Remove($i) }
        elseif ($retryOld.ContainsKey($i)) { $fine[$i] = $retryOld[$i]; $retry[$i] = $retryOld[$i] }
    }
    $pending.Clear()
}

# --- destination ---
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir | Out-Null }
if (-not (Test-Path -LiteralPath $img)) {
    $free = [RawDisk]::FreeBytes($OutDir)
    if ($free -ge 0 -and $free -lt $Size + 10GB) { throw 'Not enough free space for the image.' }
}
$script:out = $null
function Open-Out {
    $script:out = [System.IO.FileStream]::new($img, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read, 1MB)
    if ($script:out.Length -ne $Size) { $script:out.SetLength($Size) }
}
function Write-Out([long]$off, [byte[]]$b, [int]$c) {
    try { $script:out.Position = $off; $script:out.Write($b, 0, $c) }
    catch { throw [OutputLostException]::new($_.Exception.Message) }
}
function Checkpoint {
    try { $script:out.Flush($true) } catch { throw [OutputLostException]::new($_.Exception.Message) }
    Save-State; $pending.Clear()
}

# --- reading ---
$script:h = $null; $script:lastErr = 0; $script:drops = 0; $script:hang = $false
# Opens the disk; waits up to 10 minutes. Returns $true if the disk was absent for some time.
function Open-Src {
    if ($script:h) { try { $script:h.Dispose() } catch {}; $script:h = $null }
    $waited = $false
    for ($i = 0; $i -lt 120; $i++) {
        $d = Find-Src
        if ($d) {
            $e = 0
            $path = if ($test) { $TestSrc } else { "\\.\PhysicalDrive$($d.Number)" }
            $hh = [RawDisk]::Open($path, [ref]$e)
            if ($hh) { $script:h = $hh; return $waited }
            Log "Could not open $path, error $e"
        } elseif (-not $waited) { Log 'Disk disappeared, waiting for it to reconnect...' }
        $waited = $true
        Start-Sleep -Seconds 5
    }
    throw 'Source disk unavailable for more than 10 minutes. The map is saved; run the script again after reconnecting the disk.'
}
# $true on success. Does not retry a disk error (CRC, I/O); after a USB disconnect tries once more.
function Read-At([long]$off, [byte[]]$b, [int]$cnt) {
    $script:hang = $false
    foreach ($r in $simBad) { if ($off -lt $r[0] + $r[1] -and $off + $cnt -gt $r[0]) { $script:lastErr = $r[2]; $script:hang = ($r[2] -eq 1117); return $false } }
    for ($t = 0; $t -lt 2; $t++) {
        $e = [RawDisk]::Read($script:h, $off, $b, $cnt)
        if ($e -eq 0) { return $true }
        $script:lastErr = $e
        if ($e -eq 23) { return $false }
        # 1117 (I/O error after a long wait) - the disk hung on a sector; usually it drops off USB right after
        if ($e -eq 1117) { $script:hang = $true; return $false }
        $gone = Open-Src
        if (-not $gone) { return $false }
        $script:hang = $true
        $script:drops++
        Log "Disk disconnected while reading offset $off (error $e), disconnects this run: $script:drops"
        if ($script:drops -ge $MaxDrops) { throw "The disk dropped off USB $MaxDrops times. Stopping: check power and cable, let the disk cool down and run again." }
        Start-Sleep -Seconds 3
    }
    return $false
}

$buf = [byte[]]::new($CH)
$script:tickN = 0; $script:tickT = [Diagnostics.Stopwatch]::StartNew(); $script:cpDone = $false
$script:phSw = $null; $script:phBytes = [long]0; $script:phRemain = 0; $script:phName = ''
function Start-Phase([string]$name, [int]$remain) {
    $script:phName = $name; $script:phRemain = $remain; $script:phBytes = 0
    $script:phSw = [Diagnostics.Stopwatch]::StartNew()
    Log "=== ${name}: blocks to process: $remain ($([math]::Round($remain * $CH / 1GB, 1)) GiB) ==="
}
function Tick([int]$i) {
    $script:phRemain--; $script:tickN++
    if ($script:tickN -lt 256 -and $script:tickT.Elapsed.TotalSeconds -lt 60) { return }
    $script:tickN = 0; $script:tickT.Restart()
    Checkpoint; $script:cpDone = $true
    $speed = $script:phBytes / 1MB / [math]::Max($script:phSw.Elapsed.TotalSeconds, 1)
    $eta = [TimeSpan]::FromSeconds([math]::Min(($script:phRemain * $CH / 1MB) / [math]::Max($speed, 0.01), 8640000))
    $c = [int[]]::new(8); foreach ($s in $state) { $c[$s]++ }
    Log ("{0}: position {1,7:N1} GiB  {2,5:N0} MiB/s  remaining {3:N1} GiB (~{4:d\.hh\:mm})  done {5:N1} GiB  bad blocks: {6}  postponed: {7}" -f `
        $script:phName, ($i * $CH / 1GB), $speed, ($script:phRemain * $CH / 1GB), $eta, ($c[$S_DONE] * $CH / 1GB), ($c[$S_BAD] + $c[$S_PART]), ($c[$S_SKIP] + $c[$S_HOLE] + $c[$S_DEAD]))
}
function Count-St([int]$cls, [int]$st) { $k = 0; for ($i = 0; $i -lt $N; $i++) { if ($state[$i] -eq $st -and $used[$i] -eq $cls) { $k++ } }; return $k }
function Chunk-Len([int]$i) { return [int][math]::Min([long]$CH, [long]($Size - [long]$i * $CH)) }

# Pass 1: forward, no retries, with a jump on an error or a slow read.
function Pass-Forward([int]$cls, [string]$title) {
    $todo = $cls   # S_FREE = 0 for free space, S_USED = 1 for used areas
    $rem = Count-St $cls $todo
    if ($rem -eq 0) { return }
    Start-Phase "$title, forward pass" $rem
    $skip = $SkipInit; $skipUntil = -1; $consec = 0; $hangSkip = $HangSkip
    $crawl = 0; $fast = 0; $crawlSkip = $SkipInit
    for ($i = 0; $i -lt $N; $i++) {
        if ($state[$i] -ne $todo -or $used[$i] -ne $cls) { continue }
        if ($i -lt $skipUntil) { Set-St $i $S_SKIP; Tick $i; continue }
        $cnt = Chunk-Len $i; $off = [long]$i * $CH
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $ok = Read-At $off $buf $cnt
        $sec = $sw.Elapsed.TotalSeconds
        if ($ok) {
            Write-Out $off $buf $cnt; Set-St $i $S_DONE; $script:phBytes += $cnt; $consec = 0
            if ($sec -gt $SlowSec) {
                Log ("Slow read at offset {0} ({1:N0} s), postponing the next {2} MiB" -f $off, $sec, ($SkipInit * $CH / 1MB))
                $skipUntil = $i + 1 + $SkipInit; $fast = 0
            } elseif ($sec -gt $CrawlSec) {
                # The disk reads, but with internal retries (below ~4 MiB/s). Two such blocks in a row - leave the zone.
                $crawl++; $fast = 0
                if ($crawl -ge 2) {
                    Log ("Slow zone at offset {0} ({1:N1} s per block), postponing the next {2} MiB" -f $off, $sec, ($crawlSkip * $CH / 1MB))
                    $skipUntil = $i + 1 + $crawlSkip
                    $crawlSkip = [math]::Min($crawlSkip * 2, $SkipMax); $crawl = 0
                }
            } else {
                $skip = $SkipInit; $crawl = 0; $fast++
                if ($fast -ge 8) { $crawlSkip = $SkipInit }
            }
        } else {
            $consec++
            if ($script:hang -and -not $Scrape) {
                # The disk hung: leave the block alone until -Scrape and move far away from this zone.
                Set-St $i $S_DEAD
                $skip = [math]::Max($skip, $hangSkip)
                $hangSkip = [math]::Min($hangSkip * 2, $HangSkipMax)
            } else { Set-St $i $S_BAD }
            Log ("Read failure at offset {0} (error {1}, {2:N0} s), postponing the next {3} MiB" -f $off, $script:lastErr, $sec, ($skip * $CH / 1MB))
            $skipUntil = $i + 1 + $skip
            $skip = [math]::Min($skip * 2, [math]::Max($SkipMax, $skip))
            if ($consec -ge $MaxConsec) { throw "Consecutive errors: $consec, even after jumps. Stopping: let the disk cool down and run again (or with -Scrape to read no matter what)." }
        }
        Tick $i
    }
    Checkpoint
}
# Pass 1b: what was postponed is read forward once more. Needed because after any pause (checkpoint, jump)
# the disk reads the first blocks slowly, and the first pass mistook that for a slow zone. Here the first blocks
# after a pause do not count; a range is abandoned only on a failure or on consistently slow reading.
function Pass-Retry([int]$cls, [string]$title) {
    $rem = Count-St $cls $S_SKIP
    if ($rem -eq 0) { return }
    Start-Phase "$title, postponed forward" $rem
    $holeMode = $false; $crawl = 0; $warm = 0; $prev = -2
    for ($i = 0; $i -lt $N; $i++) {
        if ($used[$i] -ne $cls) { continue }
        if ($state[$i] -ne $S_SKIP) { $holeMode = $false; continue }
        # The rest of a difficult range stays postponed: the next pass will enter it from the end.
        if ($holeMode) { continue }
        if ($i -ne $prev + 1 -or $script:cpDone) { $warm = 4; $crawl = 0; $script:cpDone = $false }
        $prev = $i
        $cnt = Chunk-Len $i; $off = [long]$i * $CH
        $sw = [Diagnostics.Stopwatch]::StartNew()
        if (Read-At $off $buf $cnt) {
            Write-Out $off $buf $cnt; Set-St $i $S_DONE; $script:phBytes += $cnt
            if ($warm -gt 0) { $warm-- }
            elseif ($sw.Elapsed.TotalSeconds -gt $CrawlSec) {
                $crawl++
                if ($crawl -ge 8) { $holeMode = $true; $crawl = 0; Log "Consistently slow reading at offset $off, the rest of the range is left for the next stage" }
            } else { $crawl = 0 }
        }
        else { Set-St $i $(if ($script:hang -and -not $Scrape) { $S_DEAD } else { $S_BAD }); $holeMode = $true; Log "Read failure at offset $off (error $script:lastErr) during the forward retry" }
        Tick $i
    }
    Checkpoint
}
# Pass 2: what was postponed is read from the end towards the start until the first error; the rest is marked as a "hole".
function Pass-Reverse([int]$cls, [string]$title) {
    $rem = Count-St $cls $S_SKIP
    if ($rem -eq 0) { return }
    Start-Phase "$title, postponed from the end" $rem
    $holeMode = $false; $crawl = 0
    for ($i = $N - 1; $i -ge 0; $i--) {
        if ($used[$i] -ne $cls) { continue }
        if ($state[$i] -ne $S_SKIP) { $holeMode = $false; continue }
        if ($holeMode) { Set-St $i $S_HOLE; Tick $i; continue }
        $cnt = Chunk-Len $i; $off = [long]$i * $CH
        $sw = [Diagnostics.Stopwatch]::StartNew()
        if (Read-At $off $buf $cnt) {
            Write-Out $off $buf $cnt; Set-St $i $S_DONE; $script:phBytes += $cnt
            # Slow zone: the rest of the range is left for the very end (the "between errors" pass).
            if ($sw.Elapsed.TotalSeconds -gt $CrawlSec) { $crawl++; if ($crawl -ge 3) { $holeMode = $true; $crawl = 0 } } else { $crawl = 0 }
        }
        else { Set-St $i $(if ($script:hang -and -not $Scrape) { $S_DEAD } else { $S_BAD }); $holeMode = $true; Log "Read failure at offset $off (error $script:lastErr) while reading from the end" }
        Tick $i
    }
    Checkpoint
}
# Pass 3: "holes" between two errors, once each. Many consecutive errors - the zone is declared dead.
function Pass-Holes([int]$cls, [string]$title) {
    $rem = Count-St $cls $S_HOLE
    if ($rem -eq 0) { return }
    Start-Phase "$title, ranges between errors" $rem
    $consec = 0; $dead = $false
    for ($i = 0; $i -lt $N; $i++) {
        if ($used[$i] -ne $cls) { continue }
        if ($state[$i] -ne $S_HOLE) { $consec = 0; $dead = $false; continue }
        if ($dead) { Set-St $i $S_DEAD; Tick $i; continue }
        $cnt = Chunk-Len $i; $off = [long]$i * $CH
        if (Read-At $off $buf $cnt) { Write-Out $off $buf $cnt; Set-St $i $S_DONE; $script:phBytes += $cnt; $consec = 0 }
        else {
            $consec++
            if ($script:hang -and -not $Scrape) { Set-St $i $S_DEAD; $consec = $HoleConsec } else { Set-St $i $S_BAD }
            if ($consec -ge $HoleConsec) { $dead = $true; Log "Consecutive errors: $consec near offset $off - the rest of the range is left untried (read it with -Scrape)" }
        }
        Tick $i
    }
    Checkpoint
}
# Pass 4: bad blocks are split into 64 KiB pieces, then into 4 KiB pieces.
function Pass-Split([int]$cls, [string]$title) {
    $rem = 0
    for ($i = 0; $i -lt $N; $i++) { if ($used[$i] -eq $cls -and ($state[$i] -eq $S_BAD -or ($state[$i] -eq $S_PART -and $retry.ContainsKey($i)))) { $rem++ } }
    if ($rem -eq 0) { return }
    Start-Phase "$title, splitting bad blocks" $rem
    for ($i = 0; $i -lt $N; $i++) {
        if ($used[$i] -ne $cls) { continue }
        $isRetry = $state[$i] -eq $S_PART -and $retry.ContainsKey($i)
        if ($state[$i] -ne $S_BAD -and -not $isRetry) { continue }
        # A block inside a solid bad zone (both neighbours are bad too) is not split: that is hours of useless attempts.
        if (-not $Scrape -and $i -gt 0 -and $i -lt $N - 1 -and $used[$i - 1] -eq $cls -and $used[$i + 1] -eq $cls -and
            $state[$i - 1] -in $S_BAD, $S_DEAD, $S_PART -and $state[$i + 1] -in $S_BAD, $S_DEAD, $S_PART) {
            Set-St $i $S_DEAD; Tick $i; continue
        }
        $base = [long]$i * $CH; $end = $base + (Chunk-Len $i)
        $r =[System.Collections.Generic.List[string]]::new(); $fails = 0
        # What to read: the whole block or (on a retry) only the ranges not read last time.
        $todo = [System.Collections.Generic.List[object]]::new()
        if ($isRetry) { foreach ($l in $retry[$i]) { $q = $l.Split("`t"); $todo.Add(@([long]$q[0], ([long]$q[0] + [long]$q[1]), $q[2])) } }
        else { $todo.Add(@($base, $end, 'untried')) }
        $stop = $false
        foreach ($td in $todo) {
            $ra = [long]$td[0]; $rb = [long]$td[1]
            if ($stop) { $r.Add("$ra`t$($rb - $ra)`t$($td[2])"); continue }
            $c = 0
            for ($o = $ra; $o -lt $rb; $o += $c) {
                if ($fails -ge $SplitBudget) { $r.Add("$o`t$($rb - $o)`tuntried"); $stop = $true; break }
                $c = [int][math]::Min([long](64KB - ($o % 64KB)), [long]($rb - $o))
                if (Read-At $o $buf $c) { Write-Out $o $buf $c; $script:phBytes += $c; continue }
                if ($script:hang -and -not $Scrape) { $r.Add("$o`t$($rb - $o)`tuntried"); $stop = $true; break }
                $fails++
                if ($c -le 4KB) { $r.Add("$o`t$c`tbad"); continue }
                for ($o2 = $o; $o2 -lt $o + $c; $o2 += 4KB) {
                    if ($fails -ge $SplitBudget) { $r.Add("$o2`t$($o + $c - $o2)`tuntried"); break }
                    $c2 = [int][math]::Min([long]4KB, [long]($o + $c - $o2))
                    if (Read-At $o2 $buf $c2) { Write-Out $o2 $buf $c2; $script:phBytes += $c2 }
                    else {
                        $fails++; $r.Add("$o2`t$c2`tbad")
                        if ($script:hang -and -not $Scrape) { $fails = $SplitBudget }
                    }
                }
            }
        }
        if ($r.Count -eq 0) { Set-St $i $S_DONE; $fine.Remove($i) } else { Set-St $i $S_PART; $fine[$i] = $r }
        if ($isRetry) { $retryOld[$i] = $retry[$i]; $retry.Remove($i) }
        Log "Block at offset $base split: read errors $fails, unreadable ranges $($r.Count)"
        Tick $i
    }
    Checkpoint
}
function Run-Class([int]$cls, [string]$title) {
    Pass-Forward $cls $title
    Pass-Retry   $cls $title
    Pass-Reverse $cls $title
    Pass-Holes   $cls $title
    Pass-Split   $cls $title
}

[RawDisk]::KeepAwake($true)
Open-Out
[void](Open-Src)
$completed = $false
try {
    while ($true) {
        try {
            Run-Class 1 'Used areas'
            if (-not $SkipFree) { Run-Class 0 'Free space' }
            break
        } catch [OutputLostException] {
            Log "Image write failure (network/NAS): $($_.Exception.Message). Rolling back the last blocks and waiting for the destination..."
            Revert-Pending; Save-State
            try { $script:out.Dispose() } catch {}
            $script:out = $null
            while (-not $script:out) {
                Start-Sleep -Seconds 15
                try { Open-Out } catch { $script:out = $null; Log "Destination still unavailable: $($_.Exception.Message)" }
            }
            Log 'Destination is available again, continuing.'
        }
    }
    $completed = $true
}
finally {
    if ($script:out) {
        try { $script:out.Flush($true); $pending.Clear() } catch { Revert-Pending }
        try { $script:out.Dispose() } catch {}
    } else { Revert-Pending }
    Save-State
    if ($script:h) { $script:h.Dispose() }
    [RawDisk]::KeepAwake($false)
}

# --- summary ---
$unreadUsed = [long]0; $unreadFree = [long]0
for ($i = 0; $i -lt $N; $i++) {
    $s = $state[$i]; $lost = [long]0
    if ($s -eq $S_PART) { foreach ($l in $fine[$i]) { $lost += [long]($l.Split("`t")[1]) } }
    elseif ($s -ne $S_DONE -and -not ($s -eq $S_FREE -and $SkipFree)) { $lost = Chunk-Len $i }
    if ($used[$i] -eq 1) { $unreadUsed += $lost } else { $unreadFree += $lost }
}
Log ("DONE. Image: {0}. Unread in used areas: {1:N0} bytes, in free space: {2:N0} bytes. List: {3}" -f $img, $unreadUsed, $unreadFree, $badF)
if ($completed) {
    foreach ($f in $stateF, $usedF, $log, $badF) { try { Copy-Item -LiteralPath $f -Destination $OutDir -Force } catch { Log "Could not copy $f to the output folder: $($_.Exception.Message)" } }
}
