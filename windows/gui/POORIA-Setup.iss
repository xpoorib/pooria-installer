; POORIA-Setup.iss — official graphical installer for Windows (x64).
;
; Built by GitHub Actions with Inno Setup 6 (see .github/workflows/release.yml):
;   iscc /DAppVersion=<ver> /DPayloadDir=<dir> windows\gui\POORIA-Setup.iss
;
; Design:
;   * per-user install (PrivilegesRequired=lowest — NEVER asks for admin)
;   * payload = the offline install bundle (toolchain + install.ps1 +
;     pooriaup.ps1 + manifests + checksums) — the setup works with no
;     network at all
;   * the actual installation runs the exact same install.ps1 that the
;     CLI uses, so behavior is identical and covered by the test suite
;   * POORIA_HOME defaults to %USERPROFILE%\.pooria; this folder only
;     keeps the payload and the uninstaller
;   * uninstall runs install.ps1 -Uninstall (removes the toolchain, the
;     manager, and the user PATH entry), then deletes this folder

#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
#ifndef PayloadDir
  #define PayloadDir "..\..\dist\payload"
#endif

[Setup]
AppId={{E7A1B5C2-9D34-4F8E-A6B1-2C9D0E7F4A11}
AppName=POORIA
AppVersion={#AppVersion}
AppPublisher=POORIA Project
AppPublisherURL=https://github.com/xpoorib/pooria-installer
DefaultDirName={localappdata}\POORIA\installer
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputBaseFilename=POORIA-Setup-{#AppVersion}-windows-x64
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
ArchitecturesAllowed=x64compatible
ShowLanguageDialog=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "healthcheck"; Description: "Run installation health checks after setup (pooriaup doctor)"; GroupDescription: "Post-install:"

[Files]
; the offline bundle contents: pooriaup.ps1, install.ps1, toolchain
; tarball + .sha256 + .manifest, channel files, README
Source: "{#PayloadDir}\*"; DestDir: "{app}\payload"; Flags: recursesubdirs createallsubdirs ignoreversion

[Code]
// ---------------------------------------------------------------------------
// PATH management (HKCU — no administrator rights required)
// ---------------------------------------------------------------------------
function BinDir(): String;
begin
  Result := ExpandConstant('{userprofile}\.pooria\bin');
end;

function AppendToUserPath(const Dir: String): Boolean;
var
  Path: String;
  Parts: TStringList;
  I: Integer;
  Found: Boolean;
begin
  Result := False;
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Path) then
    Path := '';
  Parts := TStringList.Create;
  try
    Parts.Delimiter := ';';
    Parts.StrictDelimiter := True;
    Parts.DelimitedText := Path;
    Found := False;
    for I := 0 to Parts.Count - 1 do
      if SameText(Parts[I], Dir) then
        Found := True;
    if not Found then begin
      if (Path <> '') and (Path[Length(Path)] <> ';') then
        Path := Path + ';';
      Path := Path + Dir;
      RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Path);
      Result := True;
    end;
  finally
    Parts.Free;
  end;
end;

procedure RemoveFromUserPath(const Dir: String);
var
  Path: String;
  Parts: TStringList;
  I: Integer;
  NewPath: String;
  Removed: Boolean;
  First: Boolean;
begin
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Path) then
    Exit;
  Parts := TStringList.Create;
  try
    Parts.Delimiter := ';';
    Parts.StrictDelimiter := True;
    Parts.DelimitedText := Path;
    NewPath := '';
    Removed := False;
    First := True;
    for I := 0 to Parts.Count - 1 do
    begin
      if SameText(Parts[I], Dir) then
        Removed := True
      else begin
        if not First then
          NewPath := NewPath + ';';
        NewPath := NewPath + Parts[I];
        First := False;
      end;
    end;
    // Do not touch HKCU at all when this installer added no matching entry.
    if Removed then
      RegWriteExpandStringValue(HKCU, 'Environment', 'Path', NewPath);
  finally
    Parts.Free;
  end;
end;

// ---------------------------------------------------------------------------
// Install: run the bundled install.ps1 exactly like the CLI would
// ---------------------------------------------------------------------------
function RunInstallScript(const Args: String; var ErrText: String): Boolean;
var
  ResultCode: Integer;
  Params: String;
begin
  Params := '-NoProfile -ExecutionPolicy Bypass -File "'
    + ExpandConstant('{app}\payload\install.ps1') + '" ' + Args;
  Result := Exec('powershell.exe', Params, '', SW_SHOW, ewWaitUntilTerminated, ResultCode);
  if not Result then begin
    ErrText := 'Could not start PowerShell.';
    Exit;
  end;
  if ResultCode <> 0 then begin
    ErrText := Format('install.ps1 exited with code %d. See the PowerShell window for the verification or permission error. Re-run install.ps1 from the payload directory for recovery details.', [ResultCode]);
    Result := False;
  end;
end;

var
  InstallOk: Boolean;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ErrText: String;
  ResultCode: Integer;
begin
  if CurStep = ssPostInstall then begin
    InstallOk := RunInstallScript(
      '-Offline "' + ExpandConstant('{app}\payload') + '" -Prefix "' + ExtractFileDir(BinDir()) + '"', ErrText);
    if InstallOk then begin
      AppendToUserPath(BinDir());
      if WizardIsTaskSelected('healthcheck') then
        Exec('powershell.exe',
          '-NoProfile -ExecutionPolicy Bypass -File "'
          + ExpandConstant('{app}\payload\pooriaup.ps1') + '" doctor',
          '', SW_SHOW, ewWaitUntilTerminated, ResultCode);
    end else begin
      MsgBox('POORIA installation failed.' + #13#10 + #13#10 + ErrText
        + #13#10 + #13#10 + 'The setup will finish, but POORIA is not installed yet.'
        + #13#10 + 'Re-run this installer or use: powershell -ExecutionPolicy Bypass -File install.ps1',
        mbError, MB_OK);
    end;
  end;
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if CurPageID = wpFinished then begin
    if InstallOk then
      WizardForm.FinishedLabel.Caption :=
        'POORIA has been installed.' + #13#10 + #13#10 +
        'Open a NEW terminal and try:' + #13#10 +
        '  por version' + #13#10 +
        '  pooriaup list' + #13#10 +
        '  pooriaup doctor' + #13#10 + #13#10 +
        'The version manager (pooriaup) can install, switch and roll back'
        + ' toolchain versions. Run "pooriaup help" for everything it can do.';
  end;
end;

// ---------------------------------------------------------------------------
// Uninstall: same script, then clean this folder
// ---------------------------------------------------------------------------
function InitializeUninstall(): Boolean;
var
  ErrText: String;
  Payload: String;
begin
  Result := True;
  Payload := ExpandConstant('{app}\payload\install.ps1');
  if FileExists(Payload) then begin
    if not RunInstallScript('-Uninstall -Purge -Prefix "' + ExtractFileDir(BinDir()) + '"', ErrText) then begin
      if MsgBox('The automatic uninstall reported a problem:'#13#10 + ErrText
        + #13#10 + #13#10 + 'Continue removing the installer files anyway?',
        mbError, MB_YESNO) = IDNO then
        Result := False;
    end;
  end;
  RemoveFromUserPath(BinDir());
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then begin
    // nothing extra: install.ps1 -Uninstall already removed %USERPROFILE%\.pooria
  end;
end;
