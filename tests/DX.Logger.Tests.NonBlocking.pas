unit DX.Logger.Tests.NonBlocking;

{
  DX.Logger.Tests.NonBlocking - Logging must never block the caller

  Copyright (c) 2026 Olaf Monien
  SPDX-License-Identifier: MIT

  Reproduces the stalled-sink failure: a Seq endpoint that accepts the TCP
  connection but never answers. Before the fix, TAsyncLogProvider.Log blocked
  the calling thread as soon as the queue was full, and every batch waited for
  the HTTP default timeout (about 60 s). A server that logs per request then
  answered requests only in bursts, once per minute.

  Note: WinHTTP enforces the receive timeout in steps of about 4 s (measured:
  1 s and 3.9 s -> 4.0 s, 5 s -> 8.0 s). With a 1 s response timeout a send to
  the black hole therefore takes about 4 s; the limits below allow for that.

  All checks run against a local fake server on 127.0.0.1 (no network access).
  Every potentially blocking step runs in a helper thread with a hard deadline,
  so a regression shows up as a failed test instead of a hanging test run. On a
  missed deadline the objects still used by the stuck thread are leaked on
  purpose: freeing them would crash or hang the run.
}

interface

uses
  DUnitX.TestFramework,
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.Generics.Collections,
  System.Diagnostics,
  Winapi.Windows,
  Winapi.Winsock2,
  DX.Logger,
  DX.Logger.Provider.Async,
  DX.Logger.Provider.Seq,
  DX.Logger.Provider.TextFile;

type
  /// <summary>
  /// Minimal TCP endpoint on 127.0.0.1. In black-hole mode it accepts every
  /// connection and never answers (the failure seen in production). In answer
  /// mode it reads one HTTP request per connection and replies with AnswerStatus
  /// (default 201 Created, like Seq).
  /// </summary>
  TFakeSeqServer = class
  private
    FListenSocket: TSocket;
    FPort: Word;
    FThread: TThread;
    FStopping: Boolean;
    FAnswer: Boolean;
    FStatus: Integer;
    FConnections: Integer;
    FRequests: Integer;
    FEvents: Integer;
    FHeld: TList<TSocket>;
    procedure AcceptLoop;
    procedure AnswerRequest(ASocket: TSocket);
    function GetUrl: string;
  public
    constructor Create(AAnswer: Boolean);
    destructor Destroy; override;
    /// <summary>Number of accepted TCP connections (= send attempts).</summary>
    function GetConnections: Integer;
    /// <summary>Number of HTTP requests answered with 201.</summary>
    function GetRequests: Integer;
    /// <summary>Number of CLEF lines received in answered requests.</summary>
    function GetEvents: Integer;
    property Url: string read GetUrl;
    /// <summary>False = black hole, True = answer with AnswerStatus.</summary>
    property Answer: Boolean read FAnswer write FAnswer;
    /// <summary>HTTP status of the answer (201 or e.g. 503).</summary>
    property AnswerStatus: Integer read FStatus write FStatus;
  end;

  /// <summary>
  /// Async provider whose sink blocks until the gate is opened. Used to test the
  /// queue behaviour of TAsyncLogProvider without any network.
  /// </summary>
  TStallingProvider = class(TAsyncLogProvider)
  private
    FGate: TEvent;
    FWritten: Integer;
    FPushTimeoutMs: Cardinal;
    FQueueDepth: Integer;
  protected
    procedure WriteBatch(const AEntries: TArray<TLogEntry>); override;
    function GetPushTimeout: Cardinal; override;
    function GetQueueDepth: Integer; override;
  public
    constructor Create(APushTimeoutMs: Cardinal; AQueueDepth: Integer = 1000);
    destructor Destroy; override;
    procedure OpenGate;
    function GetWritten: Integer;
  end;

  /// <summary>
  /// The real file provider (its push timeout and queue), but the write waits
  /// for a gate first - a file that is blocked.
  /// </summary>
  TFileLogProviderProbe = class(TFileLogProvider)
  private
    FGate: TEvent;
  protected
    procedure WriteBatch(const AEntries: TArray<TLogEntry>); override;
  public
    constructor Create;
    destructor Destroy; override;
    procedure OpenGate;
  end;

  /// <summary>Collects messages that reach TDXLogger (drop/recovery notices).</summary>
  TNoticeCapture = class(TInterfacedObject, ILogProvider)
  private
    FMessages: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Log(const AEntry: TLogEntry);
    function CountContaining(const AText: string): Integer;
    function FirstContaining(const AText: string): string;
  end;

  [TestFixture]
  TNonBlockingTests = class
  public
    [Setup]
    procedure Setup;
    [TearDown]
    procedure TearDown;

    [Test]
    procedure TestSeqLogReturnsQuicklyWhenSinkStalls;
    [Test]
    procedure TestSeqDroppedEntriesAreCountedConsistently;
    [Test]
    procedure TestSeqDestroyDoesNotHangOnStalledSink;
    [Test]
    procedure TestSeqSendingResumesAfterSinkRecovers;
    [Test]
    procedure TestSeqCircuitBreakerLimitsConnectionAttempts;
    [Test]
    procedure TestSeqConcurrentLoggingDuringStall;
    [Test]
    procedure TestSeqDropNoticeOnceAndRecoveryReported;
    [Test]
    procedure TestAsyncFullQueueDropsWithoutBlocking;
    [Test]
    procedure TestAsyncPushTimeoutIsBounded;
    [Test]
    procedure TestFileProviderWaitsOncePerStall;
    [Test]
    procedure TestStalledProviderOverTDXLoggerWaitsOnce;
    [Test]
    procedure TestSeqRejectedBatchKeepsSending;
  end;

