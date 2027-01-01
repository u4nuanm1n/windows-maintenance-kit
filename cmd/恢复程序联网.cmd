@echo off
chcp 936 >nul
setlocal
set "ROOT=%~dp0.."
echo === 恢复某个程序的网络访问 ===
echo.
set /p "NAME=之前设置的规则名称： "
if "%NAME%"=="" goto :eof
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\Block-AppNetwork.ps1" -AppName "%NAME%" -Restore
echo.
pause