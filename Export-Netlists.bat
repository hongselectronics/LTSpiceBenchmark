@echo off
rem Re-creates the portable netlists in .\netlists (used by the macOS benchmark).
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0benchmark.ps1" -ExportNetlistsOnly %*
