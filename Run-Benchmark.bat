@echo off
rem Runs the LTspice benchmark. Extra arguments are passed through, e.g.
rem   Run-Benchmark.bat -Iterations 3 -Tag "Best performance"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0benchmark.ps1" %*
