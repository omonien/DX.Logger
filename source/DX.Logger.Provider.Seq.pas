unit DX.Logger.Provider.Seq;

{
  DX.Logger.Provider.Seq - Seq logging provider for DX.Logger

  Copyright (c) 2025 Olaf Monien
  SPDX-License-Identifier: MIT

  Simple usage:
    uses
      DX.Logger,
      DX.Logger.Provider.Seq;

    // Configure and register Seq provider
    TSeqLogProvider.SetServerUrl('https://your-seq-server.example.com');
    TSeqLogProvider.SetApiKey('your-api-key-here');
    TSeqLogProvider.SetSource('MyApplication'); // Optional, defaults to EXE name
    TDXLogger.Instance.RegisterProvider(TSeqLogProvider.Instance);

  Features:
    - Asynchronous logging (non-blocking)
    - Automatic batching of log events
    - CLEF (Compact Log Event Format) support
    - Configurable batch size and flush interval

  Startup behavior:
    Unlike DX.Logger.Provider.TextFile, this provider does not register
    itself on unit initialization -- it must be registered explicitly (as
    shown above). Once registered, entries are delivered once
    TDXLogger.CompleteConfiguration closes the configuration window (or the
    startup timeout elapses).

  Behaviour when Seq is slow or down:
    - Log never waits for Seq: when the queue (1000 entries) is full, the
      entry is dropped and counted (DroppedCount).
    - Every send has explicit time limits (connect/send/response, defaults
      3/3/4 s, see SetConnectionTimeout etc.). WinHTTP (Windows) enforces the
      response timeout in steps of about 4 s, so 4 s is the shortest effective
      value there.
    - After a failed send (exception or HTTP status >= 400 except 400/413/422,
      which only drop that batch) the provider pauses
      sending (5 s, doubling up to 60 s, see SetRetryBackoff); batches that
      arrive during the pause are dropped and counted instead of waiting for a
      timeout again. The first successful send ends the pause.
    - Start and end of an outage are reported once through the other
      registered providers (e.g. the text log).
}

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.Threading,
  System.Net.URLClient,
  DX.Logger,
  DX.Logger.Provider.Async;

