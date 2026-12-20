## Tests for key/chord parsing, virtual-screen coord normalization, clipboard round-trip (restores prior text),
## and visible window discovery.

import std/[options, unittest]
import winim/lean
import nim_wincap/types as wctypes
import ../src/cu_server/[input, windows]

suite "computer-use-nim input & windows":
  test "key names and chords resolve cleanly":
    let chord = parseKeyChord("ctrl+shift+s")
    check chord.len == 3
    check resolveKeyName("enter") == 0x0D
    check resolveKeyName("f5") == 0x74
    var caught = false
    try:
      discard resolveKeyName("not_a_real_key_xyz")
    except ValueError:
      caught = true
    check caught

  test "toAbsVirtualCoord handles negative dual-monitor coordinates":
    let v = wctypes.Rect(left: -1920, top: -135, right: 3840, bottom: 2160)
    let (ax0, ay0) = toAbsVirtualCoord(-1920, -135, v)
    check ax0 == 0 and ay0 == 0
    let (ax1, ay1) = toAbsVirtualCoord(3839, 2159, v)
    check ax1 == 65535 and ay1 == 65535

  test "clipboard round-trips Unicode and restores previous text":
    let prev = clipboardGetText()
    defer:
      try: clipboardSetText(prev)
      except OSError: discard
    let sample = "nim-cu clipboard test 🚀 Café"
    clipboardSetText(sample)
    check clipboardGetText() == sample

  test "listVisibleWindows returns non-empty list with valid metadata":
    let wins = listVisibleWindows()
    check wins.len > 0
    check wins[0].hwnd != 0
    check wins[0].pid > 0

  test "getMonitorsPhysical finds primary monitor":
    let mons = getMonitorsPhysical()
    check mons.len >= 1
    let prim = getMonitorByIndex(0)
    check prim.isSome
    check prim.get().rect.width > 0
    check prim.get().rect.height > 0

  test "ensureForegroundDetailed handles invalid hwnd cleanly":
    let bad = ensureForegroundDetailed(cast[HWND](0))
    check not bad.focused
    check bad.strategy == "invalid_hwnd"
