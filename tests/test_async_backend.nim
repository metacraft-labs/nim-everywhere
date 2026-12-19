## NE-Async-M0 backend matrix tests.
##
## Verifies the public `async_compat` surface — `PlatformFuture`,
## `onComplete`, `newCompletedFuture`, `newFailedFuture`,
## `drainPlatformCallbacks`, and `sleepFor` — under every native
## backend (`asyncdispatch`, `chronos`, `none`) and the default (no
## `-d:asyncBackend`).
##
## Run via the Justfile matrix targets:
##   just test-async-default
##   just test-async-asyncdispatch
##   just test-async-chronos
##   just test-async-none

import std/unittest
import nim_everywhere
when asyncBackend in ["", "asyncdispatch", "chronos"]:
  import std/times  # epochTime; only used by the real-sleep test below

suite "nim-everywhere async backend (matrix)":
  test "default backend exposes PlatformFuture and onComplete":
    var seen = 0
    var errSeen = ""
    newCompletedFuture(42).onComplete(
      proc(v: int) = seen = v,
      proc(m: string) = errSeen = m)
    drainPlatformCallbacks()
    check seen == 42
    check errSeen == ""

  test "newFailedFuture surfaces error message":
    var seen = 0
    var err = ""
    newFailedFuture[int]("boom").onComplete(
      proc(v: int) = seen = v,
      proc(m: string) = err = m)
    drainPlatformCallbacks()
    check seen == 0
    check err == "boom"

  test "void future completes via onComplete(proc())":
    let fut = newCompletedFuture()
    var done = false
    var err = ""
    fut.onComplete(
      proc() = done = true,
      proc(m: string) = err = m)
    drainPlatformCallbacks()
    check done
    check err == ""

  test "real sleepFor advances real wall clock when no fake context installed":
    # The `none` backend has no event loop, so the real-sleep path is
    # not available. Skip that backend; the fake-time test in
    # test_fake_time.nim covers the `none` backend instead.
    when asyncBackend in ["", "asyncdispatch", "chronos"]:
      let started = epochTime()
      let fut = sleepFor(30)
      waitFor fut
      let elapsed = epochTime() - started
      check elapsed >= 0.025  # tolerant lower bound
      check elapsed < 0.500   # tolerant upper bound
    else:
      check true  # backend has no real sleep path; covered by fake-time tests

  test "a failed void future reports its error through onComplete":
    let fut = newFuture[void]("failing void future")
    var done = false
    var err = ""
    fut.onComplete(
      proc() = done = true,
      proc(m: string) = err = m)
    fut.fail(newException(CatchableError, "void boom"))
    drainPlatformCallbacks()
    check not done
    check err == "void boom"

when asyncBackend == "none":
  suite "sync-stub futures (-d:asyncBackend=none)":
    test "read refuses a pending future and re-raises a failure":
      let pending = newFuture[int]()
      check not pending.finished
      expect ValueError:
        discard pending.read
      let pendingVoid = newFuture[void]()
      expect ValueError:
        pendingVoid.read

      let failed = newFuture[int]()
      failed.fail(newException(IOError, "int failed"))
      check failed.finished
      check failed.failed
      expect IOError:
        discard failed.read

      let failedVoid = newFuture[void]()
      failedVoid.fail(newException(IOError, "void failed"))
      check failedVoid.finished
      expect IOError:
        failedVoid.read

    test "a callback runs once, on settling or at once when already settled":
      let runs = new(int)
      let fut = newFuture[int]()
      fut.addCallback(proc() {.gcsafe.} =
        {.cast(gcsafe).}: inc runs[])
      check runs[] == 0
      fut.complete(1)
      check runs[] == 1
      fut.addCallback(proc() {.gcsafe.} =
        {.cast(gcsafe).}: inc runs[])
      check runs[] == 2
      check fut.read == 1

when not defined(js) and asyncBackend in ["", "asyncdispatch", "nginx"]:
  # `drainPlatformCallbacks` on these arms is `poll(0)`. `poll` raises
  # ValueError when the dispatcher is idle ("No handles or timers
  # registered in dispatcher.") AND it runs queued callbacks, so that
  # same exception type is also what application code raises. These
  # cases pin the contract: a callback's ValueError and IOError both
  # reach the caller, and an idle drain still does not raise.
  suite "drainPlatformCallbacks propagates callback exceptions":
    test "a callback's ValueError reaches the caller":
      let fut = newFuture[int]("callback raises ValueError")
      fut.onComplete(
        proc(v: int) = raise newException(ValueError, "x"),
        proc(m: string) = discard)
      fut.complete(1)
      # The callback is queued, not run: the drain below is what runs it.
      check hasPendingOperations()
      var message = ""
      try:
        drainPlatformCallbacks()
      except ValueError as err:
        message = err.msg
      check message == "x"

    test "a callback's IOError still reaches the caller":
      let fut = newFuture[int]("callback raises IOError")
      fut.onComplete(
        proc(v: int) = raise newException(IOError, "io"),
        proc(m: string) = discard)
      fut.complete(1)
      var message = ""
      try:
        drainPlatformCallbacks()
      except IOError as err:
        message = err.msg
      check message == "io"

    test "draining an idle dispatcher does not raise":
      # Without this the case is vacuous: a drain with work queued would
      # never reach the dispatcher's idle ValueError.
      check not hasPendingOperations()
      drainPlatformCallbacks()
