@echo off
rem Windows installer: release build, Visual C++ runtime, Inno Setup
rem (app\windows\installer\build.ps1), copied into dist\.
rem   scripts\build-windows.bat [-SkipBuild]
rem Needs Flutter, Rust, Visual Studio (C++) and Inno Setup 6
rem (winget install JRSoftware.InnoSetup).
setlocal
set "ROOT=%~dp0.."
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\app\windows\installer\build.ps1" %*
if errorlevel 1 exit /b 1
if not exist "%ROOT%\dist" mkdir "%ROOT%\dist"
copy /y "%ROOT%\app\build\installer\LocalDrop-*-windows-x64-setup.exe" "%ROOT%\dist\" >nul
if errorlevel 1 exit /b 1
dir /b "%ROOT%\dist\LocalDrop-*-windows-*"
rem Show the result; LOCALDROP_NO_OPEN=1 skips it.
for %%i in ("%ROOT%\dist") do if not defined LOCALDROP_NO_OPEN start "" explorer "%%~fi"
exit /b 0
