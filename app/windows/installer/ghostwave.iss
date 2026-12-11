; GhostWave Windows installer (Inno Setup 6).
;
; Built by CI from the release folder of `flutter build windows`:
;   iscc /DAppVersion=0.1.0-dev.47 /DSourceDir=..\..\build\windows\x64\runner\Release
;        /DOutputDir=..\..\out ghostwave.iss
;
; Installs for the current user by default (no administrator prompt); the
; dialog offers all users too. The installer is not code-signed, so Windows
; SmartScreen warns until there is a signing certificate.

#ifndef AppVersion
  #define AppVersion "0.0.0-local"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\build\windows\x64\runner\Release"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\out"
#endif

[Setup]
; Never change AppId: Windows uses it to find the installed copy to upgrade.
AppId={{59A748E2-6D4D-41C5-9878-BEB6AA6A6B7A}
AppName=GhostWave
AppVersion={#AppVersion}
AppVerName=GhostWave {#AppVersion}
AppPublisher=GhostWave
DefaultDirName={autopf}\GhostWave
DefaultGroupName=GhostWave
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
MinVersion=10.0
OutputDir={#OutputDir}
OutputBaseFilename=ghostwave-windows-x64-setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\ghostwave_app.exe
UninstallDisplayName=GhostWave
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; Close a running copy before replacing its files, and start it again after.
CloseApplications=yes
RestartApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\GhostWave"; Filename: "{app}\ghostwave_app.exe"
Name: "{autodesktop}\GhostWave"; Filename: "{app}\ghostwave_app.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\ghostwave_app.exe"; Description: "{cm:LaunchProgram,GhostWave}"; Flags: nowait postinstall skipifsilent
