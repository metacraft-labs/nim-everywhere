## `withTimeout` on the JavaScript target: an inner failure before the
## deadline must reject the wrapper with the same message.
##
## The wrapper is a Promise. Its `onComplete` / `await` observers see a
## rejection only when that Promise is rejected through its own reject
## function. Raising from the inner future's callback does not reject it:
## the exception is uncaught, and the wrapper stays pending.
##
## Cases:
##   - an inner Promise that rejects after some milliseconds
##   - `newFailedFuture` followed by `drainPlatformCallbacks`
##   - an inner failure after the deadline: the wrapper stays `none`,
##     nothing is uncaught
##   - success before the deadline
##   - `await` in an `{.async.}` procedure catches the failure as
##     `CatchableError` with the same message
##
## A wait for the wrapper is bounded. A wrapper that stays pending fails
## the case instead of hanging, and a driver that never finishes fails
## the process through the watchdog.
##
## MOCK POLICY: no mocks. Real JS Promises, `setTimeout`, and
## `newFailedFuture` / `drainPlatformCallbacks`.
##
## JS only, run under Node (`just test-js`), the same gate as
## `tests/test_async_http.nim`.

when not defined(js):
  {.error: "test_js_with_timeout runs on the JS backend only".}

import std/[options, strutils, unittest]
import nim_everywhere

proc setExitFailure() =
  {.emit: "process.exitCode = 1;".}

proc installUncaughtGuards() =
  {.emit: """
    if (!globalThis.__nimEverywhereTimeoutUncaught) {
      globalThis.__nimEverywhereTimeoutUncaught = [];
      process.on("uncaughtException", function(err) {
        globalThis.__nimEverywhereTimeoutUncaught.push(String(err && err.message || err));
      });
      process.on("unhandledRejection", function(err) {
        globalThis.__nimEverywhereTimeoutUncaught.push(String(err && err.message || err));
      });
    }
  """.}

proc uncaughtMessages(): seq[string] =
  var joined: cstring = ""
  {.emit: "`joined` = (globalThis.__nimEverywhereTimeoutUncaught || []).join('\\n');".}
  if ($joined).len == 0:
    return @[]
  result = ($joined).split('\n')

proc clearUncaught() =
  {.emit: "globalThis.__nimEverywhereTimeoutUncaught = [];".}

proc rejectAfterMs(ms: int; message: string): PlatformFuture[int] =
  ## A Promise that rejects after `ms` with a host Error carrying `message`.
  let delay = ms
  let msg = cstring(message)
  {.emit: """
    `result` = new Promise(function(_resolve, reject) {
      setTimeout(function() { reject(new Error(`msg`)); }, `delay`);
    });
  """.}

proc resolveAfterMs(ms: int; value: int): PlatformFuture[int] =
  var resolveFn: proc(v: int)
  result = newPromise proc(resolve: proc(v: int)) =
    resolveFn = resolve
  let captured = value
  discard scheduleAt(ms, proc() = resolveFn(captured))

proc fail(msg: string) =
  echo "[FAILED] ", msg
  setExitFailure()

proc pass(msg: string) =
  echo "[OK] ", msg

type
  Settle[T] = ref object
    done: bool
    failed: bool
    value: T
    error: string

proc watch[T](fut: PlatformFuture[T]): Settle[T] =
  result = Settle[T]()
  let seen = result
  fut.onComplete(
    proc(v: T) =
      seen.done = true
      seen.value = v
    ,
    proc(m: string) =
      seen.done = true
      seen.failed = true
      seen.error = m)

proc waitUntil(seenDone: proc(): bool; ms: int) {.async.} =
  ## Drive the loop until `seenDone` or `ms` of real time have passed.
  var waited = 0
  while not seenDone() and waited < ms:
    await sleepFor(10)
    waited += 10

var casesFinished = false

proc checkUncaught(context: string): bool =
  let seen = uncaughtMessages()
  if seen.len > 0:
    fail(context & ": uncaught " & $seen)
    return false
  true

