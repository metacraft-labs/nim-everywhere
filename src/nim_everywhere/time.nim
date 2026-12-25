## Cross-target time facade for nim-everywhere.
##
## Builds on `async_compat.nim` (PlatformFuture + onComplete + sleepFor)
## and `fake_time.nim` (FakeAsyncContext) to give downstream IsoNim apps
## a single entry point for every time-related operation they typically
## need:
##
##   sleepFor(ms)            — relocated from async_compat; signature unchanged.
##   monotonicNowMs()        — int64 ms; respects an installed FakeAsyncContext.
##   withTimeout(fut, ms)    — race a future against a deadline; returns Option[T].
##   scheduleAt(afterMs, cb) — one-shot timer with cancellation.
##   scheduleEvery(ms, cb)   — periodic timer with cancellation.
##   cancelTimer(handle)     — stop pending firings; idempotent.
##   scheduleMicrotask(cb)   — run once after the current turn, before any
##                             timer (FIFO; cancellable like a timer).
##
## All primitives route through `FakeAsyncContext` when one is installed
## on the current thread; otherwise they fall through to the backend's
## native primitives via `sleepFor`. This means a test that installs a
## fake context controls every clock the app touches through this
## module, without per-call ceremony.
##
## ### Module placement (NE-Time-M0 — Option A1)
##
## `sleepFor` lives here now, not in `async_compat.nim`. The split keeps
## the bare async surface (PlatformFuture, onComplete, newCompletedFuture,
## drainPlatformCallbacks) in `async_compat.nim` so consumers that only
## need the future plumbing don't pull in timer machinery. The umbrella
## `nim_everywhere.nim` re-exports both modules so `import nim_everywhere`
## continues to work for every existing caller (isonim editor's
## streaming_preview, the EX-M17 fake_db, the EX-M18 tests).
##
## ### Cancellation semantics
##
## `TimerHandle` carries a `cancelled` flag the scheduled closure checks
## before firing (one-shot) or before re-scheduling (periodic). Under
## fake time the closure also checks before firing each periodic tick:
## cancelling between an `advance` boundary and the next `runPending`
## drain prevents the queued callback from executing. Under real time
## (no fake context), the implementation uses the same `sleepFor`-backed
## closure pattern — cancellation prevents the *next* firing but a
## firing already mid-`sleepFor` callback continues to completion. Tests
## verify both semantics.
##
## ### Zero-cost-when-no-context
##
## With no fake context installed, every primitive funnels through
## `sleepFor`'s real-backend path — exactly the same path EX-M17/EX-M18
## already use in production. The only allocation per timer is the
## `TimerHandle` ref (necessary for cancellation), which matches the
## allocation profile of `addTimer` in asyncdispatch / chronos.

import ./raw_nondet
export raw_nondet

import std/[monotimes, options]

import ./async_compat
import ./fake_time
import ./backend

export async_compat
export fake_time

# Re-export Option helpers so callers of `withTimeout` don't need a
# separate `import std/options`.
export options.Option
export options.some
export options.none
export options.isSome
export options.isNone
export options.get

# ---------------------------------------------------------------------------
# sleepFor — relocated from async_compat.nim (signature unchanged).
# ---------------------------------------------------------------------------

