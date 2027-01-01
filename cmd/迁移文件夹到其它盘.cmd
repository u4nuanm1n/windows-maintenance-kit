@echo off
chcp 936 >nul
setlocal
set "ROOT=%~dp0.."
echo === 迁移目录到其它盘并留下目录联接 ===
echo 请先关闭正在使用该目录的程序（iTunes、微信等）。
echo.
set /p "SRC=源目录： "
if "%SRC%"=="" goto :eof
set "SRC=%SRC:"=%"
set /p "DST=目标路径（如 D:\iPhoneBackup）： "
if "%DST%"=="" goto :eof
set "DST=%DST:"=%"
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\Move-FolderWithJunction.ps1" -Source "%SRC%" -Target "%DST%"
echo.
pause