type
  /// <summary>
  /// Seq-based log provider with asynchronous batching
  /// </summary>
  TSeqLogProvider = class(TAsyncLogProvider, ILogProviderValidation)
  private
    class var FInstance: TSeqLogProvider;
    class var FServerUrl: string;
    class var FApiKey: string;
    class var FSource: string;
    class var FInstanceName: string;  // Instance identifier (e.g., "at.esculenta.elkerest-t")
    class var FBatchSize: Integer;
    class var FFlushInterval: Integer;
    class var FValidateCertificate: Boolean;
    class var FConnectionTimeout: Integer;
    class var FSendTimeout: Integer;
    class var FResponseTimeout: Integer;
    class var FRetryBackoffInitial: Integer;
    class var FRetryBackoffMax: Integer;
    class var FLock: TObject;
  private
    // Circuit breaker state, used by the worker thread only.
    FBackoffMs: Integer;
    FBackoffUntil: Int64;
    /// <summary>Sends one batch and returns the HTTP status code; 0 when the
    /// request failed with an exception (no answer, timeout, invalid URL ...);
    /// 200 when no server is configured. Never raises.</summary>
    function SendBatch(const ABatch: TArray<TLogEntry>): Integer;
    function LogLevelToSeqLevel(ALevel: TLogLevel): string;
    procedure AcceptAnyCertificate(const Sender: TObject;
      const ARequest: TURLRequest; const Certificate: TCertificate;
      var Accepted: Boolean);
    // ILogProviderValidation implementation - calls class function in background
    procedure DoValidateConnection;
    procedure  ILogProviderValidation.ValidateConnection = DoValidateConnection;
  protected
    /// <summary>
    /// Write batch of log entries to Seq
    /// </summary>
    procedure WriteBatch(const AEntries: TArray<TLogEntry>); override;

    /// <summary>
    /// Override batch size from configuration
    /// </summary>
    function GetBatchSize: Integer; override;

    /// <summary>
    /// Override flush interval from configuration
    /// </summary>
    function GetFlushInterval: Integer; override;
  public
    constructor Create;
    destructor Destroy; override;

    /// <summary>
    /// Set Seq server URL (e.g., 'https://seqsrv1.esculenta.at')
    /// </summary>
    class procedure SetServerUrl(const AUrl: string);

    /// <summary>
    /// Set Seq API key for authentication
    /// </summary>
    class procedure SetApiKey(const AKey: string);

    /// <summary>
    /// Set source identifier (default: application EXE name)
    /// </summary>
    class procedure SetSource(const ASource: string);

    /// <summary>
    /// Set instance identifier (e.g., "at.esculenta.elkerest-t")
    /// </summary>
    class procedure SetInstance(const AInstance: string);

    /// <summary>
    /// Set batch size (default: 10)
    /// </summary>
    class procedure SetBatchSize(ASize: Integer);

    /// <summary>
    /// Set flush interval in milliseconds (default: 2000)
    /// </summary>
    class procedure SetFlushInterval(AInterval: Integer);

    /// <summary>
    /// Enable/disable server certificate validation (default: True).
    /// Set to False to accept any TLS certificate — useful behind
    /// deep-inspection firewalls that re-sign HTTPS traffic. WARNING:
    /// disabling validation defeats MITM protection; use only when
    /// required and the network path is otherwise trusted.
    /// </summary>
    class procedure SetValidateCertificate(AValidate: Boolean);

    /// <summary>
    /// Time limit for establishing the connection in ms (default: 3000).
    /// Values &lt;= 0 are ignored.
    /// </summary>
    class procedure SetConnectionTimeout(AMilliseconds: Integer);

    /// <summary>
    /// Time limit for sending the request in ms (default: 3000; applied on
    /// Delphi 11 and later, older RTLs have no separate send timeout).
    /// Values &lt;= 0 are ignored.
    /// </summary>
    class procedure SetSendTimeout(AMilliseconds: Integer);

    /// <summary>
    /// Time limit for the server's response in ms (default: 4000). This is
    /// the limit that matters when Seq accepts the connection but never
    /// answers. On Windows (WinHTTP) the limit is enforced in steps of about
    /// 4 s - 5000 behaves like 8000. Values &lt;= 0 are ignored.
    /// </summary>
    class procedure SetResponseTimeout(AMilliseconds: Integer);

    /// <summary>
    /// Pause after a failed send: starts at AInitialMilliseconds (default
    /// 5000) and doubles per consecutive failure up to AMaxMilliseconds
    /// (default 60000). Batches arriving during the pause are dropped and
    /// counted. Values &lt;= 0 are ignored; AMax is raised to AInitial if
    /// smaller.
    /// </summary>
    class procedure SetRetryBackoff(AInitialMilliseconds, AMaxMilliseconds: Integer);

    /// <summary>Effective connection timeout in ms.</summary>
    class function GetConnectionTimeout: Integer;
    /// <summary>Effective send timeout in ms.</summary>
    class function GetSendTimeout: Integer;
    /// <summary>Effective response timeout in ms.</summary>
    class function GetResponseTimeout: Integer;
    /// <summary>Initial pause after a failed send in ms.</summary>
    class function GetRetryBackoffInitial: Integer;
    /// <summary>Maximum pause after failed sends in ms.</summary>
    class function GetRetryBackoffMax: Integer;

    /// <summary>
    /// Get singleton instance
    /// </summary>
    class function Instance: TSeqLogProvider;

    /// <summary>
    /// Cleanup on application exit
    /// </summary>
    class destructor Destroy;

    /// <summary>
    /// Validates the Seq server connection by sending a test request.
    /// Logs success or detailed error information to help diagnose configuration issues.
    /// Call this after configuring URL and API key to verify the connection works.
    /// </summary>
    /// <returns>True if connection is valid, False otherwise</returns>
    class function ValidateConnection: Boolean;

    /// <summary>
    /// Render a single log entry as the exact CLEF JSON line that would be
    /// shipped to Seq. Public so callers (tests, diagnostics) can inspect
    /// the structured output without going through the network path.
    /// </summary>
    function FormatCLEF(const AEntry: TLogEntry): string;
  end;

implementation

uses
  System.SyncObjs,
  System.Net.HttpClient,
  System.DateUtils,
  System.Diagnostics,
  System.Math,
  System.JSON;

