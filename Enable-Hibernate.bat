@echo off
REM Turns on Windows hibernation (needed for PowerGuard to hibernate). Asks for admin rights.
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powercfg /hibernate on
if %errorlevel%==0 (echo Hibernation is now enabled.) else (echo Could not enable hibernation.)
pause
