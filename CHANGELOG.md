# Changelog

## 2.1.1 (December 2026)

- **Windows:** fixed the netlist export for circuits whose LTspice instance names use `§`, such as Electrometer's `L§T3a` transformer windings. The `§` was written as `?`, which broke those circuits in `-UseNetlists` / `--use-netlists` mode. The export now writes them as plain names (`LT3a`) and updates the coupling (`K`) statements to match. Re-export with `Export-Netlists.bat` if you made netlists with 2.0 or 2.1.
- README links to the companion [QSpiceBenchmark](https://github.com/hongselectronics/QSpiceBenchmark).

## 2.1 (December 2026)

- **macOS:** runs the schematics (`.asc`) by default. This works with LTspice 26 for Mac, so no netlists from a Windows machine are needed. `--use-netlists` keeps the netlist path for older Mac builds.
- **Windows:** the Defender exclusion check now also matches exclusions that Windows stored as 8.3 short paths. This happens when the user name contains a space, e.g. `C:\Users\JEREMY~1\...`.
- Credits to Eric Sims added to both script headers.

## 2.0 (December 2026)

A rewrite of the Windows script and a new macOS version. The circuits are unchanged from 1.0.

**Windows** (`benchmark.ps1`):
- Finds LTspice XVII, 24.x and 26.x, whether installed per user or for all users. `-LTspicePath` overrides it.
- Works on PowerShell 5.1 and 7.x (`Get-CimInstance` replaces the removed `Get-WmiObject`).
- Uses absolute paths, so it can be started from any folder. Scratch files go to `%TEMP%`, outside OneDrive-synced folders.
- Measures the start-up baseline with a real circuit, `Baseline.asc`, instead of a file that doesn't exist. LTspice 24 and later can hang on a dialog for a missing file.
- Adds a timeout for each circuit and reads each LTspice `.log` to detect failures.
- Records LTspice's own solver time ("Total elapsed time") alongside wall-clock time.
- Adds `-Iterations N`, which reports medians.
- Writes a structured result block, `format: ltspice-bench/2`, recording:
  - OS, CPU, RAM and power settings
  - Defender state and the LTspice version and architecture
  It's appended to `LTSpiceBenchmarkReport.txt` and copied to the clipboard.
- Keeps the PC awake during the run. Detects x64 emulation on ARM64 PCs.
- Exports portable netlists to `netlists/`.
- `Run-Benchmark.bat` and `Export-Netlists.bat` launchers bypass the execution policy for this script only.

**macOS** (`benchmark_macos.command`, new):
- zsh script for Apple silicon and Intel Macs. It produces the same result block as the Windows script.
- Reports whether LTspice runs natively or under Rosetta 2. `--arch arm64|x86_64` forces one on a universal build.
- Turns library paths into absolute paths when running netlists, and adds the standard model libraries the circuits use.

## 1.0 (March 2020)

Original LTspice XVII benchmark by [Eric Sims](https://github.com/ericsims/LTSpiceBenchmark): six circuits and a PowerShell timing script. His notes already identified Windows Defender's real-time protection as the bottleneck on MonteCarlo-style runs.
