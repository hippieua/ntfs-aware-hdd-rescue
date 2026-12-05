<#
retry-sectors.ps1 - repeated attempts to read individual 4 KB sectors, approaching them with the head
from different directions.

The source disk is only read. Every sector that reads successfully is written into the image and removed
from the list of unread ranges (<Name>.bad.txt); blocks that become complete are marked as read in
<Name>.map.bin. The state files are the ones produced by image-hdd.ps1.

Requirements: Windows, PowerShell 7, run as administrator (raw access to \\.\PhysicalDriveN).
Run it only while image-hdd.ps1 is not running and the image is not mounted (e.g. in OSFMount).

Usage:
    pwsh -File retry-sectors.ps1 -Serial <SERIAL> -Size 2000398934016 -OutDir \\nas\share\images -Name disk
    pwsh -File retry-sectors.ps1 -Serial <SERIAL> -Size 2000398934016 -List .\disk.retry-sectors.txt -Rounds 40
#>
param(
    [string]$List,                      # lines "offset<TAB>length"; default: <StateDir>\<Name>.retry-sectors.txt
    [int]   $Rounds   = 25,
    [string]$Serial,                    # serial number of the source disk (required unless -TestSrc is used)
    [long]  $Size,                      # exact size of the source disk in bytes (required unless -TestSrc is used)
    [string]$OutDir   = (Join-Path $PSScriptRoot 'image'),  # folder with the image, e.g. \\nas\share\images
    [string]$StateDir = $PSScriptRoot,  # folder with the state files (.map.bin, .bad.txt, .log)
    [string]$Name     = 'disk',
    # Only for checking the logic: a file instead of the disk and the probability of a simulated read failure for a listed sector
    [string]$TestSrc,
    [double]$TestFail = 0.7
)
$ErrorActionPreference = 'Stop'
if (-not $TestSrc -and (-not $Serial -or $Size -le 0)) { throw 'Parameters -Serial and -Size are required (unless -TestSrc is used).' }
if (-not $List) { $List = Join-Path $StateDir "$Name.retry-sectors.txt" }
$CH = 4MB; $SEC = 4096
$img = Join-Path $OutDir "$Name.img"; $mapF = Join-Path $StateDir "$Name.map.bin"; $badF = Join-Path $StateDir "$Name.bad.txt"; $log = Join-Path $StateDir "$Name.log"
function Log($m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m; Write-Host $line
    for ($t = 0; $t -lt 20; $t++) { try { Add-Content -LiteralPath $log -Value $line -Encoding utf8 -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 250 } }
}
try {
    Add-Type -Namespace W32 -Name Con -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);'
    $hc = [W32.Con]::GetStdHandle(-10); [uint32]$cm = 0
    if ([W32.Con]::GetConsoleMode($hc, [ref]$cm)) { [void][W32.Con]::SetConsoleMode($hc, [uint32](($cm -band [uint32]4294967231) -bor [uint32]128)) }
} catch {}
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class RawRd {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle h, long dist, out long newPos, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, byte[] buf, uint n, out uint read, IntPtr ov);
    [DllImport("kernel32.dll")]
    static extern uint SetThreadExecutionState(uint flags);
    public static SafeFileHandle Open(string path, out int err) {
        SafeFileHandle h = CreateFileW(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
        err = h.IsInvalid ? Marshal.GetLastWin32Error() : 0;
        return h.IsInvalid ? null : h;
    }
    public static int Read(SafeFileHandle h, long offset, byte[] buf, int count) {
        long np;
        if (!SetFilePointerEx(h, offset, out np, 0u)) return Marshal.GetLastWin32Error();
        uint got;
        if (!ReadFile(h, buf, (uint)count, out got, IntPtr.Zero)) { int e = Marshal.GetLastWin32Error(); return e == 0 ? -2 : e; }
        return got == (uint)count ? 0 : -1;
    }
    public static void KeepAwake(bool on) { SetThreadExecutionState(on ? 0x80000001u : 0x80000000u); }
}
'@
$test = [bool]$TestSrc
if ($test) { $Size = (Get-Item -LiteralPath $TestSrc).Length }
$rnd = [Random]::new(7)
function Find-Path {
    if ($test) { return $TestSrc }
    $d = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $Serial -and $_.Size -eq $Size -and $_.BusType -eq 'USB' }
    if (@($d).Count -eq 1) { return "\\.\PhysicalDrive$($d.Number)" }
    return $null
}
$script:h = $null
function Open-Src {
    if ($script:h) { try { $script:h.Dispose() } catch {}; $script:h = $null }
    for ($i = 0; $i -lt 120; $i++) {
        $p = Find-Path
        if ($p) { $e = 0; $hh = [RawRd]::Open($p, [ref]$e); if ($hh) { $script:h = $hh; return $true } }
        if ($i -eq 0) { Log 'Disk is unavailable, waiting for it to reconnect (up to 10 minutes)...' }
        Start-Sleep -Seconds 5
    }
    return $false
}

