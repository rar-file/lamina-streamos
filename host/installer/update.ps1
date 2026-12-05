# update.ps1: run by Lamina Host's self-update (lamina-hostlink, as SYSTEM) after the new files are in
# place and before the services start again; settings a new version needs go here (idempotent).
param([string]$Install, [string]$Data, [string]$From)
$ErrorActionPreference = 'Continue'
"update.ps1: from v$From to v$((Get-Content (Join-Path $Install 'VERSION')).Trim())"

# 0.2.1: the virtual display draws the pointer into the picture itself (software cursor), as the
# installer now ships it. With its hardware cursor the pointer reaches the stream on a path of its
# own, and owners saw a still pointer flash. Restarting the virtual display is safe here: nothing
# streams during an update.
$x = 'C:\VirtualDisplayDriver\vdd_settings.xml'
if (Test-Path $x) {
    $t = [IO.File]::ReadAllText($x)
    if ($t -match '<HardwareCursor>true</HardwareCursor>') {
        [IO.File]::WriteAllText($x, ($t -replace '<HardwareCursor>true</HardwareCursor>', '<HardwareCursor>false</HardwareCursor>'))
        $dev = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains 'Root\MttVDD' } | Select-Object -First 1
        if ($dev) { & pnputil.exe /restart-device "$($dev.InstanceId)" | Out-Null }
        "update.ps1: the virtual display draws the pointer itself now (software cursor)"
    }
}
