unit DX.Logger.Provider.Async;

{
  DX.Logger.Provider.Async - Base class for asynchronous log providers
  
  Copyright (c) 2025 Olaf Monien
  SPDX-License-Identifier: MIT
  
  This base class provides:
    - Thread-safe singleton pattern
    - Worker thread with message queue
    - Automatic batching of log messages
    - Clean shutdown handling
    - Never blocks the caller indefinitely: when the queue is full, Log waits
      at most GetPushTimeout ms (default 0) and then drops the entry. After
      such a timeout the provider is "saturated": further entries are dropped
      at once, without waiting, until the worker has drained the queue to half
      its depth - so during one stall at most one call waits for the timeout.
      Dropped entries are counted (DroppedCount) and reported once per outage
      through the other registered providers, from a short-lived thread, so
      the worker never waits for TDXLogger's lock.
    Note: TDXLogger calls all providers under one lock, so a provider's wait
    adds up for concurrent callers; providers should keep Log short.
    
  Usage:
    Inherit from TAsyncLogProvider and implement WriteBatch method:
    
    type
      TMyLogProvider = class(TAsyncLogProvider)
      protected
        procedure WriteBatch(const AEntries: TArray<TLogEntry>); override;
      end;
}

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.Diagnostics,
  DX.Logger;

type
  /// <summary>
  /// Base class for asynchronous log providers with batching support
  /// </summary>
  TAsyncLogProvider = class abstract(TInterfacedObject, ILogProvider)
  private
    FPendingMessages: TThreadedQueue<TLogEntry>;
    FWorkerThread: TThread;
    /// <summary>1 after a push timeout until the worker has drained the queue
    /// to half its depth; while set, Log drops without waiting.</summary>
    FSaturated: Integer;
    FShutdown: Boolean;
    /// <summary>Counts log entries that have been pushed into the queue but
    /// not yet written by the worker. Decremented after each successful
    /// WriteBatch. Used by Flush to wait for true drain (queue empty AND
    /// in-flight batch written), not just queue empty.</summary>
    FInFlightCount: Integer;
    /// <summary>Entries rejected by Log because the queue stayed full.</summary>
    FQueueDroppedCount: Int64;
    /// <summary>Entries the concrete provider discarded (ReportDropped).</summary>
    FSinkDroppedCount: Int64;
    // Drop-notice state, used by the worker thread only.
    FOutageActive: Boolean;
    FOutageStartDropped: Int64;
    FNoticeBaseDropped: Int64;
    FLastSeenDropped: Int64;
    FLastNoticeTick: Int64;

    procedure WorkerThreadExecute;
    procedure WriteBatchChecked(ABatch: TList<TLogEntry>);
    procedure CheckDropNotice(ABatchDelivered: Boolean);
    procedure EmitNotice(const AMessage: string; ALevel: TLogLevel);
    function GetDroppedCount: Int64;
  protected
    /// <summary>
    /// Override this method to implement actual logging
    /// Called from worker thread with batched entries
    /// </summary>
    procedure WriteBatch(const AEntries: TArray<TLogEntry>); virtual; abstract;
    
    /// <summary>
    /// Override to customize batch size (default: 10)
    /// </summary>
    function GetBatchSize: Integer; virtual;
    
    /// <summary>
    /// Override to customize flush interval in ms (default: 100)
    /// </summary>
    function GetFlushInterval: Integer; virtual;
    
    /// <summary>
    /// Override to customize queue depth (default: 1000)
    /// </summary>
    function GetQueueDepth: Integer; virtual;

    /// <summary>
    /// Maximum time in ms that Log waits for room in a full queue before the
    /// entry is dropped and counted (default: 0 = drop immediately, never
    /// block the caller). Read once in the constructor. Providers whose sink
    /// is local and fast may return a short back-pressure window instead;
    /// never return INFINITE, a stalled sink would then block every caller.
    /// </summary>
    function GetPushTimeout: Cardinal; virtual;

    /// <summary>
    /// Call from WriteBatch when the sink discards entries (e.g. a network
    /// sink that is down). Counted in DroppedCount and reported through the
    /// drop notice. Thread-safe.
    /// </summary>
    procedure ReportDropped(ACount: Integer);

    /// <summary>
    /// Name used in drop/recovery notices (default: class name).
    /// </summary>
    function GetProviderName: string; virtual;
  public
    constructor Create;
    destructor Destroy; override;
    
    /// <summary>
    /// Log message (queued for async processing)
    /// </summary>
    procedure Log(const AEntry: TLogEntry);

    /// <summary>
    /// Flush all pending messages synchronously.
    /// Blocks until all queued messages have been processed (at most 5 s).
    /// </summary>
    procedure Flush;

    /// <summary>
    /// Total number of log entries this provider has dropped: entries
    /// rejected because the queue was full plus entries the sink discarded.
    /// Thread-safe; monotonically increasing.
    /// </summary>
    property DroppedCount: Int64 read GetDroppedCount;
  end;

