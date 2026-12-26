@echo off
setlocal
set "shell=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not exist "%shell%" set "shell=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%shell%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0Set-PicPickStartup.ps1" -Action Restore
if errorlevel 1 (
    echo Restore did not complete. Check the PicPick Start entry and backup.
    pause
    exit /b 1
)
echo Original PicPick startup restored.
pause
