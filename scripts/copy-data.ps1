<#
copy-data.ps1 - copies data from a mounted disk image to a new data partition with robocopy,
preserving ACLs, owners and timestamps. The source is only read.

Requirements: Windows, PowerShell 7, elevated (Run as administrator) session
(robocopy /B backup mode and /COPYALL need it).

Parameters:
  -Src          Source root with a trailing backslash, e.g. 'F:\' (mandatory).
  -Dst          Destination root with a trailing backslash, e.g. 'E:\' (mandatory).
  -SrcLabel     Optional: expected volume label of the source; the copy is refused if it differs.
  -DstLabel     Optional: expected volume label of the destination; the copy is refused if it differs.
  -RequirePath  Optional: path relative to -Src that must exist (a sanity check that the right volume is mounted).
  -ExcludeDir   Optional: folders to skip, relative to -Src. '$RECYCLE.BIN' and
                'System Volume Information' are always excluded, as is the file pagefile.sys.
  -Log          robocopy log (default: copy-data.log next to the script).
  -DoneFile     Completion marker file (default: copy-data.done.txt next to the script).
                It is deleted at start and written at the end with 'DONE robocopy exit code N'
                or 'REFUSED: ...'.

Example:
  pwsh -File .\copy-data.ps1 -Src 'F:\' -Dst 'E:\' -SrcLabel 'OldDisk' -DstLabel 'Data' -ExcludeDir 'Video','Temp'
#>
param(
    [Parameter(Mandatory)][string]$Src,
    [Parameter(Mandatory)][string]$Dst,
    [string]$SrcLabel,
    [string]$DstLabel,
    [string]$RequirePath,
    [string[]]$ExcludeDir = @(),
    [string]$Log = (Join-Path $PSScriptRoot 'copy-data.log'),
    [string]$DoneFile = (Join-Path $PSScriptRoot 'copy-data.done.txt')
)
$done = $DoneFile
Remove-Item -LiteralPath $done -ErrorAction SilentlyContinue
# a disk mounted by OSFMount in Logical Drive Emulation mode is not visible through Get-Volume, so the labels are read through DriveInfo
$sl = try { [IO.DriveInfo]::new($Src).VolumeLabel } catch { '?' }; $dl = try { [IO.DriveInfo]::new($Dst).VolumeLabel } catch { '?' }
if (($SrcLabel -and $sl -ne $SrcLabel) -or ($DstLabel -and $dl -ne $DstLabel) -or ($RequirePath -and -not (Test-Path -LiteralPath (Join-Path $Src $RequirePath)))) { "REFUSED: unexpected volumes ($sl -> $dl)" | Set-Content $done; return }
$xd = @($ExcludeDir | Where-Object { $_ } | ForEach-Object { Join-Path $Src $_ }) + @((Join-Path $Src '$RECYCLE.BIN'), (Join-Path $Src 'System Volume Information'))
robocopy $Src $Dst /E /COPYALL /DCOPY:DAT /B /XJ /XD $xd /XF pagefile.sys /R:1 /W:1 /A-:SH /MT:8 /NP /NFL /NDL "/UNILOG:$Log"
"DONE robocopy exit code $LASTEXITCODE  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Set-Content $done
attrib -s -h $Dst 2>$null
