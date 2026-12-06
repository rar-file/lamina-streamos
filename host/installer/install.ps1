<#
  Lamina Host: install (Windows 10/11). Run as administrator (it asks Windows for that itself).

  What it sets up:
   - Lamina Host (Sunshine + Lamina's patches, GPL-3.0) as the Windows service "LaminaHost".
     Sunshine's own service launcher runs it in the console session as SYSTEM, so the lock screen
     and UAC prompts can be streamed too.
   - A virtual display (Virtual Display Driver, MIT). While a Lamina streams, it is the PC's only
     display, at the Lamina's own resolution and refresh rate (16:10, no black bars). The real
     monitor can be off, and it comes back when the stream ends.
   - Lamina Link (lamina-hostlink) as the service "LaminaLink": the PC's node on Lamina Link,
     from boot. Pairing is "copy the pattern", with a window on this PC's own screen; the
     4-digit PIN stays as the fallback.
   - Nothing listens on the network for Lamina Host except through Lamina Link. No firewall
     rules are added.

  Usage: install.ps1 -LinkKeyFile <file with the Lamina Link pre-auth key> [-LinkName lamina-host-office]
  Over an installed Lamina Host (an upgrade): install.ps1 [-LinkName <its name>], no key: the PC keeps
  its Lamina Link node and name, Sunshine's pairings and certificate, and the virtual display.
  What it did is in %TEMP%\lamina-host-install.log.
#>
param(
    [string]$Package = $PSScriptRoot,
    [string]$LinkKeyFile = '',
    [string]$LinkName = '',
    [string]$LinkServer = 'https://lamina-link.rar.md',
    [string]$Stats = '',
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
$Version = (Get-Content (Join-Path $Package 'VERSION') -ErrorAction Stop).Trim()

# ---------------------------------------------------------------- administrator (a normal UAC prompt)
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [switch]) { if ($v) { $a += "-$k" } } else { $a += "-$k"; $a += "`"$v`"" }
    }
    Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $a -Wait
    exit
}

$Dest = Join-Path $env:ProgramFiles 'Lamina Host'
$Data = Join-Path $env:ProgramData 'Lamina Host'
$Sun = Join-Path $Dest 'sunshine'
. (Join-Path $Package 'vdd.ps1')
function Step($t) { Write-Host "== $t" }
# what this run did, for the person who ran it (the elevated window closes at the end); no keys or
# passwords are ever written to the screen
try { Start-Transcript -Path (Join-Path $env:TEMP 'lamina-host-install.log') -Force | Out-Null } catch {}
Write-Host "Lamina Host $Version from $Package"

# ---------------------------------------------------------------- checks
$listen = Get-NetTCPConnection -LocalPort 47989 -State Listen -ErrorAction SilentlyContinue
if ($listen -and -not $Force) {
    $p = Get-Process -Id $listen[0].OwningProcess -ErrorAction SilentlyContinue
    if (-not ($p -and $p.Path -and $p.Path.StartsWith($Dest))) {
        throw "Another streaming host ($($p.ProcessName)) is using Sunshine's ports. Close it first (Lamina Host replaces it)."
    }
}
if (-not $LinkName) { $LinkName = 'lamina-host-' + ($env:COMPUTERNAME.ToLower() -replace '[^a-z0-9-]', '-') }
if ($LinkName -notmatch '^[a-z0-9][a-z0-9-]{0,62}$') { throw "bad Lamina Link name: $LinkName" }

# ---------------------------------------------------------------- files
Step 'files'
foreach ($s in 'LaminaLink', 'LaminaHost', 'LaminaCam', 'FrameServerMonitor', 'FrameServer') {
    if (Get-Service $s -ErrorAction SilentlyContinue) { Stop-Service $s -Force -ErrorAction SilentlyContinue }
}
$was = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\LaminaHost' -ErrorAction SilentlyContinue
if ($was) { Write-Host "upgrading Lamina Host $($was.DisplayVersion) (Lamina Link state, Sunshine's pairings and certificate stay)" }
New-Item -ItemType Directory -Force -Path $Dest, $Data, (Join-Path $Data 'link'), $Sun, (Join-Path $Dest 'link'), (Join-Path $Dest 'licenses') | Out-Null
& icacls.exe $Data /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null   # keys and passwords
Copy-Item -Recurse -Force (Join-Path $Package 'sunshine\*') $Sun
Copy-Item -Recurse -Force (Join-Path $Package 'link\*') (Join-Path $Dest 'link')
if (Test-Path (Join-Path $Package 'cam')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $Dest 'cam') | Out-Null
    Copy-Item -Recurse -Force (Join-Path $Package 'cam\*') (Join-Path $Dest 'cam')
}
foreach ($f in 'install.ps1', 'uninstall.ps1', 'vdd.ps1', 'NOTICE.txt', 'README.txt', 'VERSION', 'update.ps1') {
    Copy-Item -Force (Join-Path $Package $f) $Dest
}
Copy-Item -Recurse -Force (Join-Path $Package 'licenses\*') (Join-Path $Dest 'licenses')

# ---------------------------------------------------------------- Sunshine's settings
Step 'settings'
$conf = Join-Path $Sun 'config\sunshine.conf'
New-Item -ItemType Directory -Force -Path (Split-Path $conf) | Out-Null
# Sunshine's config folder (its state: the web login's hash, the paired Laminas) and its TLS key:
# SYSTEM and administrators only. (As a service, Sunshine would otherwise put its certificate in a
# "credentials" folder next to sunshine.exe, readable by every user.)
& icacls.exe (Split-Path $conf) /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null
$certDir = Join-Path $Data 'sunshine-credentials'
# the logs every user of this PC can read (Lamina Host 0.2.5): lamina-hostlink copies Sunshine's log
# and its own there every 30 s, without any line that could carry a secret
$pubLogs = Join-Path $Data 'logs-public'
New-Item -ItemType Directory -Force -Path $pubLogs | Out-Null
& icacls.exe $pubLogs /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
# (and Users may list the Lamina Host folder itself, this folder only, to find logs-public; its other
# folders and files stay SYSTEM and Administrators only)
& icacls.exe $Data /grant '*S-1-5-32-545:(RD,X)' | Out-Null
New-Item -ItemType Directory -Force -Path $certDir | Out-Null
@(
    "# Lamina Host (written by install.ps1)",
    "sunshine_name = $env:COMPUTERNAME",
    "# while a Lamina streams: the virtual display is the only display, at the Lamina's own size and rate",
    "dd_configuration_option = ensure_only_display",
    "dd_resolution_option = auto",
    "dd_refresh_rate_option = auto",
    "# the web page only for this PC itself",
    "origin_web_ui_allowed = pc",
    "# nothing of Sunshine's is reachable from the network: every port (web page, pairing, the",
    "# stream's TCP and UDP) listens on this PC only, and Lamina Link (lamina-hostlink) brings the",
    "# Laminas in",
    "address_family = ipv4",
    "bind_address = 127.0.0.1",
    "# its TLS certificate and key, where only SYSTEM and administrators can read them",
    "cert = $certDir\cacert.pem",
    "pkey = $certDir\cakey.pem",
    "# picture quality (Lamina Host 0.2.3): NVENC preset P4, spatial AQ and a quarter-resolution first",
    "# pass: about 3.4 ms per 1080p frame on a GTX 1660 Super (Turing), less on an RTX (P1 without AQ: 2.2 ms)",
    "nvenc_preset = 4",
    "nvenc_twopass = quarter_res",
    "nvenc_spatial_aq = enabled"
) | Set-Content -Encoding ascii $conf
# web API login for Lamina Link's pairing (random; only SYSTEM and administrators can read it)
$credFile = Join-Path $Data 'sunshine-creds.txt'
if (-not (Test-Path $credFile)) {
    $chars = [char[]]'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    $bytes = New-Object byte[] 64
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)   # works in Windows PowerShell 5.1 too
    $pass = -join ($bytes[0..31] | ForEach-Object { $chars[$_ % $chars.Length] })
    Set-Content -Encoding ascii $credFile -Value @("SUNSHINE_USER=lamina-host", "SUNSHINE_PASS=$pass")
}
$cred = @{}
Get-Content $credFile | ForEach-Object { $k, $v = $_ -split '=', 2; $cred[$k] = $v }
Push-Location $Sun
& .\sunshine.exe --creds $cred['SUNSHINE_USER'] $cred['SUNSHINE_PASS'] | Out-Null
Pop-Location
$cred = $null

# ---------------------------------------------------------------- virtual display
Step 'virtual display'
Add-LaminaVdd -DriverDir (Join-Path $Package 'vdd') -StateDir $Data

# ---------------------------------------------------------------- services
Step 'services'
function Set-LaminaService($Name, $Display, $BinPath, $Description) {
    if (Get-Service $Name -ErrorAction SilentlyContinue) {
        Stop-Service $Name -Force -ErrorAction SilentlyContinue
        & sc.exe delete $Name | Out-Null
        Start-Sleep 1
    }
    # New-Service: no command-line quoting games with sc.exe
    New-Service -Name $Name -BinaryPathName $BinPath -DisplayName $Display -Description $Description -StartupType Automatic | Out-Null
    & sc.exe failure $Name reset= 86400 actions= restart/5000/restart/5000/restart/30000 | Out-Null
    Write-Host "service $Name ready"
}
Set-LaminaService 'LaminaHost' 'Lamina Host' "`"$Sun\tools\sunshinesvc.exe`"" `
    'Lamina Host: streams this PC to your Lamina (Sunshine, GPL-3.0, with Lamina patches).'
$keyArg = ''
if ($LinkKeyFile) {
    $key = (Get-Content $LinkKeyFile -Raw).Trim()
    if ($key -match '=') { $key = ($key -split '=', 2)[1].Trim() }
    Set-Content -Encoding ascii (Join-Path $Data 'link.key') -Value "LAMINA_LINK_HOST_KEY=$key"
    $key = $null
    $keyArg = " -authkey-file `"$Data\link.key`""
}
# the virtual display, so a Lamina's exact screen mode can be added to it before a stream (/v1/mode)
$vddDev = Get-LaminaVddDevices | Select-Object -First 1
$vddArg = if ($vddDev) { " -vdd-settings `"$VddSettingsDir\vdd_settings.xml`" -vdd-instance `"$($vddDev.InstanceId)`"" } else { '' }
$linkBin = "`"$Dest\link\lamina-hostlink.exe`" -dir `"$Data\link\state`" -hostname $LinkName -login-server $LinkServer" +
    "$keyArg -sunshine-creds `"$credFile`" -sunshine-ca `"$certDir\cacert.pem`" -stats=$Stats -log `"$Data\hostlink.log`"$vddArg" +
    " -sunshine-log `"$Sun\config\sunshine.log`""
Set-LaminaService 'LaminaLink' 'Lamina Link' $linkBin `
    'Lamina Link: this PC''s node on Lamina Link (reachable only by your Laminas). Pairing: copy the pattern.'

# Lamina Cam: the Lamina's camera as a camera on this PC (Windows 11's virtual camera, no driver).
# The media source DLL is registered where Windows' Frame Server can read it (Program Files).
$camDll = Join-Path $Dest 'cam\LaminaCamSource.dll'
$build = [Environment]::OSVersion.Version.Build
if ((Test-Path $camDll) -and $build -ge 22000) {
    $r = Start-Process regsvr32.exe -ArgumentList '/s', "`"$camDll`"" -Wait -PassThru
    if ($r.ExitCode -ne 0) { Write-Warning "Lamina Cam: the camera source did not register ($($r.ExitCode))" }
    Set-LaminaService 'LaminaCam' 'Lamina Cam' "`"$Dest\cam\lamina-cam.exe`" --service --log `"$Data\lamina-cam.log`"" `
        'Lamina Cam: your Lamina''s camera as a camera on this PC, on only while an app uses it.'
} elseif (Test-Path $camDll) {
    Write-Host "Lamina Cam: needs Windows 11 (this is build $build); skipped"
}

# ---------------------------------------------------------------- start; point Sunshine at the virtual display
Step 'start'
$log = Join-Path $Sun 'config\sunshine.log'
Remove-Item $log -Force -ErrorAction SilentlyContinue
Start-Service LaminaHost
$deadline = (Get-Date).AddSeconds(60)
$devices = $null
while ((Get-Date) -lt $deadline -and -not $devices) {
    Start-Sleep 2
    if (Test-Path $log) {
        $t = Get-Content $log -Raw -ErrorAction SilentlyContinue
        $i = if ($t) { $t.IndexOf('Currently available display devices:') } else { -1 }
        if ($i -ge 0) {
            $j = $t.IndexOf('[', $i)
            $depth = 0; $end = -1
            for ($k = $j; $k -lt $t.Length; $k++) {
                if ($t[$k] -eq '[') { $depth++ } elseif ($t[$k] -eq ']') { $depth--; if ($depth -eq 0) { $end = $k; break } }
            }
            if ($end -gt $j) { $devices = $t.Substring($j, $end - $j + 1) | ConvertFrom-Json }
        }
    }
}
if (-not $devices) { throw 'Lamina Host did not start (no display list in its log)' }
$vdd = $devices | Where-Object { "$($_.friendly_name) $($_.edid.manufacturer_id)" -match 'VDD|MTT|Virtual' } | Select-Object -First 1
if (-not $vdd) { throw "Lamina Host does not see the virtual display (it sees: $(($devices | ForEach-Object friendly_name) -join ', '))" }
Write-Host "virtual display for Sunshine: $($vdd.friendly_name) $($vdd.device_id) ($($vdd.display_name))"
Add-Content -Encoding ascii $conf "output_name = $($vdd.device_id)"
Restart-Service LaminaHost
for ($i = 0; $i -lt 30 -and -not (Test-Path (Join-Path $certDir 'cacert.pem')); $i++) { Start-Sleep 1 }
if (-not (Test-Path (Join-Path $certDir 'cacert.pem'))) { Write-Warning 'Lamina Host has not made its certificate yet: pairing by pattern stays off until LaminaLink restarts' }
$hl = Join-Path $Data 'hostlink.log'
$hlFrom = if (Test-Path $hl) { (Get-Item $hl).Length } else { 0 }
Start-Service LaminaLink
if (Get-Service LaminaCam -ErrorAction SilentlyContinue) { Start-Service LaminaCam }
$deadline = (Get-Date).AddSeconds(90)
$up = $false
while ((Get-Date) -lt $deadline -and -not $up) {
    Start-Sleep 2
    if (Test-Path $hl) {
        $f = [IO.File]::Open($hl, 'Open', 'Read', 'ReadWrite, Delete')   # Lamina Link has it open
        try { $t = (New-Object IO.StreamReader($f)).ReadToEnd() } finally { $f.Dispose() }
        if ($t.Length -lt $hlFrom) { $hlFrom = 0 }
        $up = $t.Substring([Math]::Min($hlFrom, $t.Length)).Contains('on Lamina Link as')
    }
}
if ($up) {
    Remove-Item -Force (Join-Path $Data 'link.key') -ErrorAction SilentlyContinue   # joined: the key is not needed again
    Write-Host "Lamina Link: up as $LinkName"
} else {
    Write-Warning 'Lamina Link did not come up yet (it keeps trying; see hostlink.log)'
}

# ---------------------------------------------------------------- Add/Remove Programs
$u = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\LaminaHost'
New-Item -Force -Path $u | Out-Null
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
Set-ItemProperty $u DisplayName 'Lamina Host'
Set-ItemProperty $u DisplayVersion $Version
Set-ItemProperty $u Publisher 'Lamina'
Set-ItemProperty $u InstallLocation $Dest
Set-ItemProperty $u UninstallString "`"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$Dest\uninstall.ps1`""
Set-ItemProperty $u NoModify 1
Set-ItemProperty $u NoRepair 1
Write-Host "Lamina Host $Version installed."
try { Stop-Transcript | Out-Null } catch {}
