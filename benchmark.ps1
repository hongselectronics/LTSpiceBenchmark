<#
.SYNOPSIS
    LTspice performance benchmark for Windows 10 / 11 (x64 and ARM64).

.DESCRIPTION
    Runs six reference circuits through LTspice in batch mode and times them.

    Based on LTSpiceBenchmark by Eric Sims (3/29/2020), https://github.com/ericsims/LTSpiceBenchmark.
    Version 2 adds:
      * LTspice 24.x / 26.x support (per-user and all-users installs) as well as XVII
      * PowerShell 5.1 and 7.x support (Get-CimInstance instead of the removed Get-WmiObject)
      * absolute paths, so it works no matter which folder it is started from
      * a real baseline circuit (LTspice 24+ can hang on a dialog for a missing file)
      * per-run timeout, failure detection from the LTspice .log, and LTspice's own
        "Total elapsed time" alongside wall-clock time
      * a scratch folder in %TEMP% (keeps .raw writes out of OneDrive-synced folders)
      * a structured result block (system, power, antivirus, LTspice version) appended to
        LTSpiceBenchmarkReport.txt and copied to the clipboard, ready to paste
      * export of portable netlists for the macOS version of the benchmark

.PARAMETER LTspicePath
    Full path to LTspice.exe (or XVIIx64.exe). Found automatically when omitted.
.PARAMETER Iterations
    Times to run the whole suite. The summary uses the median per circuit. Default 1.
.PARAMETER BaselineRuns
    Number of timed baseline (LTspice start-up) runs after one warm-up. Default 5.
.PARAMETER TimeoutMinutes
    Per-circuit time limit. Default 30.
.PARAMETER WorkDir
    Scratch folder for simulation outputs. Default %TEMP%\LTSpiceBenchmark_work.
.PARAMETER Tag
    Free-text label stored in the result, e.g. "on battery" or "Best performance".
.PARAMETER UseNetlists
    Run the portable netlists in .\netlists instead of the schematics (same input as macOS).
.PARAMETER ExportNetlistsOnly
    Only (re)create the portable netlists in .\netlists, then exit.
.PARAMETER KeepOutputs
    Keep the .raw waveform files (they are deleted after each run by default).
.PARAMETER NoPause
    Do not wait for Enter at the end.

.EXAMPLE
    .\benchmark.ps1
.EXAMPLE
    .\benchmark.ps1 -Iterations 3 -Tag "AC power, Best performance"
.EXAMPLE
    .\benchmark.ps1 -UseNetlists
#>
[CmdletBinding()]
param(
    [string]$LTspicePath,
    [ValidateRange(1, 20)][int]$Iterations = 1,
    [ValidateRange(1, 20)][int]$BaselineRuns = 5,
    [ValidateRange(1, 600)][int]$TimeoutMinutes = 30,
    [string]$WorkDir,
    [string]$Tag = '',
    [switch]$UseNetlists,
    [switch]$ExportNetlistsOnly,
    [switch]$KeepOutputs,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = '2.1.1-win'
$Inv = [Globalization.CultureInfo]::InvariantCulture
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$BenchFiles = @('DCopPnt', 'LT3845_TA01', 'BuckBoost', 'MonteCarlo', 'SettleTime', 'Electrometer')
$NetlistDir = Join-Path $ScriptDir 'netlists'
$ReportFile = Join-Path $ScriptDir 'LTSpiceBenchmarkReport.txt'
if (-not $WorkDir) { $WorkDir = Join-Path ([IO.Path]::GetTempPath()) 'LTSpiceBenchmark_work' }
$ProblemPattern = '(?im)^.*\b(error|fatal|unable to find|could not open|cannot find|singular matrix|time step too small)\b.*$'

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Get-OrNull([scriptblock]$Block) {
    # Runs a block and swallows errors; returns nothing on failure.
    try { & $Block } catch { }
}

function Fmt($Value, [string]$Format = '0.000') {
    if ($null -eq $Value -or ($Value -is [string] -and $Value -eq '')) { return '' }
    return ([double]$Value).ToString($Format, $Inv)
}

function Get-Median($Values) {
    $v = @($Values | Where-Object { $null -ne $_ -and -not ($_ -is [string] -and $_ -eq '') } | ForEach-Object { [double]$_ } | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    if ($v.Count % 2 -eq 1) { return $v[[int](($v.Count - 1) / 2)] }
    return ($v[$v.Count / 2 - 1] + $v[$v.Count / 2]) / 2
}

function Clean([string]$s) {
    # Make a value safe for one line of the key: value / CSV report.
    if ($null -eq $s) { return '' }
    return (($s -replace '[\r\n]+', ' ') -replace ',', ';').Trim()
}

function Write-Section([string]$Text) {
    Write-Host ''
    Write-Host "== $Text ==" -ForegroundColor Cyan
}

function Read-TextAuto([string]$Path) {
    # LTspice writes logs/netlists as UTF-16LE (XVII), UTF-8 or Latin-1 depending on version.
    $b = [IO.File]::ReadAllBytes($Path)
    if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return [Text.Encoding]::Unicode.GetString($b, 2, $b.Length - 2) }
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return [Text.Encoding]::UTF8.GetString($b, 3, $b.Length - 3) }
    $n = [Math]::Min($b.Length, 4096)
    $zeros = 0
    for ($i = 1; $i -lt $n; $i += 2) { if ($b[$i] -eq 0) { $zeros++ } }
    if ($n -gt 1 -and $zeros -gt ($n / 8)) { return [Text.Encoding]::Unicode.GetString($b) }
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($b) }
    catch { return [Text.Encoding]::GetEncoding(28591).GetString($b) }
}