implementation

uses
  System.SyncObjs,
  System.DateUtils;

const
  /// <summary>Minimum distance between two "dropping" notices of one provider,
  /// so a flapping sink cannot flood the other providers.</summary>
  C_MIN_NOTICE_INTERVAL_MS = 30000;
  /// <summary>How long finalization waits for notices still being logged.</summary>
  C_NOTICE_FINALIZE_WAIT_MS = 5000;

var
  /// <summary>Guards GNoticeFinalizing/GNoticeActive against finalization.</summary>
  GNoticeLock: TObject;
  GNoticeFinalizing: Boolean;
  GNoticeActive: Integer;

threadvar
  /// <summary>Provider whose notice the current thread is logging (see Log).</summary>
  GNoticeSource: Pointer;

function MonotonicMs: Int64;
begin
  Result := TStopwatch.GetTimeStamp div (TStopwatch.Frequency div 1000);
end;

{ TAsyncLogProvider }

constructor TAsyncLogProvider.Create;
begin
  inherited Create;
  FShutdown := False;
  FPendingMessages := TThreadedQueue<TLogEntry>.Create(GetQueueDepth, GetPushTimeout, GetFlushInterval);
  FLastNoticeTick := MonotonicMs - C_MIN_NOTICE_INTERVAL_MS;

  // Start worker thread
  FWorkerThread := TThread.CreateAnonymousThread(WorkerThreadExecute);
  FWorkerThread.FreeOnTerminate := False;
  FWorkerThread.Start;
end;

destructor TAsyncLogProvider.Destroy;
begin
  FShutdown := True;

  // Wake the worker (and any caller waiting for room) right away instead of
  // after the next pop timeout. The worker finishes at most the batch it is
  // currently writing; concrete providers bound that with their own timeouts.
  if Assigned(FPendingMessages) then
    FPendingMessages.DoShutDown;

  // Wait for worker thread to finish
  if Assigned(FWorkerThread) then
  begin
    FWorkerThread.Terminate;
    FWorkerThread.WaitFor;
    FreeAndNil(FWorkerThread);
  end;
  
  FreeAndNil(FPendingMessages);
  inherited;
end;

function TAsyncLogProvider.GetBatchSize: Integer;
begin
  Result := 10;
end;

function TAsyncLogProvider.GetFlushInterval: Integer;
begin
  Result := 100; // 100ms
end;

function TAsyncLogProvider.GetQueueDepth: Integer;
begin
  Result := 1000;
end;

function TAsyncLogProvider.GetPushTimeout: Cardinal;
begin
  Result := 0;
end;

function TAsyncLogProvider.GetProviderName: string;
begin
  Result := ClassName;
end;

function TAsyncLogProvider.GetDroppedCount: Int64;
begin
  Result := TInterlocked.Read(FQueueDroppedCount) + TInterlocked.Read(FSinkDroppedCount);
end;

procedure TAsyncLogProvider.ReportDropped(ACount: Integer);
begin
  if ACount > 0 then
    TInterlocked.Add(FSinkDroppedCount, Int64(ACount));
end;

