@echo off
chcp 65001 >nul
rem 立即检查并安装更新；结果写到 logs\update-report.txt
cd /d "%~dp0"
if not exist "FolderSyncer.exe" (
  echo [X] 这个目录里没有 FolderSyncer.exe，请把本文件放在程序同一个目录。
  pause
  exit /b 1
)
del /q "logs\update-report.txt" 2>nul
FolderSyncer.exe --update
if exist "logs\update-report.txt" (
  type "logs\update-report.txt"
) else (
  echo [X] 没有生成 update-report.txt。
  echo     说明当前这个 FolderSyncer.exe 还不支持 --update（1.1.3 之前没有这个参数），
  echo     请先用新版包里的 FolderSyncer.exe 覆盖本目录的同名文件。
)
echo.
pause