implementation

const
  C_DEADLINE_MS = 20000;

function MakeEntry(AIndex: Integer): TLogEntry;
begin
  Result := Default(TLogEntry);
  Result.Timestamp := Now;
  Result.Level := TLogLevel.Info;
  Result.Message := 'non-blocking test entry ' + IntToStr(AIndex);
  Result.ThreadID := TThread.Current.ThreadID;
end;

procedure Report(const AText: string);
begin
  if IsConsole then
    Writeln('    [measure] ' + AText);
end;

/// <summary>
/// Runs AProc in a helper thread and waits at most ATimeoutMs. Returns False if
/// the deadline passed; then the helper thread and its event are leaked on
/// purpose (the thread is still running).
/// </summary>
function RunWithDeadline(const AProc: TProc; ATimeoutMs: Cardinal; out AElapsedMs: Int64): Boolean;
var
  LDone: TEvent;
  LThread: TThread;
  LWatch: TStopwatch;
begin
  LDone := TEvent.Create(nil, True, False, '');
  LThread := TThread.CreateAnonymousThread(
    procedure
    begin
      try
        AProc();
      finally
        LDone.SetEvent;
      end;
    end);
  LThread.FreeOnTerminate := False;
  LWatch := TStopwatch.StartNew;
  LThread.Start;
  Result := LDone.WaitFor(ATimeoutMs) = TWaitResult.wrSignaled;
  AElapsedMs := LWatch.ElapsedMilliseconds;
  if Result then
  begin
    LThread.WaitFor;
    LThread.Free;
    LDone.Free;
  end;
end;

/// <summary>Frees AObject with a deadline; returns the elapsed time or -1 on timeout.</summary>
function FreeWithDeadline(AObject: TObject): Int64;
var
  LElapsed: Int64;
begin
  if RunWithDeadline(
    procedure
    begin
      AObject.Free;
    end, C_DEADLINE_MS, LElapsed) then
    Result := LElapsed
  else
    Result := -1;
end;

function WaitUntil(const ACondition: TFunc<Boolean>; ATimeoutMs: Integer): Boolean;
var
  LWatch: TStopwatch;
begin
  LWatch := TStopwatch.StartNew;
  Result := ACondition();
  while not Result and (LWatch.ElapsedMilliseconds < ATimeoutMs) do
  begin
    Sleep(20);
    Result := ACondition();
  end;
end;

{ TFakeSeqServer }

constructor TFakeSeqServer.Create(AAnswer: Boolean);
var
  LData: TWSAData;
  LAddr: TSockAddrIn;
  LLen: Integer;
begin
  inherited Create;
  FAnswer := AAnswer;
  FStatus := 201;
  FHeld := TList<TSocket>.Create;
  if WSAStartup($0202, LData) <> 0 then
    raise Exception.Create('WSAStartup failed');
  FListenSocket := socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if FListenSocket = INVALID_SOCKET then
    raise Exception.Create('socket failed');
  FillChar(LAddr, SizeOf(LAddr), 0);
  LAddr.sin_family := AF_INET;
  LAddr.sin_port := htons(0);
  LAddr.sin_addr.S_addr := inet_addr('127.0.0.1');
  if bind(FListenSocket, PSockAddr(@LAddr)^, SizeOf(LAddr)) <> 0 then
    raise Exception.Create('bind failed');
  if listen(FListenSocket, 64) <> 0 then
    raise Exception.Create('listen failed');
  LLen := SizeOf(LAddr);
  if getsockname(FListenSocket, PSockAddr(@LAddr)^, LLen) <> 0 then
    raise Exception.Create('getsockname failed');
  FPort := ntohs(LAddr.sin_port);
  FThread := TThread.CreateAnonymousThread(AcceptLoop);
  FThread.FreeOnTerminate := False;
  FThread.Start;
end;

destructor TFakeSeqServer.Destroy;
var
  LSocket: TSocket;
begin
  FStopping := True;
  if Assigned(FThread) then
  begin
    FThread.WaitFor;
    FThread.Free;
  end;
  for LSocket in FHeld do
    closesocket(LSocket);
  closesocket(FListenSocket);
  FHeld.Free;
  WSACleanup;
  inherited;
end;

function TFakeSeqServer.GetUrl: string;
begin
  Result := Format('http://127.0.0.1:%d', [FPort]);
end;

function TFakeSeqServer.GetConnections: Integer;
begin
  Result := TInterlocked.CompareExchange(FConnections, 0, 0);
end;

