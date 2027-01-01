@echo off
chcp 936 >nul
setlocal
set "ROOT=%~dp0.."
echo === 彻底停用 Windows 自动更新 ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\Disable-WindowsUpdate.ps1"
echo.
pause