## Unit tests for failsafe trip/reset, corner detection, and cancel hook.

import std/unittest
import ../src/cu_server/failsafe

var gCancelCalls = 0
proc onCancelHook() {.gcsafe, raises: [].} =
  inc gCancelCalls

suite "computer-use-nim failsafe":
  test "corner bounds check":
    check isCornerPosition(0, 0)
    check isCornerPosition(2, 1)
    check not isCornerPosition(100, 100)
    check not isCornerPosition(0, 10)
    # Virtual desktop with secondary monitor to the left (virtualLeft = -1920, virtualTop = 0)
    check isCornerPosition(-1920, 0, virtualLeft = -1920, virtualTop = 0)
    check isCornerPosition(-1918, 2, virtualLeft = -1920, virtualTop = 0)
    check not isCornerPosition(0, 0, virtualLeft = -1920, virtualTop = 0)

  test "trip invokes cancel hook and reset clears state":
    gCancelCalls = 0
    let fs = newFailsafe(startHotkeyThread = false, cornerEnabled = false, onTrip = onCancelHook)
    defer: fs.close()
    check not fs.isTripped
    fs.checkAndGuard()

    fs.trip()
    check fs.isTripped
    check gCancelCalls == 1

    var caught = false
    try:
      fs.checkAndGuard()
    except CatchableError:
      caught = true
    check caught

    fs.reset()
    check not fs.isTripped
    fs.checkAndGuard()
