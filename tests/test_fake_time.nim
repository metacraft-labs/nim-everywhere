## NE-Async-M0 fake-time tests.
##
## Verifies `FakeAsyncContext` and its integration with `sleepFor`
## across every native backend. The "100 simulated sleeps without
## waiting on real time" test is the headline assertion for the
## milestone — it proves that the fake clock decouples test time from
## real time even when the underlying async backend is fully real.

import std/[times, unittest]
import nim_everywhere

# The number of timers the active backend's real event loop holds. A real
# timer is the only thing that can make the backend's poll wait on the real
# clock: asyncdispatch's `poll(0)` (what `drainPlatformCallbacks` calls)
# computes its select timeout from the next real timer, clamped to the
# 0 ms it is given, and chronos's drain skips `poll()` entirely when it
# has neither callbacks nor timers. So "no real timer exists" is the
# direct, host-speed-independent form of "the drain cannot wait".
when asyncBackend in ["", "asyncdispatch", "nginx"]:
  # nginx pumps the same std/asyncdispatch dispatcher (see async_compat).
  import std/heapqueue
  proc realTimerCount(): int = getGlobalDispatcher().timers.len
elif asyncBackend == "chronos":
  # Qualified for the same `len` ambiguity async_compat's
  # `chronosHasTimers` works around.
  import std/heapqueue as stdHeapqueue
  proc realTimerCount(): int = stdHeapqueue.len(getThreadDispatcher().timers)
else:
  # `none` has no event loop, so there is no real timer to register.
  proc realTimerCount(): int = 0

suite "FakeAsyncContext":
  test "advance fires scheduled callbacks at-or-before the new time":
    let ctx = newFakeAsyncContext()
    var fired = 0
    ctx.schedule(50, proc() = fired = 1)
    check fired == 0
    ctx.advance(49)
    check fired == 0
    ctx.advance(1)
    check fired == 1

  test "install routes sleepFor through fake context":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    var completed = false
    var err = ""
    let fut = sleepFor(50)
    fut.onComplete(proc() = completed = true, proc(m: string) = err = m)
    check not completed
    ctx.advance(50)
    ctx.runPending()
    drainPlatformCallbacks()
    check completed
    check err == ""

  test "stable ordering at same time":
    let ctx = newFakeAsyncContext()
    var order: seq[int] = @[]
    ctx.schedule(10, proc() = order.add 1)
    ctx.schedule(10, proc() = order.add 2)
    ctx.schedule(10, proc() = order.add 3)
    ctx.advance(10)
    check order == @[1, 2, 3]

  test "interleaved operations at different times":
    let ctx = newFakeAsyncContext()
    var fired: seq[string] = @[]
    ctx.schedule(30, proc() = fired.add "a")
    ctx.schedule(80, proc() = fired.add "b")
    ctx.advance(50)
    check fired == @["a"]
    ctx.advance(50)
    check fired == @["a", "b"]

  test "cascaded schedule at same simulated time fires within the same drain":
    let ctx = newFakeAsyncContext()
    var order: seq[int] = @[]
    ctx.schedule(10, proc() =
      order.add 1
      ctx.schedule(0, proc() = order.add 2))
    ctx.advance(10)
    check order == @[1, 2]

  test "uninstall restores prior context (supports nesting)":
    let outer = newFakeAsyncContext()
    let inner = newFakeAsyncContext()
    check currentFakeContext() == nil
    outer.install()
    check currentFakeContext() == outer
    inner.install()
    check currentFakeContext() == inner
    inner.uninstall()
    check currentFakeContext() == outer
    outer.uninstall()
    check currentFakeContext() == nil

  test "100 simulated 30 ms sleeps complete without waiting on real time":
    # Intent: fake time never waits on real time. This used to be checked
    # by requiring the whole run to finish in < 100 ms of wall clock, a
    # proxy for the intent that depends on host speed; it failed on
    # windows-x64 when the suite ran as monitored `repro test` actions. See
    # metacraft-pm
    # issues/2026-12-07-nim-everywhere-test-fake-time-wall-clock-budget-fails-under-repro-test-on-windows-x64.md
    # The intent is now asserted directly, in two parts:
    #
    #  1. Every sleep is owned by the fake clock and none by the real one:
    #     all 100 sit in the fake queue, none has completed before the fake
    #     clock moves, and the backend's event loop holds no real timer
    #     before, during or after the drain. A real timer is the only thing
    #     the drain's zero-timeout poll could wait for, so this catches a
    #     `sleepFor` that leaks onto the backend even when 100 *concurrent*
    #     real 30 ms sleeps would finish in ~30 ms, which no wall-clock
    #     budget a slow host can meet would detect.
    #  2. Nothing on the path waits per operation: real 30 ms waits taken
    #     one after another would cost 100 x 30 ms = 3 s, so a 1 s bound
    #     rejects any per-operation real wait of 10 ms or more while
    #     leaving a slow, monitored CI host ten times the headroom the old
    #     100 ms budget did.
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let realTimersBefore = realTimerCount()
    let started = epochTime()
    var completedCount = 0
    for i in 0 ..< 100:
      let fut = sleepFor(30)
      fut.onComplete(
        proc() = completedCount += 1,
        proc(m: string) = discard)
    check ctx.scheduled.len == 100
    check realTimerCount() == realTimersBefore
    check completedCount == 0
    ctx.advance(30)
    ctx.runPending()
    check realTimerCount() == realTimersBefore
    drainPlatformCallbacks()
    let elapsed = epochTime() - started
    check completedCount == 100
    check ctx.scheduled.len == 0
    check realTimerCount() == realTimersBefore
    check elapsed < 1.0  # 1 s, a third of the 3 s 100 serial real waits take

  test "schedule counts its delay from the current simulated time":
    let ctx = newFakeAsyncContext()
    ctx.advance(100)
    var fired = false
    ctx.schedule(10, proc() = fired = true)
    ctx.advance(9)
    check not fired
    ctx.advance(1)
    check fired
    check ctx.now == 110

  test "runPending fires what is due without moving the clock":
    let ctx = newFakeAsyncContext()
    var fired: seq[int] = @[]
    ctx.schedule(0, proc() = fired.add 0)
    ctx.schedule(1, proc() = fired.add 1)
    ctx.runPending()
    check fired == @[0]
    check ctx.now == 0
    check ctx.scheduled.len == 1

  test "install and uninstall call the registered clock hooks with the context":
    # The backend clock-injection wiring (`chronos_fake_clock`,
    # `asyncdispatch_fake_clock`) relies on these two hooks being called
    # from `install` / `uninstall`. Save and restore whatever a backend
    # module registered.
    let savedInstaller = clockHookInstaller
    let savedUninstaller = clockHookUninstaller
    defer:
      clockHookInstaller = savedInstaller
      clockHookUninstaller = savedUninstaller
    let ctx = newFakeAsyncContext()
    let log = new(seq[string])
    clockHookInstaller = proc(c: FakeAsyncContext) {.gcsafe.} =
      {.cast(gcsafe).}:
        log[].add(if c == ctx: "install" else: "install:other")
    clockHookUninstaller = proc(c: FakeAsyncContext) {.gcsafe.} =
      {.cast(gcsafe).}:
        log[].add(if c == ctx: "uninstall" else: "uninstall:other")
    ctx.install()
    check log[] == @["install"]
    ctx.uninstall()
    check log[] == @["install", "uninstall"]
    check currentFakeContext() == nil
