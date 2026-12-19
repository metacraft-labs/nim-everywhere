## The microtask scheduler (`scheduleMicrotask`): queued work runs once, in
## FIFO order, after the current synchronous turn and before any timer,
## including a 0 ms `scheduleAt` queued earlier; a microtask queued by a
## running microtask runs in the same drain, still before the timers; a
## cancelled microtask never runs; an exception leaves the microtasks queued
## after it in place. The cases run under an installed `FakeAsyncContext`, an
## installed `PlatformBackendHook`, and the real backend of the build: JS
## (`queueMicrotask`, checked after the loop has run), asyncdispatch and
## nginx (the std dispatcher), chronos, and `-d:asyncBackend=none` (which
## refuses without a fake context).
##
## MOCK POLICY: the hook cases install a scripted `PlatformBackendHook`,
## because what they check is that the facade hands the microtask to the hook
## (and falls back to the hook's timer entry); no real behaviour is replaced.
## Every other case runs on the real backend or nim-everywhere's own
## `FakeAsyncContext`.
##
## Run in the backend matrix (`just test-time-matrix`, `just test-js`).

import std/unittest
import nim_everywhere
import nim_everywhere/backend

proc pushTo(log: ref seq[string]; tag: string): proc() =
  ## A callback that records `tag` when it runs.
  result = proc() = log[].add tag

suite "microtask scheduler: under a fake context":
  test "FIFO, after the current turn, before a 0 ms timer queued earlier":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleAt(0, log.pushTo("timer"))
    discard scheduleMicrotask(log.pushTo("m1"))
    discard scheduleMicrotask(log.pushTo("m2"))
    check log[].len == 0
    ctx.runPending()
    check log[] == @["m1", "m2", "timer"]

  test "a microtask queued by a microtask runs in the same drain, before timers":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleAt(0, log.pushTo("timer"))
    discard scheduleMicrotask(proc() =
      log[].add "outer"
      discard scheduleMicrotask(log.pushTo("inner")))
    discard scheduleMicrotask(log.pushTo("second"))
    ctx.runPending()
    check log[] == @["outer", "second", "inner", "timer"]

  test "runMicrotasks runs the queue and fires no timer":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleAt(0, log.pushTo("timer"))
    discard scheduleMicrotask(log.pushTo("m"))
    ctx.runMicrotasks()
    check log[] == @["m"]
    ctx.runPending()
    check log[] == @["m", "timer"]

  test "advance runs microtasks before the clock moves":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    var seenAt = -1'i64
    discard scheduleMicrotask(proc() = seenAt = monotonicNowMs())
    ctx.advance(10)
    check seenAt == 0
    check ctx.now == 10

  test "a microtask queued by a timer runs before the next timer":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleAt(0, proc() =
      log[].add "t1"
      discard scheduleMicrotask(log.pushTo("m")))
    discard scheduleAt(0, log.pushTo("t2"))
    ctx.runPending()
    check log[] == @["t1", "m", "t2"]

  test "a cancelled microtask does not run; cancelling twice is harmless":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleMicrotask(log.pushTo("a"))
    let h = scheduleMicrotask(log.pushTo("b"))
    discard scheduleMicrotask(log.pushTo("c"))
    cancelTimer(h)
    cancelTimer(h)
    check h.cancelled
    ctx.runPending()
    check log[] == @["a", "c"]
    cancelTimer(h)       # after the drain: still nothing
    check log[] == @["a", "c"]

  test "an exception leaves the rest of the queue for the next drain":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleAt(0, log.pushTo("timer"))
    discard scheduleMicrotask(proc() =
      log[].add "boom"
      raise newException(IOError, "microtask failed"))
    discard scheduleMicrotask(log.pushTo("after"))
    expect IOError:
      ctx.runPending()
    check log[] == @["boom"]
    ctx.runPending()
    check log[] == @["boom", "after", "timer"]

  test "the raw entry point also honours the fake context":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleAt(0, log.pushTo("timer"))
    discard scheduleMicrotaskRaw(rawBackendAccess, log.pushTo("raw"))
    check log[].len == 0
    ctx.runPending()
    check log[] == @["raw", "timer"]

  test "a microtask stays on the context it was queued on":
    let first = newFakeAsyncContext()
    first.install()
    let log = new(seq[string])
    discard scheduleMicrotask(log.pushTo("first"))
    first.uninstall()
    let second = newFakeAsyncContext()
    second.install()
    discard scheduleMicrotask(log.pushTo("second"))
    second.runPending()
    check log[] == @["second"]
    second.uninstall()
    first.runPending()
    check log[] == @["second", "first"]

