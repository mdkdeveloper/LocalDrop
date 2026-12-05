@echo off
rem Clears build caches. Use it when a build fails inside Flutter's own sources or after
rem switching Flutter versions.
rem   scripts\clean.bat           app\build, app\.dart_tool, generated plugin files
rem                               (flutter clean), then flutter pub get
rem   scripts\clean.bat --all     also Rust's target\ (slow to rebuild) and dist\
rem   scripts\clean.bat --wsl     also the WSL build copy (~/LocalDrop-build)
rem Flags combine: scripts\clean.bat --all --wsl
setlocal
set "ROOT=%~dp0.."
set "ALL="
set "WSL="
set "DISTRO_ARG="
if defined LOCALDROP_WSL_DISTRO set "DISTRO_ARG=-d %LOCALDROP_WSL_DISTRO%"
:args
if "%~1"=="" goto run
if /i "%~1"=="--all" (set "ALL=1") else if /i "%~1"=="--wsl" (set "WSL=1") else (
  echo Unknown option %~1. Use --all and/or --wsl.
  exit /b 1
)
shift
goto args
:run
pushd "%ROOT%\app"
call flutter clean
if errorlevel 1 (popd & exit /b 1)
call flutter pub get
if errorlevel 1 (popd & exit /b 1)
popd
if defined ALL (
  pushd "%ROOT%"
  cargo clean
  popd
  if exist "%ROOT%\dist" rmdir /s /q "%ROOT%\dist"
  echo Removed target\ and dist\
)
if defined WSL (
  wsl %DISTRO_ARG% -- bash -c "rm -rf ${LOCALDROP_WSL_WORK:-$HOME/LocalDrop-build} && echo Removed the WSL build copy"
)
echo Clean.
