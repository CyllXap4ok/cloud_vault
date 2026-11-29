@echo off
rem Double-click this file to start the local "Vault Cloud" server.
rem Autostart at Windows logon: run install-autostart.ps1 once.
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-server.ps1" %*
echo.
pause
