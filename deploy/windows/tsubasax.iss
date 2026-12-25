#define MyAppName "TsubasaX"
#ifndef MyAppVersion
  #define MyAppVersion "0.1.0"
#endif
#ifndef MyNumericVersion
  #define MyNumericVersion "0.1.0.0"
#endif
#ifndef MyWithTsubasa
  #define MyWithTsubasa "1"
#endif
#ifndef MyOutputName
  #define MyOutputName "tsubasax-" + MyAppVersion + "-windows-amd64-setup"
#endif
#ifndef MyStagingDir
  #define MyStagingDir "..\..\dist\windows-staging"
#endif
#define MyAppPublisher "TsubasaX"
#define MyAppExeName "tsubasax-windows-ui.exe"
#define MyHelperExeName "tsubasax-helper.exe"
#define MyCoreExeName "tsubasax-core.exe"

; Self-extracting bootstrapper that unpacks the LZMA2-compressed payload into
; Inno Setup's temporary directory, hides the bootstrapper window, and launches
; TsubasaX's native GPUI install wizard while propagating exit codes and
; cleaning up {tmp} on exit.

[Setup]
AppId={{7B6F5C4E-8F29-4B2A-9D6E-2E31E8F4B9A1}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
VersionInfoVersion={#MyNumericVersion}
VersionInfoProductVersion={#MyNumericVersion}
VersionInfoTextVersion={#MyAppVersion}
VersionInfoProductTextVersion={#MyAppVersion}
VersionInfoProductName={#MyAppName}
VersionInfoDescription={#MyAppName} Setup
CreateAppDir=no
Uninstallable=no
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
DisableWelcomePage=yes
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableFinishedPage=yes
DisableStartupPrompt=yes
CloseApplications=no
OutputDir=..\..\dist
OutputBaseFilename={#MyOutputName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\..\assets\brand\tsubasax.ico

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Files]
Source: "{#MyStagingDir}\{#MyAppExeName}"; Flags: dontcopy
Source: "{#MyStagingDir}\{#MyHelperExeName}"; Flags: dontcopy
Source: "{#MyStagingDir}\{#MyCoreExeName}"; Flags: dontcopy
Source: "{#MyStagingDir}\tsubasax.ico"; Flags: dontcopy
Source: "{#MyStagingDir}\NOTICE.txt"; Flags: dontcopy
#if MyWithTsubasa == "1"
Source: "{#MyStagingDir}\LICENSE-TSUBASA.txt"; Flags: dontcopy
Source: "{#MyStagingDir}\THIRD-PARTY-LICENSES.txt"; Flags: dontcopy
#endif

[Code]
var
  WizardExitCode: Integer;

function HasUnsafeControlChars(const S: String): Boolean;
var
  I: Integer;
  Ch: Char;
begin
  Result := False;
  for I := 1 to Length(S) do
  begin
    Ch := S[I];
    if (Ord(Ch) < 32) or (Ch = '"') then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

function QuoteWinArg(const S: String): String;
var
  I: Integer;
  Backslashes: Integer;
  Ch: Char;
  OutStr: String;
begin
  OutStr := '"';
  Backslashes := 0;
  for I := 1 to Length(S) do
  begin
    Ch := S[I];
    if Ch = '\' then
    begin
      Backslashes := Backslashes + 1;
    end
    else if Ch = '"' then
    begin
      while Backslashes > 0 do
      begin
        OutStr := OutStr + '\\';
        Backslashes := Backslashes - 1;
      end;
      OutStr := OutStr + '\"';
    end
    else
    begin
      while Backslashes > 0 do
      begin
        OutStr := OutStr + '\';
        Backslashes := Backslashes - 1;
      end;
      OutStr := OutStr + Ch;
    end;
  end;
  while Backslashes > 0 do
  begin
    OutStr := OutStr + '\\';
    Backslashes := Backslashes - 1;
  end;
  OutStr := OutStr + '"';
  Result := OutStr;
end;

function IsAllowedTheme(const S: String): Boolean;
begin
  Result := (S = 'auto') or (S = 'system') or (S = 'light') or (S = 'dark');
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  Result := True;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  TmpDir: String;
  WorkDir: String;
  UiExe: String;
  Params: String;
  CustomDir: String;
  CustomTheme: String;
  ResultCode: Integer;
begin
  if CurStep <> ssInstall then
    Exit;

  WizardExitCode := 0;
  try
    WizardForm.StatusLabel.Caption := 'Preparing TsubasaX Setup Wizard...';
    ExtractTemporaryFiles('*');
    TmpDir := ExpandConstant('{tmp}');
    WorkDir := ExpandConstant('{userdocs}');
    UiExe := AddBackslash(TmpDir) + '{#MyAppExeName}';

    if not FileExists(UiExe) then
    begin
      WizardExitCode := 1;
      MsgBox(
        'Failed to extract TsubasaX installer payload (missing {#MyAppExeName}).',
        mbError,
        MB_OK
      );
      Exit;
    end;

    Params := '--install-wizard --payload-dir ' + QuoteWinArg(TmpDir);

    CustomDir := Trim(ExpandConstant('{param:DIR|}'));
    if (CustomDir <> '') and (not HasUnsafeControlChars(CustomDir)) then
      Params := Params + ' --install-dir ' + QuoteWinArg(CustomDir);

    CustomTheme := LowerCase(Trim(ExpandConstant('{param:THEME|}')));
    if IsAllowedTheme(CustomTheme) then
      Params := Params + ' --theme ' + QuoteWinArg(CustomTheme);

    WizardForm.Hide;
    if not Exec(UiExe, Params, WorkDir, SW_SHOWNORMAL, ewWaitUntilTerminated, ResultCode) then
    begin
      WizardExitCode := 1;
      MsgBox(
        'Failed to launch TsubasaX Setup Wizard: ' + SysErrorMessage(ResultCode),
        mbError,
        MB_OK
      );
    end
    else if ResultCode <> 0 then
    begin
      WizardExitCode := ResultCode;
      MsgBox(
        Format('TsubasaX Setup Wizard exited with code %d.', [ResultCode]),
        mbError,
        MB_OK
      );
    end;
  except
    WizardExitCode := 1;
    MsgBox(
      'Failed to prepare TsubasaX Setup Wizard: ' + GetExceptionMessage,
      mbError,
      MB_OK
    );
  end;
end;

function GetCustomSetupExitCode: Integer;
begin
  Result := WizardExitCode;
end;