function Get-PeMachine([string]$Path) {
    # Reads the PE header to tell whether LTspice is an x64 or ARM64 build.
    try {
        $fs = [IO.File]::OpenRead($Path)
        try {
            $br = New-Object IO.BinaryReader($fs)
            $fs.Position = 0x3C
            $peOffset = $br.ReadInt32()
            $fs.Position = $peOffset + 4
            $machine = [int]$br.ReadUInt16()
        } finally { $fs.Dispose() }
        switch ($machine) {
            0x8664 { return 'x64' }
            0xAA64 { return 'ARM64' }
            0xA641 { return 'ARM64EC' }
            0x014C { return 'x86' }
            default { return ('0x{0:X4}' -f $machine) }
        }
    } catch { return 'unknown' }
}

# ---------------------------------------------------------------------------
# Locating LTspice and its libraries
# ---------------------------------------------------------------------------

function Find-LTspice([string]$Explicit) {
    if ($Explicit) {
        if (Test-Path -LiteralPath $Explicit -PathType Leaf) { return (Resolve-Path -LiteralPath $Explicit).Path }
        throw "LTspice not found at -LTspicePath '$Explicit'."
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:LTSPICE_EXE) { $candidates.Add($env:LTSPICE_EXE) }
    if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\ADI\LTspice\LTspice.exe')) }   # 24/26, "install for me"
    foreach ($pf in @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($pf) {
            $candidates.Add((Join-Path $pf 'ADI\LTspice\LTspice.exe'))          # 24/26, "install for all"
            $candidates.Add((Join-Path $pf 'LTC\LTspiceXVII\XVIIx64.exe'))      # XVII
        }
    }
    $candidates.Add('C:\ADI\LTspice\LTspice.exe')
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    # Last resort: the uninstall registry entries.
    $keys = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
    foreach ($k in $keys) {
        $entries = @(Get-OrNull { Get-ItemProperty $k -ErrorAction SilentlyContinue | Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -like 'LTspice*' } })
        foreach ($e in $entries) {
            if ($e.PSObject.Properties['InstallLocation'] -and $e.InstallLocation) {
                foreach ($exeName in @('LTspice.exe', 'XVIIx64.exe')) {
                    $p = Join-Path $e.InstallLocation $exeName
                    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
                }
            }
        }
    }
    return $null
}

function Get-WinLibRoots([string]$Exe) {
    $roots = @()
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'LTspice\lib') }      # 24/26
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if ($docs) { $roots += (Join-Path $docs 'LTspiceXVII\lib') }                          # XVII
    $roots += (Join-Path (Split-Path -Parent $Exe) 'lib')
    return @($roots | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
}

function Get-LibIndex([string[]]$Roots) {
    # file name (lower case) -> full path; cmp\ and sub\ win over everything else.
    $index = @{}
    foreach ($r in $Roots) {
        foreach ($sub in @('cmp', 'sub', '')) {
            $p = if ($sub) { Join-Path $r $sub } else { $r }
            if (-not (Test-Path -LiteralPath $p -PathType Container)) { continue }
            Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
                $key = $_.Name.ToLowerInvariant()
                if (-not $index.ContainsKey($key)) { $index[$key] = $_.FullName }
            }
        }
    }
    return $index
}

# ---------------------------------------------------------------------------
# Netlists
# ---------------------------------------------------------------------------

$LibLinePattern = '^\s*(\.(?:lib|include|inc))\s+(.+?)\s*$'

