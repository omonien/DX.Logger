# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed
- **Logging no longer blocks the caller when a sink stalls.** `TAsyncLogProvider` created its queue
  with an infinite push timeout, and `TDXLogger.Log` calls every provider under one lock. When Seq
  accepted the TCP connection but never answered, each batch waited for the HTTP default timeout
  (about 60 s), the queue (1000 entries) filled up, and every thread that logged - in a server,
  every request thread - hung until the next batch went through. A server then answered requests
  only in bursts, once per minute.
  - `TAsyncLogProvider.Log` waits at most `GetPushTimeout` ms (new virtual, default **0**) and then
    drops the entry. After such a timeout the provider is saturated: further entries are dropped at
    once, without waiting, until the worker has drained the queue to half its depth - during one
    stall at most one call waits for the push timeout. New `DroppedCount` property (thread-safe)
    counts entries dropped by a full queue and entries the sink discarded (new protected
    `ReportDropped`). The in-flight counter stays consistent, so `Flush` still returns.
  - `TFileLogProvider` keeps back-pressure for short bursts but bounded: `GetPushTimeout` = 2000 ms,
    once per stall. Batches it cannot write after all retries now also count in `DroppedCount`.
  - `TSeqLogProvider` sends with explicit time limits (new `SetConnectionTimeout` /
    `SetSendTimeout` / `SetResponseTimeout`, defaults 3000 / 3000 / 4000 ms; WinHTTP enforces the
    response timeout in steps of about 4 s) and pauses after a failed
    send (new `SetRetryBackoff`, 5 s doubling up to 60 s). An exception (anywhere in the send) or
    an HTTP status >= 400 now counts as failure (was silently ignored); batches during the pause are
    dropped and counted. 400/413/422 reject only that batch: it is dropped, sending continues.
  - Start and end of an outage are reported once through the other providers (warning "... is
    dropping log entries", info "... recovered; N log entries were dropped"), at most one drop notice
    per 30 s. The notices are logged from a short-lived thread, so the worker never waits for
    `TDXLogger`'s lock; a provider's own notices are not fed back into it, and no notice touches
    `TDXLogger` once unit finalization has begun.
  - `Destroy` wakes the worker immediately (`DoShutDown`) and waits at most for the send in progress.

### Changed
- Custom providers derived from `TAsyncLogProvider` now drop entries on a full queue instead of
  blocking. Override `GetPushTimeout` for a (bounded) back-pressure window.

### Known limitation (follow-up)
- `TDXLogger.Log` still calls every provider under one global lock, so the time one provider spends
  in `Log` adds up for concurrent callers (bounded by this fix to one push timeout per stall).
  Calling providers outside the global lock is a larger change to `TDXLogger` and not part of this
  fix.

### Tests
- `DX.Logger.Tests.NonBlocking`: fake Seq endpoint on 127.0.0.1 that accepts connections and never
  answers (or answers 201/503): log calls return immediately, drops are counted exactly, destroy is
  bounded, sending resumes after recovery, the breaker limits connection attempts, 8 threads log
  concurrently without deadlock, one drop notice and one recovery notice per outage, bounded push
  timeout of the base class; a stalled provider registered with `TDXLogger` holds concurrent callers
  for one push timeout in total, not one per call; the file provider waits once per stall; HTTP 400
  does not pause sending.

## [2.0.0] - 2026-08-14

### Changed (BREAKING)
- `DX.Logger.CpuInfo` und `DX.Logger.MemoryInfo` wurden zu **`DX.Logger.SystemInfo`**
  zusammengeführt. Typen (`TProcessCpuMonitor`, `TProcessMemoryMonitor`, …) und die
  Prozeduren `EnableMemoryInfo`/`DisableMemoryInfo` bleiben unverändert — nur der
  Unit-Name ändert sich. **Migration:** in `uses` `DX.Logger.CpuInfo`/`DX.Logger.MemoryInfo`
  durch `DX.Logger.SystemInfo` ersetzen.

### Added
- `DX.Logger.SystemInfo`: `TSystemInfo.GetSnapshot` (CPU-Cores, RAM, OS, Bitness, VM-Hinweis)
  für einmaliges Startup-Logging.
- `DX.Logger.ThreadCpu`: `TThreadCpuMonitor` — per-Thread-CPU-Diagnose (Top-N + Hot-Thread-IP).
- **Startup configuration window**: `TDXLogger` now buffers log entries for every registered
  provider except the platform default one, from process start until the configuration window
  closes. `TFileLogProvider` becomes active with default settings the instant its unit
  initializes; `TSeqLogProvider`/`TUILogProvider` require an explicit `RegisterProvider` call from
  the host application but are equally subject to the window once registered — either way, this is
  long before the DPR body gets to call `SetLogFileName`, `SetMinLevel`, the Seq server URL, etc.
  The window makes sure those early entries are neither lost nor written to an unconfigured
  target. See `docs/CONFIGURATION.md` ("Startup & Configuration Window") for the full picture and
  the recommended DPR layout.
- **`TDXLogger.CompleteConfiguration`**: thread-safe, idempotent class procedure that closes the
  configuration window. Replays all buffered entries, in original order and filtered with the
  `MinLevel` valid at close time, to every registered provider except the default one, then
  discards the buffer. Providers registered after `CompleteConfiguration` has returned start empty
  and receive live entries only; a registration racing the close may still be included in the
  replay (it never receives less, only more).
- **`TDXLogger.StartupTimeoutMs`**: class property (default `10000`, i.e. 10 s) controlling the
  fallback watchdog that auto-closes the configuration window when `CompleteConfiguration` is
  never called explicitly. `0` disables the auto-close (explicit close or process shutdown only).
- **Shutdown flush**: the class destructor closes a still-open configuration window (replaying the
  buffer to all registered providers) before tearing down, so short-lived CLI processes that exit
  before `StartupTimeoutMs` elapses never lose their early log entries, subject to the startup
  buffer's 10 000-entry cap (see below).
- Startup buffer overflow protection: fixed cap of 10 000 entries; on overflow the **newest**
  entries are dropped (the oldest boot lines carry the highest diagnostic value) and one `Warn`
  entry reporting the drop count is emitted on replay.

### Changed
- Non-default providers (File, Seq, UI, and any custom `ILogProvider`) no longer write during the
  startup configuration window; their entries are buffered and replayed once the window closes
  (see "Added" above). Unadapted existing applications see file/Seq/UI output appear up to
  `StartupTimeoutMs` later than before — in exchange the output is complete (subject to the
  startup buffer's 10 000-entry cap, see "Added" above) and correctly configured. The platform
  default provider is unaffected and keeps writing immediately, as before.

## [1.1.0] - 2026-04-15

### Added
- **`TLogEntry.MemoryInfo`**: new optional free-form string field. When a host registers `TDXLogger.Instance.MemoryInfoCallback`, every log entry carries a short memory snapshot (e.g. `"WS:45MB PB:22MB"`). Standard providers render it between `[Thread:N]` and the message; the Seq provider exposes it as a structured `MemoryInfo` field so it can be filtered and charted.
- **`DX.Logger.MemoryInfo`**: new ready-to-use cross-platform unit. `EnableMemoryInfo` installs the callback with a cached `TProcessMemoryMonitor` (default 500 ms). Implementations: Windows (`GetProcessMemoryInfo`), macOS/iOS (`task_info`), Linux/Android (`/proc/self/status`). Unsupported platforms fall back to an empty snapshot so logging keeps running.
- **Thread-ID in UI provider**: `TUILogProvider` now renders `[Thread:N]` just like the File and Seq providers. Previously the UI line omitted the thread-id, which made parallel work hard to follow in live log views.
- **Thread-ID in default provider**: `TDefaultLogProvider` (`OutputDebugString` / `WriteLn` / `NSLog` / `syslog` / Android log) now also renders `[Thread:N]` for consistency across all outputs.

### Changed
- Log line format across all standard providers is now consistent:
  `[timestamp] [LEVEL] [Thread:N]` optionally followed by `[MemoryInfo]`, then the message. Any custom provider that formatted entries itself (via `AEntry.Message`) keeps working unchanged.

### Fixed
- **`TFileLogProvider`** silently dropped batches when the file was briefly held by another thread or process (old code had a swallow-everything `except`). Replaced with a 10×5 ms retry loop. If all retries fail, the drop is reported via `OutputDebugString` (Windows) / `stderr` (other platforms) so the failure is visible — never recursing back into the logger.
- **`TFileLogProvider.SetLogFileName`** now flushes pending writes against the previous filename before switching. Prevents log entries from bleeding between files when the host changes the log target while the async worker is mid-batch.
- **`TAsyncLogProvider.Flush`** now waits for true drain (queue empty *and* in-flight batch written) using an interlocked counter, instead of just polling `QueueSize`. Previously a flush could return while the worker was still inside `WriteBatch`, losing a few entries to a race between `Flush` and a subsequent `Delete`/rotation.

### Tests
- 13 new tests covering the memory-info feature: 4 for the core callback hook (`TestMemoryInfoDefaultEmpty`, `TestMemoryInfoCallbackPopulatesEntry`, `TestMemoryInfoCallbackClearedByNil`, `TestMemoryInfoCallbackExceptionSwallowed`) and 9 for `DX.Logger.MemoryInfo` (`IsSupported`, snapshot values, short/display formatting, caching vs. fresh, enable/disable lifecycle, end-to-end pattern check).
- `TFileLogProviderTests.TestThreadSafety` rewritten to use a real `TThread` subclass with per-instance fields. The previous closure over the for-loop variable captured by reference, so all worker threads ran with the post-loop index — masquerading as a "logger loses entries" defect. With the rewrite plus the `Flush` fix above the test is now stable across consecutive runs (verified 5×).

## [1.0.0] - 2025-11-18

### Added
- Core logging functionality with multiple log levels (Trace, Debug, Info, Warn, Error)
- Cross-platform support (Windows, macOS, iOS, Android, Linux)
- Platform-specific output mechanisms (Console, OutputDebugString, NSLog, Android Log, syslog)
- File provider with automatic rotation
- Seq provider for structured logging to Seq servers
- Thread-safe logging with queue-based processing
- Extensible provider architecture (ILogProvider interface)
- Configuration management system with `config.local.ini` support
- Comprehensive unit tests using DUnitX (25 tests)
- SeqExample with automatic configuration loading
- GitHub issue and PR templates
- Comprehensive documentation (README, CONTRIBUTING, SECURITY, CHANGELOG)
- Technical documentation (CONFIGURATION.md, SEQ_PROVIDER.md)
- MIT License with SPDX headers

### Features
- Simple API with `DXLog()` function
- Convenience functions for each log level (DXLogTrace, DXLogDebug, DXLogInfo, DXLogWarn, DXLogError)
- Configurable minimum log level
- Singleton pattern for logger instance
- Provider registration/unregistration
- Automatic file rotation based on size
- Asynchronous Seq logging with batching
- CLEF (Compact Log Event Format) support for Seq

### Security
- Implemented secure credential management
- Added `.gitignore` rules for sensitive configuration files (*.local.ini)
- Removed all hardcoded API keys and URLs from codebase
- Configuration template system (config.example.ini)
- Security policy and vulnerability reporting process

[Unreleased]: https://github.com/omonien/DX.Logger/compare/v2.0.0...HEAD
[2.0.0]: https://github.com/omonien/DX.Logger/releases/tag/v2.0.0
[1.1.0]: https://github.com/omonien/DX.Logger/releases/tag/v1.1.0
[1.0.0]: https://github.com/omonien/DX.Logger/releases/tag/v1.0.0

