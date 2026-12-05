<#
usb-reset.ps1 - tries to bring a dropped USB disk adapter back in software: a device rescan first,
then a restart of the USB root hub the adapter is plugged into.

It does not touch the disk itself and writes nothing to it. A report is written to usb-reset.txt
next to the script (or to -Out).

Requirements: Windows, PowerShell 7, run as administrator (pnputil /restart-device).

Find the instance IDs while the adapter is connected:
    Get-PnpDevice -PresentOnly -Class USB | Format-Table InstanceId, FriendlyName

Usage:
    pwsh -File usb-reset.ps1 -Adapter 'USB\VID_xxxx&PID_xxxx\<SERIAL>' -Hub 'USB\ROOT_HUB30\<INSTANCE>'
#>
param(
    # Example: 'USB\VID_152D&PID_0578\<SERIAL>' (a JMicron USB-SATA bridge)
    [Parameter(Mandatory)][string]$Adapter,
    # Example: 'USB\ROOT_HUB30\<INSTANCE>'
    [Parameter(Mandatory)][string]$Hub,
    [string]$Out = (Join-Path $PSScriptRoot 'usb-reset.txt')
)
function Say($m) { "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m | Tee-Object -FilePath $out -Append }
function Present { [bool](Get-PnpDevice -InstanceId $adapter -PresentOnly -ErrorAction SilentlyContinue) }
Set-Content -LiteralPath $out -Value ''
Say "adapter present: $(Present)"
Say 'scan-devices'; pnputil /scan-devices 2>&1 | Out-File $out -Append
Start-Sleep -Seconds 8
Say "adapter present after scan: $(Present)"
if (-not (Present)) {
    Say 'restart root hub'; pnputil /restart-device $hub 2>&1 | Out-File $out -Append
    Start-Sleep -Seconds 15
    Say "adapter present after hub restart: $(Present)"
}
Get-Disk | Select-Object Number, FriendlyName, OperationalStatus | Out-String | Out-File $out -Append
Say 'done'