function TFakeSeqServer.GetRequests: Integer;
begin
  Result := TInterlocked.CompareExchange(FRequests, 0, 0);
end;

function TFakeSeqServer.GetEvents: Integer;
begin
  Result := TInterlocked.CompareExchange(FEvents, 0, 0);
end;

procedure TFakeSeqServer.AcceptLoop;
var
  LReadSet: TFDSet;
  LTimeout: TTimeVal;
  LClient: TSocket;
begin
  while not FStopping do
  begin
    LReadSet.fd_count := 1;
    LReadSet.fd_array[0] := FListenSocket;
    LTimeout.tv_sec := 0;
    LTimeout.tv_usec := 100000;
    if select(0, @LReadSet, nil, nil, @LTimeout) <= 0 then
      Continue;
    LClient := accept(FListenSocket, nil, nil);
    if LClient = INVALID_SOCKET then
      Continue;
    TInterlocked.Increment(FConnections);
    if FAnswer then
      AnswerRequest(LClient)
    else
      FHeld.Add(LClient); // black hole: keep the connection open, never read, never answer
  end;
end;

function FindHeaderEnd(const AData: TBytes): Integer;
var
  i: Integer;
begin
  for i := 0 to Length(AData) - 4 do
    if (AData[i] = 13) and (AData[i + 1] = 10) and (AData[i + 2] = 13) and (AData[i + 3] = 10) then
      Exit(i + 4);
  Result := -1;
end;

function ParseContentLength(const AHeader: string): Integer;
var
  LLines: TArray<string>;
  LLine: string;
