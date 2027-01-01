## When `onComplete` / `onCompleteVoid` call back.
##
## On every backend with an event loop (JS, asyncdispatch, nginx, chronos) a
## callback attached with `onComplete` never runs inside the call that
## attaches it, nor inside the `complete` / `fail` that settles a pending
## future: it runs when the loop is next driven (`drainPlatformCallbacks`,
## `poll`, `waitFor`, the browser's microtask checkpoint). That holds for a
## future that is already settled when the callback is attached, and it holds
## before anything in the process has created the std dispatcher.
##
## The last condition is the one these cases exist for. `std/asyncfutures`'
## `callSoon` runs its argument inline until `getGlobalDispatcher()` has
## installed `callSoonProc`, so on asyncdispatch and nginx a plain
## `addCallback` on a settled future calls back at once in a thread that has
## not yet touched the dispatcher, and on a later turn in one that has. The
## same code then behaves differently depending on whether something earlier
## (a `waitFor`, a server start) happened to create the dispatcher. Each
## native case therefore runs on a FRESH thread, whose dispatcher state is
## its own (both `callSoonProc` and the global dispatcher are thread-local),
## and checks first that no dispatcher exists there.
##
## `-d:asyncBackend=none` has no loop: nothing would ever run a deferred
## callback, so there `onComplete` calls back at once for a settled future,
## and `complete` / `fail` call back inline. The cases check that too.
##
## MOCK POLICY: no mocks. Every case runs on the backend of the build.
##
## Run in the backend matrix (`just test-async-matrix`, `just test-js`).

import std/unittest
import nim_everywhere

const hasLoop = defined(js) or asyncBackend != "none"
  ## Whether the backend of this build has an event loop to defer to.

const isStdDispatcher = not defined(js) and
  asyncBackend in ["", "asyncdispatch", "nginx"]
  ## The arms built on `std/asyncdispatch`, where `callSoon` depends on
  ## whether a dispatcher exists.

const freshThreads = not defined(js) and compileOption("threads")
  ## Native builds run each case on its own thread, so no case inherits a
  ## dispatcher created by an earlier one.

type Observed = object
  ## What a case saw. Plain data, so a case thread can write it and the test
  ## body can read it after joining.
  noDispatcherBefore: bool  # std dispatcher arms: none existed at the start
  ranAtAttach: bool         # the callback had run when the attaching call returned
  ranAtSettle: bool         # ... when `complete` / `fail` returned
  ranAfterDrain: bool       # ... after one drive of the loop
  value: int
  failedWith: bool

var observed: Observed

proc noDispatcherYet(): bool =
  ## True when this thread has no std dispatcher: `callSoon` would still run
  ## its argument inline. Only meaningful on the std dispatcher arms.
  when isStdDispatcher:
    getCallSoonProc().isNil
  else:
    true

proc settledValueCase() {.gcsafe.} =
  var o = Observed(noDispatcherBefore: noDispatcherYet())
  var seen = new(int)
  newCompletedFuture(42).onComplete(
    proc(v: int) = seen[] = v,
    proc(m: string) = seen[] = -1)
  o.ranAtAttach = seen[] != 0
  drainPlatformCallbacks()
  o.ranAfterDrain = seen[] != 0
  o.value = seen[]
  {.cast(gcsafe).}: observed = o

proc settledFailureCase() {.gcsafe.} =
  var o = Observed(noDispatcherBefore: noDispatcherYet())
  var failed = new(bool)
  newFailedFuture[int]("boom").onComplete(
    proc(v: int) = discard,
    proc(m: string) = failed[] = m == "boom")
  o.ranAtAttach = failed[]
  drainPlatformCallbacks()
  o.ranAfterDrain = failed[]
  o.failedWith = failed[]
  {.cast(gcsafe).}: observed = o

proc settledVoidCase() {.gcsafe.} =
  var o = Observed(noDispatcherBefore: noDispatcherYet())
  var done = new(bool)
  newCompletedFuture().onComplete(
    proc() = done[] = true,
    proc(m: string) = discard)
  o.ranAtAttach = done[]
  drainPlatformCallbacks()
  o.ranAfterDrain = done[]
  {.cast(gcsafe).}: observed = o

