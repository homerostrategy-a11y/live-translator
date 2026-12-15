@echo off
setlocal
set "APP_EXE=%~dp0app\build\windows\x64\runner\Release\live_translator_2.exe"
if not exist "%APP_EXE%" (
  echo Live Translator 2 Windows build not found at:
  echo   %APP_EXE%
  echo Run "flutter build windows --release" inside "%~dp0app" first.
  pause
  exit /b 1
)
cd /d "%~dp0"
start "" "%APP_EXE%"
endlocal
