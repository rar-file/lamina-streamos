# vdd.ps1: the virtual display for Lamina Host (dot-sourced by install.ps1 / uninstall.ps1).
#
# Driver: Virtual Display Driver (VirtualDrivers/Virtual-Display-Driver, MIT, see
# licenses/Virtual-Display-Driver-MIT.txt), an IddCx (indirect display) driver: a monitor that
# exists only in Windows, so the PC streams at the Lamina's own size (16:10, no black bars) and
# its real monitor can be off. Its package is signed (SignPath Foundation); we trust that
# publisher for driver installs only while installing it, and remove that trust on uninstall if
# we added it.
#
# Windows has no command that creates a root-enumerated device (devcon does, but it is not
# shipped), so Add-LaminaVdd does what devcon does, with SetupAPI: create ROOT\DISPLAY\xxxx with
# hardware id Root\MttVDD, register it, then install the driver on it.

$VddHwId = 'Root\MttVDD'
$VddSettingsDir = 'C:\VirtualDisplayDriver'     # the driver reads vdd_settings.xml from here

if (-not ('LaminaSetupApi' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class LaminaSetupApi {
    [StructLayout(LayoutKind.Sequential)]
    public struct SP_DEVINFO_DATA { public uint cbSize; public Guid ClassGuid; public uint DevInst; public IntPtr Reserved; }

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid ClassGuid, IntPtr hwndParent);
    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool SetupDiCreateDeviceInfoW(IntPtr set, string name, ref Guid cls, string desc, IntPtr hwnd, uint flags, ref SP_DEVINFO_DATA data);
    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr set, ref SP_DEVINFO_DATA data, uint prop, byte[] buf, uint size);
    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiCallClassInstaller(uint fn, IntPtr set, ref SP_DEVINFO_DATA data);
    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("newdev.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr hwnd, string hwid, string inf, uint flags, out bool reboot);

    const uint DICD_GENERATE_ID = 1, SPDRP_HARDWAREID = 1, DIF_REGISTERDEVICE = 0x19, INSTALLFLAG_FORCE = 1;

    // returns "" on success, else what failed and the Win32 error
    public static string CreateRootDevice(string className, Guid cls, string hwid, string inf, out bool reboot) {
        reboot = false;
        IntPtr set = SetupDiCreateDeviceInfoList(ref cls, IntPtr.Zero);
        if (set == new IntPtr(-1)) return "SetupDiCreateDeviceInfoList " + Marshal.GetLastWin32Error();
        try {
            var d = new SP_DEVINFO_DATA();
            d.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
            if (!SetupDiCreateDeviceInfoW(set, className, ref cls, null, IntPtr.Zero, DICD_GENERATE_ID, ref d))
                return "SetupDiCreateDeviceInfo " + Marshal.GetLastWin32Error();
            byte[] ids = Encoding.Unicode.GetBytes(hwid + "\0\0");
            if (!SetupDiSetDeviceRegistryPropertyW(set, ref d, SPDRP_HARDWAREID, ids, (uint)ids.Length))
                return "SetupDiSetDeviceRegistryProperty " + Marshal.GetLastWin32Error();
            if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, ref d))
                return "DIF_REGISTERDEVICE " + Marshal.GetLastWin32Error();
        } finally {
            SetupDiDestroyDeviceInfoList(set);
        }
        if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, hwid, inf, INSTALLFLAG_FORCE, out reboot))
            return "UpdateDriverForPlugAndPlayDevices " + Marshal.GetLastWin32Error();
        return "";
    }
}
'@
}

function Get-LaminaVddDevices {
    Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains $VddHwId }
}

function Get-LaminaVddDriverPackages {
    # the oemNN.inf names Windows gave the driver package(s), from pnputil's list (works in both
    # Windows PowerShell and PowerShell 7, unlike Get-WindowsDriver)
    $published = $null
    foreach ($line in (& pnputil.exe /enum-drivers)) {
        if ($line -match '^\s*Published Name\s*:\s*(\S+)') { $published = $Matches[1] }
        elseif ($line -match '^\s*Original Name\s*:\s*(\S+)' -and $Matches[1] -ieq 'mttvdd.inf' -and $published) { $published }
    }
}

function Add-LaminaVdd([string]$DriverDir, [string]$StateDir) {
    $inf = Join-Path $DriverDir 'MttVDD.inf'
    $cat = Join-Path $DriverDir 'MttVDD.cat'
    # 1. the settings the driver reads when it starts (our list of modes, 16:10 first)
    New-Item -ItemType Directory -Force -Path $VddSettingsDir | Out-Null
    Copy-Item (Join-Path $DriverDir 'vdd_settings.xml') (Join-Path $VddSettingsDir 'vdd_settings.xml') -Force
    # 2. trust the driver's publisher (silent install); remember if we added it
    $sig = Get-AuthenticodeSignature $cat
    if ($sig.Status -ne 'Valid') { throw "virtual display driver: catalog signature is $($sig.Status)" }
    $cert = $sig.SignerCertificate
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('TrustedPublisher', 'LocalMachine')
    $store.Open('ReadWrite')
    if (-not ($store.Certificates | Where-Object Thumbprint -eq $cert.Thumbprint)) {
        $store.Add($cert)
        Set-Content -Path (Join-Path $StateDir 'vdd-trusted-publisher.txt') -Value $cert.Thumbprint
        Write-Host "virtual display: trusted its publisher ($($cert.Subject))"
    }
    $store.Close()
    # 3. the driver package, then one root device that uses it
    & pnputil.exe /add-driver $inf /install | Out-Host
    if (-not (Get-LaminaVddDevices)) {
        $reboot = $false
        $err = [LaminaSetupApi]::CreateRootDevice('Display', [Guid]'4D36E968-E325-11CE-BFC1-08002BE10318', $VddHwId, $inf, [ref]$reboot)
        if ($err) { throw "virtual display: $err" }
        if ($reboot) { Write-Host 'virtual display: Windows says a restart is needed' }
    }
    $dev = Get-LaminaVddDevices | Select-Object -First 1
    if (-not $dev) { throw 'virtual display: no device after install' }
    Write-Host "virtual display: $($dev.FriendlyName) [$($dev.InstanceId)] status $($dev.Status)"
}

function Remove-LaminaVdd([string]$StateDir) {
    foreach ($d in Get-LaminaVddDevices) {
        & pnputil.exe /remove-device $d.InstanceId | Out-Host
    }
    foreach ($oem in Get-LaminaVddDriverPackages) {
        & pnputil.exe /delete-driver $oem /uninstall /force | Out-Host
    }
    $tp = Join-Path $StateDir 'vdd-trusted-publisher.txt'
    if (Test-Path $tp) {
        $thumb = (Get-Content $tp -Raw).Trim()
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('TrustedPublisher', 'LocalMachine')
        $store.Open('ReadWrite')
        $store.Certificates | Where-Object Thumbprint -eq $thumb | ForEach-Object { $store.Remove($_) }
        $store.Close()
    }
    if (Test-Path $VddSettingsDir) { Remove-Item -Recurse -Force $VddSettingsDir }
}
