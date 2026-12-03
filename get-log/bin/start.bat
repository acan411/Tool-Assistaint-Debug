@echo off
setlocal
cd /d "%~dp0.."
if not exist "logs" mkdir "logs"
>>"logs\console.log" echo ==================== %time% START ====================
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Get-Log.ps1"
if errorlevel 1 pause
exit
