; LocalDrop installer for Windows (Inno Setup 6). Build it with build.ps1 next to this
; file, which passes the version and the folder of the release build:
;   ISCC /DAppVersion=0.1.0 /DSourceDir=<app>\build\windows\x64\runner\Release localdrop.iss
;
; Installs for all users (Program Files) because the firewall rules need an
; administrator. Uninstalling keeps the user's state (keys, settings, jobs) in their
; profile, so a reinstall is the same device in the same group.

#ifndef AppVersion
  #error Pass /DAppVersion=x.y.z
#endif
#ifndef SourceDir
  #error Pass /DSourceDir=<folder of the release build>
#endif
#ifndef OutputDir
  #define OutputDir "..\..\build\installer"
#endif

#define AppName "LocalDrop"
#define AppExe "localdrop.exe"
; Firewall rules carry this name; uninstalling and upgrading delete them by it.
#define RuleName "LocalDrop"

[Setup]
; Never change the AppId: it ties upgrades and the uninstaller to earlier installs.
AppId={{94ba0d57-fbd2-4840-9fd8-72789ea17768}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher=LocalDrop
AppPublisherURL=https://github.com/mdkdeveloper/LocalDrop
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
; The running app holds this mutex (runner/main.cpp); setup asks to close it.
AppMutex=Local\LocalDrop.SingleInstance
CloseApplications=yes
OutputDir={#OutputDir}
OutputBaseFilename=LocalDrop-{#AppVersion}-windows-x64-setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
VersionInfoVersion={#AppVersion}
VersionInfoProductName={#AppName}

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Run]
; LocalDrop listens on UDP only: QUIC on its port, mDNS 5353 and broadcast 47473
; (docs/platforms.md#windows). One rule per program covers them all. Private and
; domain networks only: on a network Windows calls Public, inbound stays blocked and
; the app shows why.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""{#RuleName}"""; Flags: runhidden waituntilterminated
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""{#RuleName}"" dir=in action=allow protocol=UDP profile=private,domain program=""{app}\{#AppExe}"" enable=yes"; StatusMsg: "Allowing LocalDrop through Windows Firewall..."; Flags: runhidden waituntilterminated
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent runasoriginaluser

[UninstallRun]
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""{#RuleName}"""; Flags: runhidden waituntilterminated; RunOnceId: "DeleteFirewallRule"

[Code]
// Launch at login is the app's own setting (HKCU Run, value "LocalDrop"); don't leave
// it pointing at a removed program.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', '{#AppName}');
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run', '{#AppName}');
  end;
end;
