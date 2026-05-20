@echo off
setlocal
cd /d "%~dp0"

set "PS1=%~dp0optimize_office_pc_launcherfix.ps1"
if not exist "%PS1%" (
  echo ERROR: optimize_office_pc_launcherfix.ps1 not found in this folder.
  pause
  exit /b 1
)

net session >nul 2>&1
if errorlevel 1 (
  echo Requesting Administrator rights...
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%ComSpec%' -ArgumentList '/c cd /d \"%~dp0\" ^& powershell -NoProfile -ExecutionPolicy Bypass -File \"%PS1%\" -DisableSearch -DisableHibernate -DisableOneDriveStartup -ApplyCurrentUserTweaks ^& echo. ^& echo Done. Check C:\OfficeLite\ for the log. ^& pause' -Verb RunAs"
  exit /b
)

echo ======================================
echo Office Lite Optimization for Windows
echo ======================================
echo.
echo Running with Administrator rights...
echo After completion, check C:\OfficeLite\ for the log.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" -DisableSearch -DisableHibernate -DisableOneDriveStartup -ApplyCurrentUserTweaks
echo.
echo Done. Check C:\OfficeLite\ for the log.
pause
