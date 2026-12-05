<#
finish-system-disk.ps1 - finishes a disk after a Windows 7 (BIOS/MBR) system image has been restored to it.

Steps:
  1. chkdsk /F on the system partition.
  2. Boot loader: marks the system partition active and creates the BCD store with bcdboot
     (falls back to building the store manually with bcdedit). An existing working store is left alone.
  3. Creates an NTFS data partition in the remaining free space (skipped if one already exists).

Requirements: Windows, PowerShell 7, elevated (Run as administrator) session.
The disk must be attached over USB (BusType USB) and is selected by serial number, model and,
optionally, size. The script stops if the system partition is not found, has letter C:,
is not NTFS or does not contain \Windows\System32\winload.exe.

Parameters:
  -Serial                 Serial number of the disk as reported by Get-Disk (mandatory).
  -Model                  Model string that the disk's FriendlyName must contain (mandatory).
  -MinSize, -MaxSize      Optional: disk size must be strictly between these values (bytes); checked only if given.
  -SysMinSize, -SysMaxSize  System partition size must be strictly between these values (default 100GB..125GB).
  -DataMinSize            A partition larger than this counts as an existing data partition (default 500GB).
  -DataLabel              Volume label for the new data partition (default 'Data').
  -Locale                 Locale written to the BCD entries in the manual fallback (default en-US).
  -Report                 Report file (default: finish-system-disk.txt next to the script); overwritten on each run.

Example (128 GB system image restored to a new 1 TB SSD in a USB adapter):
  pwsh -File .\finish-system-disk.ps1 -Serial 'ABC123456789' -Model 'MySSD1TB' -MinSize 900GB -MaxSize 1100GB