proc sleepForRaw*(access: RawBackendAccess; ms: int): PlatformFuture[void] {.tags: [RawNondet].} =
  ## Cross-backend sleep primitive.
  ##
  ## If a `FakeAsyncContext` is installed on the current thread, the
  ## returned future completes when the fake context fires the
  ## scheduled callback (i.e. when test code calls `advance(ms)` +
  ## `runPending()`). The real backend's sleep primitive is bypassed
  ## entirely — this is what makes fake-time tests work uniformly
  ## across the matrix.
  ##
  ## When no fake context is installed, `sleepFor` falls through to:
  ##   - JS: `setTimeout(ms)`-backed Promise
  ##   - asyncdispatch: `std/asyncdispatch.sleepAsync(ms)`
  ##   - chronos: `chronos.sleepAsync(ms.milliseconds)`
  ##   - none: raises a Defect (no event loop, no fake context →
  ##           there is nothing that could wake the sleep)
  {.cast(tags: []).}:
    let fake = currentFakeContext()
    if fake != nil:
      when defined(js):
        var resolveFn: proc()
        result = newPromise proc(resolve: proc()) =
          resolveFn = resolve
        fake.schedule(ms, proc() = resolveFn())
      else:
        let fut = newFuture[void]("nim-everywhere sleepFor (fake-time)")
        fake.schedule(ms, proc() = fut.complete())
        result = fut
      return

    when defined(js):
      let msArg = ms
      result = newPromise proc(resolve: proc()) =
        {.emit: "setTimeout(function() { `resolve`(); }, `msArg`);".}
    else:
      when asyncBackend in ["", "asyncdispatch", "nginx"]:
        result = sleepAsync(ms)
      elif asyncBackend == "chronos":
        result = chronos.sleepAsync(chronos.milliseconds(ms))
      elif asyncBackend == "none":
        raise newException(Defect,
          "sleepFor without an installed FakeAsyncContext requires an event loop; " &
          "build with -d:asyncBackend=asyncdispatch|chronos, or install a " &
          "FakeAsyncContext for deterministic tests")

when defined(isonimStrictNondet):
  proc sleepForRaw*(ms: int): PlatformFuture[void] {.error: "isonimStrictNondet: raw platform binding sleepForRaw; use the nondeterminism seam".}
else:
  proc sleepForRaw*(ms: int): PlatformFuture[void] {.tags: [RawNondet].} =
    sleepForRaw(rawBackendAccess, ms)

proc sleepFor*(ms: int): PlatformFuture[void] =
  ## Sleep also reaches the hook; raw timers use sleepForRaw to avoid recursion.
  if currentFakeContext() == nil and currentBackendHook != nil and currentBackendHook.schedule != nil:
    when defined(js):
      result = newPromise proc(resolve: proc()) =
        discard currentBackendHook.schedule(ms, resolve)
    else:
      let pending = newFuture[void]("backend sleep")
      discard currentBackendHook.schedule(ms, proc() = pending.complete())
      result = pending
  else:
    result = sleepForRaw(rawBackendAccess, ms)

# ---------------------------------------------------------------------------
# monotonicNowMs — int64 milliseconds, respecting the fake clock.
# ---------------------------------------------------------------------------

proc monotonicNowMs*(): int64 =
  ## Monotonic time in milliseconds. Returns `currentFakeContext().nowMs`
  ## when a fake context is installed (so tests advancing the fake clock
  ## see the advanced value); otherwise returns
  ## `getMonoTime().ticks div 1_000_000`. `std/monotimes` works on both
  ## native and JS (the JS backend reads `performance.now()`).
  let fake = currentFakeContext()
  if fake != nil:
    return fake.nowMs
  if currentBackendHook != nil and currentBackendHook.monotonicNowMs != nil:
    return currentBackendHook.monotonicNowMs()
  getMonoTime().ticks div 1_000_000

# ---------------------------------------------------------------------------
# TimerHandle — opaque cancellation handle.
# ---------------------------------------------------------------------------

type
  TimerHandle* = ref object
    ## Opaque cancellation handle. `cancelled` is checked by the
    ## scheduled closure before firing (one-shot) or before each
    ## re-schedule (periodic). The handle is allocated once per
    ## scheduleAt / scheduleEvery call and survives any number of
    ## firings until cancelled.
    cancelled*: bool
    cancelBackend: proc()

proc cancelTimer*(h: TimerHandle) =
  ## Stop pending firings. Idempotent — safe to call on an already-fired
  ## one-shot or an already-cancelled handle. After this call no new
  ## firings will occur, though a periodic firing already in flight (the
  ## user callback currently executing) is not interrupted.
  if h != nil:
    if not h.cancelled and h.cancelBackend != nil:
      h.cancelBackend()
    h.cancelled = true

