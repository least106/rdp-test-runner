@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Set-ConsoleStartup.ps1" -Action Restore -Prompt
if errorlevel 1 (
    echo Restore did not complete. Check the backup and the two startup entries.
    pause
    exit /b 1
)
echo Original console startup settings restored.
pause
