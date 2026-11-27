@echo off
setlocal
cd /d "%~dp0"
if not exist "logs" mkdir "logs"
>>"logs\console.log" echo.
>>"logs\console.log" echo ==================== %time% START ====================
wscript //nologo //B "%~dp0bin\Launch.vbs"
exit