function ConvertTo-PortableNetlist([string]$Text, [string]$Name) {
    # Strips machine-specific paths so the netlist can be used on any PC or Mac.
    $lines = $Text -split "`r?`n"
    # LTspice names some instances with a section sign (L§T3a = inductor "T3a"), and its
    # K statements refer to them by the part after it ("K3 T3a T3b"). Rewrite them as plain
    # ASCII names (LT3a) and update the K statements, so no non-ASCII character is needed.
    $sect = [string][char]0x00A7
    $renamed = @{}
    for ($k = 0; $k -lt $lines.Count; $k++) {
        $m = [regex]::Match($lines[$k], '^([A-Za-z])' + $sect + '(\S+)')
        if ($m.Success) {
            $renamed[$m.Groups[2].Value.ToLowerInvariant()] = $m.Groups[1].Value + $m.Groups[2].Value
            $lines[$k] = $m.Groups[1].Value + $m.Groups[2].Value + $lines[$k].Substring($m.Length)
        }
    }
    if ($renamed.Count -gt 0) {
        for ($k = 0; $k -lt $lines.Count; $k++) {
            if ($lines[$k] -match '^[Kk]\S*\s') {
                $tok = $lines[$k] -split '\s+'
                for ($j = 1; $j -lt $tok.Count; $j++) {
                    $key = $tok[$j].ToLowerInvariant()
                    if ($renamed.ContainsKey($key)) { $tok[$j] = $renamed[$key] }
                }
                $lines[$k] = $tok -join ' '
            }
        }
    }
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add("* $Name - LTspiceBenchmark portable netlist (.lib/.include reduced to file names)")
    for ($k = 1; $k -lt $lines.Count; $k++) {
        $line = $lines[$k]
        $m = [regex]::Match($line, $LibLinePattern, 'IgnoreCase')
        if ($m.Success) {
            $arg = $m.Groups[2].Value.Trim('"')
            $base = ($arg -split '[\\/]')[-1]
            if ($base -match '\s') { $base = '"' + $base + '"' }
            $line = $m.Groups[1].Value + ' ' + $base
        }
        $out.Add($line)
    }
    $text2 = ($out -join "`n").TrimEnd() + "`n"
    $text2 = $text2.Replace([string][char]0x00B5, 'u').Replace([string][char]0x03BC, 'u')   # micro sign -> SPICE 'u'
    return [regex]::Replace($text2, '[^\x00-\x7F]', '?')
}

function Resolve-NetlistLibs([string]$Text, [hashtable]$Index, $Missing) {
    $lines = $Text -split "`r?`n"
    for ($k = 0; $k -lt $lines.Count; $k++) {
        $m = [regex]::Match($lines[$k], $LibLinePattern, 'IgnoreCase')
        if (-not $m.Success) { continue }
        $arg = $m.Groups[2].Value.Trim('"')
        $base = ($arg -split '[\\/]')[-1]
        $key = $base.ToLowerInvariant()
        if ($Index.ContainsKey($key)) { $lines[$k] = '{0} "{1}"' -f $m.Groups[1].Value, $Index[$key] }
        elseif (-not (Test-Path -LiteralPath $arg)) { $Missing.Add($base) }
    }
    return ($lines -join "`r`n")
}

# ---------------------------------------------------------------------------
# Running LTspice
# ---------------------------------------------------------------------------

function Invoke-LTspice([string]$Exe, [string[]]$ArgList, [string]$WorkingDir, [int]$TimeoutSec) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($ArgList | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $psi.WorkingDirectory = $WorkingDir
    $psi.UseShellExecute = $false
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    $finished = $p.WaitForExit($TimeoutSec * 1000)
    $sw.Stop()
    $exit = $null
    if ($finished) { $exit = $p.ExitCode }
    else {
        try { $p.Kill() } catch { }
        [void]$p.WaitForExit(10000)
    }
    $p.Dispose()
    return [pscustomobject]@{ Seconds = $sw.Elapsed.TotalSeconds; TimedOut = (-not $finished); ExitCode = $exit }
}

function Get-LogInfo([string]$Text) {
    $info = [ordered]@{ Elapsed = $null; Solver = ''; Problem = '' }
    if (-not $Text) { return $info }
    $m = [regex]::Matches($Text, 'Total elapsed time:\s*([0-9][0-9.eE+-]*)\s*seconds')
    if ($m.Count -gt 0) { $info.Elapsed = [double]::Parse($m[$m.Count - 1].Groups[1].Value, $Inv) }
    $s = [regex]::Match($Text, '(?im)^\s*solver\s*=\s*(\S+)')
    if ($s.Success) { $info.Solver = $s.Groups[1].Value }
    $p = [regex]::Match($Text, $ProblemPattern)
    if ($p.Success) { $info.Problem = $p.Value.Trim() }
    return $info
}