# ---------------------------------------------------------------------------
# withTimeout — race a future against a deadline.
# ---------------------------------------------------------------------------

proc withTimeout*[T](fut: PlatformFuture[T]; ms: int): PlatformFuture[Option[T]] =
  ## Race `fut` against a deadline. Returns `some(value)` if `fut`
  ## completes within `ms` milliseconds, `none(T)` otherwise. If `fut`
  ## fails before the deadline, the wrapper propagates the failure (the
  ## timeout does not suppress errors).
  ##
  ## Late-completion semantics: once the wrapper resolves (either with
  ## `some`, `none`, or an error), it stays resolved. Subsequent
  ## completion of the inner future is observable on the inner future
  ## but does not retroactively update the wrapper. This is the OOO-guard
  ## pattern from `isonim/core/resource.nim`'s generation-counter
  ## (simplified here to a single boolean since there's only one race).
  ##
  ## Future extension (not yet shipped): a `withTimeoutVoid` overload for
  ## `PlatformFuture[void]` returning `PlatformFuture[bool]` (true on
  ## inner success, false on deadline). Add when a real consumer surfaces;
  ## not blocking on it because `withTimeout[int]` covers the canonical
  ## use case and the void path is trivial to derive once needed.
  let resolved = new(bool)
  resolved[] = false

  when defined(js):
    # JS path: build a Promise resolved by whichever onComplete fires
    # first. asyncjs's `newPromise` exposes the resolver to us; we
    # store both resolve and reject in let-bindings and route the
    # input + deadline callbacks through them.
    var resolveFn: proc(value: Option[T])
    var rejectFn: proc(reason: ref CatchableError)
    let outFut = newPromise proc(resolve: proc(value: Option[T])) =
      resolveFn = resolve
    # asyncjs doesn't expose a typed reject in the same proc shape, so
    # we synthesise rejection by raising — wrap that in a thrower.
    rejectFn = proc(reason: ref CatchableError) = raise reason
  else:
    let outFut = newFuture[Option[T]]("nim-everywhere withTimeout")

  let deadline = sleepFor(ms)

  fut.onComplete(
    onSuccess = proc(v: T) =
      if not resolved[]:
        resolved[] = true
        when defined(js):
          resolveFn(some(v))
        else:
          outFut.complete(some(v)),
    onError = proc(msg: string) =
      if not resolved[]:
        resolved[] = true
        when defined(js):
          # On JS, an exception thrown from the resolver body propagates
          # into the Promise's reject path — that's how asyncjs surfaces
          # failed completions.
          rejectFn(newException(CatchableError, msg))
        else:
          outFut.fail(newException(CatchableError, msg)))

  deadline.onCompleteVoid(
    onSuccess = proc() =
      if not resolved[]:
        resolved[] = true
        when defined(js):
          resolveFn(none(T))
        else:
          outFut.complete(none(T)),
    onError = proc(msg: string) = discard)
        # Deadline failure (rare; can only happen when -d:asyncBackend=none
        # raises out of sleepFor on the fake path) should not surface to
        # the wrapper — the inner future still has a chance to succeed.

  outFut

# ---------------------------------------------------------------------------
# scheduleAt / scheduleEvery / cancelTimer — timer primitives.
# ---------------------------------------------------------------------------

proc guarded(handle: TimerHandle; cb: proc()): proc() =
  ## The callback every one-shot path hands to its queue: it runs `cb`
  ## unless the handle was cancelled first. One shared shape keeps the JS
  ## output to a single closure environment for all of them.
  result = proc() =
    if not handle.cancelled:
      cb()

