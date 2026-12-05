<#
find-dups.ps1 - finds duplicate files (same size and same SHA-256) under a folder.
It deletes nothing; it only writes a list.

Requirements: Windows, PowerShell 7. Elevation is not required, but files the current
user cannot read are skipped (run elevated to cover them).

Parameters:
  -Root  Folder to scan recursively (mandatory).
  -Out   Tab-separated report: Hash, Size, Time, Path (default: duplicates.tsv next to the script).

Example:
  pwsh -File .\find-dups.ps1 -Root 'D:\Downloads' -Out '.\downloads-dups.tsv'

The last line of output is 'SEARCH COMPLETE'.
#>
param(
    [Parameter(Mandatory)][string]$Root,
    [string]$Out = (Join-Path $PSScriptRoot 'duplicates.tsv')
)
$errs = @()
$files = Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue -ErrorVariable errs
"Files: $($files.Count), access errors: $($errs.Count)"
$cand = $files | Where-Object Length -gt 0 | Group-Object Length | Where-Object Count -gt 1
"Groups with the same size: $($cand.Count), GiB to hash: {0:N1}" -f ((($cand | ForEach-Object { $_.Group } | Measure-Object Length -Sum).Sum) / 1GB)
$rows = foreach ($g in $cand) {
    $g.Group | ForEach-Object {
        $h = try { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256 -ErrorAction Stop).Hash } catch { $null }
        if ($h) { [pscustomobject]@{ Hash = $h; Size = $_.Length; Time = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); Path = $_.FullName } }
    } | Group-Object Hash | Where-Object Count -gt 1 | ForEach-Object { $_.Group }
}
$rows | Sort-Object @{e='Size';Descending=$true}, Hash, Path | Export-Csv -LiteralPath $Out -Delimiter "`t" -NoTypeInformation -Encoding utf8
$grp = $rows | Group-Object Hash
$waste = ($grp | ForEach-Object { $_.Group[0].Size * ($_.Count - 1) } | Measure-Object -Sum).Sum
"Duplicate groups: $($grp.Count), redundant files: $($rows.Count - $grp.Count), redundant GiB: {0:N2}" -f ($waste / 1GB)
"SEARCH COMPLETE"
