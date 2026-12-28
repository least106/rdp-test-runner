@echo off
setlocal
set "shell=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not exist "%shell%" set "shell=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%shell%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Set-ConsoleStartup.ps1" -Action Restore -Prompt
if errorlevel 1 (
    echo Restore did not complete. Check the backup and the two startup entries.
    pause
    exit /b 1
)
echo Original console startup settings restored.
pause
