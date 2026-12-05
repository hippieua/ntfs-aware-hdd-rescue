<#
scrape-loop.ps1 - runs several image-hdd.ps1 -Scrape passes in a row over the blocks listed in
<StateDir>\<Name>.scrape-chunks.txt (the blocks that hold the files you care about).

Requirements: Windows, PowerShell 7, run as administrator; image-hdd.ps1 must be in the same folder.

Usage:
    pwsh -File scrape-loop.ps1 -Serial <SERIAL> -Size 2000398934016 -OutDir \\nas\share\images -Name disk -Passes 5
#>
param(
    [int]$Passes = 5,
    [Parameter(Mandatory)][string]$Serial,   # serial number of the source disk
    [Parameter(Mandatory)][long]  $Size,     # exact size of the source disk in bytes
    [string]$OutDir   = (Join-Path $PSScriptRoot 'image'),   # folder with the image, e.g. \\nas\share\images
    [string]$StateDir = $PSScriptRoot,       # folder with the state files and the block list
    [string]$Name     = 'disk'
)
$d = $PSScriptRoot
for ($n = 1; $n -le $Passes; $n++) {
    Write-Host "=================== Pass $n of $Passes ===================" -ForegroundColor Cyan
    try {
        & "$d\image-hdd.ps1" -Serial $Serial -Size $Size -OutDir $OutDir `
            -StateDir $StateDir -Name $Name -SkipFree -Scrape -OnlyList "$StateDir\$Name.scrape-chunks.txt" -ScrapeBudget 48
    } catch {
        Write-Host "Pass $n interrupted: $($_.Exception.Message)" -ForegroundColor Red
        break
    }
}
Add-Content -LiteralPath "$StateDir\$Name.log" -Value ("{0}  PASS SERIES FINISHED (passes: {1})" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), [math]::Min($n, $Passes)) -Encoding utf8
