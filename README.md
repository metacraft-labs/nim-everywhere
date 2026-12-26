# nim-everywhere

`nim-everywhere` provides small platform seams for Nim libraries that target both native Nim and Nim JS from the same source.

It currently exposes:

- `NativeString`, native collection aliases, and conversion helpers for code
  that should avoid backend-specific string/container choices
- async compatibility helpers for callback-based code that targets both
  native Nim and Nim JS
- a full time-related facade (`sleepFor`, `monotonicNowMs`, `withTimeout`,
  `scheduleAt`, `scheduleEvery`, `cancelTimer`, `scheduleMicrotask`, plus an
  opaque `TimerHandle`)
  that routes through a thread-local `FakeAsyncContext` when one is installed
  and falls through to backend-native primitives otherwise — see
  [`src/nim_everywhere/time.nim`](src/nim_everywhere/time.nim)
- filesystem read/write/existence helpers with native implementations and browser-safe JS stubs
- deterministic clock injection
- HTTP request/response records with sync and async fake transport support
- a browser `fetch` wrapper exposed as an async transport, with native kept
  pluggable for host-specific HTTP clients
- JSON parse/stringify helpers
- immediate event-loop scheduling usable from native and JS tests
- with `-d:ssl` on native targets, `nim_everywhere/tls_peer_name`: TLS
  contexts and connections on which OpenSSL accepts a server's certificate
  only if it names a given host, checked during the handshake
  (`hostBoundContext`, `contextForUrl`, `bindPeerName`, `expectPeerName`).
  It is not part of the `nim_everywhere` umbrella; import it directly

## Time facade

Downstream code should reach for `nim_everywhere/time` (or the umbrella
`nim_everywhere`) for any clock-touching operation. The reason to prefer
this over calling `asyncdispatch.sleepAsync` / `chronos.sleepAsync` /
`addTimer` directly is **fake-time testability**: every primitive in
this facade routes through an installed `FakeAsyncContext` so a test can
drive 200 ms of simulated latency in microseconds of wall-clock without
losing determinism.

```nim
import nim_everywhere/time

# `sleepFor` and the rest of the facade all consult an installed
# `FakeAsyncContext` first; without one they fall through to the
# backend's native primitives (`asyncdispatch.sleepAsync`,
# `chronos.sleepAsync`, JS `setTimeout`, etc.).

let now = monotonicNowMs()                       # int64 ms; fake-aware
discard sleepFor(50)                              # PlatformFuture[void]

let h = scheduleAt(100, proc() = echo "fired")    # one-shot
cancelTimer(h)

let timer = scheduleEvery(500, proc() = echo "tick")
# … later: cancelTimer(timer)

# Run soon: after the current synchronous turn, before any timer (even a
# `scheduleAt(0, …)` queued earlier), in FIFO order. JS `queueMicrotask`;
# on asyncdispatch / nginx / chronos the next dispatcher turn; a Defect
# under `-d:asyncBackend=none` without a fake context.
let m = scheduleMicrotask(proc() = echo "soon")
cancelTimer(m)                                    # cancellable like a timer

# Race a future against a deadline; returns Option[T].
proc fetchProfile(): PlatformFuture[Profile] = ...
discard withTimeout(fetchProfile(), 200).onComplete(
  proc(result: Option[Profile]) =
    if result.isSome:
      use(result.get)
    else:
      handleTimeout(),
  proc(msg: string) = handleError(msg))
```

Tests install a `FakeAsyncContext` from `nim_everywhere/fake_time` to drive
every primitive synchronously without waiting on the OS clock. Microtasks
queued under a context go on its own FIFO queue: `runMicrotasks()` runs only
them, and `runPending()` / `advance(ms)` run them before the first timer and
after every timer callback, as a browser does between two tasks. See
`tests/test_time_facade.nim` for the canonical patterns and
`isonim-examples/tests/test_async_perf_demo.nim` for downstream usage.

## Development

```sh
direnv exec /home/zahary/metacraft/nim-everywhere just test
direnv exec /home/zahary/metacraft/nim-everywhere just test-js
```

### Platform interception

Import `nim_everywhere/backend` to install a `PlatformBackendHook` for
monotonic reads, timers, microtasks, and HTTP requests. Install `nil` to
restore the platform defaults. An installed `FakeAsyncContext` takes
precedence over time hooks. A hook without a `microtask` entry receives a
microtask as a 0 ms timer through `schedule`. Implementations can delegate
through `sleepForRaw`, `scheduleAtRaw`, `scheduleMicrotaskRaw`, and
`fetchHttpRaw` without recursively entering the hook.
Cancellation is forwarded to the hook and prevents queued timer delivery.

Browser backend implementations can delegate through
`fetchBrowserResponseRaw(rawBackendAccess, url, init)` before their buffered
response projection. It returns the original platform fetch Promise and
Response, with no extra continuation, body read, clone or error conversion.
This raw implementation primitive does not install an observer or change the
public `HttpRequest`/`HttpResponse` contract. Strict builds reject its legacy
overload without the explicit raw access argument, as for other raw primitives.

The `nginx` selector uses std/asyncdispatch, which ngx-isonim pumps from its
worker event loop. It does not select a separate or blocking event loop.