proc caseDelayedReject() {.async.} =
  const message = "inner promise rejected"
  let wrapper = withTimeout(rejectAfterMs(20, message), 200)
  let seen = watch(wrapper)
  await waitUntil(proc(): bool = seen.done, 400)
  if not seen.done:
    fail("delayed reject: wrapper stayed pending")
    discard checkUncaught("delayed reject")
    return
  if not seen.failed:
    fail("delayed reject: wrapper succeeded")
    return
  if seen.error != message:
    fail("delayed reject: onComplete message '" & seen.error & "'")
    return
  try:
    discard await wrapper
    fail("delayed reject: await succeeded")
    return
  except CatchableError as e:
    if e.msg != message:
      fail("delayed reject: await message '" & e.msg & "'")
      return
  if not checkUncaught("delayed reject"):
    return
  await sleepFor(220)
  if seen.error != message or not seen.failed:
    fail("delayed reject: deadline changed the error")
    return
  if not checkUncaught("delayed reject after deadline"):
    return
  pass("inner Promise rejects before the deadline")

proc caseFailedFutureDrain() {.async.} =
  const message = "planned failure"
  let wrapper = withTimeout(newFailedFuture[int](message), 200)
  let seen = watch(wrapper)
  try:
    drainPlatformCallbacks()
  except CatchableError as e:
    fail("failed future: drainPlatformCallbacks raised " & e.msg)
    return
  await waitUntil(proc(): bool = seen.done, 400)
  if not seen.done:
    fail("failed future: wrapper stayed pending after drain")
    discard checkUncaught("failed future")
    return
  if not seen.failed:
    fail("failed future: wrapper succeeded")
    return
  if seen.error != message:
    fail("failed future: onComplete message '" & seen.error & "'")
    return
  try:
    discard await wrapper
    fail("failed future: await succeeded")
    return
  except CatchableError as e:
    if e.msg != message:
      fail("failed future: await message '" & e.msg & "'")
      return
  if not checkUncaught("failed future"):
    return
  pass("newFailedFuture drain rejects the wrapper")

proc caseFailureAfterDeadline() {.async.} =
  let wrapper = withTimeout(rejectAfterMs(80, "late inner failure"), 20)
  let seen = watch(wrapper)
  await waitUntil(proc(): bool = seen.done, 400)
  if not seen.done:
    fail("late failure: wrapper stayed pending")
    return
  if seen.failed:
    fail("late failure: wrapper failed with " & seen.error)
    return
  if seen.value.isSome:
    fail("late failure: wrapper was some")
    return
  await sleepFor(100)
  if seen.failed or seen.value.isSome:
    fail("late failure: wrapper changed after the inner rejected")
    return
  if not checkUncaught("late failure"):
    return
  pass("inner failure after the deadline leaves none")

proc caseSuccessBeforeDeadline() {.async.} =
  let wrapper = withTimeout(resolveAfterMs(20, 42), 200)
  let seen = watch(wrapper)
  await waitUntil(proc(): bool = seen.done, 400)
  if not seen.done:
    fail("success: wrapper stayed pending")
    return
  if seen.failed:
    fail("success: wrapper failed with " & seen.error)
    return
  if seen.value.isNone or seen.value.get != 42:
    fail("success: onComplete got " & $seen.value)
    return
  let timed = await wrapper
  if timed.isNone or timed.get != 42:
    fail("success: await got " & $timed)
    return
  await sleepFor(220)
  if seen.failed or seen.value.isNone or seen.value.get != 42:
    fail("success: deadline afterwards changed the wrapper")
    return
  if not checkUncaught("success"):
    return
  pass("success before the deadline")

var watchdogHandle: TimerHandle

proc runCases() {.async.} =
  await caseDelayedReject()
  clearUncaught()
  await caseFailedFutureDrain()
  clearUncaught()
  await caseFailureAfterDeadline()
  clearUncaught()
  await caseSuccessBeforeDeadline()
  casesFinished = true
  cancelTimer(watchdogHandle)
  if uncaughtMessages().len == 0:
    pass("withTimeout JS cases finished")
  else:
    fail("withTimeout JS cases finished with uncaught errors")

proc armWatchdog() =
  watchdogHandle = scheduleAt(3000, proc() =
    if not casesFinished:
      fail("withTimeout JS cases did not finish"))

installUncaughtGuards()

suite "withTimeout on JS":
  test "async cases are started":
    armWatchdog()
    discard runCases()
    check true