suite "microtask scheduler: through the platform backend hook":
  test "a hook with a microtask entry receives it, and cancellation reaches it":
    var queued: seq[proc()]
    var cancels = 0
    var timers = 0
    installBackendHook(PlatformBackendHook(
      schedule: proc(ms: int; cb: proc()): proc() =
        inc timers
        result = proc() = discard,
      microtask: proc(cb: proc()): proc() =
        queued.add cb
        result = proc() = inc cancels))
    defer: installBackendHook(nil)
    let log = new(seq[string])
    discard scheduleMicrotask(log.pushTo("a"))
    let h = scheduleMicrotask(log.pushTo("b"))
    check queued.len == 2
    check timers == 0
    check log[].len == 0
    cancelTimer(h)
    check cancels == 1
    for cb in queued: cb()
    check log[] == @["a"]

  test "a hook with only a timer entry gets a 0 ms timer":
    var delays: seq[int]
    var pending: seq[proc()]
    installBackendHook(PlatformBackendHook(
      schedule: proc(ms: int; cb: proc()): proc() =
        delays.add ms
        pending.add cb
        result = proc() = discard))
    defer: installBackendHook(nil)
    let log = new(seq[string])
    discard scheduleMicrotask(log.pushTo("m"))
    check delays == @[0]
    check log[].len == 0
    pending[0]()
    check log[] == @["m"]

  test "the fake context wins over the hook":
    var hookCalls = 0
    installBackendHook(PlatformBackendHook(
      microtask: proc(cb: proc()): proc() =
        inc hookCalls
        result = proc() = discard))
    defer: installBackendHook(nil)
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let log = new(seq[string])
    discard scheduleMicrotask(log.pushTo("m"))
    ctx.runPending()
    check hookCalls == 0
    check log[] == @["m"]

  test "the raw entry point bypasses the hook":
    var hookCalls = 0
    installBackendHook(PlatformBackendHook(
      microtask: proc(cb: proc()): proc() =
        inc hookCalls
        result = proc() = discard))
    defer: installBackendHook(nil)
    when not defined(js) and asyncBackend == "none":
      expect Defect:
        discard scheduleMicrotaskRaw(rawBackendAccess, proc() = discard)
    else:
      let h = scheduleMicrotaskRaw(rawBackendAccess, proc() = discard)
      cancelTimer(h)
    check hookCalls == 0

