@echo off
chcp 65001 >nul 2>&1
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0upload-github.ps1" %*
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo Upload failed, exit code %RC%.
if "%RC%"=="0" echo Done. Check the repository URL printed above.
echo Press any key to close...
pause >nul
exit /b %RC%
