# Builds the Windows installer: the release build, the Visual C++ runtime next to it,
# then Inno Setup. Run from anywhere:
#   powershell -ExecutionPolicy Bypass -File app\windows\installer\build.ps1 [-SkipBuild]
# The installer lands in app\build\installer.
param(
    # Use the release build that is already there.
    [switch]$SkipBuild
)
$ErrorActionPreference = 'Stop'

$app = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$release = Join-Path $app 'build\windows\x64\runner\Release'

# "version: 0.1.0+1" in pubspec.yaml: the installer uses 0.1.0.
$line = Select-String -Path (Join-Path $app 'pubspec.yaml') -Pattern '^version:\s*([0-9.]+)' |
    Select-Object -First 1
if (-not $line) { throw 'No version in pubspec.yaml' }
$version = $line.Matches[0].Groups[1].Value

if (-not $SkipBuild) {
    Push-Location $app
    try {
        flutter build windows --release
        if ($LASTEXITCODE -ne 0) { throw 'flutter build windows failed' }
    } finally {
        Pop-Location
    }
}
if (-not (Test-Path (Join-Path $release 'localdrop.exe'))) {
    throw "No release build in $release"
}

# The app and the Rust library link the Visual C++ runtime dynamically; ship it next to
# the exe so a PC without the redistributable runs LocalDrop too.
foreach ($dll in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
    Copy-Item (Join-Path $env:SystemRoot "System32\$dll") $release -Force
}

$iscc = @(
    $env:ISCC,
    (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $iscc) { throw 'Inno Setup 6 not found (winget install JRSoftware.InnoSetup)' }

& $iscc "/DAppVersion=$version" "/DSourceDir=$release" (Join-Path $PSScriptRoot 'localdrop.iss')
if ($LASTEXITCODE -ne 0) { throw 'Inno Setup failed' }
Get-ChildItem (Join-Path $app 'build\installer') -Filter "LocalDrop-$version-*"