const
  C_DEFAULT_BATCH_SIZE = 10;
  C_DEFAULT_FLUSH_INTERVAL = 2000; // 2 seconds
  C_QUEUE_DEPTH = 1000;
  C_DEFAULT_CONNECTION_TIMEOUT = 3000;
  C_DEFAULT_SEND_TIMEOUT = 3000;
  /// <summary>WinHTTP enforces the receive timeout in steps of about 4 s
  /// (measured: 1 s -> 4 s, 5 s -> 8 s); 4 s is the shortest effective value.</summary>
  C_DEFAULT_RESPONSE_TIMEOUT = 4000;
  C_DEFAULT_RETRY_BACKOFF_INITIAL = 5000;
  C_DEFAULT_RETRY_BACKOFF_MAX = 60000;

function MonotonicMs: Int64;
begin
  Result := TStopwatch.GetTimeStamp div (TStopwatch.Frequency div 1000);
end;

{ TSeqLogProvider }

constructor TSeqLogProvider.Create;
begin
  inherited Create;
end;

destructor TSeqLogProvider.Destroy;
begin
  inherited;
end;

class destructor TSeqLogProvider.Destroy;
begin
  // During shutdown, just set to nil without freeing
  // The instance will be freed by the reference counting
  FInstance := nil;
  FreeAndNil(FLock);
end;

class function TSeqLogProvider.Instance: TSeqLogProvider;
begin
  if not Assigned(FInstance) then
  begin
    if not Assigned(FLock) then
      FLock := TObject.Create;

    TMonitor.Enter(FLock);
    try
      if not Assigned(FInstance) then  // Double-checked locking
        FInstance := TSeqLogProvider.Create;
    finally
      TMonitor.Exit(FLock);
    end;
  end;
  Result := FInstance;
end;

class procedure TSeqLogProvider.SetServerUrl(const AUrl: string);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    FServerUrl := AUrl;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetApiKey(const AKey: string);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    FApiKey := AKey;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetSource(const ASource: string);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    FSource := ASource;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetInstance(const AInstance: string);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    FInstanceName := AInstance;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetBatchSize(ASize: Integer);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    if ASize > 0 then
      FBatchSize := ASize;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetFlushInterval(AInterval: Integer);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    if AInterval > 0 then
      FFlushInterval := AInterval;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetValidateCertificate(AValidate: Boolean);
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    FValidateCertificate := AValidate;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetConnectionTimeout(AMilliseconds: Integer);
begin
  TMonitor.Enter(FLock);
  try
    if AMilliseconds > 0 then
      FConnectionTimeout := AMilliseconds;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetSendTimeout(AMilliseconds: Integer);
begin
  TMonitor.Enter(FLock);
  try
    if AMilliseconds > 0 then
      FSendTimeout := AMilliseconds;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetResponseTimeout(AMilliseconds: Integer);
begin
  TMonitor.Enter(FLock);
  try
    if AMilliseconds > 0 then
      FResponseTimeout := AMilliseconds;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSeqLogProvider.SetRetryBackoff(AInitialMilliseconds, AMaxMilliseconds: Integer);
begin
  TMonitor.Enter(FLock);
  try
    if AInitialMilliseconds > 0 then
      FRetryBackoffInitial := AInitialMilliseconds;
    if AMaxMilliseconds > 0 then
      FRetryBackoffMax := AMaxMilliseconds;
    if FRetryBackoffMax < FRetryBackoffInitial then
      FRetryBackoffMax := FRetryBackoffInitial;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSeqLogProvider.GetConnectionTimeout: Integer;
begin
  TMonitor.Enter(FLock);
  try
    Result := FConnectionTimeout;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSeqLogProvider.GetSendTimeout: Integer;
begin
  TMonitor.Enter(FLock);
  try
    Result := FSendTimeout;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSeqLogProvider.GetResponseTimeout: Integer;
begin
  TMonitor.Enter(FLock);
  try
    Result := FResponseTimeout;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSeqLogProvider.GetRetryBackoffInitial: Integer;
begin
  TMonitor.Enter(FLock);
  try
    Result := FRetryBackoffInitial;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSeqLogProvider.GetRetryBackoffMax: Integer;
