@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0FileIconHandler.ps1"
if errorlevel 1 (
    echo.
    echo FileIconHandler failed to start. Re-running in a visible window to show the error...
    echo.
    powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0FileIconHandler.ps1"
    echo.
    echo If no specific error is shown above, check Data\log.txt if it exists.
    echo.
    pause
)
