@echo off
setlocal
cd /d "%~dp0"
if not exist "restart_node.ps1" (
  echo restart_node.ps1 not found next to this file.
  pause & exit /b 1
)
echo Installing/loading PS2EXE for current user...
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$ErrorActionPreference='Stop'; if (-not (Get-Module -ListAvailable ps2exe)) { Install-PackageProvider NuGet -Force -Scope CurrentUser | Out-Null; Install-Module ps2exe -Scope CurrentUser -Force }; Import-Module ps2exe; Invoke-ps2exe -inputFile '.\restart_node.ps1' -outputFile '.\restart_node.exe' -title 'Raven Node Restart' -product 'Raven Node' -version '2.0.0.0' -x64"
if errorlevel 1 (
  echo Build failed.
  pause & exit /b 1
)
echo.
echo Built: %~dp0restart_node.exe
echo Test with: restart_node.exe -DryRun
pause
