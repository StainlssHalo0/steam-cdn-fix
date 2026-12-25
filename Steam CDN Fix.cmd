@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0steam-cdn-hosts.ps1" %*
echo.
pause
endlocal
