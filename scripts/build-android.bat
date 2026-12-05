@echo off
rem Android release builds: one APK per CPU and the Play bundle, into dist\.
rem   scripts\build-android.bat [--apk-only]
rem Signed with the release key from app\android\key.properties or LOCALDROP_KEYSTORE*
rem (docs\release.md#android), otherwise with the debug key.
setlocal
set "ROOT=%~dp0.."
set "APP=%ROOT%\app"
set "DIST=%ROOT%\dist"
for /f "usebackq delims=" %%v in (`powershell -NoProfile -Command "(Select-String -Path '%APP%\pubspec.yaml' -Pattern '^version:\s*([0-9.]+)').Matches[0].Groups[1].Value"`) do set "VERSION=%%v"
if not defined VERSION (echo No version in app\pubspec.yaml & exit /b 1)
if not exist "%APP%\android\key.properties" if not defined LOCALDROP_KEYSTORE (
  echo warning: no release key, signing with the debug key ^(not for Play^)
)
if not exist "%DIST%" mkdir "%DIST%"
pushd "%APP%"
call flutter build apk --release --split-per-abi
if errorlevel 1 (popd & exit /b 1)
for %%a in (arm64-v8a armeabi-v7a x86_64) do (
  copy /y "build\app\outputs\flutter-apk\app-%%a-release.apk" "%DIST%\LocalDrop-%VERSION%-android-%%a.apk" >nul
)
if /i not "%~1"=="--apk-only" (
  call flutter build appbundle --release
  if errorlevel 1 (popd & exit /b 1)
  copy /y "build\app\outputs\bundle\release\app-release.aab" "%DIST%\LocalDrop-%VERSION%-android.aab" >nul
)
popd
dir /b "%DIST%\LocalDrop-%VERSION%-android*"
rem Show the result; LOCALDROP_NO_OPEN=1 skips it.
for %%i in ("%ROOT%\dist") do if not defined LOCALDROP_NO_OPEN start "" explorer "%%~fi"
exit /b 0