function Clear-SimOutputs([string]$SimPath) {
    $dir = Split-Path -Parent $SimPath
    $base = [IO.Path]::GetFileNameWithoutExtension($SimPath)
    foreach ($ext in @('.log', '.raw', '.op.raw', '.fft', '.meas')) {
        $p = Join-Path $dir ($base + $ext)
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-Sim([string]$SimPath) {
    Clear-SimOutputs $SimPath
    $r = Invoke-LTspice -Exe $script:Exe -ArgList @('-Run', '-b', $SimPath) -WorkingDir (Split-Path -Parent $SimPath) -TimeoutSec ($TimeoutMinutes * 60)
    $logPath = [IO.Path]::ChangeExtension($SimPath, '.log')
    $text = $null
    if (Test-Path -LiteralPath $logPath) { $text = Read-TextAuto $logPath }
    $info = Get-LogInfo $text

    if ($r.TimedOut) { $status = 'TIMEOUT'; $note = "killed after $TimeoutMinutes min" }
    elseif ($null -eq $info.Elapsed) {
        $status = 'FAIL'
        if ($info.Problem) { $note = $info.Problem } elseif ($null -eq $text) { $note = 'no .log written' } else { $note = 'log has no elapsed time' }
    }
    elseif ($info.Problem) { $status = 'WARN'; $note = $info.Problem }
    else { $status = 'OK'; $note = '' }

    if (-not $KeepOutputs) {
        $dir = Split-Path -Parent $SimPath
        $base = [IO.Path]::GetFileNameWithoutExtension($SimPath)
        foreach ($ext in @('.raw', '.op.raw')) {
            $p = Join-Path $dir ($base + $ext)
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
        }
    }
    return [pscustomobject]@{
        Wall = $r.Seconds; Elapsed = $info.Elapsed; Solver = $info.Solver
        Status = $status; Note = $note; ExitCode = $r.ExitCode
    }
}

function Export-PortableNetlists([string]$FromDir) {
    # Uses the .net LTspice leaves next to each simulated schematic, or makes one with -netlist.
    New-Item -ItemType Directory -Force -Path $NetlistDir | Out-Null
    $count = 0
    foreach ($n in $BenchFiles) {
        $src = Join-Path $FromDir "$n.net"
        $asc = Join-Path $FromDir "$n.asc"
        if (-not (Test-Path -LiteralPath $src)) {
            [void](Invoke-LTspice -Exe $script:Exe -ArgList @('-netlist', $asc) -WorkingDir $FromDir -TimeoutSec 120)
        }
        if (-not (Test-Path -LiteralPath $src)) {
            [void](Invoke-LTspice -Exe $script:Exe -ArgList @('-b', '-netlist', $asc) -WorkingDir $FromDir -TimeoutSec 120)
        }
        if (Test-Path -LiteralPath $src) {
            $portable = ConvertTo-PortableNetlist (Read-TextAuto $src) $n
            [IO.File]::WriteAllText((Join-Path $NetlistDir "$n.net"), $portable, (New-Object Text.ASCIIEncoding))
            $count++
        } else {
            Write-Warning "Could not create a netlist for $n."
        }
    }
    $src = @(
        "Netlists exported $((Get-Date).ToString("yyyy-MM-dd'T'HH:mm:sszzz", $Inv))",
        "by $($script:Exe) version $($script:ExeVersion) on $env:COMPUTERNAME",
        'Paths in .lib/.include lines were reduced to file names; the benchmark scripts',
        'resolve them against the local LTspice library on each machine.'
    )
    Set-Content -LiteralPath (Join-Path $NetlistDir 'SOURCE.txt') -Value $src -Encoding ASCII
    return $count
}

# ---------------------------------------------------------------------------
# System information
# ---------------------------------------------------------------------------

function Get-SystemInfo {
    $i = [ordered]@{}
    $cs = Get-OrNull { Get-CimInstance Win32_ComputerSystem }
    $os = Get-OrNull { Get-CimInstance Win32_OperatingSystem }
    $cpu = @(Get-OrNull { Get-CimInstance Win32_Processor })
    $mem = @(Get-OrNull { Get-CimInstance Win32_PhysicalMemory })
    $cv = Get-OrNull { Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' }

    $i['host'] = $env:COMPUTERNAME
    $i['platform'] = 'windows'
    if ($os) {
        $disp = ''
        if ($cv -and $cv.PSObject.Properties['DisplayVersion']) { $disp = ' ' + $cv.DisplayVersion }
        $ubr = ''
        if ($cv -and $cv.PSObject.Properties['UBR']) { $ubr = '.' + $cv.UBR }
        $i['os'] = '{0}{1} (build {2}{3})' -f $os.Caption.Trim(), $disp, $os.BuildNumber, $ubr
    } else { $i['os'] = [Environment]::OSVersion.VersionString }
    if ($cs) { $i['system'] = ('{0} {1}' -f $cs.Manufacturer, $cs.Model).Trim() } else { $i['system'] = '' }

    if ($cpu.Count -gt 0) {
        $archMap = @{ 0 = 'x86'; 5 = 'ARM'; 9 = 'x64'; 12 = 'ARM64' }
        $i['cpu'] = ($cpu[0].Name -replace '\s+', ' ').Trim()
        $i['cpu_arch'] = if ($archMap.ContainsKey([int]$cpu[0].Architecture)) { $archMap[[int]$cpu[0].Architecture] } else { [string]$cpu[0].Architecture }
        $i['cpu_sockets'] = $cpu.Count
        $i['cpu_cores'] = ($cpu | Measure-Object -Property NumberOfCores -Sum).Sum
        $i['cpu_threads'] = ($cpu | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        $i['cpu_max_mhz'] = $cpu[0].MaxClockSpeed
    } else {
        $i['cpu'] = $env:PROCESSOR_IDENTIFIER; $i['cpu_arch'] = $env:PROCESSOR_ARCHITECTURE
        $i['cpu_sockets'] = ''; $i['cpu_cores'] = ''; $i['cpu_threads'] = [Environment]::ProcessorCount; $i['cpu_max_mhz'] = ''
    }

    $i['ram_gb'] = if ($cs) { Fmt ($cs.TotalPhysicalMemory / 1GB) '0.0' } else { '' }
    $i['ram_modules'] = $mem.Count
    $speeds = @($mem | ForEach-Object {
            if ($_.PSObject.Properties['ConfiguredClockSpeed'] -and $_.ConfiguredClockSpeed) { $_.ConfiguredClockSpeed } else { $_.Speed }
        } | Where-Object { $_ } | Sort-Object -Unique)
    $i['ram_speed_mts'] = ($speeds -join '/')

    # Power plan, Windows 10/11 power mode slider, AC/battery
    $scheme = Get-OrNull { (powercfg /getactivescheme) -join ' ' }
    if ($scheme -and $scheme -match '\(([^)]+)\)\s*$') { $i['power_plan'] = $Matches[1] } else { $i['power_plan'] = Clean $scheme }
    $overlayNames = @{
        '00000000-0000-0000-0000-000000000000' = 'Balanced'
        '961cc777-2547-4f9d-8174-7d86181b8a7a' = 'Best power efficiency'
        '3af9b8d9-7c97-431d-ad78-34a8bfea439f' = 'Better performance'
        'ded574b5-45a0-4f42-8737-46345c09c238' = 'Best performance'
    }
    $ov = Get-OrNull { Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' }
    foreach ($pair in @(@('power_mode_ac', 'ActiveOverlayAcPowerScheme'), @('power_mode_dc', 'ActiveOverlayDcPowerScheme'))) {
        $val = ''
        if ($ov -and $ov.PSObject.Properties[$pair[1]]) {
            $g = ([string]$ov.($pair[1])).ToLowerInvariant()
            $val = if ($overlayNames.ContainsKey($g)) { "$($overlayNames[$g]) ($g)" } else { $g }
        }
        $i[$pair[0]] = $val
    }
    $line = Get-OrNull { Add-Type -AssemblyName System.Windows.Forms; [string][System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus }
    $bat = @(Get-OrNull { Get-CimInstance Win32_Battery })
    if ($bat.Count -eq 0) { $i['power_source'] = 'AC (no battery)' }
    else {
        $src = if ($line -eq 'Online') { 'AC' } elseif ($line -eq 'Offline') { 'BATTERY' } elseif ($bat[0].BatteryStatus -eq 1) { 'BATTERY' } else { 'AC' }
        $i['power_source'] = "$src, battery $($bat[0].EstimatedChargeRemaining)%"
    }

    # Antivirus (real-time scanning slows LTspice's many small .raw writes)
    $mp = Get-OrNull { Get-MpComputerStatus }
    $i['defender_realtime'] = if ($mp) { [string]$mp.RealTimeProtectionEnabled } else { 'unknown' }
    $excluded = 'unknown (run as admin to check)'
    $pref = Get-OrNull { Get-MpPreference }
    if ($pref -and $pref.ExclusionPath) {
        $paths = @($pref.ExclusionPath)
        if (-not ($paths -match '^N/A')) {
            $excluded = 'False'
            # Exclusions may be stored in 8.3 short form (e.g. C:\Users\JEREMY~1\...) when the
            # user name contains a space, so compare against both the long and short work-dir paths.
            $forms = @($script:WorkDirFull)
            $short = Get-OrNull { (New-Object -ComObject Scripting.FileSystemObject).GetFolder($script:WorkDirFull).ShortPath }
            if ($short) { $forms += $short }
            foreach ($x in $paths) {
                if (-not $x) { continue }
                $xp = [Environment]::ExpandEnvironmentVariables($x).TrimEnd('\')
                $xl = Get-OrNull { (Get-Item -LiteralPath $xp -ErrorAction Stop).FullName.TrimEnd('\') }
                foreach ($cand in @($xp, $xl)) {
                    if (-not $cand) { continue }
                    foreach ($f in $forms) {
                        if ($f.Equals($cand, [StringComparison]::OrdinalIgnoreCase) -or
                            $f.StartsWith($cand + '\', [StringComparison]::OrdinalIgnoreCase)) { $excluded = 'True' }
                    }
                }
            }
        }
    } elseif ($pref) { $excluded = 'False' }
    $i['defender_workdir_excluded'] = $excluded
    $av = @(Get-OrNull { Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct } | ForEach-Object { $_.displayName })
    $i['antivirus'] = Clean (($av | Sort-Object -Unique) -join '; ')

    $i['powershell'] = $PSVersionTable.PSVersion.ToString()
    $isAdmin = Get-OrNull { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    $i['elevated'] = [string][bool]$isAdmin
    return $i
}

function Get-LTspiceSettings {
    # Best effort: thread count / solver lines from the LTspice .ini, if one exists.
    $files = @()
    if ($env:APPDATA) { $files += (Join-Path $env:APPDATA 'LTspice.ini'); $files += (Join-Path $env:APPDATA 'LTspiceXVII.ini') }
    if ($env:LOCALAPPDATA) { $files += (Join-Path $env:LOCALAPPDATA 'LTspice\LTspice.ini') }
    foreach ($f in $files) {
        if (Test-Path -LiteralPath $f) {
            $hits = @(Get-OrNull { Read-TextAuto $f } | ForEach-Object { $_ -split "`r?`n" } |
                    Where-Object { $_ -match '(?i)^\s*[^=]*(thread|solver)[^=]*=' } | Select-Object -First 6)
            return (Clean (($hits | ForEach-Object { $_.Trim() }) -join '; '))
        }
    }
    return ''
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

$exitCode = 0
$keptAwake = $false
try {
    Write-Host 'LTspice Benchmark' -ForegroundColor Green
    Write-Host "script $ScriptVersion  |  PowerShell $($PSVersionTable.PSVersion)"

    $script:Exe = Find-LTspice $LTspicePath
    if (-not $script:Exe) {
        throw ("LTspice was not found. Install it from https://www.analog.com/ltspice, start it once from the Start menu " +
            "(that unpacks its libraries), then run this again - or pass -LTspicePath 'C:\path\to\LTspice.exe'.")
    }
    $vi = (Get-Item -LiteralPath $script:Exe).VersionInfo
    $script:ExeVersion = if ($vi.FileVersion) { ($vi.FileVersion -replace '\s', '') } else { $vi.ProductVersion }
    $exeArch = Get-PeMachine $script:Exe
    Write-Host "LTspice: $($script:Exe)  (version $($script:ExeVersion), $exeArch)"

    $running = @(Get-Process -Name 'LTspice', 'XVIIx64' -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        Write-Warning 'LTspice is already open. Close it for clean results (it competes for the CPU).'
    }

    # Scratch folder (only our own files in it are ever deleted)
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    $script:WorkDirFull = (Get-Item -LiteralPath $WorkDir).FullName
    foreach ($n in ($BenchFiles + 'Baseline')) {
        Get-ChildItem -LiteralPath $script:WorkDirFull -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "$n.*" } | Remove-Item -Force -ErrorAction SilentlyContinue
    }

    # Keep the PC awake while the benchmark runs (reverted at the end).
    try {
        Add-Type -Namespace LtBench -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
        [void][LtBench.Power]::SetThreadExecutionState([uint32]2147483649)   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
        $keptAwake = $true
    } catch { }

    # Inputs
    $missingLibs = New-Object System.Collections.Generic.List[string]
    if ($UseNetlists) {
        $inputMode = 'netlist'
        foreach ($n in $BenchFiles) {
            if (-not (Test-Path -LiteralPath (Join-Path $NetlistDir "$n.net"))) {
                throw "netlists\$n.net is missing. Run Export-Netlists.bat (or benchmark.ps1 -ExportNetlistsOnly) first."
            }
        }
        $libRoots = Get-WinLibRoots $script:Exe
        if ($libRoots.Count -eq 0) { throw 'No LTspice library folder found. Start LTspice once from the Start menu so it unpacks its libraries.' }
        Write-Host "Indexing LTspice library in $($libRoots -join '; ') ..."
        $libIndex = Get-LibIndex $libRoots
        foreach ($n in $BenchFiles) {
            $text = Resolve-NetlistLibs (Read-TextAuto (Join-Path $NetlistDir "$n.net")) $libIndex $missingLibs
            [IO.File]::WriteAllText((Join-Path $script:WorkDirFull "$n.net"), $text, (New-Object Text.ASCIIEncoding))
        }
        Copy-Item -LiteralPath (Join-Path $ScriptDir 'Baseline.net') -Destination $script:WorkDirFull -Force
        $ext = '.net'
        if ($missingLibs.Count -gt 0) { Write-Warning ('Library files not found locally: ' + (($missingLibs | Sort-Object -Unique) -join ', ')) }
    } else {
        $inputMode = 'schematic'
        foreach ($n in ($BenchFiles + 'Baseline')) {
            $src = Join-Path $ScriptDir "$n.asc"
            if (-not (Test-Path -LiteralPath $src)) { throw "$n.asc is missing from $ScriptDir." }
            Copy-Item -LiteralPath $src -Destination $script:WorkDirFull -Force
        }
        $ext = '.asc'
    }

    if ($ExportNetlistsOnly) {
        if ($UseNetlists) { throw '-ExportNetlistsOnly and -UseNetlists cannot be combined.' }
        Write-Section 'Exporting portable netlists'
        $c = Export-PortableNetlists $script:WorkDirFull
        Write-Host "$c of $($BenchFiles.Count) netlists written to $NetlistDir"
        if ($c -ne $BenchFiles.Count) { $exitCode = 1 }
        return
    }

    Write-Section 'System'
    $sys = Get-SystemInfo
    Write-Host "$($sys['cpu'])  |  $($sys['cpu_cores']) cores / $($sys['cpu_threads']) threads  |  $($sys['ram_gb']) GB RAM"
    Write-Host "$($sys['os'])  |  power: $($sys['power_source']), plan $($sys['power_plan'])"
    if ($sys['cpu_arch'] -eq 'ARM64' -and $exeArch -ne 'ARM64') { Write-Host 'Note: x64 LTspice on an ARM64 PC runs under emulation (Prism).' -ForegroundColor Yellow }
    if ($sys['power_source'] -like 'BATTERY*') { Write-Warning 'Running on battery - plug in for comparable results.' }
    if ($sys['defender_realtime'] -eq 'True' -and $sys['defender_workdir_excluded'] -ne 'True') {
        Write-Host "Note: Defender real-time scanning is on for $($script:WorkDirFull); results will be slower (see README)." -ForegroundColor Yellow
    }

    # Baseline: LTspice start-up + a trivial circuit
    Write-Section 'Baseline (LTspice start-up)'
    $basePath = Join-Path $script:WorkDirFull "Baseline$ext"
    $warm = Invoke-Sim $basePath
    if ($warm.Status -eq 'FAIL' -or $warm.Status -eq 'TIMEOUT') {
        throw ("LTspice did not finish the baseline circuit in batch mode ($($warm.Status): $($warm.Note)). " +
            'Start LTspice once from the Start menu, close it, and try again.')
    }
    $baseTimes = @()
    for ($b = 0; $b -lt $BaselineRuns; $b++) {
        $baseTimes += (Invoke-Sim $basePath).Wall
        Start-Sleep -Milliseconds 500
    }
    $baseline = Get-Median $baseTimes
    $baseMin = ($baseTimes | Measure-Object -Minimum).Minimum
    $baseMax = ($baseTimes | Measure-Object -Maximum).Maximum
    Write-Host ("median start-up time: {0} s  (min {1}, max {2}, warm-up {3})" -f (Fmt $baseline), (Fmt $baseMin), (Fmt $baseMax), (Fmt $warm.Wall))

    # Benchmark
    $runs = New-Object System.Collections.Generic.List[object]
    $t0 = Get-Date
    for ($it = 1; $it -le $Iterations; $it++) {
        Write-Section "Iteration $it of $Iterations"
        $k = 0
        foreach ($n in $BenchFiles) {
            $k++
            Write-Host -NoNewline ("[{0}/{1}] {2,-14} " -f $k, $BenchFiles.Count, $n)
            $r = Invoke-Sim (Join-Path $script:WorkDirFull "$n$ext")
            $net = $r.Wall - $baseline
            $runs.Add([pscustomobject]@{
                    Iter = $it; File = $n; Wall = $r.Wall; Net = $net; Elapsed = $r.Elapsed
                    Solver = $r.Solver; Status = $r.Status; Note = $r.Note
                })
            $color = switch ($r.Status) { 'OK' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
            $el = if ($null -ne $r.Elapsed) { Fmt $r.Elapsed } else { 'n/a' }
            Write-Host -NoNewline ("{0,9} s net   (LTspice {1} s)  " -f (Fmt $net), $el)
            Write-Host $r.Status -ForegroundColor $color
            if ($r.Note) { Write-Host "      $($r.Note)" -ForegroundColor DarkGray }
            Start-Sleep -Seconds 1
        }
    }
    $duration = ((Get-Date) - $t0).TotalSeconds

    # Summary (median per circuit)
    $rank = @{ 'OK' = 0; 'WARN' = 1; 'FAIL' = 2; 'TIMEOUT' = 3 }
    $summary = foreach ($n in $BenchFiles) {
        $rs = @($runs | Where-Object { $_.File -eq $n })
        $worst = ($rs | Sort-Object { $rank[$_.Status] } -Descending | Select-Object -First 1).Status
        [pscustomobject]@{
            File = $n
            Wall = Get-Median ($rs | ForEach-Object { $_.Wall })
            Net = Get-Median ($rs | ForEach-Object { $_.Net })
            Elapsed = Get-Median ($rs | ForEach-Object { $_.Elapsed })
            Status = $worst
        }
    }
    $totNet = ($summary | Measure-Object -Property Net -Sum).Sum
    $totWall = ($summary | Measure-Object -Property Wall -Sum).Sum
    $elVals = @($summary | Where-Object { $null -ne $_.Elapsed })
    $totEl = if ($elVals.Count -eq $BenchFiles.Count) { ($elVals | Measure-Object -Property Elapsed -Sum).Sum } else { $null }
    $allOk = -not ($summary | Where-Object { $_.Status -ne 'OK' -and $_.Status -ne 'WARN' })

    Write-Section 'Summary'
    $summary | Format-Table -AutoSize @{ n = 'File'; e = { $_.File } },
        @{ n = 'Net s'; e = { Fmt $_.Net }; a = 'right' },
        @{ n = 'LTspice s'; e = { Fmt $_.Elapsed }; a = 'right' },
        @{ n = 'Wall s'; e = { Fmt $_.Wall }; a = 'right' },
        @{ n = 'Status'; e = { $_.Status } } | Out-Host
    Write-Host ('Total time: {0} seconds (sum of net times, comparable with v1 "Total time")' -f (Fmt $totNet)) -ForegroundColor Green
    if ($null -ne $totEl) { Write-Host ('LTspice solver total: {0} seconds' -f (Fmt $totEl)) }

    # Portable netlists for the macOS benchmark (only when not present yet)
    if (-not $UseNetlists -and -not (Test-Path -LiteralPath (Join-Path $NetlistDir 'SOURCE.txt'))) {
        Write-Section 'Exporting portable netlists (for the macOS benchmark)'
        $c = Export-PortableNetlists $script:WorkDirFull
        Write-Host "$c netlists written to $NetlistDir"
    }

    # Result block
    $sb = New-Object System.Text.StringBuilder
    $add = { param([string]$s) [void]$sb.AppendLine($s) }
    & $add '===== BEGIN LTSPICE BENCHMARK RESULT ====='
    & $add 'format: ltspice-bench/2'
    & $add "script_version: $ScriptVersion"
    & $add "tag: $(Clean $Tag)"
    & $add "timestamp: $((Get-Date).ToString("yyyy-MM-dd'T'HH:mm:sszzz", $Inv))"
    foreach ($key in $sys.Keys) { & $add ("{0}: {1}" -f $key, (Clean ([string]$sys[$key]))) }
    & $add "ltspice_path: $($script:Exe)"
    & $add "ltspice_version: $($script:ExeVersion)"
    & $add "ltspice_binary_arch: $exeArch"
    & $add "ltspice_run_arch: $(if ($sys['cpu_arch'] -eq 'ARM64' -and $exeArch -eq 'x64') { 'x64 (emulated on ARM64)' } else { $exeArch })"
    & $add "ltspice_settings: $(Get-LTspiceSettings)"
    & $add "input_mode: $inputMode"
    & $add "missing_libs: $(Clean (($missingLibs | Sort-Object -Unique) -join ' '))"
    & $add "workdir: $($script:WorkDirFull)"
    & $add "iterations: $Iterations"
    & $add "baseline_runs: $BaselineRuns"
    & $add "baseline_median_s: $(Fmt $baseline)"
    & $add "baseline_min_s: $(Fmt $baseMin)"
    & $add "baseline_max_s: $(Fmt $baseMax)"
    & $add "benchmark_duration_s: $(Fmt $duration '0.0')"
    & $add '-- runs --'
    & $add 'iter,file,wall_s,net_s,ltspice_elapsed_s,solver,status,note'
    foreach ($r in $runs) {
        & $add ('{0},{1},{2},{3},{4},{5},{6},{7}' -f $r.Iter, $r.File, (Fmt $r.Wall), (Fmt $r.Net), (Fmt $r.Elapsed), (Clean $r.Solver), $r.Status, (Clean $r.Note))
    }
    & $add '-- summary (median per file) --'
    & $add 'file,wall_s,net_s,ltspice_elapsed_s,status'
    foreach ($s in $summary) { & $add ('{0},{1},{2},{3},{4}' -f $s.File, (Fmt $s.Wall), (Fmt $s.Net), (Fmt $s.Elapsed), $s.Status) }
    & $add "total_net_s: $(Fmt $totNet)"
    & $add "total_wall_s: $(Fmt $totWall)"
    & $add "total_ltspice_elapsed_s: $(Fmt $totEl)"
    & $add "all_ok: $allOk"
    & $add '===== END LTSPICE BENCHMARK RESULT ====='
    $block = $sb.ToString()

    Add-Content -LiteralPath $ReportFile -Value ($block + [Environment]::NewLine) -Encoding ASCII
    Write-Host ''
    Write-Host "Result appended to $ReportFile" -ForegroundColor Green
    $copied = Get-OrNull { Set-Clipboard -Value $block; $true }
    if ($copied) { Write-Host 'The result block is also on the clipboard - paste it into the chat.' -ForegroundColor Green }
    if (-not $allOk) { $exitCode = 1 }
}
catch {
    $exitCode = 1
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    if ($keptAwake) { try { [void][LtBench.Power]::SetThreadExecutionState([uint32]2147483648) } catch { } }
    if (-not $NoPause) {
        Write-Host ''
        [void](Read-Host 'Press Enter to exit')
    }
}
exit $exitCode