when defined(js):
  # The browser's own primitives, called directly: a page that schedules a
  # timer or a microtask links neither a Promise nor std/asyncjs's callback
  # machinery (see "Size" in the documentation of `scheduleAtRaw`).
  type JsTimerId = ref object of JsRoot
    ## What `setTimeout` returns: a number in browsers, an object in Node.
  proc jsSetTimeout(cb: proc(); ms: int): JsTimerId {.importjs: "setTimeout(#, #)".}
  proc jsClearTimeout(id: JsTimerId) {.importjs: "clearTimeout(#)".}
  proc jsQueueMicrotask(cb: proc()) {.importjs: "queueMicrotask(#)".}

proc scheduleAtRaw*(access: RawBackendAccess; afterMs: int; cb: proc()): TimerHandle {.tags: [RawNondet].} =
  ## One-shot timer. `cb` fires `afterMs` milliseconds after the call
  ## site. Under fake time, fires when `advance(...)` crosses the target
  ## tick. Under real time, fires from the backend's own timer.
  ##
  ## Returns a `TimerHandle` callers can pass to `cancelTimer` to
  ## prevent the firing. On JS that also clears the timer in the browser;
  ## a native backend's sleep runs to its end and then does nothing.
  ##
  ## Under fake time we schedule directly on the FakeAsyncContext so
  ## firing happens *within* the same `advance(...)` call rather than
  ## bouncing through the backend's `addCallback` queue (which would
  ## defer firing until the next `drainPlatformCallbacks`). Under real
  ## time on JS this is `setTimeout` itself; on the native backends it is
  ## `sleepFor`'s backend sleep, whose completion runs the callback.
  ##
  ## Size: on JS the real path calls `setTimeout` directly instead of going
  ## through `sleepFor`'s Promise and `onCompleteVoid`, so a page that only
  ## schedules timers does not link the Promise / callback-list machinery.
  {.cast(tags: []).}:
    let handle = TimerHandle()
    let run = guarded(handle, cb)
    let fake = currentFakeContext()
    if fake != nil:
      fake.schedule(afterMs, run)
    else:
      when defined(js):
        # Cancelling has to reach the browser. The `cancelled` flag alone
        # keeps `cb` from running, but the timer, and everything `cb` holds,
        # would stay alive until it is due.
        let id = jsSetTimeout(run, afterMs)
        handle.cancelBackend = proc() = jsClearTimeout(id)
      else:
        let slept = sleepForRaw(rawBackendAccess, afterMs)
        slept.onCompleteVoid(
          onSuccess = run,
          onError = proc(msg: string) = discard)
    handle

when defined(isonimStrictNondet):
  proc scheduleAtRaw*(afterMs: int; cb: proc()): TimerHandle {.error: "isonimStrictNondet: raw platform binding scheduleAtRaw; use the nondeterminism seam".}
else:
  proc scheduleAtRaw*(afterMs: int; cb: proc()): TimerHandle {.tags: [RawNondet].} =
    scheduleAtRaw(rawBackendAccess, afterMs, cb)

proc scheduleAt*(afterMs: int; cb: proc()): TimerHandle =
  ## Hooked timer entry point; raw timers permit delegation without recursion.
  if currentFakeContext() == nil and currentBackendHook != nil and
      currentBackendHook.schedule != nil:
    let handle = TimerHandle()
    handle.cancelBackend = currentBackendHook.schedule(afterMs, guarded(handle, cb))
    return handle
  scheduleAtRaw(rawBackendAccess, afterMs, cb)

# ---------------------------------------------------------------------------
# scheduleMicrotask — run soon: after the current turn, before any timer.
# ---------------------------------------------------------------------------

