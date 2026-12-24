## Unit tests for violent mouse-shake takeover (AnyDesk co-op style >= 2 cycles),
## relative Raw Input delta detection, and remappable global hotkeys.

import std/[json, math, unittest]
import ../src/cu_server/[hotkeys, shake_detector]

proc feedLinearMove(d: var ShakeDetector, x0, y0, x1, y1: int32, t0, t1: int64, steps: int = 8): ShakeEvent =
  for i in 1 .. steps:
    let f = float64(i) / float64(steps)
    let x = int32(round(float64(x0) + float64(x1 - x0) * f))
    let y = int32(round(float64(y0) + float64(y1 - y0) * f))
    let t = t0 + int64(round(float64(t1 - t0) * f))
    let ev = d.feedSample(x, y, t)
    if ev.triggered:
      return ev

proc feedLinearDelta(d: var ShakeDetector, dxTotal, dyTotal: int32, t0, t1: int64, steps: int = 8): ShakeEvent =
  var sentX = 0'i32
  var sentY = 0'i32
  for i in 1 .. steps:
    let f = float64(i) / float64(steps)
    let targetX = int32(round(float64(dxTotal) * f))
    let targetY = int32(round(float64(dyTotal) * f))
    let t = t0 + int64(round(float64(t1 - t0) * f))
    let ev = d.feedDelta(targetX - sentX, targetY - sentY, t)
    sentX = targetX
    sentY = targetY
    if ev.triggered:
      return ev

suite "violent mouse-shake human takeover":
  test "violent 2-cycle left-right shake triggers immediately":
    var d = initShakeDetector(defaultShakeConfig())
    discard d.feedSample(500, 400, 1000)
    check not feedLinearMove(d, 500, 400, 680, 405, 1000, 1080).triggered
    check not feedLinearMove(d, 680, 405, 480, 398, 1080, 1160).triggered
    check not feedLinearMove(d, 480, 398, 670, 404, 1160, 1240).triggered
    let ev = feedLinearMove(d, 670, 404, 470, 400, 1240, 1320)
    check ev.triggered
    check ev.cycles >= 2
    check ev.peakVelocityPxPerSec >= 1500.0
    check ev.totalHorizontalPx >= 500

  test "relative Raw Input feedDelta triggers even when cursor is pinned at screen edge":
    var d = initShakeDetector(defaultShakeConfig())
    check not feedLinearDelta(d, 180, 4, 1000, 1080).triggered
    check not feedLinearDelta(d, -200, -5, 1080, 1160).triggered
    check not feedLinearDelta(d, 190, 3, 1160, 1240).triggered
    let ev = feedLinearDelta(d, -200, -2, 1240, 1320)
    check ev.triggered
    check ev.cycles >= 2
    check ev.totalHorizontalPx >= 500

  test "single cycle (left-right once) does NOT false-trigger":
    var d = initShakeDetector(defaultShakeConfig())
    discard d.feedSample(500, 400, 1000)
    check not feedLinearMove(d, 500, 400, 720, 400, 1000, 1090).triggered
    check not feedLinearMove(d, 720, 400, 480, 400, 1090, 1180).triggered

  test "slow left-right motion does NOT false-trigger":
    var d = initShakeDetector(defaultShakeConfig())
    discard d.feedSample(500, 400, 1000)
    check not feedLinearMove(d, 500, 400, 650, 400, 1000, 1450).triggered
    check not feedLinearMove(d, 650, 400, 500, 400, 1450, 1900).triggered
    check not feedLinearMove(d, 500, 400, 650, 400, 1900, 2350).triggered
    check not feedLinearMove(d, 650, 400, 500, 400, 2350, 2800).triggered

  test "violent vertical shake does NOT false-trigger":
    var d = initShakeDetector(defaultShakeConfig())
    discard d.feedSample(500, 400, 1000)
    check not feedLinearMove(d, 500, 400, 520, 620, 1000, 1080).triggered
    check not feedLinearMove(d, 520, 620, 495, 380, 1080, 1160).triggered
    check not feedLinearMove(d, 495, 380, 525, 630, 1160, 1240).triggered
    check not feedLinearMove(d, 525, 630, 490, 380, 1240, 1320).triggered

  test "3-cycle custom threshold requires 6 alternating swings":
    var cfg = defaultShakeConfig()
    cfg.minCycles = 3
    var d = initShakeDetector(cfg)
    discard d.feedSample(500, 400, 1000)
    check not feedLinearMove(d, 500, 400, 680, 400, 1000, 1070).triggered
    check not feedLinearMove(d, 680, 400, 490, 400, 1070, 1140).triggered
    check not feedLinearMove(d, 490, 400, 680, 400, 1140, 1210).triggered
    check not feedLinearMove(d, 680, 400, 490, 400, 1210, 1280).triggered
    check not feedLinearMove(d, 490, 400, 680, 400, 1280, 1350).triggered
    let ev = feedLinearMove(d, 680, 400, 490, 400, 1350, 1420)
    check ev.triggered
    check ev.cycles >= 3

  test "cooldown prevents immediate double trigger":
    var d = initShakeDetector(defaultShakeConfig())
    discard d.feedSample(500, 400, 1000)
    discard feedLinearMove(d, 500, 400, 700, 400, 1000, 1070)
    discard feedLinearMove(d, 700, 400, 480, 400, 1070, 1140)
    discard feedLinearMove(d, 480, 400, 700, 400, 1140, 1210)
    let ev1 = feedLinearMove(d, 700, 400, 480, 400, 1210, 1280)
    check ev1.triggered
    check not feedLinearMove(d, 480, 400, 700, 400, 1300, 1370).triggered
    check not feedLinearMove(d, 700, 400, 480, 400, 1370, 1440).triggered
    check not feedLinearMove(d, 480, 400, 700, 400, 1440, 1510).triggered
    check not feedLinearMove(d, 700, 400, 480, 400, 1510, 1580).triggered

  test "JSON roundtrip for ShakeConfig":
    let cfg = parseShakeConfigJson(%*{"enabled": true, "min_cycles": 3, "min_swing_px": 110, "max_window_ms": 900})
    check cfg.minCycles == 3
    check cfg.minSwingPx == 110
    check cfg.maxWindowMs == 900
    let j = cfg.toJson()
    check j["min_cycles"].getInt() == 3

