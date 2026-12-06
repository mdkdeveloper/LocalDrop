@echo off
rem Linux build from Windows through WSL2 (scripts/wsl-build-linux.sh): copies the
rem working tree into WSL, builds there and puts the .tar.gz and .AppImage into dist\.
rem   scripts\build-linux-wsl.bat            build
rem   scripts\build-linux-wsl.bat --setup    first install packages, Rust and Flutter
rem                                          (the same Flutter version as on Windows)
rem The distribution is WSL's default, or LOCALDROP_WSL_DISTRO (e.g. Ubuntu).
setlocal
set "ROOT=%~dp0.."
set "DISTRO_ARG="
if defined LOCALDROP_WSL_DISTRO set "DISTRO_ARG=-d %LOCALDROP_WSL_DISTRO%"
set "ARGS="
if /i "%~1"=="--setup" (
  for /f "tokens=2" %%v in ('call flutter --version 2^>nul ^| findstr /b "Flutter"') do set "ARGS=--setup %%v"
  if not defined ARGS set "ARGS=--setup"
)
wsl %DISTRO_ARG% --cd "%ROOT%" -- bash scripts/wsl-build-linux.sh %ARGS%
if errorlevel 1 exit /b 1
rem Show the result; LOCALDROP_NO_OPEN=1 skips it.
for %%i in ("%ROOT%\dist") do if not defined LOCALDROP_NO_OPEN start "" explorer "%%~fi"
exit /b 0