begin
  TMonitor.Enter(FLock);
  try
    Result := FRetryBackoffMax;
  finally
    TMonitor.Exit(FLock);
  end;
end;

function TSeqLogProvider.GetBatchSize: Integer;
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    Result := FBatchSize;
  finally
    TMonitor.Exit(FLock);
  end;
end;

function TSeqLogProvider.GetFlushInterval: Integer;
begin
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    Result := FFlushInterval;
  finally
    TMonitor.Exit(FLock);
  end;
end;

/// <summary>
/// HTTP statuses that reject this one batch (malformed or too large), not the
/// server: drop the batch, but keep sending.
/// </summary>
function IsBatchRejected(AStatusCode: Integer): Boolean;
begin
  Result := (AStatusCode = 400) or (AStatusCode = 413) or (AStatusCode = 422);
end;

procedure TSeqLogProvider.WriteBatch(const AEntries: TArray<TLogEntry>);
var
  LNow: Int64;
  LStatus: Integer;
begin
  // Circuit breaker: while paused after a failure, drop the batch at once
  // instead of running into the next timeout. The queue keeps draining, so
  // callers are never held up by a dead or hanging Seq server.
  LNow := MonotonicMs;
  if (FBackoffUntil <> 0) and (LNow < FBackoffUntil) then
  begin
    ReportDropped(Length(AEntries));
    Exit;
  end;

  LStatus := SendBatch(AEntries);
  if (LStatus >= 200) and (LStatus < 400) then
  begin
    FBackoffMs := 0;
    FBackoffUntil := 0;
  end
  else if IsBatchRejected(LStatus) then
  begin
    // The server answered: it is up. Only this batch is lost.
    ReportDropped(Length(AEntries));
    FBackoffMs := 0;
    FBackoffUntil := 0;
  end
  else
  begin
    // No answer, 401/403 (API key), 404, 408, 429, 5xx ...: pause sending.
    ReportDropped(Length(AEntries));
    if FBackoffMs = 0 then
      FBackoffMs := GetRetryBackoffInitial
    else
      FBackoffMs := Min(FBackoffMs * 2, GetRetryBackoffMax);
    FBackoffUntil := MonotonicMs + FBackoffMs;
  end;
end;

function TSeqLogProvider.LogLevelToSeqLevel(ALevel: TLogLevel): string;
begin
  case ALevel of
    TLogLevel.Trace: Result := 'Verbose';
    TLogLevel.Debug: Result := 'Debug';
    TLogLevel.Info:  Result := 'Information';
    TLogLevel.Warn:  Result := 'Warning';
    TLogLevel.Error: Result := 'Error';
  else
    Result := 'Information';
  end;
end;

function TSeqLogProvider.FormatCLEF(const AEntry: TLogEntry): string;
var
  LJson: TJSONObject;
  LTimestamp: string;
  LSource: string;
  LInstance: string;
  LAppVersion: string;
  LProp: TPair<string, string>;
begin
  // Format timestamp as ISO 8601
  LTimestamp := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss.zzz"Z"',
    TTimeZone.Local.ToUniversalTime(AEntry.Timestamp));

  // Get source and instance (thread-safe)
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    LSource := FSource;
    LInstance := FInstanceName;
  finally
    TMonitor.Exit(FLock);
  end;

  // AppVersion is centrally managed by TDXLogger so every provider sees the
  // same value. Read once per event; auto-detection (Windows) is cached.
  LAppVersion := TDXLogger.GetAppVersion;

  LJson := TJSONObject.Create;
  try
    LJson.AddPair('@t', LTimestamp);
    LJson.AddPair('@l', LogLevelToSeqLevel(AEntry.Level));
    LJson.AddPair('@m', AEntry.Message);
    LJson.AddPair('ThreadId', TJSONNumber.Create(AEntry.ThreadID));

    // Add memory-pressure snapshot if the host provided one via
    // TDXLogger.MemoryInfoCallback. Exposed as its own structured field so
    // Seq queries can filter/aggregate on it without string-parsing @m.
    if AEntry.MemoryInfo <> '' then
      LJson.AddPair('MemoryInfo', AEntry.MemoryInfo);

    // Add details if present
    if AEntry.Details <> '' then
      LJson.AddPair('Details', AEntry.Details);

    // Add instance if configured
    if LInstance <> '' then
      LJson.AddPair('Instance', LInstance);

    // Add source if configured
    if LSource <> '' then
      LJson.AddPair('source', LSource);

    // Add app version if known (set explicitly or auto-detected from EXE)
    if LAppVersion <> '' then
      LJson.AddPair('AppVersion', LAppVersion);

    // Render structured properties as top-level CLEF fields. Skip empty
    // keys and reject CLEF-reserved '@'-prefixed names so we cannot
    // overwrite the canonical @t/@l/@m fields.
    for LProp in AEntry.Properties do
    begin
      if (LProp.Key = '') or LProp.Key.StartsWith('@') then
        Continue;
      LJson.AddPair(LProp.Key, LProp.Value);
    end;

    Result := LJson.ToJSON;
  finally
    LJson.Free;
  end;
