## Optional platform interception, independent of consumer frameworks.
## Raw facade functions let implementations delegate without recursion.
import ./[async_compat, platform]

type PlatformBackendHook* = ref object
  monotonicNowMs*: proc(): int64
  schedule*: proc(afterMs: int; cb: proc()): proc()
  fetch*: proc(request: HttpRequest): PlatformFuture[HttpResponse]
  microtask*: proc(cb: proc()): proc()
    ## Optional. Queues `cb` as a microtask and returns its cancel procedure.
    ## Without it, `scheduleMicrotask` gives a hook that has `schedule` a
    ## 0 ms timer, so a hook that virtualises time keeps every callback.

var currentBackendHook* {.threadvar.}: PlatformBackendHook

proc installBackendHook*(hook: PlatformBackendHook) =
  ## Install nil to restore platform defaults. FakeAsyncContext retains
  ## precedence for time operations so existing fake-time consumers work.
  currentBackendHook = hook