procedure TAsyncLogProvider.Log(const AEntry: TLogEntry);
begin
  if FShutdown then
    Exit;
  // This provider's own drop/recovery notices are not fed back into it:
  // no recursion, no self-inflicted drops.
  if GNoticeSource = Pointer(Self) then
    Exit;

  // Fast path during a stall: the queue was full and has not drained yet -
  // drop at once instead of letting every caller wait for the push timeout
  // (TDXLogger calls providers under one lock, so the waits would add up).
  if TInterlocked.CompareExchange(FSaturated, 0, 0) <> 0 then
  begin
    TInterlocked.Increment(FQueueDroppedCount);
    Exit;
  end;

  TInterlocked.Increment(FInFlightCount);
  // Waits at most GetPushTimeout ms. If the queue stays full (stalled sink),
  // the entry is dropped and counted - the caller must never hang on logging.
  if FPendingMessages.PushItem(AEntry) <> TWaitResult.wrSignaled then
  begin
    TInterlocked.Decrement(FInFlightCount);
    TInterlocked.Increment(FQueueDroppedCount);
    TInterlocked.Exchange(FSaturated, 1);
  end;
end;

procedure TAsyncLogProvider.Flush;
var
  LTimeout: Integer;
begin
  // Wait until both the queue is empty AND the worker has finished
  // writing the in-flight batch. FInFlightCount counts every Log() push
  // and is decremented after a successful WriteBatch — so reaching zero
  // means "everything pushed up to this point is on disk".
  LTimeout := 5000;
  while (FInFlightCount > 0) and (LTimeout > 0) do
  begin
    Sleep(10);
    Dec(LTimeout, 10);
  end;
end;

procedure TAsyncLogProvider.WriteBatchChecked(ABatch: TList<TLogEntry>);
var
  LBatchSize: Integer;
  LSinkDroppedBefore: Int64;
  LDelivered: Boolean;
begin
  LBatchSize := ABatch.Count;
  LSinkDroppedBefore := TInterlocked.Read(FSinkDroppedCount);
  try
    WriteBatch(ABatch.ToArray);
    LDelivered := TInterlocked.Read(FSinkDroppedCount) = LSinkDroppedBefore;
  except
    // Never let a sink error kill the worker thread. An exception that
    // escapes WriteBatch means the batch is lost: count it.
    ReportDropped(LBatchSize);
    LDelivered := False;
  end;
  // Decrement in-flight regardless of WriteBatch outcome - Flush() must
  // not deadlock if a single batch fails.
  TInterlocked.Add(FInFlightCount, -LBatchSize);
  ABatch.Clear;
  CheckDropNotice(LDelivered);
end;

procedure TAsyncLogProvider.EmitNotice(const AMessage: string; ALevel: TLogLevel);
var
  LSource: Pointer;
  LProperties: TArray<TPair<string, string>>;
begin
  // The worker must never wait for TDXLogger's lock while it is needed to
  // drain its queue (callers hold that lock while they push). So the notice
  // is logged from a short-lived thread. It reaches the other registered
  // providers; this provider skips it (GNoticeSource, see Log).
  if FShutdown or not Assigned(GNoticeLock) then
    Exit;
  LSource := Pointer(Self);
  LProperties := [
    TPair<string, string>.Create('SourceContext', 'DX.Logger'),
    TPair<string, string>.Create('LogProvider', GetProviderName),
    TPair<string, string>.Create('DroppedCount', IntToStr(GetDroppedCount))];

  // Register the notice under the lock that finalization takes: once the
  // unit is finalizing (before TDXLogger is torn down), no new notice may
  // touch TDXLogger.Instance, and finalization waits for running ones.
  TMonitor.Enter(GNoticeLock);
  try
    if GNoticeFinalizing then
      Exit;
    Inc(GNoticeActive);
  finally
    TMonitor.Exit(GNoticeLock);
  end;

  try
    TThread.CreateAnonymousThread(
      procedure
      begin
        GNoticeSource := LSource;
        try
          try
            TDXLogger.Instance.Log(AMessage, ALevel, '', LProperties);
          except
            // A notice must never raise.
          end;
        finally
          GNoticeSource := nil;
          TInterlocked.Decrement(GNoticeActive);
        end;
      end).Start;
  except
    // Thread creation failed: give up on this notice.
    TInterlocked.Decrement(GNoticeActive);
  end;
end;

procedure TAsyncLogProvider.CheckDropNotice(ABatchDelivered: Boolean);
var
  LDropped: Int64;
  LNow: Int64;