suite "remappable global hotkeys":
  test "defaults bind Right Alt (ralt) to voice_ptt in hold mode":
    let defs = defaultHotkeyBindings()
    let idx = defs.findBinding("voice_ptt")
    check idx >= 0
    check defs[idx].vk == VkRMenu
    check defs[idx].spec == "ralt"
    check defs[idx].mode == hkmHold

  test "Right Alt standalone press/repeat/release and AltGr LCtrl suppression":
    var m = initHotkeyMatcher(defaultHotkeyBindings())
    let e0 = m.processKeyEvent(VkLControl, true, 1000)
    check e0.len == 0
    let e1 = m.processKeyEvent(VkRMenu, true, 1001)
    check e1.len == 1
    check e1[0].action == "voice_ptt"
    check e1[0].kind == hePressed

    let eRep = m.processKeyEvent(VkRMenu, true, 1300)
    check eRep.len == 0

    let eRel = m.processKeyEvent(VkRMenu, false, 1600)
    check eRel.len == 1
    check eRel[0].action == "voice_ptt"
    check eRel[0].kind == heReleased
    discard m.processKeyEvent(VkLControl, false, 1601)

  test "deliberate LCtrl + RAlt (> 20ms apart) does not misfire plain ralt":
    var m = initHotkeyMatcher(defaultHotkeyBindings())
    discard m.processKeyEvent(VkLControl, true, 2000)
    let e1 = m.processKeyEvent(VkRMenu, true, 2050)
    check e1.len == 0

  test "chords ralt+m and ctrl+alt+shift+esc fire cleanly":
    var m = initHotkeyMatcher(defaultHotkeyBindings())
    discard m.processKeyEvent(VkRMenu, true, 3000)
    let evCycle = m.processKeyEvent(int32('M'), true, 3020)
    check evCycle.len == 1
    check evCycle[0].action == "model_cycle"
    check evCycle[0].kind == heTriggered
    discard m.processKeyEvent(int32('M'), false, 3050)
    discard m.processKeyEvent(VkRMenu, false, 3060)

    discard m.processKeyEvent(VkLControl, true, 4000)
    discard m.processKeyEvent(VkLMenu, true, 4010)
    discard m.processKeyEvent(VkLShift, true, 4020)
    let evKill = m.processKeyEvent(VkEscape, true, 4030)
    check evKill.len == 1
    check evKill[0].action == "failsafe_trip"
    check evKill[0].kind == heTriggered

  test "live remapping via JSON and CLI assignment with toggle mode":
    let b = parseHotkeyAssignment("voice_ptt=f13:toggle")
    check b.action == "voice_ptt"
    check b.vk == VkF1 + 12
    check b.mode == hkmToggle

    var m = initHotkeyMatcher(@[b])
    let onEv = m.processKeyEvent(b.vk, true, 5000)
    check onEv.len == 1 and onEv[0].kind == heToggledOn
    discard m.processKeyEvent(b.vk, false, 5050)
    let offEv = m.processKeyEvent(b.vk, true, 5200)
    check offEv.len == 1 and offEv[0].kind == heToggledOff

    let merged = parseHotkeyConfigJson(%*{
      "voice_ptt": {"spec": "rctrl", "mode": "hold", "enabled": true},
      "failsafe_trip": "ctrl+shift+pause"
    })
    check merged[merged.findBinding("voice_ptt")].vk == VkRControl
    check merged[merged.findBinding("failsafe_trip")].vk == VkPause
