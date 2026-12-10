@echo off
rem Popup AutoClicker - create a desktop shortcut, then start the app.
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -LiteralPath '%~dp0' | Unblock-File" >nul 2>&1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0PopupClicker.ps1" -Install
start "" powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0PopupClicker.ps1"