begin
  // One notice when an outage starts, one when it ends - never one per
  // dropped entry. An outage ends with a delivered batch and no new drops
  // since the previous check.
  LDropped := GetDroppedCount;
  if not FOutageActive then
  begin
    LNow := MonotonicMs;
    if (LDropped > FNoticeBaseDropped) and (LNow - FLastNoticeTick >= C_MIN_NOTICE_INTERVAL_MS) then
    begin
      FOutageActive := True;
      FOutageStartDropped := FNoticeBaseDropped;
      FLastNoticeTick := LNow;
      EmitNotice(Format('DX.Logger: %s is dropping log entries (sink stalled or queue full); '
        + '%d dropped so far; further entries are dropped without waiting.', [GetProviderName, LDropped - FOutageStartDropped]),
        TLogLevel.Warn);
    end;
  end
  else if ABatchDelivered and (LDropped = FLastSeenDropped) then
  begin
    FOutageActive := False;
    FNoticeBaseDropped := LDropped;
    EmitNotice(Format('DX.Logger: %s recovered; %d log entries were dropped during the outage.',
      [GetProviderName, LDropped - FOutageStartDropped]), TLogLevel.Info);
  end;
  FLastSeenDropped := LDropped;
end;

procedure TAsyncLogProvider.WorkerThreadExecute;
var
  LBatch: TList<TLogEntry>;
  LEntry: TLogEntry;
  LWaitResult: TWaitResult;
  LLastFlush: TDateTime;
begin
  LBatch := TList<TLogEntry>.Create;
  try
    LLastFlush := Now;

    while not FShutdown do
    begin
      // Try to get a message with timeout
      LWaitResult := FPendingMessages.PopItem(LEntry);

      // Exit if queue was shut down. Some RTL versions return wrSignaled
      // with an empty item after DoShutDown, hence the extra check.
      if (LWaitResult = TWaitResult.wrAbandoned) or FPendingMessages.ShutDown then
        Break;

      if LWaitResult = TWaitResult.wrSignaled then
      begin
        LBatch.Add(LEntry);
      end;

      // End the fast-drop phase once the queue has room again (hysteresis:
      // half the depth, so callers do not flip between waiting and dropping).
      if (TInterlocked.CompareExchange(FSaturated, 0, 0) <> 0) and
         (FPendingMessages.QueueSize <= GetQueueDepth div 2) then
        TInterlocked.Exchange(FSaturated, 0);

      // Flush batch if interval elapsed or we have enough messages
      if (LBatch.Count > 0) and
         ((MilliSecondsBetween(Now, LLastFlush) >= GetFlushInterval) or
          (LBatch.Count >= GetBatchSize)) then
      begin
        WriteBatchChecked(LBatch);
        LLastFlush := Now;
      end;
    end;

    // Final flush on shutdown
    if LBatch.Count > 0 then
      WriteBatchChecked(LBatch);
  finally
    LBatch.Free;
  end;
end;

procedure FinalizeNotices;
var
  LWaited: Integer;
begin
  // This unit uses DX.Logger, so it is finalized before TDXLogger's class
  // destructor runs. From here on no notice touches TDXLogger.Instance (it
  // would be re-created during finalization); wait briefly for running ones.
  TMonitor.Enter(GNoticeLock);
  try
    GNoticeFinalizing := True;
  finally
    TMonitor.Exit(GNoticeLock);
  end;
  LWaited := 0;
  while (TInterlocked.CompareExchange(GNoticeActive, 0, 0) > 0) and (LWaited < C_NOTICE_FINALIZE_WAIT_MS) do
  begin
    Sleep(10);
    Inc(LWaited, 10);
  end;
end;

initialization
  GNoticeLock := TObject.Create;
  // Deliberately never freed (see finalization): not a leak to report.
  {$WARN SYMBOL_PLATFORM OFF}
  RegisterExpectedMemoryLeak(GNoticeLock);
  {$WARN SYMBOL_PLATFORM DEFAULT}

finalization
  FinalizeNotices;
  // GNoticeLock stays allocated: providers are destroyed later (with
  // TDXLogger) and their workers may still check it. GNoticeFinalizing keeps
  // them from logging.

end.