when not defined(js) and asyncBackend in ["", "asyncdispatch", "nginx", "chronos"]:
  import std/deques

  # The native microtask queue: one FIFO per thread, drained by a single
  # dispatcher callback. That callback goes to the FRONT of the dispatcher's
  # run-soon queue. A due timer reaches that queue at its back (the timer
  # completes its future, whose callbacks are queued with `callSoon`, i.e.
  # `addLast`), so the drain runs before it, whether the microtask was queued
  # from top-level code (the next poll's timers are queued behind it) or
  # from a dispatcher callback (it runs right after that callback, ahead of
  # the callbacks the same poll already released). This is the browser's
  # "microtask checkpoint after each task".
  var nativeMicrotasks {.threadvar.}: Deque[proc()]
  var nativeDrainQueued {.threadvar.}: bool
    ## A drain callback is on the dispatcher's queue, or running. While it
    ## runs, a microtask queued by a microtask joins the same drain.

  when asyncBackend == "chronos":
    # Called from the drain, a chronos callback, which may not raise.
    proc queueNativeDrain() {.gcsafe, raises: [].}
  else:
    proc queueNativeDrain() {.gcsafe.}

  when asyncBackend == "chronos":
    proc drainNativeMicrotasks(arg: pointer) {.gcsafe, raises: [].} =
      ## chronos dispatcher callbacks may not raise, so a CatchableError
      ## leaving a microtask is dropped, as `onComplete`'s trampoline drops
      ## one leaving a timer callback, and the next microtask runs. A Defect
      ## propagates, with the rest of the queue left for the next drain.
      {.cast(gcsafe).}:
        try:
          while nativeMicrotasks.len > 0:
            let cb = nativeMicrotasks.popFirst()
            {.push warning[BareExcept]: off.}
            try:
              cb()
            except CatchableError:
              discard
            except Defect as defect:
              raise defect
            except Exception:
              discard
            {.pop.}
        finally:
          nativeDrainQueued = false
          if nativeMicrotasks.len > 0:
            queueNativeDrain()
  else:
    proc drainNativeMicrotasks() {.gcsafe.} =
      ## An exception leaving a microtask propagates out of the dispatcher
      ## (and so out of `poll` / `drainPlatformCallbacks`); the microtasks
      ## after it are put back at the front, to run on the next turn before
      ## any timer.
      {.cast(gcsafe).}:
        try:
          while nativeMicrotasks.len > 0:
            let cb = nativeMicrotasks.popFirst()
            cb()
        finally:
          nativeDrainQueued = false
          if nativeMicrotasks.len > 0:
            queueNativeDrain()

  proc queueNativeDrain() =
    ## Put the drain callback at the front of the dispatcher's run-soon
    ## queue, unless one is already there or running.
    if nativeDrainQueued:
      return
    nativeDrainQueued = true
    when asyncBackend == "chronos":
      getThreadDispatcher().callbacks.addFirst(
        AsyncCallback(function: drainNativeMicrotasks, udata: nil))
    else:
      getGlobalDispatcher().callbacks.addFirst(drainNativeMicrotasks)

proc scheduleMicrotaskRaw*(access: RawBackendAccess; cb: proc()): TimerHandle {.tags: [RawNondet].} =
  ## Queue `cb` to run once, after the current synchronous turn and before
  ## any timer, without consulting the platform backend hook (so a hook can
  ## delegate here without recursion). An installed `FakeAsyncContext` still
  ## takes it, on its microtask queue. Otherwise:
  ##
  ##   - JS: `queueMicrotask` (https://html.spec.whatwg.org/multipage/timers-and-user-prompts.html#microtask-queuing);
  ##   - asyncdispatch / nginx / chronos: the thread's microtask queue,
  ##     drained by one callback at the front of the dispatcher's run-soon
  ##     queue, so it runs at the next poll (or right after the dispatcher
  ##     callback that is running) and before any timer callback;
  ##   - none: raises a `Defect`, as `sleepFor` does: with no event loop
  ##     nothing could ever run the queue.
  ##
  ## Microtasks run in FIFO order; one queued by a running microtask runs in
  ## the same drain. `cancelTimer` on the handle stops a microtask that has
  ## not run.
  {.cast(tags: []).}:
    let handle = TimerHandle()
    let run = guarded(handle, cb)
    let fake = currentFakeContext()
    if fake != nil:
      fake.scheduleMicrotask(run)
    else:
      when defined(js):
        jsQueueMicrotask(run)
      elif asyncBackend == "none":
        raise newException(Defect,
          "scheduleMicrotask without an installed FakeAsyncContext requires an " &
          "event loop; build with -d:asyncBackend=asyncdispatch|chronos, or " &
          "install a FakeAsyncContext for deterministic tests")
      else:
        nativeMicrotasks.addLast(run)
        queueNativeDrain()
    handle

