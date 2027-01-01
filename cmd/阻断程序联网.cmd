@echo off
chcp 936 >nul
setlocal
set "ROOT=%~dp0.."
echo === 阻断某个程序的全部网络访问 ===
echo 需要管理员权限，脚本会自动弹出 UAC。
echo.
set /p "TARGET=程序目录（可把文件夹拖进来）： "
if "%TARGET%"=="" goto :eof
set "TARGET=%TARGET:"=%"
set /p "NAME=规则名称（回车则用目录名）： "
if "%NAME%"=="" for %%I in ("%TARGET%") do set "NAME=%%~nxI"
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\Block-AppNetwork.ps1" -AppPath "%TARGET%" -AppName "%NAME%"
echo.
pause