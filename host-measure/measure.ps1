<#
  measure.ps1: CI only (windows runner). What the Lamina Host package holds, and what the installed
  Lamina Host costs while nobody streams. Numbers only.
    measure.ps1 package  <dir>               files by folder, the biggest, which ones install.ps1 uses
    measure.ps1 idle     <seconds> <tag>     CPU, memory, disk I/O, threads per Lamina Host process
    measure.ps1 installed                    size on disk of what install.ps1 left
#>
param([string]$What, [string]$Arg1 = '', [string]$Arg2 = '')
$ErrorActionPreference = 'Stop'
$out = Join-Path $PWD 'out'
New-Item -ItemType Directory -Force $out | Out-Null
function Say($t) { Write-Host $t; Add-Content -Encoding utf8 (Join-Path $out 'host-measure.txt') $t }

switch ($What) {
'package' {
    $root = (Resolve-Path $Arg1).Path
    $files = Get-ChildItem -Recurse -File $root
    $sum = ($files | Measure-Object Length -Sum).Sum
    Say "PACKAGE: $($files.Count) files, $([math]::Round($sum / 1MB, 1)) MB"
    $files | Group-Object { $r = $_.FullName.Substring($root.Length + 1); $p = $r -split '[\\/]'; if ($p.Count -gt 2) { "$($p[0])/$($p[1])" } else { $p[0] } } |
        ForEach-Object { [pscustomobject]@{ Folder = $_.Name; Files = $_.Count; MB = [math]::Round(($_.Group | Measure-Object Length -Sum).Sum / 1MB, 2) } } |
        Sort-Object MB -Descending | ForEach-Object { Say ("  {0,-28} {1,4} files {2,8} MB" -f $_.Folder, $_.Files, $_.MB) }
    Say "BIGGEST FILES"
    $scripts = (Get-ChildItem $root -Filter *.ps1 | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n"
    $files | Sort-Object Length -Descending | Select-Object -First 12 | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length + 1)
        $used = if ($scripts -match [regex]::Escape($_.Name)) { 'named by the install scripts' } else { '' }
        Say ("  {0,10:N0}  {1}  {2}" -f $_.Length, $rel, $used)
    }
    $zip = Join-Path $env:RUNNER_TEMP 'pkg.zip'
    Compress-Archive -Path "$root\*" -DestinationPath $zip -CompressionLevel Optimal -Force
    Say "  as a zip (download size): $([math]::Round((Get-Item $zip).Length / 1MB, 1)) MB"
    Remove-Item $zip
}
'idle' {
    $secs = [int]$Arg1
    $names = 'sunshine', 'sunshinesvc', 'lamina-hostlink', 'lamina-cam'
    function Snap {
        $h = @{}
        foreach ($p in Get-Process -Name $names -ErrorAction SilentlyContinue) {
            $w = Get-CimInstance Win32_Process -Filter "ProcessId = $($p.Id)"
            $h["$($p.Name)#$($p.Id)"] = [pscustomobject]@{ Name = $p.Name; Cpu = $p.TotalProcessorTime.TotalMilliseconds;
                WS = $p.WorkingSet64; Private = $p.PrivateMemorySize64; Threads = $p.Threads.Count; Handles = $p.HandleCount;
                Reads = [double]$w.ReadOperationCount; Writes = [double]$w.WriteOperationCount; WriteBytes = [double]$w.WriteTransferCount;
                OtherOps = [double]$w.OtherOperationCount }
        }
        $h
    }
    $a = Snap; $t0 = Get-Date
    Start-Sleep $secs
    $b = Snap; $dt = ((Get-Date) - $t0).TotalSeconds
    Say "IDLE $Arg2 ($([int]$dt) s, nobody streaming)"
    $rows = foreach ($k in $b.Keys) {
        if (-not $a.ContainsKey($k)) { continue }
        $x = $a[$k]; $y = $b[$k]
        [pscustomobject]@{ process = $y.Name; cpu_ms_per_min = [math]::Round(($y.Cpu - $x.Cpu) / $dt * 60, 1)
            cpu_pct_one_core = [math]::Round(($y.Cpu - $x.Cpu) / ($dt * 10), 3); working_set_mb = [math]::Round($y.WS / 1MB, 1)
            private_mb = [math]::Round($y.Private / 1MB, 1); threads = $y.Threads; handles = $y.Handles
            disk_writes_per_min = [math]::Round(($y.Writes - $x.Writes) / $dt * 60, 1)
            kb_written_per_min = [math]::Round(($y.WriteBytes - $x.WriteBytes) / 1KB / $dt * 60, 1)
            other_io_per_min = [math]::Round(($y.OtherOps - $x.OtherOps) / $dt * 60, 1) }
    }
    $rows | ForEach-Object { Say ("  {0,-16} cpu {1,8} ms/min ({2}% of a core)  working set {3} MB  private {4} MB  threads {5}  handles {6}  writes {7}/min ({8} KB/min)  other I/O {9}/min" -f
        $_.process, $_.cpu_ms_per_min, $_.cpu_pct_one_core, $_.working_set_mb, $_.private_mb, $_.threads, $_.handles, $_.disk_writes_per_min, $_.kb_written_per_min, $_.other_io_per_min) }
    $rows | ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $out "idle-$Arg2.json")
    Say "  listening:"
    Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
        if ($p -and $names -contains $p.Name) { Say ("    tcp {0}:{1} {2}" -f $_.LocalAddress, $_.LocalPort, $p.Name) } }
    Get-NetUDPEndpoint -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
        if ($p -and $names -contains $p.Name) { Say ("    udp {0}:{1} {2}" -f $_.LocalAddress, $_.LocalPort, $p.Name) } }
}
'installed' {
    foreach ($d in "$env:ProgramFiles\Lamina Host", "$env:ProgramData\Lamina Host", 'C:\VirtualDisplayDriver') {
        if (Test-Path $d) {
            $f = Get-ChildItem -Recurse -File -Force $d -ErrorAction SilentlyContinue
            Say ("INSTALLED {0}: {1} files, {2} MB" -f $d, $f.Count, [math]::Round(($f | Measure-Object Length -Sum).Sum / 1MB, 1))
        }
    }
    $st = "$env:ProgramData\Lamina Host\link\state"
    if (Test-Path $st) {
        Say "  Lamina Link's state folder (what tsnet keeps on disk):"
        Get-ChildItem -Force $st | ForEach-Object { Say ("    {0,-32} {1,10:N0}" -f $_.Name, $(if ($_.PSIsContainer) { 0 } else { $_.Length })) }
    }
}
default { throw "measure.ps1 package|idle|installed" }
}
