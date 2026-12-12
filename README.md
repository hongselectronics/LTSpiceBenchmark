# LTSpiceBenchmark

LTspice performance benchmark for **Windows 10/11** (x64 and ARM64) and **macOS** (Apple silicon and Intel).

> Based on **[LTSpiceBenchmark by Eric Sims](https://github.com/ericsims/LTSpiceBenchmark)** (2020). The benchmark idea, the six circuits and the original PowerShell script are his. This version keeps his circuits unchanged, so its **Total time** stays comparable with results from the original. It updates the tooling for current LTspice releases and adds a macOS version. See [Credits](#credits).

Six circuits run in LTspice batch mode:
- a DC operating point
- two switching-regulator start-ups
- a 1,001-step Monte Carlo AC sweep
- a stepped settling-time sweep
- an electrometer transient

The script times each run with a wall clock and also reads LTspice's own solver time ("Total elapsed time") from its log. At the end it prints a result block you can compare across machines.

## Quick start

### Windows 10 / 11

1. Install [LTspice](https://www.analog.com/ltspice). Start it once from the Start menu, then close it, so it unpacks its component library.
2. Download or clone this repository.
3. Double-click **`Run-Benchmark.bat`**. The run takes about 1.5–5 minutes, depending on `-Iterations`.
4. The result block is appended to `LTSpiceBenchmarkReport.txt` and copied to the clipboard.

For comparable numbers, run it from an **Administrator** PowerShell with Defender's real-time scanning excluded from the scratch folder:

```powershell
Add-MpPreference -ExclusionPath "$env:TEMP\LTSpiceBenchmark_work"
cd path\to\LTSpiceBenchmark
.\Run-Benchmark.bat -Iterations 3 -Tag "Defender excluded"
# afterwards, if you like:
Remove-MpPreference -ExclusionPath "$env:TEMP\LTSpiceBenchmark_work"
```

Without the exclusion, Defender scans each small write LTspice makes to its results file. Eric Sims spotted this in 2020: his original README said to turn off real-time protection for this reason. Measured here, Defender made the MonteCarlo circuit **4.5× slower** on a Ryzen 9 5950X (28.1 s vs 6.2 s). The exclusion above gets the same speed without switching off protection for the whole PC. The report records Defender's state, so results with and without the exclusion aren't mixed up silently.

Options (for the `.bat` or `benchmark.ps1`):

| Option | Meaning |
|---|---|
| `-Iterations N` | Run the suite N times and report the median per circuit (default 1) |
| `-Tag "text"` | Label stored with the result |
| `-LTspicePath <exe>` | Use a specific `LTspice.exe` / `XVIIx64.exe` |
| `-TimeoutMinutes N` | Time limit per circuit (default 30) |
| `-UseNetlists` | Run `netlists\*.net` instead of the schematics |
| `-ExportNetlistsOnly` | Only write `netlists\` (same as `Export-Netlists.bat`) |
| `-KeepOutputs` | Keep the `.raw` waveform files |

### macOS

1. Install LTspice for macOS. Open it once from Finder, then quit it.
2. In Terminal:
   ```
   cd path/to/LTSpiceBenchmark
   zsh benchmark_macos.command --iterations 3
   ```
   You can also double-click `benchmark_macos.command`. The first time, macOS may block it as a downloaded script: right-click it, choose Open, then confirm.

**Apple silicon note:** ADI's current Mac build (LTspice 26.x) is Intel x86-64 only. On Apple silicon it runs under Rosetta 2, and the result records this as `ltspice_run_arch: x86_64 (Rosetta 2)`. The older LTspice 17.2.4 for Mac, marked end-of-support, includes native arm64 code. On a universal build, `--arch arm64` and `--arch x86_64` measure Rosetta's cost directly. If LTspice asks for Rosetta: `softwareupdate --install-rosetta --agree-to-license`.

| Option | Meaning |
|---|---|
| `--iterations N` | Run the suite N times and report medians |
| `--tag TEXT` | Label stored with the result |
| `--ltspice PATH` | A specific `LTspice.app` |
| `--arch auto\|arm64\|x86_64` | Force native or Rosetta on a universal build |
| `--use-netlists` | Run `netlists/*.net` (exported on Windows) for Mac builds that can't run schematics in batch mode |
| `--timeout-min N`, `--keep-outputs`, `--lib-dir DIR`, `--workdir DIR`, `--no-pause` | As named |

## Tips for comparable results

- Plug laptops in. On Windows, set the same power mode on each machine (Settings → System → Power). On a Mac, turn off Low Power Mode. The report records all of these.
- Quit LTspice and other heavy apps before running.
- Use `-Iterations 3` / `--iterations 3`. In testing, Windows machines varied up to ~10% run to run on some circuits; the Macs stayed within ~2%.
- Compare the same LTspice version where possible. Model libraries and solver defaults change between releases.

## Reading the result

```
===== BEGIN LTSPICE BENCHMARK RESULT =====
format: ltspice-bench/2
...
-- summary (median per file) --
file,wall_s,net_s,ltspice_elapsed_s,status
...
total_net_s: 63.681
total_wall_s: 66.009
total_ltspice_elapsed_s: 63.580
all_ok: True
===== END LTSPICE BENCHMARK RESULT =====
```

- **`ltspice_elapsed_s`**: LTspice's own solver time from its log. It leaves out start-up, so it's the cleanest CPU comparison.
- **`wall_s`**: launch to exit, which is what you actually wait for.
- **`net_s`**: wall time minus the median LTspice start-up time. `total_net_s` corresponds to the original benchmark's "Total time".
- The report also records system, power, antivirus and LTspice version details. Hostnames and the Windows scratch path are included, so check them before you post a result publicly.

## Results

LTspice 26.2.1, median of 3 runs, Windows machines with the Defender exclusion. Times in seconds.

| Machine | LT3845 | BuckBoost | MonteCarlo | SettleTime | Electrometer | **Solver total** | Start-up | **Wall total** |
|---|---|---|---|---|---|---|---|---|
| MacBook Air M3 (Rosetta 2) | 4.18 | 8.14 | 6.92 | 17.16 | 20.79 | **57.4** | 3.65 | 79.2 |
| Dell G16, Core i9-13900HX | 4.30 | 9.54 | 6.97 | 22.75 | 19.97 | **63.6** | 0.39 | **66.0** |
| MacBook Pro M1 Max (Rosetta 2) | 4.84 | 9.36 | 9.32 | 19.71 | 26.08 | **69.5** | 6.29 | 105.6 |
| Desktop, Ryzen 9 5950X | 5.15 | 10.78 | 6.84 | 24.19 | 26.79 | **73.8** | 0.86 | 79.2 |

DCopPnt solves in under 0.25 s on every machine. It is left out of the columns but included in the totals.

What the results show so far:
- **Single-core speed matters more than core count.** A 4-performance-core M3 beats a 16-core 5950X.
- **On Windows, LTspice starts about 10× faster than on the Macs.** That's why the Dell wins on wall-clock time.

The original v1 reference was a Xeon E5-2670 running LTspice XVII, at a total of 301.4 s. It used a different LTspice version, so it doesn't compare directly.

## Files

| File | Purpose |
|---|---|
| `Run-Benchmark.bat` | Windows launcher |
| `Export-Netlists.bat` | Writes `netlists\` only |
| `benchmark.ps1` | Windows benchmark |
| `benchmark_macos.command` | macOS benchmark (zsh) |
| `DCopPnt.asc`, `LT3845_TA01.asc`, `BuckBoost.asc`, `MonteCarlo.asc`, `SettleTime.asc`, `Electrometer.asc` | Benchmark circuits, unchanged from Eric Sims' original |
| `Baseline.asc`, `Baseline.net` | Tiny circuit used to measure LTspice start-up |
| `netlists/` | Created by the Windows script; used by `-UseNetlists` / `--use-netlists` |

## See also

- [QSpiceBenchmark](https://github.com/hongselectronics/QSpiceBenchmark): the same approach for Qorvo QSpice. It reuses four of these circuits, so the two simulators can be compared on the same machine.

## Credits

- **Eric Sims** ([@ericsims](https://github.com/ericsims)) created [LTSpiceBenchmark](https://github.com/ericsims/LTSpiceBenchmark) in March 2020. The concept, the six benchmark circuits and the original timing script are his work, and this project exists because of it. He also first identified Windows Defender's real-time scanning as the bottleneck on MonteCarlo-style runs.
- Some benchmark circuits are derived from Linear Technology / Analog Devices LTspice example schematics, which carry their own notices inside the files.
- Version 2 (the Windows rewrite, the macOS port and the result format) by Jeremy Hong. See [CHANGELOG.md](CHANGELOG.md).

## License

MIT. See [LICENSE](LICENSE). The original copyright notice by Eric Sims is kept, as the MIT license requires.