# --- what to read ---
$map = [IO.File]::ReadAllBytes($mapF)
$todo = [System.Collections.Generic.List[long]]::new()
foreach ($l in Get-Content -LiteralPath $List) {
    if ($l -notmatch '^(\d+)\t(\d+)') { continue }
    $a = [long]$Matches[1]; $b = $a + [long]$Matches[2]
    for ($o = $a - ($a % $SEC); $o -lt $b; $o += $SEC) {
        if ($map[[int][math]::Floor($o / $CH)] -ne 6) { Log "Sector $o is in a block that is not marked as partially read - skipping"; continue }
        if (-not $todo.Contains($o)) { $todo.Add($o) }
    }
}
if ($todo.Count -eq 0) { Log 'No sectors to read.'; return }
$done = [System.Collections.Generic.HashSet[long]]::new()

# The file may be briefly locked by an antivirus or the indexer: retry, and do not fail if that does not help -
# the data read is already in the image, the list will be updated on the next round.
function Swap-File([string]$tmp, [string]$path) {
    for ($t = 0; $t -lt 40; $t++) {
        try { [IO.File]::Replace($tmp, $path, [NullString]::Value); return } catch { Start-Sleep -Milliseconds 500 }
    }
    Log "Could not update $path (file is busy), will try again on the next round."
}
# Removes the sectors that were read from the list of unread ranges and marks fully read blocks in the map.
function Save-Progress {
    $out = [System.Collections.Generic.List[string]]::new(); $left = @{}
    foreach ($l in Get-Content -LiteralPath $badF) {
        if ($l -notmatch '^(\d+)\t(\d+)\t(bad|untried)$') { $out.Add($l); continue }
        $a = [long]$Matches[1]; $b = $a + [long]$Matches[2]; $k = $Matches[3]; $ci = [int][math]::Floor($a / $CH)
        $s = [long]-1
        for ($o = $a; $o -lt $b; $o += $SEC) {
            if ($done.Contains($o)) { if ($s -ge 0) { $out.Add("$s`t$($o - $s)`t$k"); $left[$ci] = 1; $s = -1 } }
            elseif ($s -lt 0) { $s = $o }
        }
        if ($s -ge 0) { $out.Add("$s`t$($b - $s)`t$k"); $left[$ci] = 1 }
    }
    $m = [IO.File]::ReadAllBytes($mapF); $freed = 0
    foreach ($o in $done) { $ci = [int][math]::Floor($o / $CH); if ($m[$ci] -eq 6 -and -not $left.ContainsKey($ci)) { $m[$ci] = 2; $freed++ } }
    [IO.File]::WriteAllLines("$badF.tmp", $out); Swap-File "$badF.tmp" $badF
    [IO.File]::WriteAllBytes("$mapF.tmp", $m);  Swap-File "$mapF.tmp" $mapF
    return $freed
}

[RawRd]::KeepAwake($true)
$outS = [System.IO.FileStream]::new($img, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
if (-not (Open-Src)) { throw 'Source disk is unavailable.' }
$buf = [byte[]]::new($SEC); $pre = [byte[]]::new(64KB)
$modes = 'no approach', 'approach from the start of the disk', 'approach from the end of the disk', 'run-up over the neighbouring sectors'
Log "=== Targeted sector read: $($todo.Count) sectors, rounds: $Rounds ==="
$abort = $false
try {
    for ($r = 1; $r -le $Rounds -and -not $abort; $r++) {
        $left = @($todo | Where-Object { -not $done.Contains($_) })
        if ($left.Count -eq 0) { break }
        if ($r % 2 -eq 0) { [array]::Reverse($left) }
        # a single read without an approach never helped, while the "run-up" helped most often - it runs every other round
        $mode = (3, 1, 3, 2)[$r % 4]; $got = 0
        foreach ($o in $left) {
            # bring the head in from the other side: the result of this read does not matter
            if ($mode -eq 1 -and $o -ge 128MB)          { [void][RawRd]::Read($script:h, $o - 128MB, $buf, $SEC) }
            elseif ($mode -eq 2 -and $o + 129MB -lt $Size) { [void][RawRd]::Read($script:h, $o + 128MB, $buf, $SEC) }
            elseif ($mode -eq 3 -and $o -ge 64KB)        { [void][RawRd]::Read($script:h, $o - 64KB, $pre, 64KB) }
            $e = if ($test -and $rnd.NextDouble() -lt $TestFail) { 23 } else { [RawRd]::Read($script:h, $o, $buf, $SEC) }
            if ($e -eq 0) {
                $outS.Position = $o; $outS.Write($buf, 0, $SEC); [void]$done.Add($o); $got++
                Log "  sector $o read (round $r, $($modes[$mode]))"
            } elseif ($e -notin 23, 483, 1117) {
                Log "  error $e at sector $o - looks like the disk has dropped off"
                if (-not (Open-Src)) { Log 'The disk did not come back within 10 minutes, stopping.'; $abort = $true; break }
            }
        }
        $outS.Flush($true)
        $freed = Save-Progress
        Log ("Round {0} ({1}): read {2}, remaining {3}, blocks completed: {4}" -f $r, $modes[$mode], $got, ($todo.Count - $done.Count), $freed)
    }
}
finally {
    try { $outS.Flush($true) } catch {}; $outS.Dispose()
    [void](Save-Progress)
    if ($script:h) { $script:h.Dispose() }
    [RawRd]::KeepAwake($false)
}
Log "TARGETED READ FINISHED: read $($done.Count) of $($todo.Count) sectors."
if (-not $test) { foreach ($f in $mapF, $badF, $log) { try { Copy-Item -LiteralPath $f -Destination $OutDir -Force } catch {} } }
