<#
  Lamina Host: uninstall. Removes both services, the virtual display (device, driver package, the
  publisher trust we added, its settings folder), the files, the saved settings and keys, and the
  Add/Remove Programs entry. Then checks nothing is left; exit code 1 if something is.
  -KeepSettings keeps C:\ProgramData\Lamina Host (Lamina Link identity, pairing login).
#>
param([switch]$KeepSettings)
$ErrorActionPreference = 'Continue'

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($KeepSettings) { $a += '-KeepSettings' }
    Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $a -Wait
    exit
}

$Dest = Join-Path $env:ProgramFiles 'Lamina Host'
$Data = Join-Path $env:ProgramData 'Lamina Host'
$here = if (Test-Path (Join-Path $PSScriptRoot 'vdd.ps1')) { $PSScriptRoot } else { $Dest }
. (Join-Path $here 'vdd.ps1')
# (PowerShell has read this whole script already, so deleting its folder below is fine)

Write-Host '== services'
foreach ($s in 'LaminaCam', 'LaminaLink', 'LaminaHost') {
    if (Get-Service $s -ErrorAction SilentlyContinue) {
        Stop-Service $s -Force -ErrorAction SilentlyContinue
        & sc.exe delete $s | Out-Null
    }
}
$camDll = Join-Path $Dest 'cam\LaminaCamSource.dll'
if (Test-Path $camDll) { Start-Process regsvr32.exe -ArgumentList '/s', '/u', "`"$camDll`"" -Wait }
# Sunshine itself (started by the service launcher) and the pairing window, if still running
$deadline = (Get-Date).AddSeconds(20)
do {
    $left = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($Dest) }
    if ($left) { $left | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep 1 }
} while ($left -and (Get-Date) -lt $deadline)

Write-Host '== virtual display'
Remove-LaminaVdd -StateDir $Data

Write-Host '== files'
# Windows' camera service keeps Lamina Cam's source DLL loaded after an app used it: let it go
# (it starts again by itself the next time an app wants a camera)
foreach ($fs in 'FrameServerMonitor', 'FrameServer') {
    if ((Get-Service $fs -ErrorAction SilentlyContinue).Status -eq 'Running') { Stop-Service $fs -Force -ErrorAction SilentlyContinue }
}
for ($i = 0; $i -lt 10 -and (Test-Path $Dest); $i++) {
    Remove-Item -Recurse -Force $Dest -ErrorAction SilentlyContinue
    if (Test-Path $Dest) { Start-Sleep 1 }
}
if (Test-Path $Dest) {
    Get-ChildItem -Recurse -File $Dest | ForEach-Object { Write-Host "still there: $($_.FullName)" }
}
if (-not $KeepSettings) { Remove-Item -Recurse -Force $Data -ErrorAction SilentlyContinue }
Remove-Item -Recurse -Force 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\LaminaHost' -ErrorAction SilentlyContinue

Write-Host '== check'
$left = @()
foreach ($s in 'LaminaCam', 'LaminaLink', 'LaminaHost') { if (Get-Service $s -ErrorAction SilentlyContinue) { $left += "service $s" } }
if (Test-Path 'HKLM:\SOFTWARE\Classes\CLSID\{273CF838-EA69-41B6-8ECF-73D08467AEB1}') { $left += 'Lamina Cam source registration' }
if (Get-LaminaVddDevices) { $left += 'virtual display device' }
if (Get-LaminaVddDriverPackages) { $left += 'virtual display driver package' }
if (Test-Path $VddSettingsDir) { $left += $VddSettingsDir }
if (Test-Path $Dest) { $left += $Dest }
if (-not $KeepSettings -and (Test-Path $Data)) { $left += $Data }
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\LaminaHost') { $left += 'Add/Remove Programs entry' }
if (Get-NetTCPConnection -LocalPort 47989 -State Listen -ErrorAction SilentlyContinue) { $left += 'something still listens on 47989' }
if ($left) {
    Write-Host "Lamina Host removed, but these are left: $($left -join '; ')"
    exit 1
}
Write-Host 'Lamina Host removed. Nothing left behind.'
exit 0
