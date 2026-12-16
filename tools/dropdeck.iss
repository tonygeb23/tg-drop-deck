; Inno Setup script for TG Drop Deck.
;
; Drop Deck shipped as a zip through 2.0.0, which meant there was no way to send
; anyone a new version - a release with no update channel is frozen forever,
; bugs included. An installer is what appupdate.py can actually run, so from
; 2.1.0 the installer is the update path and the zip stays only for people who
; would rather unpack a folder.
;
; Per-user install under LocalAppData with PrivilegesRequired=lowest. That is an
; accessibility decision, not a packaging one: installing into Program Files
; raises a UAC prompt, and a UAC prompt appearing while the app is closing
; around it is a dialog with no context for a screen reader user.
;
; The AppId GUID must never change. Change it and the next release installs
; alongside the old one instead of over it.

#define AppName "TG Drop Deck"
#define AppPublisher "TG Studios"
#define AppExeName "TG Drop Deck.exe"
#define AppURL "https://tgstudios.app"

#ifndef AppVersion
  #define AppVersion "2.1.0"
#endif
#ifndef SourceDir
  #define SourceDir "dist\TG Drop Deck"
#endif
#ifndef OutputDir
  #define OutputDir "installer"
#endif
#ifndef IconFile
  #define IconFile "..\assets\dropdeck.ico"
#endif

[Setup]
#ifdef Sign
; Signs the uninstaller and the finished Setup (TG Studios Release\codesign.py).
SignTool=tgsign
#endif
AppId={{3D7B9E42-8C15-4A6F-B03E-1F5A72C8D904}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
AppSupportURL={#AppURL}
AppUpdatesURL={#AppURL}
DefaultDirName={localappdata}\Programs\{#AppPublisher}\{#AppName}
; The folder cannot be chosen. Uninstalling removes what this program put in
; its folder, and a folder that could be pointed at Documents made that
; somebody's Documents. An existing install keeps the folder it has.
DisableDirPage=yes
UsePreviousAppDir=yes
; Inno APPENDS to the uninstall log of the version installed before, so on a
; copy upgraded from 3.10.1 its old "filesandordirs {app}" line would still
; run at uninstall and empty the folder (Mark). A fresh log each install
; means only the [UninstallDelete] below is ever run.
UninstallLogMode=overwrite
DefaultGroupName={#AppPublisher}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=
OutputDir={#OutputDir}
OutputBaseFilename=TGDropDeck-{#AppVersion}-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayName={#AppName}
SetupIconFile={#IconFile}
UninstallDisplayIcon={app}\{#AppExeName}
; Close the app before replacing files, and restart it after. Without this an
; update fails silently because the exe is locked - and Drop Deck holds an open
; audio stream, which makes that more likely, not less.
CloseApplications=yes
RestartApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional shortcuts:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{group}\Uninstall {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExeName}"; Description: "Open {#AppName}"; Flags: nowait postinstall skipifsilent
; And the same thing for a SILENT install, which is how the app updates
; itself. The line above cannot do it: skipifsilent means what it says, so
; an app that installed its own update never reopened. Guarded on a flag
; rather than made unconditional, so somebody running the installer silently
; from a script does not get a window they did not ask for.
Filename: "{app}\{#AppExeName}"; Flags: nowait; Check: WantsRestart

[UninstallDelete]
; Only what the program itself leaves in its folder. The uninstaller already
; removes every file this script installed, so this list is the rest, and it
; is NAMED: a delete of the whole of {app} emptied whatever folder had been
; chosen, Documents included. What the program writes there:
;   _internal.replaced    the old files, kept aside while an update replaces
;                         them, if removing them afterwards failed
;   .dropdeck-write-test  the probe that asks whether the folder can be
;                         written, if removing it failed
; Nothing else. The error log and the board live in the settings folder,
; {userappdata}\TG Studios\TG Drop Deck, which is left alone: uninstalling to
; fix a problem must not destroy a board someone spent an afternoon building.
; A portable style userdata folder inside {app} is the user's settings too and
; is never named here, so the folder itself is removed only when empty.
; Update staging goes BESIDE the program folder, not in it, and the program
; clears it at its next start.
Type: filesandordirs; Name: "{app}\_internal.replaced"
Type: files; Name: "{app}\.dropdeck-write-test"
Type: dirifempty; Name: "{app}"

[Code]
function WantsRestart: Boolean;
begin
  { Set by the app when it installs its own update: /restartapp=1 }
  Result := ExpandConstant('{param:restartapp|0}') = '1';
end;
