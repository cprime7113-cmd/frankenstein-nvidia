@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0dev\tools\performance-overlay.ps1"
endlocal
