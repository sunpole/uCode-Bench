@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\launch.ps1" batch
set "ucode_exit=%errorlevel%"
if "%ucode_exit%"=="2" pause
exit /b %ucode_exit%
