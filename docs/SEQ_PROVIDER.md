# DX.Logger.Provider.Seq

Seq provider for DX.Logger - sends structured log events to a Seq server.

## Overview

The Seq provider enables sending log entries from DX.Logger to a [Seq](https://datalust.co/seq) server. Seq is a modern logging platform for structured log events with powerful search and analysis capabilities.

## Features

- **Asynchronous Logging**: Non-blocking through queue-based processing
- **Automatic Batching**: Collects multiple events and sends them bundled
- **CLEF Format**: Uses Compact Log Event Format (CLEF)
- **Configurable**: Batch size and flush interval adjustable
- **Thread-safe**: Can be used from multiple threads simultaneously
- **Fault Tolerant**: HTTP errors do not block the application

## Installation

1. Add `DX.Logger.Provider.Seq.pas` to your project
2. Add the unit to your `uses` clause:

```delphi
uses
  DX.Logger,
  DX.Logger.Provider.Seq;
```

## Usage

### Basic Configuration

```delphi
// Configure Seq server
TSeqLogProvider.SetServerUrl('https://your-seq-server.example.com');
TSeqLogProvider.SetApiKey('your-api-key-here');

// Register provider
TDXLogger.Instance.RegisterProvider(TSeqLogProvider.Instance);

// Close the startup window so buffered entries are replayed immediately
// instead of after StartupTimeoutMs (see CONFIGURATION.md#startup--configuration-window).
TDXLogger.CompleteConfiguration;

// Log as usual
DXLog('Application started');
DXLogError('Something went wrong!');
```

> **Note:** See [CONFIGURATION.md](CONFIGURATION.md) for details on configuration with `config.local.ini`.

### Advanced Configuration

```delphi
// Set batch size (default: 10)
TSeqLogProvider.SetBatchSize(20);

// Set flush interval in milliseconds (default: 2000)
TSeqLogProvider.SetFlushInterval(5000);

// Register provider
TDXLogger.Instance.RegisterProvider(TSeqLogProvider.Instance);
```

### Manual Flushing

```delphi
// Send all pending events immediately
TSeqLogProvider.Instance.Flush;
```

## CLEF Format

The provider sends events in CLEF (Compact Log Event Format):

```json
{"@t":"2025-11-18T13:45:30.123Z","@l":"Information","@m":"Application started","ThreadId":1234}
{"@t":"2025-11-18T13:45:31.456Z","@l":"Error","@m":"Something went wrong!","ThreadId":1234}
```

### Field Mapping

| DX.Logger | Seq/CLEF | Description |
|-----------|----------|-------------|
| `TLogLevel.Trace` | `Verbose` | Detailed trace information |
| `TLogLevel.Debug` | `Debug` | Debug information |
| `TLogLevel.Info` | `Information` | Informational messages |
| `TLogLevel.Warn` | `Warning` | Warnings |
| `TLogLevel.Error` | `Error` | Errors |

## Configuration Parameters

### SetServerUrl

Sets the URL of the Seq server (without `/api/events/raw`).

```delphi
TSeqLogProvider.SetServerUrl('https://seq.example.com');
```

### SetApiKey

Sets the API key for authentication with the Seq server.

```delphi
TSeqLogProvider.SetApiKey('your-api-key-here');
```

### SetBatchSize

Specifies after how many events a batch is sent (default: 10).

```delphi
TSeqLogProvider.SetBatchSize(50);  // Sends after 50 events
```

### SetFlushInterval

Sets the maximum interval in milliseconds after which a batch is sent (default: 2000).

```delphi
TSeqLogProvider.SetFlushInterval(1000);  // Sends at most after 1 second
```

### SetConnectionTimeout / SetSendTimeout / SetResponseTimeout

Explicit time limits for every send, in milliseconds (defaults: 3000 / 3000 / 4000).
The response timeout is the one that matters when Seq accepts the TCP connection
but never answers. `SetSendTimeout` takes effect on Delphi 11 and later (older RTLs
have no separate send timeout). Values <= 0 are ignored.
On Windows, WinHTTP enforces the response timeout in steps of about 4 s
(measured: 1 s -> 4 s, 5 s -> 8 s), so 4000 is the shortest effective value.

```delphi
TSeqLogProvider.SetConnectionTimeout(2000);
TSeqLogProvider.SetResponseTimeout(3000);
```

### SetRetryBackoff

Pause after a failed send (default: starts at 5000 ms, doubles per consecutive
failure, at most 60000 ms). During the pause, batches are dropped and counted
instead of waiting for another timeout.

```delphi
TSeqLogProvider.SetRetryBackoff(5000, 60000);
```

The effective values can be read with `GetConnectionTimeout`, `GetSendTimeout`,
`GetResponseTimeout`, `GetRetryBackoffInitial` and `GetRetryBackoffMax`, e.g. to
log them at startup.

## Example

A complete example can be found at `examples/SeqExample/SeqExample.dpr`.

## Technical Details

### Asynchronous Processing

The provider uses a worker thread that:
1. Reads log entries from a thread-safe queue
2. Collects events until `BatchSize` is reached or `FlushInterval` has elapsed
3. Sends bundled events via HTTP POST to Seq

### HTTP Communication

- **Endpoint**: `{ServerUrl}/api/events/raw`
- **Method**: POST
- **Content-Type**: `application/vnd.serilog.clef`
- **Authentication**: `X-Seq-ApiKey` Header
- **Format**: Newline-delimited JSON (CLEF)

### Error Handling and Outages

The Seq provider's `Log` never waits for the Seq server, whatever the server
does. (This is per call and per provider: `TDXLogger` calls all providers one
after another under one lock, so a provider that does wait - the file provider,
at most one push timeout per stall - delays the call as a whole.)

1. **Full queue:** `Log` does not wait. When the queue (1000 entries) is full,
   the entry is dropped and counted in `TSeqLogProvider.Instance.DroppedCount`;
   until the queue has drained to half its depth, further entries are dropped
   without touching the queue.
2. **Time limits:** every send uses the connection/send/response timeouts above,
   so a server that accepts the connection but never answers costs at most one
   response timeout per send - not the RTL default of about 60 s.
3. **Circuit breaker:** a send counts as failed on an exception (no answer,
   timeout, invalid URL ...) or an HTTP status >= 400 other than 400/413/422
   (e.g. 401/403 for a wrong API key, 404, 408, 429, 5xx). The batch is dropped
   and sending pauses for the retry backoff (5 s, doubling up to 60 s). Batches
   arriving during the pause are dropped at once, so the queue keeps draining.
   The first successful send ends the pause. A wrong API key therefore costs at
   most one request per minute. 400, 413 and 422 reject only that batch (e.g.
   too large): it is dropped and counted, sending continues.
4. **Visibility:** when entries start being dropped, one warning is logged
   through the other registered providers (e.g. the text log), and one info
   message with the number of dropped entries when sending works again. At most
   one "dropping" notice per 30 s; the Seq provider never sends its own notices.
   The notices are logged from a short-lived thread, so the worker never waits
   for `TDXLogger`'s lock.
5. **Shutdown:** destroying the provider wakes the worker at once; it waits at
   most for the send in progress, which the time limits bound.

Exceptions are never raised out of the logger.

## Performance Tips

1. **Batch Size**: Larger batches reduce HTTP overhead but increase latency
2. **Flush Interval**: Shorter intervals increase timeliness but generate more HTTP requests
3. **Queue Depth**: Default is 1000 events - adjust if needed for very high throughput

## License

MIT License - see main README of the DX.Logger project.

