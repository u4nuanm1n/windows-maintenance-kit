@echo off
chcp 936 >nul
setlocal
set "ROOT=%~dp0.."
echo === 恢复 Windows 自动更新 ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\Disable-WindowsUpdate.ps1" -Restore
echo.
pause