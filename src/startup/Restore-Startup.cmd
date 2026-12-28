@echo off
setlocal
"%~dp0StartupManager.exe" --restore-all
if errorlevel 1 (
    echo Restore cancelled or incomplete. Check StartupManager.exe.
    pause
    exit /b 1
)