when not defined(js):
  proc settledLaterCase() {.gcsafe.} =
    ## A pending future, subscribed and then completed by the producer: the
    ## callback does not run inside `complete`.
    var o = Observed(noDispatcherBefore: noDispatcherYet())
    var seen = new(int)
    let fut = newFuture[int]("on-complete timing")
    fut.onComplete(
      proc(v: int) = seen[] = v,
      proc(m: string) = seen[] = -1)
    o.ranAtAttach = seen[] != 0
    fut.complete(7)
    o.ranAtSettle = seen[] != 0
    drainPlatformCallbacks()
    o.ranAfterDrain = seen[] != 0
    o.value = seen[]
    {.cast(gcsafe).}: observed = o

when isStdDispatcher:
  proc rawAddCallbackCase() {.gcsafe.} =
    ## The hazard itself: std's `addCallback` on a settled future, with no
    ## dispatcher yet, calls back at once. Shows the fresh-thread setup does
    ## reach the state the cases above are about.
    var o = Observed(noDispatcherBefore: noDispatcherYet())
    var ran = new(bool)
    let fut = newCompletedFuture(1)
    fut.addCallback(proc() = ran[] = true)
    o.ranAtAttach = ran[]
    {.cast(gcsafe).}: observed = o

proc runCase(body: proc() {.nimcall, gcsafe.}): Observed =
  ## Run `body` on a fresh thread where threads exist, inline otherwise.
  observed = Observed()
  when freshThreads:
    proc entry(body: proc() {.nimcall, gcsafe.}) {.thread.} = body()
    var th: Thread[proc() {.nimcall, gcsafe.}]
    createThread(th, entry, body)
    joinThread(th)
  else:
    body()
  observed

suite "onComplete timing":
  test "a settled future's success waits for the loop (inline on none)":
    let o = runCase(settledValueCase)
    check o.noDispatcherBefore
    when hasLoop:
      check not o.ranAtAttach
    else:
      check o.ranAtAttach
    check o.ranAfterDrain
    check o.value == 42

  test "a settled future's failure waits for the loop (inline on none)":
    let o = runCase(settledFailureCase)
    check o.noDispatcherBefore
    when hasLoop:
      check not o.ranAtAttach
    else:
      check o.ranAtAttach
    check o.ranAfterDrain
    check o.failedWith

  test "a settled void future waits for the loop (inline on none)":
    let o = runCase(settledVoidCase)
    check o.noDispatcherBefore
    when hasLoop:
      check not o.ranAtAttach
    else:
      check o.ranAtAttach
    check o.ranAfterDrain

  when not defined(js):
    test "a future completed after subscribing waits for the loop (inline on none)":
      let o = runCase(settledLaterCase)
      check o.noDispatcherBefore
      check not o.ranAtAttach
      when hasLoop:
        check not o.ranAtSettle
      else:
        check o.ranAtSettle
      check o.ranAfterDrain
      check o.value == 7

  when isStdDispatcher and freshThreads:
    test "control: std addCallback alone calls back at once with no dispatcher":
      let o = runCase(rawAddCallbackCase)
      check o.noDispatcherBefore
      check o.ranAtAttach

  test "callbacks on settled futures run in the order they were attached":
    # Every backend delivers them in attach order: the std dispatcher's and
    # chronos's run-soon queues and the JS arm's `pendingCallbacks` are FIFO,
    # and `none` calls back inline.
    let order = new(seq[string])
    newCompletedFuture(1).onComplete(
      proc(v: int) = order[].add("first"),
      proc(m: string) = order[].add("first:error"))
    newFailedFuture[int]("second").onComplete(
      proc(v: int) = order[].add("second:value"),
      proc(m: string) = order[].add(m))
    newCompletedFuture().onComplete(
      proc() = order[].add("third"),
      proc(m: string) = order[].add("third:error"))
    drainPlatformCallbacks()
    check order[] == @["first", "second", "third"]