end;

procedure TSeqLogProvider.AcceptAnyCertificate(const Sender: TObject;
  const ARequest: TURLRequest; const Certificate: TCertificate;
  var Accepted: Boolean);
begin
  Accepted := True;
end;

function TSeqLogProvider.SendBatch(const ABatch: TArray<TLogEntry>): Integer;
var
  LHttpClient: THTTPClient;
  LRequest: IHTTPRequest;
  LResponse: IHTTPResponse;
  LPayload: TStringBuilder;
  LEntry: TLogEntry;
  LStream: TStringStream;
  LUrl, LApiKey: string;
  LValidateCertificate: Boolean;
  LConnectionTimeout, LSendTimeout, LResponseTimeout: Integer;
begin
  // Snapshot the configuration (thread-safe; FLock is created in initialization)
  TMonitor.Enter(FLock);
  try
    LUrl := FServerUrl;
    LApiKey := FApiKey;
    LValidateCertificate := FValidateCertificate;
    LConnectionTimeout := FConnectionTimeout;
    LSendTimeout := FSendTimeout;
    LResponseTimeout := FResponseTimeout;
  finally
    TMonitor.Exit(FLock);
  end;

  // Skip if no server URL configured (nothing to deliver, not a failure)
  if LUrl = '' then
    Exit(200);

  // Never raise out of the logger: every exception - creating the client,
  // an invalid URL in GetRequest, formatting, the request itself - counts as
  // a failed send (0). WriteBatch drops the batch and pauses sending.
  Result := 0;
  try
    LHttpClient := THTTPClient.Create;
    try
      if not LValidateCertificate then
        LHttpClient.OnValidateServerCertificate := AcceptAnyCertificate;

      // Explicit, short limits: the RTL defaults (about 60 s) let a server that
      // accepts the connection but never answers stall the queue for minutes.
      LHttpClient.ConnectionTimeout := LConnectionTimeout;
      {$IF CompilerVersion >= 35.0}
      LHttpClient.SendTimeout := LSendTimeout;
      {$ENDIF}
      LHttpClient.ResponseTimeout := LResponseTimeout;

      LPayload := TStringBuilder.Create;
      try
        // Build newline-delimited JSON (CLEF format)
        for LEntry in ABatch do
        begin
          LPayload.AppendLine(FormatCLEF(LEntry));
        end;

        LStream := TStringStream.Create(LPayload.ToString, TEncoding.UTF8);
        try
          LRequest := LHttpClient.GetRequest('POST', LUrl + '/api/events/raw');
          LRequest.SourceStream := LStream;
          LRequest.SetHeaderValue('Content-Type', 'application/vnd.serilog.clef');
          if LApiKey <> '' then
            LRequest.SetHeaderValue('X-Seq-ApiKey', LApiKey);

          LResponse := LHttpClient.Execute(LRequest);
          Result := LResponse.StatusCode;
        finally
          LStream.Free;
        end;
      finally
        LPayload.Free;
      end;
    finally
      LHttpClient.Free;
    end;
  except
    Result := 0;
  end;
end;

procedure TSeqLogProvider.DoValidateConnection;
begin
  // Delegate to class function, run in background
 TTask.Run(
   procedure
   begin
    ValidateConnection;
   end);
end;

class function TSeqLogProvider.ValidateConnection: Boolean;
var
  LHttpClient: THTTPClient;
  LResponse: IHTTPResponse;
  LUrl: string;
  LApiKey: string;
  LStatusCode: Integer;
  LStatusText: string;
