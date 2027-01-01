## Cancelling a real timer on JS leaves no timer behind in the runtime.
##
## The callback of a cancelled timer never runs on any backend. On JS the
## timer itself must go too: a page that closes would otherwise keep it, and
## everything its callback holds, until it is due. The cases ask Node how many
## timers it has pending (`process.getActiveResourcesInfo`), before and after.
##
## MOCK POLICY: no mocks. Every case runs on the real `setTimeout`.
##
## JS only, run under Node (`just test-js`).

when not defined(js):
  {.error: "test_js_timer_cancel runs on the JS backend only".}

import std/unittest
import nim_everywhere

proc pendingTimers(): int {.importjs: "process.getActiveResourcesInfo().filter(r => r === 'Timeout').length@".}

const farAway = 3_000
  ## Never reached when cancelling works. Short, so that a failing run ends.

suite "cancelling a real timer on JS":
  test "a cancelled one-shot timer is gone from the runtime":
    let before = pendingTimers()
    var fired = 0
    let handle = scheduleAt(farAway, proc() = inc fired)
    check pendingTimers() == before + 1
    cancelTimer(handle)
    check pendingTimers() == before
    cancelTimer(handle)
    check pendingTimers() == before
    check fired == 0

  test "a cancelled periodic timer is gone from the runtime":
    let before = pendingTimers()
    let handle = scheduleEvery(farAway, proc() = discard)
    check pendingTimers() == before + 1
    cancelTimer(handle)
    check pendingTimers() == before

  test "only the cancelled timer is taken away":
    let before = pendingTimers()
    let first = scheduleAt(farAway, proc() = discard)
    let second = scheduleAt(farAway, proc() = discard)
    cancelTimer(first)
    check pendingTimers() == before + 1
    cancelTimer(second)
    check pendingTimers() == before