The report always ends with '=== DONE ==='; failures are reported as 'ERROR: ...'.
#>
param(
    # Some USB-SATA bridges report the bridge's own serial number for every disk plugged into them,
    # which is why the model (and optionally the size) is checked in addition to the serial number.
    [Parameter(Mandatory)][string]$Serial,
    [Parameter(Mandatory)][string]$Model,
    [long]$MinSize = 0,             # 0 = do not check
    [long]$MaxSize = 0,             # 0 = do not check
    [long]$SysMinSize = 100GB,
    [long]$SysMaxSize = 125GB,
    [long]$DataMinSize = 500GB,
    [string]$DataLabel = 'Data',
    [string]$Locale = 'en-US',
    [string]$Report = (Join-Path $PSScriptRoot 'finish-system-disk.txt')
)
$ErrorActionPreference = 'Continue'
Set-Content -LiteralPath $Report -Value "Finishing the system disk  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -Encoding utf8
function Out($m) { $m | Out-String -Width 220 | ForEach-Object { $_.TrimEnd() } | Tee-Object -FilePath $Report -Append | Write-Host }
function Clean($lines) { $lines | Where-Object { "$_".Trim() -and "$_" -notmatch 'Stage:.*Total:|^\s*Progress' } }
try {
    $disk = @(Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $Serial -and $_.FriendlyName -match [regex]::Escape($Model) -and ($MinSize -le 0 -or $_.Size -gt $MinSize) -and ($MaxSize -le 0 -or $_.Size -lt $MaxSize) -and $_.BusType -eq 'USB' })
    if ($disk.Count -ne 1) { Out 'Disk not found.'; return }
    $n = $disk[0].Number
    if ($disk[0].IsOffline)  { Set-Disk -Number $n -IsOffline $false }
    if ($disk[0].IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false }
    $part = @(Get-Partition -DiskNumber $n | Where-Object { $_.Size -gt $SysMinSize -and $_.Size -lt $SysMaxSize })
    if ($part.Count -ne 1) { Out "System partition not found (partitions of a suitable size: $($part.Count))."; return }
    $part = $part[0]
    if (-not $part.DriveLetter) { $part | Add-PartitionAccessPath -AssignDriveLetter; Start-Sleep 3; $part = Get-Partition -DiskNumber $n -PartitionNumber $part.PartitionNumber }
    $letter = $part.DriveLetter; $L = "${letter}:"
    $vol = Get-Volume -DriveLetter $letter
    if (-not $letter -or $letter -eq 'C' -or $vol.FileSystem -ne 'NTFS' -or -not (Test-Path "$L\Windows\System32\winload.exe")) { Out "Unexpected volume '$L' ($($vol.FileSystem), '$($vol.FileSystemLabel)') - stopping."; return }
    Out "Disk $n, system partition $($part.PartitionNumber), volume $L, label '$($vol.FileSystemLabel)'"

    Out "`n=== 1. CHKDSK /F ==="
    Out (Clean ('N' | & chkdsk.exe $L /F /X 2>&1))
    Out "Exit code: $LASTEXITCODE  (0 = no errors, 1 = errors fixed, 2/3 = not fixed)"
    Out (& fsutil.exe dirty query $L)

    Out "`n=== 2. Boot loader ==="
    Set-Partition -DiskNumber $n -PartitionNumber $part.PartitionNumber -IsActive $true
    $store = "$L\Boot\BCD"
    function Remove-Store { Get-ChildItem "$L\Boot" -Force -Filter 'BCD*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
    function Test-Store { if (-not (Test-Path $store)) { return $false }; $o = & bcdedit.exe /store $store /enum all 2>&1 | Out-String; return ($LASTEXITCODE -eq 0) -and ($o -match 'winload') }
    if (Test-Store) { Out 'The BCD store already exists and contains a Windows entry - leaving it untouched.' }
    else {
        Remove-Store
        Out (& bcdboot.exe "$L\Windows" /s $L /f BIOS 2>&1); Out "bcdboot exit code: $LASTEXITCODE"
        if (-not (Test-Store)) {
            Out 'bcdboot failed, creating the store manually.'
            Remove-Store
            if (-not (Test-Path "$L\Boot")) { New-Item -ItemType Directory "$L\Boot" | Out-Null }
            function B { $o = & bcdedit.exe /store $store @args 2>&1 | Out-String; Out ("bcdedit " + ($args -join ' ') + "  ->  " + $o.Trim()); return $o }
            $null = & bcdedit.exe /createstore $store 2>&1 | ForEach-Object { Out $_ }
            $null = B /create '{bootmgr}' /d 'Windows Boot Manager'
            $null = B /set '{bootmgr}' device "partition=$L"
            $null = B /set '{bootmgr}' locale $Locale
            $null = B /set '{bootmgr}' timeout 10
            $o = B /create /d 'Windows 7' /application osloader
            if ($o -match '\{[0-9a-fA-F-]{36}\}') {
                $g = $Matches[0]
                $null = B /set $g device "partition=$L"
                $null = B /set $g path '\Windows\system32\winload.exe'
                $null = B /set $g locale $Locale
                $null = B /set $g osdevice "partition=$L"
                $null = B /set $g systemroot '\Windows'
                $null = B /set $g nx OptIn
                $null = B /set $g bootmenupolicy Legacy
                $null = B /displayorder $g /addlast
                $null = B /default $g
            } else { Out 'Failed to create the OS loader entry.' }
        }
    }
    if (-not (Test-Path "$L\bootmgr") -and (Test-Path "$L\Windows\Boot\PCAT\bootmgr")) { Copy-Item "$L\Windows\Boot\PCAT\bootmgr" "$L\bootmgr" -Force; Out 'bootmgr copied from Windows\Boot\PCAT.' }
    Out ("The store is readable and contains a Windows entry: " + (Test-Store))
    Out (& bcdedit.exe /store $store /enum all 2>&1)
    Out (Get-Item "$L\bootmgr" -Force -ErrorAction SilentlyContinue | Select-Object FullName, Length | Format-Table -AutoSize)
    Out ("Partition is active: " + (Get-Partition -DiskNumber $n -PartitionNumber $part.PartitionNumber).IsActive)

    Out "`n=== 3. Data partition ==="
    $data = @(Get-Partition -DiskNumber $n | Where-Object { $_.Size -gt $DataMinSize })
    if ($data.Count -eq 0) {
        $p = New-Partition -DiskNumber $n -UseMaximumSize -AssignDriveLetter
        Start-Sleep 3
        $null = Format-Volume -Partition $p -FileSystem NTFS -NewFileSystemLabel $DataLabel -Confirm:$false
        Out "Created partition $($p.PartitionNumber), letter $($p.DriveLetter):"
    } else { Out "The data partition already exists: $($data[0].DriveLetter):" }
    Out (Get-Partition -DiskNumber $n | Select-Object PartitionNumber, DriveLetter, Offset, Size, IsActive, Type | Format-Table -AutoSize)
    Out (Get-Partition -DiskNumber $n | Where-Object DriveLetter | ForEach-Object { Get-Volume -DriveLetter $_.DriveLetter } | Select-Object DriveLetter, FileSystemLabel, FileSystem, Size, SizeRemaining, HealthStatus | Format-Table -AutoSize)
}
catch { Out "ERROR: $($_.Exception.Message)" }
finally { Out "`n=== DONE ===" }