begin
  Result := False;

  // Get current configuration (thread-safe)
  if not Assigned(FLock) then
    FLock := TObject.Create;

  TMonitor.Enter(FLock);
  try
    LUrl := FServerUrl;
    LApiKey := FApiKey;
  finally
    TMonitor.Exit(FLock);
  end;

  // Check if URL is configured
  if LUrl = '' then
  begin
    TDXLogger.Instance.Log('Seq configuration error: Server URL is not configured', TLogLevel.Error);
    Exit;
  end;

  LHttpClient := THTTPClient.Create;
  try
    if not FValidateCertificate then
      LHttpClient.OnValidateServerCertificate := Instance.AcceptAnyCertificate;

    // Set reasonable timeout for validation
    LHttpClient.ConnectionTimeout := 5000;  // 5 seconds
    LHttpClient.ResponseTimeout := 10000;   // 10 seconds

    // Set API key header if configured
    if LApiKey <> '' then
      LHttpClient.CustomHeaders['X-Seq-ApiKey'] := LApiKey;

    try
      // Use /api endpoint to check server availability
      // This endpoint returns server info and validates API key
      LResponse := LHttpClient.Get(LUrl + '/api');
      LStatusCode := LResponse.StatusCode;
      LStatusText := LResponse.StatusText;

      case LStatusCode of
        200:
          begin
            TDXLogger.Instance.Log(Format('Seq connection validated successfully - Server: %s', [LUrl]), TLogLevel.Info);
            Result := True;
          end;
        401, 403:
          begin
            TDXLogger.Instance.Log(
              Format('Seq authentication failed - Server: %s, Status: %d %s - Check your API key configuration',
                [LUrl, LStatusCode, LStatusText]), TLogLevel.Error);
          end;
        404:
          begin
            TDXLogger.Instance.Log(
              Format('Seq API endpoint not found - Server: %s, Status: %d %s - Verify the server URL is correct',
                [LUrl, LStatusCode, LStatusText]), TLogLevel.Error);
          end;
      else
        TDXLogger.Instance.Log(
          Format('Seq connection failed - Server: %s, Status: %d %s',
            [LUrl, LStatusCode, LStatusText]), TLogLevel.Error);
      end;

    except
      on E: ENetHTTPClientException do
      begin
        // Network-level errors (connection refused, timeout, DNS failure, etc.)
        TDXLogger.Instance.Log(
          Format('Seq connection failed - Server: %s - Network error: %s',
            [LUrl, E.Message]), TLogLevel.Error);
      end;
      on E: Exception do
      begin
        // Any other unexpected errors
        TDXLogger.Instance.Log(
          Format('Seq connection failed - Server: %s - Unexpected error (%s): %s',
            [LUrl, E.ClassName, E.Message]), TLogLevel.Error);
      end;
    end;
  finally
    LHttpClient.Free;
  end;
end;

initialization
  // Lock for the class-level configuration, created once up front (the older
  // setters still create it lazily if needed).
  if not Assigned(TSeqLogProvider.FLock) then
    TSeqLogProvider.FLock := TObject.Create;
  // Set defaults
  TSeqLogProvider.FBatchSize := C_DEFAULT_BATCH_SIZE;
  TSeqLogProvider.FFlushInterval := C_DEFAULT_FLUSH_INTERVAL;
  TSeqLogProvider.FValidateCertificate := True;
  TSeqLogProvider.FConnectionTimeout := C_DEFAULT_CONNECTION_TIMEOUT;
  TSeqLogProvider.FSendTimeout := C_DEFAULT_SEND_TIMEOUT;
  TSeqLogProvider.FResponseTimeout := C_DEFAULT_RESPONSE_TIMEOUT;
  TSeqLogProvider.FRetryBackoffInitial := C_DEFAULT_RETRY_BACKOFF_INITIAL;
  TSeqLogProvider.FRetryBackoffMax := C_DEFAULT_RETRY_BACKOFF_MAX;
  TSeqLogProvider.FServerUrl := '';
  TSeqLogProvider.FApiKey := '';
  TSeqLogProvider.FSource := ChangeFileExt(ExtractFileName(ParamStr(0)), '');
  TSeqLogProvider.FInstanceName := '';

end.