proc scheduleMicrotask*(cb: proc()): TimerHandle =
  ## Queue `cb` to run once, after the current synchronous turn and before
  ## any timer (including a `scheduleAt(0, ...)` scheduled earlier), in FIFO
  ## order with the other microtasks. Returns a handle for `cancelTimer`.
  ##
  ## Routes like `scheduleAt`: an installed `FakeAsyncContext` first (its
  ## microtask queue, run by `runMicrotasks` / `runPending` / `advance`
  ## before any timer); then an installed `PlatformBackendHook`, through its
  ## `microtask` entry, or, for a hook that only has `schedule`, as a 0 ms
  ## timer of the hook (a hook that virtualises time keeps every callback);
  ## then the real backend (`scheduleMicrotaskRaw`).
  if currentFakeContext() == nil and currentBackendHook != nil:
    let hook = currentBackendHook
    if hook.microtask != nil or hook.schedule != nil:
      let handle = TimerHandle()
      let run = guarded(handle, cb)
      handle.cancelBackend =
        if hook.microtask != nil: hook.microtask(run)
        else: hook.schedule(0, run)
      return handle
  scheduleMicrotaskRaw(rawBackendAccess, cb)

proc scheduleEvery*(intervalMs: int; cb: proc()): TimerHandle =
  ## Periodic timer. `cb` fires every `intervalMs` until cancelled.
  ## Under fake time, `advance(N)` fires the callback `floor(N/intervalMs)`
  ## times. Under real time, each firing schedules the next via
  ## `sleepFor(intervalMs)`.
  ##
  ## The re-scheduling closure checks the `TimerHandle.cancelled` flag
  ## *before* firing the user callback AND before re-scheduling. This
  ## prevents the failure mode where a periodic timer keeps firing after
  ## `cancelTimer` because the next firing was already queued.
  ##
  ## Fake-time path: schedule directly on the FakeAsyncContext so the
  ## re-arm closure runs in the same `advance(...)` window (the drain
  ## loop picks up cascaded same-time entries). Under real time we route
  ## through `sleepFor` which means each re-arm bounces through the
  ## backend's microtask queue — but that's exactly the cadence a real
  ## periodic timer would have.
  if intervalMs <= 0:
    raise newException(ValueError, "timer interval must be positive")
  let handle = TimerHandle(cancelled: false)
  let fake = currentFakeContext()

  # Forward-declare the proc variable so the closure can refer to
  # itself for re-scheduling.
  var arm: proc()
  if fake != nil:
    # Track the absolute fake-time tick of the next firing so each
    # re-arm schedules relative to the *target* tick, not relative to
    # the current `nowMs` (which has already advanced past prior
    # firings inside the same `advance(...)` window). Without this, a
    # 10 ms periodic timer scheduled at t=0 and advanced through t=100
    # would only fire once (at t=10) before the next re-arm queues a
    # callback at t=110, well past the advance horizon.
    let nextFiresAt = new(int64)
    nextFiresAt[] = fake.nowMs + intervalMs.int64
    let ctx = fake
    arm = proc() =
      if handle.cancelled:
        return
      let delta = max(0, (nextFiresAt[] - ctx.nowMs).int)
      ctx.schedule(delta, proc() =
        if handle.cancelled:
          return
        cb()
        if not handle.cancelled:
          nextFiresAt[] = nextFiresAt[] + intervalMs.int64
          arm())
  else:
    arm = proc() =
      if handle.cancelled:
        return
      let pending = scheduleAt(intervalMs, proc() =
        if handle.cancelled: return
        cb()
        if not handle.cancelled: arm())
      handle.cancelBackend = proc() = cancelTimer(pending)
  arm()
  handle
