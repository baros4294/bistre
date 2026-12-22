; Bistre Windows x64 per-user installer (Inno Setup 6)
; Installs binaries into %LocalAppData%\Programs\Bistre so %LocalAppData%\Bistre user data
; (SQLite WAL database, encrypted vault, attachments) is never touched on upgrade or uninstall.

#ifndef MyAppVersion
  #define MyAppVersion "2.7.0"
#endif
#ifndef StageDir
  #define StageDir "..\..\stage"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif
#ifndef OutputBaseFilename
  #define OutputBaseFilename "bistre-v" + MyAppVersion + "-windows-x64-setup"
#endif

[Setup]
AppId={{8E5F7B43-2C14-4A6A-9C3E-5A7F1D8B9012}
AppName=Bistre
AppVersion={#MyAppVersion}
AppVerName=Bistre {#MyAppVersion}
AppPublisher=Bistre
AppPublisherURL=https://github.com/baros4294/bistre
AppSupportURL=https://github.com/baros4294/bistre/issues
AppUpdatesURL=https://github.com/baros4294/bistre/releases
DefaultDirName={autopf}\Bistre
DefaultGroupName=Bistre
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseFilename}
SetupIconFile=..\..\apps\bistre_app\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\bistre_app.exe
UninstallDisplayName=Bistre
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
CloseApplicationsFilter=bistre_app.exe,bistre-daemon.exe
; RestartApplications stays disabled so silent/CI installs never auto-relaunch a GUI;
; interactive upgrades relaunch via [Run] and silent OTA passes /RELAUNCH.
RestartApplications=no

[InstallDelete]
Type: filesandordirs; Name: "{app}\data"
; Remove obsolete Android JNI bridge left by older Windows builds.
Type: files; Name: "{app}\dartjni.dll"

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Bistre"; Filename: "{app}\bistre_app.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\Bistre"; Filename: "{app}\bistre_app.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\bistre_app.exe"; Description: "{cm:LaunchProgram,Bistre}"; Flags: nowait postinstall skipifsilent
; Silent relaunch is opt-in via /RELAUNCH (passed by in-app OTA in ota_install.rs),
; so headless CI or enterprise silent installs never launch a GUI window unexpectedly.
Filename: "{app}\bistre_app.exe"; Flags: nowait; Check: ShouldSilentRelaunch

[Code]
const
  DAEMON_EXE_NAME = 'bistre-daemon.exe';
  DAEMON_STOP_POLL_MS = 250;
  DAEMON_STOP_MAX_POLLS = 40;

function HasCommandSwitch(const Name: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 1 to ParamCount do
  begin
    if CompareText(ParamStr(I), Name) = 0 then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

function ShouldSilentRelaunch: Boolean;
begin
  Result := WizardSilent and HasCommandSwitch('/RELAUNCH');
end;

function IsBistreDaemonRunning: Boolean;
var
  ResultCode: Integer;
begin
  Result := False;
  if Exec(
    ExpandConstant('{cmd}'),
    '/C tasklist /FI "IMAGENAME eq ' + DAEMON_EXE_NAME + '" /NH | findstr /I /C:"' + DAEMON_EXE_NAME + '" >nul',
    '',
    SW_HIDE,
    ewWaitUntilTerminated,
    ResultCode
  ) then
  begin
    Result := (ResultCode = 0);
  end;
end;

function WaitForBistreDaemonExit: Boolean;
var
  Attempt: Integer;
begin
  for Attempt := 1 to DAEMON_STOP_MAX_POLLS do
  begin
    if not IsBistreDaemonRunning then
    begin
      Result := True;
      Exit;
    end;
    Sleep(DAEMON_STOP_POLL_MS);
  end;
  Result := not IsBistreDaemonRunning;
end;

function StopBistreDaemonGracefully(const AppDir: string): Boolean;
var
  DaemonExe: string;
  DataDir: string;
  ResultCode: Integer;
begin
  if not IsBistreDaemonRunning then
  begin
    Result := True;
    Exit;
  end;
  DaemonExe := AddBackslash(AppDir) + DAEMON_EXE_NAME;
  if not FileExists(DaemonExe) then
  begin
    DaemonExe := ExpandConstant('{autopf}\Bistre\') + DAEMON_EXE_NAME;
  end;
  DataDir := ExpandConstant('{localappdata}\Bistre');
  if FileExists(DaemonExe) then
  begin
    Log('Requesting graceful bistre-daemon shutdown via --stop before file changes');
    Exec(
      DaemonExe,
      '--stop --data-dir "' + DataDir + '"',
      '',
      SW_HIDE,
      ewWaitUntilTerminated,
      ResultCode
    );
  end;
  Result := WaitForBistreDaemonExit;
end;

function PrepareToInstall(var NeedsRestart: Boolean): string;
var
  AppDir: string;
begin
  Result := '';
  AppDir := ExpandConstant('{app}');
  if not StopBistreDaemonGracefully(AppDir) then
  begin
    Log('WARNING: bistre-daemon.exe did not exit within the graceful stop timeout.');
    Result :=
      'Bistre background daemon (' + DAEMON_EXE_NAME + ') is still running and holding its database open. ' +
      'Close Bistre cleanly and retry installation to avoid corrupting active WAL files.';
  end;
end;

function InitializeUninstall(): Boolean;
var
  AppDir: string;
begin
  Result := True;
  AppDir := ExpandConstant('{app}');
  if not FileExists(AddBackslash(AppDir) + DAEMON_EXE_NAME) then
  begin
    AppDir := ExtractFileDir(ExpandConstant('{uninstallexe}'));
  end;
  if not StopBistreDaemonGracefully(AppDir) then
  begin
    Log('WARNING: bistre-daemon.exe did not exit within the graceful stop timeout before uninstall.');
    if not UninstallSilent then
    begin
      MsgBox(
        'Bistre background daemon (' + DAEMON_EXE_NAME + ') did not exit cleanly within 10 seconds. ' +
        'Please close Bistre and run uninstall again so database files are not interrupted.',
        mbError,
        MB_OK
      );
    end;
    Result := False;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  DataDir: string;
  ShouldPurge: Boolean;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'Bistre');
    DataDir := ExpandConstant('{localappdata}\Bistre');
    if DirExists(DataDir) then
    begin
      ShouldPurge := HasCommandSwitch('/PURGEDATA');
      if (not ShouldPurge) and (not UninstallSilent) then
      begin
        ShouldPurge :=
          MsgBox(
            'Also delete your Bistre settings, chats, and saved API keys in ' + DataDir + '?',
            mbConfirmation,
            MB_YESNO or MB_DEFBUTTON2
          ) = IDYES;
      end;
      if ShouldPurge then
      begin
        if WaitForBistreDaemonExit then
        begin
          DelTree(DataDir, True, True, True);
        end
        else
        begin
          Log('WARNING: skipping /PURGEDATA because bistre-daemon.exe is still running.');
          if not UninstallSilent then
          begin
            MsgBox(
              'Bistre background daemon (' + DAEMON_EXE_NAME + ') is still running, so ' + DataDir +
              ' was left intact to avoid corrupting open database files.',
              mbError,
              MB_OK
            );
          end;
        end;
      end;
    end;
  end;
end;
