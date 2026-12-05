@echo off
rem 立即检查并安装更新；结果写到 logs\update-report.txt
cd /d "%~dp0"
FolderSyncer.exe --update
IF EXIST "logs\update-report.txt" (
  type "logs\update-report.txt"
) ELSE (
  echo 没有生成报告，检查程序是否在运行。
)
pause