begin
  Result := 0;
  LLines := AHeader.Split([#13#10]);
  for LLine in LLines do
    if LLine.ToLower.StartsWith('content-length:') then
      Exit(StrToIntDef(Trim(LLine.Substring(Length('content-length:'))), 0));
end;

procedure TFakeSeqServer.AnswerRequest(ASocket: TSocket);
var
  LResponse: AnsiString;
  LTimeoutMs: DWORD;
  LBuffer: array [0 .. 8191] of Byte;
  LData: TBytes;
  LReceived, LHeaderEnd, LContentLength, LOld, i, LLines: Integer;
begin
  LTimeoutMs := 2000;
  setsockopt(ASocket, SOL_SOCKET, SO_RCVTIMEO, MarshaledAString(@LTimeoutMs), SizeOf(LTimeoutMs));
  LData := nil;
  LHeaderEnd := -1;
  LContentLength := 0;
  repeat
    LReceived := recv(ASocket, LBuffer, SizeOf(LBuffer), 0);
    if LReceived <= 0 then
      Break;
    LOld := Length(LData);
    SetLength(LData, LOld + LReceived);
    Move(LBuffer[0], LData[LOld], LReceived);
    if LHeaderEnd < 0 then
    begin
      LHeaderEnd := FindHeaderEnd(LData);
      if LHeaderEnd > 0 then
        LContentLength := ParseContentLength(TEncoding.ANSI.GetString(LData, 0, LHeaderEnd));
    end;
  until (LHeaderEnd > 0) and (Length(LData) - LHeaderEnd >= LContentLength);

  if LHeaderEnd > 0 then
  begin
    LLines := 0;
    for i := LHeaderEnd to Length(LData) - 1 do
      if LData[i] = 10 then
        Inc(LLines);
    LResponse := AnsiString(Format('HTTP/1.1 %d Fake'#13#10'Content-Length: 0'#13#10'Connection: close'#13#10#13#10,
      [FStatus]));
    send(ASocket, LResponse[1], Length(LResponse), 0);
    TInterlocked.Increment(FRequests);
    if FStatus < 300 then
      TInterlocked.Add(FEvents, LLines);
  end;
  shutdown(ASocket, SD_SEND);
  closesocket(ASocket);
end;

{ TStallingProvider }

constructor TStallingProvider.Create(APushTimeoutMs: Cardinal; AQueueDepth: Integer);
begin
  // Set before inherited Create: the base constructor reads GetPushTimeout and GetQueueDepth.
  FPushTimeoutMs := APushTimeoutMs;
  FQueueDepth := AQueueDepth;
  FGate := TEvent.Create(nil, True, False, '');
  inherited Create;
end;

destructor TStallingProvider.Destroy;
begin
  FGate.SetEvent;
  inherited;
  FGate.Free;
end;

function TStallingProvider.GetPushTimeout: Cardinal;
begin
  Result := FPushTimeoutMs;
end;

function TStallingProvider.GetQueueDepth: Integer;
begin
  Result := FQueueDepth;
end;

procedure TStallingProvider.OpenGate;
begin
  FGate.SetEvent;
end;

function TStallingProvider.GetWritten: Integer;
begin
  Result := TInterlocked.CompareExchange(FWritten, 0, 0);
end;

procedure TStallingProvider.WriteBatch(const AEntries: TArray<TLogEntry>);
begin
  FGate.WaitFor(60000);
  TInterlocked.Add(FWritten, Length(AEntries));
end;

{ TFileLogProviderProbe }

constructor TFileLogProviderProbe.Create;
begin
  FGate := TEvent.Create(nil, True, False, '');
  inherited Create;
end;

destructor TFileLogProviderProbe.Destroy;
begin
  FGate.SetEvent;
  inherited;
  FGate.Free;
end;

procedure TFileLogProviderProbe.OpenGate;
begin
  FGate.SetEvent;
end;

procedure TFileLogProviderProbe.WriteBatch(const AEntries: TArray<TLogEntry>);
begin
  FGate.WaitFor(60000);
  inherited;
end;

{ TNoticeCapture }

constructor TNoticeCapture.Create;
begin
  inherited Create;
  FMessages := TStringList.Create;
end;

destructor TNoticeCapture.Destroy;
begin
  FMessages.Free;
  inherited;
end;

procedure TNoticeCapture.Log(const AEntry: TLogEntry);
begin
  TMonitor.Enter(FMessages);
  try
    FMessages.Add(AEntry.Message);
  finally
    TMonitor.Exit(FMessages);
  end;
end;

function TNoticeCapture.CountContaining(const AText: string): Integer;
var
  LMessage: string;
begin
  Result := 0;
  TMonitor.Enter(FMessages);
  try
    for LMessage in FMessages do
      if LMessage.Contains(AText) then
        Inc(Result);
  finally
    TMonitor.Exit(FMessages);
  end;
end;

function TNoticeCapture.FirstContaining(const AText: string): string;
var
  LMessage: string;
begin
  Result := '';
  TMonitor.Enter(FMessages);
  try
    for LMessage in FMessages do
      if LMessage.Contains(AText) then
        Exit(LMessage);
  finally
    TMonitor.Exit(FMessages);
  end;
end;

{ TNonBlockingTests }

procedure TNonBlockingTests.Setup;
begin
  // Drop/recovery notices travel through TDXLogger: make sure the startup
  // configuration window is closed so they are dispatched immediately.
  TDXLogger.CompleteConfiguration;
  // Short limits keep the tests fast; the production defaults are larger.
  TSeqLogProvider.SetApiKey('');
  TSeqLogProvider.SetBatchSize(10);
  TSeqLogProvider.SetFlushInterval(100);
  TSeqLogProvider.SetConnectionTimeout(1000);
  TSeqLogProvider.SetSendTimeout(1000);
  TSeqLogProvider.SetResponseTimeout(1000);
  TSeqLogProvider.SetRetryBackoff(1000, 4000);
end;

procedure TNonBlockingTests.TearDown;
begin
  // Restore the documented defaults for the other fixtures.
  TSeqLogProvider.SetServerUrl('');
  TSeqLogProvider.SetBatchSize(10);
  TSeqLogProvider.SetFlushInterval(2000);
  TSeqLogProvider.SetConnectionTimeout(3000);
  TSeqLogProvider.SetSendTimeout(3000);
  TSeqLogProvider.SetResponseTimeout(4000);
  TSeqLogProvider.SetRetryBackoff(5000, 60000);
end;

procedure TNonBlockingTests.TestSeqLogReturnsQuicklyWhenSinkStalls;
const
  C_ENTRIES = 5000;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LElapsed: Int64;
begin
  LServer := TFakeSeqServer.Create(False);
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  if not RunWithDeadline(
    procedure
    var
      i: Integer;
    begin
      for i := 1 to C_ENTRIES do
        LProvider.Log(MakeEntry(i));
    end, C_DEADLINE_MS, LElapsed) then
    Assert.Fail(Format('%d Log calls did not return within %d ms - the caller is blocked by the stalled sink',
      [C_ENTRIES, C_DEADLINE_MS]));
  Report(Format('%d Log calls against a black hole: %d ms', [C_ENTRIES, LElapsed]));
  try
    Assert.IsTrue(LElapsed < 2000, Format('%d Log calls took %d ms (limit 2000 ms)', [C_ENTRIES, LElapsed]));
  finally
    Assert.IsTrue(FreeWithDeadline(LProvider) >= 0, 'Destroy did not return');
    LServer.Free;
  end;
end;

procedure TNonBlockingTests.TestSeqDroppedEntriesAreCountedConsistently;
const
  C_ENTRIES = 5000;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LElapsed, LFlushMs: Int64;
begin
  LServer := TFakeSeqServer.Create(False);
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  if not RunWithDeadline(
    procedure
    var
      i: Integer;
    begin
      for i := 1 to C_ENTRIES do
        LProvider.Log(MakeEntry(i));
    end, C_DEADLINE_MS, LElapsed) then
    Assert.Fail('Log calls blocked');
  try
    // The black hole accepts nothing, so every entry must end up counted as dropped
    // (queue overflow + failed batch + batches discarded during the pause).
    WaitUntil(
      function: Boolean
      begin
        Result := LProvider.DroppedCount >= C_ENTRIES;
      end, 15000);
    RunWithDeadline(
      procedure
      begin
        LProvider.Flush;
      end, C_DEADLINE_MS, LFlushMs);
    Report(Format('after stall: DroppedCount=%d of %d, Flush %d ms', [LProvider.DroppedCount, C_ENTRIES, LFlushMs]));
    Assert.AreEqual(Int64(C_ENTRIES), LProvider.DroppedCount, 'DroppedCount');
    // Flush waits for the in-flight counter (max 5 s): returning at once proves it is consistent.
    Assert.IsTrue(LFlushMs < 1000, Format('Flush took %d ms - in-flight counter did not drain', [LFlushMs]));
  finally
    Assert.IsTrue(FreeWithDeadline(LProvider) >= 0, 'Destroy did not return');
    LServer.Free;
  end;
end;

procedure TNonBlockingTests.TestSeqDestroyDoesNotHangOnStalledSink;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LFreeMs: Int64;
  i: Integer;
begin
  LServer := TFakeSeqServer.Create(False);
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  for i := 1 to 25 do
    LProvider.Log(MakeEntry(i));
  // Make sure the worker is inside the HTTP call to the black hole.
  Assert.IsTrue(WaitUntil(
    function: Boolean
    begin
      Result := LServer.GetConnections > 0;
    end, 5000), 'worker never connected');
  LFreeMs := FreeWithDeadline(LProvider);
  Report(Format('Destroy while the sink hangs: %d ms', [LFreeMs]));
  if LFreeMs < 0 then
    Assert.Fail(Format('Destroy did not return within %d ms', [C_DEADLINE_MS]));
  LServer.Free;
  // At most the send in progress: one response timeout, i.e. about 4 s with WinHTTP's 4 s steps
  // (measured 3.9 s). 9 s leaves room for a loaded runner; the old code needs about 60 s.
  Assert.IsTrue(LFreeMs < 9000, Format('Destroy took %d ms (limit 9000 ms)', [LFreeMs]));
end;

procedure TNonBlockingTests.TestSeqSendingResumesAfterSinkRecovers;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LElapsed: Int64;
  i: Integer;
begin
  LServer := TFakeSeqServer.Create(False);
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  try
    for i := 1 to 20 do
      LProvider.Log(MakeEntry(i));
    Assert.IsTrue(WaitUntil(
      function: Boolean
      begin
        Result := LProvider.DroppedCount >= 10;
      end, 10000), 'the failed send was not counted');

    LServer.Answer := True;
    if not RunWithDeadline(
      procedure
      var
        LWatch: TStopwatch;
        LIndex: Integer;
      begin
        LWatch := TStopwatch.StartNew;
        LIndex := 0;
        while (LServer.GetRequests = 0) and (LWatch.ElapsedMilliseconds < 10000) do
        begin
          Inc(LIndex);
          LProvider.Log(MakeEntry(LIndex));
          Sleep(100);
        end;
      end, C_DEADLINE_MS, LElapsed) then
      Assert.Fail('Log calls blocked');
    Report(Format('after recovery: first delivery after %d ms, requests=%d, events=%d',
      [LElapsed, LServer.GetRequests, LServer.GetEvents]));
    Assert.IsTrue(LServer.GetRequests > 0, 'no request reached the recovered sink within 10 s');
    Assert.IsTrue(LServer.GetEvents > 0, 'the recovered sink received no events');
  finally
    if FreeWithDeadline(LProvider) >= 0 then
      LServer.Free;
  end;
end;

procedure TNonBlockingTests.TestSeqCircuitBreakerLimitsConnectionAttempts;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LElapsed: Int64;
  LAttempts: Integer;
begin
  // Seq answers at once with 503: without the breaker every batch (one per flush
  // interval, 100 ms) would be a new request - about 60 in 6.5 s.
  LServer := TFakeSeqServer.Create(True);
  LServer.AnswerStatus := 503;
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  try
    if not RunWithDeadline(
      procedure
      var
        LWatch: TStopwatch;
        LIndex, j: Integer;
      begin
        LWatch := TStopwatch.StartNew;
        LIndex := 0;
        while LWatch.ElapsedMilliseconds < 6500 do
        begin
          for j := 1 to 10 do
          begin
            Inc(LIndex);
            LProvider.Log(MakeEntry(LIndex));
          end;
          Sleep(50);
        end;
      end, C_DEADLINE_MS, LElapsed) then
      Assert.Fail('Log calls blocked');
    LAttempts := LServer.GetConnections;
    Report(Format('HTTP 503: requests in %d ms of continuous logging: %d, DroppedCount=%d',
      [LElapsed, LAttempts, LProvider.DroppedCount]));
    // Pauses 1 s, 2 s, 4 s: attempts at about 0.1 s, 1.1 s, 3.1 s (next 7.1 s) -> 3. Wide band for a
    // loaded runner; without the breaker there are about 60.
    Assert.IsTrue((LAttempts >= 1) and (LAttempts <= 8), Format('%d requests (expected 1..8)', [LAttempts]));
    Assert.IsTrue(LProvider.DroppedCount > 0, 'rejected batches not counted as dropped');
  finally
    if FreeWithDeadline(LProvider) >= 0 then
      LServer.Free;
  end;
end;

procedure TNonBlockingTests.TestSeqConcurrentLoggingDuringStall;
const
  C_THREADS = 8;
  C_PER_THREAD = 1000;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LElapsed, LFlushMs: Int64;
begin
  LServer := TFakeSeqServer.Create(False);
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  if not RunWithDeadline(
    procedure
    var
      LThreads: array [0 .. C_THREADS - 1] of TThread;
      t: Integer;
    begin
      for t := 0 to C_THREADS - 1 do
      begin
        LThreads[t] := TThread.CreateAnonymousThread(
          procedure
          var
            i: Integer;
          begin
            for i := 1 to C_PER_THREAD do
              LProvider.Log(MakeEntry(i));
          end);
        LThreads[t].FreeOnTerminate := False;
      end;
      for t := 0 to C_THREADS - 1 do
        LThreads[t].Start;
      for t := 0 to C_THREADS - 1 do
      begin
        LThreads[t].WaitFor;
        LThreads[t].Free;
      end;
    end, C_DEADLINE_MS, LElapsed) then
    Assert.Fail(Format('%d threads x %d Log calls did not finish within %d ms',
      [C_THREADS, C_PER_THREAD, C_DEADLINE_MS]));
  try
    WaitUntil(
      function: Boolean
      begin
        Result := LProvider.DroppedCount >= C_THREADS * C_PER_THREAD;
      end, 15000);
    RunWithDeadline(
      procedure
      begin
        LProvider.Flush;
      end, C_DEADLINE_MS, LFlushMs);
    Report(Format('%d threads x %d Log calls: %d ms, DroppedCount=%d, Flush %d ms',
      [C_THREADS, C_PER_THREAD, LElapsed, LProvider.DroppedCount, LFlushMs]));
    Assert.IsTrue(LElapsed < 5000, Format('concurrent Log calls took %d ms (limit 5000 ms)', [LElapsed]));
    Assert.AreEqual(Int64(C_THREADS * C_PER_THREAD), LProvider.DroppedCount, 'DroppedCount');
    Assert.IsTrue(LFlushMs < 1000, Format('Flush took %d ms - in-flight counter did not drain', [LFlushMs]));
  finally
    Assert.IsTrue(FreeWithDeadline(LProvider) >= 0, 'Destroy did not return');
    LServer.Free;
  end;
end;

procedure TNonBlockingTests.TestSeqDropNoticeOnceAndRecoveryReported;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LCapture: TNoticeCapture;
  LCaptureIntf: ILogProvider;
  LElapsed: Int64;
  LRecovered: string;
  i: Integer;
begin
  LCapture := TNoticeCapture.Create;
  LCaptureIntf := LCapture;
  TDXLogger.Instance.RegisterProvider(LCaptureIntf);
  LServer := TFakeSeqServer.Create(False);
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  try
    for i := 1 to 2000 do
      LProvider.Log(MakeEntry(i));
    Assert.IsTrue(WaitUntil(
      function: Boolean
      begin
        Result := LCapture.CountContaining('dropping') > 0;
      end, 10000), 'no drop notice reached the other providers');
    // More drops during the same outage must not produce more notices.
    for i := 1 to 500 do
      LProvider.Log(MakeEntry(i));
    Sleep(1500);
    Assert.AreEqual(1, LCapture.CountContaining('dropping'), 'drop notices during one outage');
    Assert.AreEqual(0, LCapture.CountContaining('recovered'), 'recovery reported too early');

    LServer.Answer := True;
    RunWithDeadline(
      procedure
      var
        LWatch: TStopwatch;
        LIndex: Integer;
      begin
        LWatch := TStopwatch.StartNew;
        LIndex := 0;
        while (LCapture.CountContaining('recovered') = 0) and (LWatch.ElapsedMilliseconds < 20000) do
        begin
          Inc(LIndex);
          LProvider.Log(MakeEntry(LIndex));
          Sleep(100);
        end;
      end, 30000, LElapsed);
    Sleep(300);
    LRecovered := LCapture.FirstContaining('recovered');
    Report(Format('notice: "%s"', [LCapture.FirstContaining('dropping')]));
    Report(Format('notice: "%s"', [LRecovered]));
    Assert.AreEqual(1, LCapture.CountContaining('recovered'), 'recovery notices');
    Assert.AreEqual(1, LCapture.CountContaining('dropping'), 'drop notices after recovery');
    Assert.IsTrue(LRecovered.Contains(IntToStr(LProvider.DroppedCount)),
      Format('recovery notice "%s" does not name the dropped count %d', [LRecovered, LProvider.DroppedCount]));
  finally
    TDXLogger.Instance.UnregisterProvider(LCaptureIntf);
    if FreeWithDeadline(LProvider) >= 0 then
      LServer.Free;
  end;
end;

procedure TNonBlockingTests.TestAsyncFullQueueDropsWithoutBlocking;
const
  C_ENTRIES = 3000;
var
  LProvider: TStallingProvider;
  LElapsed, LFlushMs: Int64;
begin
  LProvider := TStallingProvider.Create(0);
  if not RunWithDeadline(
    procedure
    var
      i: Integer;
    begin
      for i := 1 to C_ENTRIES do
        LProvider.Log(MakeEntry(i));
    end, C_DEADLINE_MS, LElapsed) then
    Assert.Fail('Log blocked on a full queue');
  Report(Format('%d Log calls into a stalled provider: %d ms, DroppedCount=%d', [C_ENTRIES, LElapsed,
    LProvider.DroppedCount]));
  try
    Assert.IsTrue(LElapsed < 1000, Format('Log calls took %d ms (limit 1000 ms)', [LElapsed]));
    Assert.IsTrue(LProvider.DroppedCount > 0, 'nothing counted as dropped');
    LProvider.OpenGate;
    RunWithDeadline(
      procedure
      begin
        LProvider.Flush;
      end, C_DEADLINE_MS, LFlushMs);
    Assert.IsTrue(LFlushMs < 4500, Format('Flush took %d ms - in-flight counter inconsistent', [LFlushMs]));
    Assert.AreEqual(Int64(C_ENTRIES), LProvider.GetWritten + LProvider.DroppedCount, 'written + dropped');
  finally
    LProvider.OpenGate;
    Assert.IsTrue(FreeWithDeadline(LProvider) >= 0, 'Destroy did not return');
  end;
end;

procedure TNonBlockingTests.TestAsyncPushTimeoutIsBounded;
var
  LProvider: TStallingProvider;
  LElapsed: Int64;
  LSlowCall: Int64;
begin
  LProvider := TStallingProvider.Create(300);
  LSlowCall := -1;
  if not RunWithDeadline(
    procedure
    var
      i: Integer;
      LWatch: TStopwatch;
    begin
      for i := 1 to 1100 do
      begin
        LWatch := TStopwatch.StartNew;
        LProvider.Log(MakeEntry(i));
        if LWatch.ElapsedMilliseconds >= 150 then
        begin
          LSlowCall := LWatch.ElapsedMilliseconds;
          Break;
        end;
      end;
    end, C_DEADLINE_MS, LElapsed) then
    Assert.Fail('Log blocked longer than the push timeout');
  Report(Format('first Log call on a full queue (push timeout 300 ms): %d ms, DroppedCount=%d',
    [LSlowCall, LProvider.DroppedCount]));
  try
    Assert.IsTrue(LSlowCall >= 150, 'the queue never filled up');
    Assert.IsTrue(LSlowCall < 2000, Format('Log waited %d ms (push timeout 300 ms)', [LSlowCall]));
    Assert.AreEqual(Int64(1), LProvider.DroppedCount, 'DroppedCount');
  finally
    LProvider.OpenGate;
    Assert.IsTrue(FreeWithDeadline(LProvider) >= 0, 'Destroy did not return');
  end;
end;

procedure TNonBlockingTests.TestFileProviderWaitsOncePerStall;
var
  LProbe: TFileLogProviderProbe;
  LElapsed: Int64;
  LFirstSlow, LNextCall: Int64;
begin
  // A blocked log file: the file provider waits up to its push timeout once (back-pressure for
  // short bursts), then drops at once until the queue has drained - not one timeout per call.
  LProbe := TFileLogProviderProbe.Create;
  LFirstSlow := -1;
  LNextCall := -1;
  if not RunWithDeadline(
    procedure
    var
      i: Integer;
      LWatch: TStopwatch;
    begin
      for i := 1 to 1100 do
      begin
        LWatch := TStopwatch.StartNew;
        LProbe.Log(MakeEntry(i));
        if LWatch.ElapsedMilliseconds >= 500 then
        begin
          LFirstSlow := LWatch.ElapsedMilliseconds;
          Break;
        end;
      end;
      LWatch := TStopwatch.StartNew;
      for i := 1 to 50 do
        LProbe.Log(MakeEntry(i));
      LNextCall := LWatch.ElapsedMilliseconds;
    end, C_DEADLINE_MS, LElapsed) then
    Assert.Fail('Log on the file provider blocked');
  Report(Format('file provider, blocked file: first full-queue call %d ms, next 50 calls %d ms, DroppedCount=%d',
    [LFirstSlow, LNextCall, LProbe.DroppedCount]));
  try
    Assert.IsTrue(LFirstSlow >= 500, 'the queue never filled up');
    Assert.IsTrue(LFirstSlow < 5000, Format('first call waited %d ms (push timeout 2000 ms)', [LFirstSlow]));
    Assert.IsTrue(LNextCall < 1000, Format('next 50 calls took %d ms - each waited again', [LNextCall]));
    Assert.AreEqual(Int64(51), LProbe.DroppedCount, 'DroppedCount');
  finally
    LProbe.OpenGate;
    Assert.IsTrue(FreeWithDeadline(LProbe) >= 0, 'Destroy did not return');
  end;
end;

procedure TNonBlockingTests.TestStalledProviderOverTDXLoggerWaitsOnce;
const
  C_THREADS = 4;
  C_PER_THREAD = 100;
  C_PUSH_TIMEOUT = 500;
var
  LProvider: TStallingProvider;
  LProviderIntf: ILogProvider;
  LCapture: TNoticeCapture;
  LCaptureIntf: ILogProvider;
  LElapsed, LRecoveryMs: Int64;
  LWatch: TStopwatch;
  LRecovered: Boolean;
begin
  // Through TDXLogger, which calls every provider under one lock: a provider with a push timeout
  // whose sink hangs. Before the fix every call after the queue filled waited the full timeout
  // under that lock - 4 x 100 calls with queue depth 50 meant about 350 x 0.5 s.
  LProvider := TStallingProvider.Create(C_PUSH_TIMEOUT, 50);
  LProviderIntf := LProvider;
  LCapture := TNoticeCapture.Create;
  LCaptureIntf := LCapture;
  TDXLogger.Instance.RegisterProvider(LProviderIntf);
  TDXLogger.Instance.RegisterProvider(LCaptureIntf);
  try
    if not RunWithDeadline(
      procedure
      var
        LThreads: array [0 .. C_THREADS - 1] of TThread;
        t: Integer;
      begin
        for t := 0 to C_THREADS - 1 do
        begin
          LThreads[t] := TThread.CreateAnonymousThread(
            procedure
            var
              i: Integer;
            begin
              for i := 1 to C_PER_THREAD do
                TDXLogger.Instance.Log('stall over TDXLogger ' + IntToStr(i), TLogLevel.Info);
            end);
          LThreads[t].FreeOnTerminate := False;
        end;
        for t := 0 to C_THREADS - 1 do
          LThreads[t].Start;
        for t := 0 to C_THREADS - 1 do
        begin
          LThreads[t].WaitFor;
          LThreads[t].Free;
        end;
      end, C_DEADLINE_MS, LElapsed) then
      Assert.Fail(Format('%d x %d TDXLogger.Log calls did not finish within %d ms - callers wait one push '
        + 'timeout each under the logger lock', [C_THREADS, C_PER_THREAD, C_DEADLINE_MS]));

    // Release the sink: the provider must recover quickly and say so.
    LWatch := TStopwatch.StartNew;
    LProvider.OpenGate;
    LRecovered := WaitUntil(
      function: Boolean
      begin
        if LCapture.CountContaining('recovered') = 0 then
          TDXLogger.Instance.Log('after the stall', TLogLevel.Info);
        Result := LCapture.CountContaining('recovered') > 0;
      end, 10000);
    LRecoveryMs := LWatch.ElapsedMilliseconds;
    Report(Format('%d x %d TDXLogger.Log calls with a stalled provider: %d ms, DroppedCount=%d; '
      + 'recovery notice after %d ms', [C_THREADS, C_PER_THREAD, LElapsed, LProvider.DroppedCount, LRecoveryMs]));
    // One push timeout (0.5 s) plus slack - not one per call.
    Assert.IsTrue(LElapsed < 3000, Format('Log calls took %d ms (limit 3000 ms)', [LElapsed]));
    Assert.IsTrue(LProvider.DroppedCount > 0, 'nothing counted as dropped');
    Assert.AreEqual(1, LCapture.CountContaining('dropping'), 'drop notices');
    Assert.IsTrue(LRecovered, 'no recovery notice within 10 s after the sink was released');
    Assert.IsTrue(LRecoveryMs < 5000, Format('recovery took %d ms', [LRecoveryMs]));
  finally
    TDXLogger.Instance.UnregisterProvider(LCaptureIntf);
    TDXLogger.Instance.UnregisterProvider(LProviderIntf);
    LProvider.OpenGate;
    LProviderIntf := nil; // frees the provider (its worker finishes the released batch)
  end;
end;

procedure TNonBlockingTests.TestSeqRejectedBatchKeepsSending;
var
  LServer: TFakeSeqServer;
  LProvider: TSeqLogProvider;
  LElapsed: Int64;
  LRequests: Integer;
begin
  // HTTP 400 rejects this one batch, not the server: drop and count it, but do not pause sending
  // (the breaker would otherwise cost seconds of entries for one malformed batch).
  LServer := TFakeSeqServer.Create(True);
  LServer.AnswerStatus := 400;
  TSeqLogProvider.SetServerUrl(LServer.Url);
  LProvider := TSeqLogProvider.Create;
  try
    if not RunWithDeadline(
      procedure
      var
        LWatch: TStopwatch;
        LIndex: Integer;
      begin
        LWatch := TStopwatch.StartNew;
        LIndex := 0;
        while LWatch.ElapsedMilliseconds < 3000 do
        begin
          Inc(LIndex);
          LProvider.Log(MakeEntry(LIndex));
          Sleep(20);
        end;
      end, C_DEADLINE_MS, LElapsed) then
      Assert.Fail('Log calls blocked');
    LRequests := LServer.GetRequests;
    Report(Format('HTTP 400: requests in %d ms: %d, DroppedCount=%d', [LElapsed, LRequests, LProvider.DroppedCount]));
    // One batch per flush interval (100 ms): about 30 in 3 s. With the breaker open after each
    // 400 (pauses 1, 2, 4 s) there would be at most 3.
    Assert.IsTrue(LRequests >= 8, Format('%d requests in 3 s - a rejected batch paused sending', [LRequests]));
    Assert.IsTrue(LProvider.DroppedCount > 0, 'rejected batches not counted as dropped');
  finally
    if FreeWithDeadline(LProvider) >= 0 then
      LServer.Free;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TNonBlockingTests);

end.