when defined(js):
  # The real JS queue cannot be drained from inside a synchronous test, so
  # the cases queue their work here and a 50 ms timer checks the outcome
  # once the event loop has run. It reports through the unittest sentinels
  # the JS gate reads, and sets the process exit code on failure.
  proc setExitFailure() =
    {.emit: "process.exitCode = 1;".}
  proc jsSetTimeout(cb: proc(); ms: int) {.importjs: "setTimeout(#, #)".}

  suite "microtask scheduler: the real JS queue":
    test "queued (the outcome is checked after the loop runs)":
      let log = new(seq[string])
      discard scheduleAt(0, log.pushTo("timer0"))
      discard scheduleAt(0, proc() =
        log[].add "t1"
        discard scheduleMicrotask(log.pushTo("from-timer")))
      discard scheduleAt(0, log.pushTo("t2"))
      discard scheduleMicrotask(proc() =
        log[].add "m1"
        discard scheduleMicrotask(log.pushTo("cascade")))
      let cancelled = scheduleMicrotask(log.pushTo("cancelled"))
      discard scheduleMicrotask(log.pushTo("m2"))
      cancelTimer(cancelled)
      check log[].len == 0
      jsSetTimeout(proc() =
        let expected = @["m1", "m2", "cascade", "timer0", "t1", "from-timer", "t2"]
        if log[] == expected:
          echo "[OK] real JS queue: FIFO, cascades and timer microtasks before the next timer; cancelled skipped"
        else:
          echo "[FAILED] real JS queue order: ", log[], " expected ", expected
          setExitFailure(), 50)

    test "a cancelled timer does not fire (checked after the loop runs)":
      let log = new(seq[string])
      let cancelled = scheduleAt(0, log.pushTo("cancelled"))
      discard scheduleAt(0, log.pushTo("kept"))
      cancelTimer(cancelled)
      jsSetTimeout(proc() =
        if log[] == @["kept"]:
          echo "[OK] real JS timers: a cancelled timer does not fire"
        else:
          echo "[FAILED] real JS timers: ", log[], " expected @[\"kept\"]"
          setExitFailure(), 50)

elif asyncBackend in ["", "asyncdispatch", "nginx", "chronos"]:
  proc pumpUntil(done: proc(): bool) =
    ## Runs the dispatcher until `done()` holds (bounded).
    var turns = 0
    while not done() and turns < 200:
      drainPlatformCallbacks()
      inc turns

  suite "microtask scheduler: the real native dispatcher":
    test "FIFO, cascades, before a 0 ms timer queued earlier":
      let log = new(seq[string])
      discard scheduleAt(0, log.pushTo("timer"))
      discard scheduleMicrotask(proc() =
        log[].add "m1"
        discard scheduleMicrotask(log.pushTo("cascade")))
      let cancelled = scheduleMicrotask(log.pushTo("cancelled"))
      discard scheduleMicrotask(log.pushTo("m2"))
      cancelTimer(cancelled)
      check log[].len == 0
      pumpUntil(proc(): bool = "timer" in log[])
      check log[] == @["m1", "m2", "cascade", "timer"]

    test "a microtask queued by a timer callback runs before the next timer":
      let log = new(seq[string])
      discard scheduleAt(0, proc() =
        log[].add "t1"
        discard scheduleMicrotask(log.pushTo("m")))
      discard scheduleAt(0, log.pushTo("t2"))
      pumpUntil(proc(): bool = "t2" in log[] and "m" in log[])
      check log[] == @["t1", "m", "t2"]

    when asyncBackend != "chronos":
      test "an exception leaves the poll; the rest run next, still before timers":
        let log = new(seq[string])
        discard scheduleAt(0, log.pushTo("timer"))
        discard scheduleMicrotask(proc() =
          log[].add "boom"
          raise newException(IOError, "microtask failed"))
        discard scheduleMicrotask(log.pushTo("after"))
        expect IOError:
          drainPlatformCallbacks()
        check log[] == @["boom"]
        pumpUntil(proc(): bool = "timer" in log[])
        check log[] == @["boom", "after", "timer"]
    else:
      test "a CatchableError is dropped and the next microtask runs":
        let log = new(seq[string])
        discard scheduleAt(0, log.pushTo("timer"))
        discard scheduleMicrotask(proc() =
          log[].add "boom"
          raise newException(IOError, "microtask failed"))
        discard scheduleMicrotask(log.pushTo("after"))
        pumpUntil(proc(): bool = "timer" in log[])
        check log[] == @["boom", "after", "timer"]

elif asyncBackend == "none":
  suite "microtask scheduler: no event loop":
    test "without a fake context or a hook it refuses":
      expect Defect:
        discard scheduleMicrotask(proc() = discard)
