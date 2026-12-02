@echo off
REM Starts PowerGuard in the background (look for the lightning icon in the system tray)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0PowerGuard.ps1"
