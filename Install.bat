@echo off
setlocal DisableDelayedExpansion
set "SCRIPT=%~dp0GGSystemMonitor\Install.ps1"

if not exist "%SCRIPT%" (
    echo Install.ps1 was not found at:
    echo   "%SCRIPT%"
    echo.
    echo The release folder must contain Install.bat next to the GGSystemMonitor folder.
    pause
    exit /b 1
)

echo Starting GGSystemMonitor Setup. Windows may ask for administrator permission.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%SCRIPT%"
set "setupStatus=%errorlevel%"
if "%setupStatus%"=="0" exit /b 0

echo.
echo GGSystemMonitor Setup exited with code %setupStatus%. Check the error above.
echo Extract the full release ZIP to a local folder before running Install.bat.
echo If setup started logging, see "%TEMP%\GGSystemMonitor-install.log".
pause
exit /b %setupStatus%
