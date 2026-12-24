## Pure-Nim remappable global hotkey parser, registry, and zero-allocation event matcher.
## Supports standalone modifier keys like Right Alt (`ralt`, VK_RMENU = 0xA5),
## arbitrary key chords (`ctrl+alt+shift+esc`, `ralt+m`, `rctrl+space`, `f13`..`f24`),
## AltGr synthetic LCtrl suppression on international layouts, and Hold/Toggle/Trigger modes.

import std/[json, os, strutils]

const
  VkBack* = 0x08'i32
  VkTab* = 0x09'i32
  VkReturn* = 0x0D'i32
  VkShift* = 0x10'i32
  VkControl* = 0x11'i32
  VkMenu* = 0x12'i32
  VkPause* = 0x13'i32
  VkCapital* = 0x14'i32
  VkEscape* = 0x1B'i32
  VkSpace* = 0x20'i32
  VkPrior* = 0x21'i32
  VkNext* = 0x22'i32
  VkEnd* = 0x23'i32
  VkHome* = 0x24'i32
  VkLeft* = 0x25'i32
  VkUp* = 0x26'i32
  VkRight* = 0x27'i32
  VkDown* = 0x28'i32
  VkSnapshot* = 0x2C'i32
  VkInsert* = 0x2D'i32
  VkDelete* = 0x2E'i32
  VkLWin* = 0x5B'i32
  VkRWin* = 0x5C'i32
  VkF1* = 0x70'i32
  VkF24* = 0x87'i32
  VkScroll* = 0x91'i32
  VkLShift* = 0xA0'i32
  VkRShift* = 0xA1'i32
  VkLControl* = 0xA2'i32
  VkRControl* = 0xA3'i32
  VkLMenu* = 0xA4'i32
  VkRMenu* = 0xA5'i32
  VkOem1* = 0xBA'i32
  VkOemPlus* = 0xBB'i32
  VkOemComma* = 0xBC'i32
  VkOemMinus* = 0xBD'i32
  VkOemPeriod* = 0xBE'i32
  VkOem2* = 0xBF'i32
  VkOem3* = 0xC0'i32
  VkOem4* = 0xDB'i32
  VkOem5* = 0xDC'i32
  VkOem6* = 0xDD'i32
  VkOem7* = 0xDE'i32

type
  HotkeyMod* = enum
    hmCtrl
    hmAlt
    hmShift
    hmWin
    hmLCtrl
    hmRCtrl
    hmLAlt
    hmRAlt
    hmLShift
    hmRShift
    hmLWin
    hmRWin

  HotkeyMode* = enum
    hkmTrigger = "trigger"
    hkmHold = "hold"
    hkmToggle = "toggle"

  HotkeyBinding* = object
    action*: string
    spec*: string
    vk*: int32
    modifiers*: set[HotkeyMod]
    mode*: HotkeyMode
    enabled*: bool

  HotkeyEventKind* = enum
    heTriggered = "triggered"
    hePressed = "pressed"
    heReleased = "released"
    heToggledOn = "toggled_on"
    heToggledOff = "toggled_off"

  HotkeyEvent* = object
    action*: string
    spec*: string
    kind*: HotkeyEventKind
    timestampMs*: int64

  ModifierState* = object
    lCtrl*, rCtrl*: bool
    lAlt*, rAlt*: bool
    lShift*, rShift*: bool
    lWin*, rWin*: bool
    lastLCtrlDownMs*: int64
    altGrLCtrlSuppressed*: bool

  HotkeyMatcher* = object
    bindings*: seq[HotkeyBinding]
    mods*: ModifierState
    pressedKeys: array[256, bool]
    activeHold: seq[bool]
    toggleState: seq[bool]

proc tokenToMod*(tok: string): tuple[isMod: bool, m: HotkeyMod, vk: int32] {.gcsafe, raises: [].} =
  case tok
  of "ctrl", "control": (true, hmCtrl, VkLControl)
  of "lctrl", "leftctrl", "left_ctrl": (true, hmLCtrl, VkLControl)
  of "rctrl", "rightctrl", "right_ctrl": (true, hmRCtrl, VkRControl)
  of "alt", "menu": (true, hmAlt, VkLMenu)
  of "lalt", "leftalt", "left_alt": (true, hmLAlt, VkLMenu)
  of "ralt", "rightalt", "right_alt", "altgr": (true, hmRAlt, VkRMenu)
  of "shift": (true, hmShift, VkLShift)
  of "lshift", "leftshift", "left_shift": (true, hmLShift, VkLShift)
  of "rshift", "rightshift", "right_shift": (true, hmRShift, VkRShift)
  of "win", "super", "meta": (true, hmWin, VkLWin)
  of "lwin", "leftwin", "left_win": (true, hmLWin, VkLWin)
  of "rwin", "rightwin", "right_win": (true, hmRWin, VkRWin)
  else: (false, hmCtrl, 0'i32)

proc resolveHotkeyVk*(token: string): int32 {.gcsafe.} =
  let t = token.strip().toLowerAscii()
  if t.len == 0:
    raise newException(ValueError, "Empty key token in hotkey spec.")

  let modInfo = tokenToMod(t)
  if modInfo.isMod:
    return modInfo.vk

  case t
  of "esc", "escape": return VkEscape
  of "space", "spacebar": return VkSpace
  of "enter", "return": return VkReturn
  of "tab": return VkTab
  of "backspace", "bs": return VkBack
  of "pause", "break": return VkPause
  of "capslock", "caps": return VkCapital
  of "scrolllock", "scroll": return VkScroll
  of "printscreen", "prtsc": return VkSnapshot
  of "insert", "ins": return VkInsert
  of "delete", "del": return VkDelete
  of "home": return VkHome
  of "end": return VkEnd
  of "pageup", "pgup": return VkPrior
  of "pagedown", "pgdn": return VkNext
  of "left": return VkLeft
  of "up": return VkUp
  of "right": return VkRight
  of "down": return VkDown
  of "grave", "backtick", "`", "~": return VkOem3
  of "minus", "-": return VkOemMinus
  of "equal", "equals", "=": return VkOemPlus
  of "bracketleft", "[": return VkOem4
  of "bracketright", "]": return VkOem6
  of "backslash", "\\": return VkOem5
  of "semicolon", ";": return VkOem1
  of "apostrophe", "'": return VkOem7
  of "comma", ",": return VkOemComma
  of "period", ".": return VkOemPeriod
  of "slash", "/": return VkOem2
  else: discard

  if t.len >= 2 and t[0] == 'f':
    var allDigits = true
    for i in 1 ..< t.len:
      if t[i] notin {'0'..'9'}:
        allDigits = false
        break
    if allDigits:
      let n = parseInt(t[1 .. ^1])
      if n >= 1 and n <= 24:
        return VkF1 + int32(n - 1)

  if t.len == 1:
    let ch = t[0]
    if ch in {'a'..'z'}:
      return int32(ord(ch.toUpperAscii()))
    if ch in {'0'..'9'}:
      return int32(ord(ch))

  raise newException(ValueError, "Unknown hotkey token: '" & token & "'")

proc parseHotkeyMode*(s: string): HotkeyMode {.gcsafe.} =
  case s.strip().toLowerAscii()
  of "hold", "ptt", "push_to_talk": hkmHold
  of "toggle": hkmToggle
  of "trigger", "press", "": hkmTrigger
  else: raise newException(ValueError, "Unknown hotkey mode: '" & s & "' (expected trigger, hold, or toggle)")

proc parseHotkeyBinding*(action, spec: string, mode: HotkeyMode = hkmTrigger,
                         enabled: bool = true): HotkeyBinding {.gcsafe.} =
  let cleanAction = action.strip().toLowerAscii()
  if cleanAction.len == 0:
    raise newException(ValueError, "Hotkey action name cannot be empty.")
  let cleanSpec = spec.strip().toLowerAscii()
  if cleanSpec.len == 0 or cleanSpec == "none" or cleanSpec == "disabled":
    return HotkeyBinding(action: cleanAction, spec: "none", vk: 0, modifiers: {}, mode: mode, enabled: false)

  var parts: seq[string] = @[]
  for raw in cleanSpec.split('+'):
    let p = raw.strip()
    if p.len > 0:
      parts.add(p)
  if parts.len == 0:
    raise newException(ValueError, "Empty hotkey spec for action '" & cleanAction & "'.")

  var mods: set[HotkeyMod] = {}
  for i in 0 ..< (parts.len - 1):
    let mi = tokenToMod(parts[i])
    if not mi.isMod:
      raise newException(ValueError, "Invalid modifier '" & parts[i] & "' in hotkey spec '" & spec & "'.")
    mods.incl(mi.m)

  let triggerVk = resolveHotkeyVk(parts[^1])
  HotkeyBinding(
    action: cleanAction,
    spec: parts.join("+"),
    vk: triggerVk,
    modifiers: mods,
    mode: mode,
    enabled: enabled
  )

proc defaultHotkeyBindings*(): seq[HotkeyBinding] {.gcsafe.} =
  @[
    parseHotkeyBinding("voice_ptt", "ralt", mode = hkmHold, enabled = true),
    parseHotkeyBinding("failsafe_trip", "ctrl+alt+shift+esc", mode = hkmTrigger, enabled = true),
    parseHotkeyBinding("voice_interrupt", "ralt+esc", mode = hkmTrigger, enabled = true),
    parseHotkeyBinding("model_cycle", "ralt+m", mode = hkmTrigger, enabled = true)
  ]

proc upsertBinding*(bindings: var seq[HotkeyBinding], b: HotkeyBinding) {.gcsafe.} =
  for i in 0 ..< bindings.len:
    if bindings[i].action == b.action:
      bindings[i] = b
      return
  bindings.add(b)

proc findBinding*(bindings: openArray[HotkeyBinding], action: string): int {.gcsafe, raises: [].} =
  let needle = action.toLowerAscii()
  for i in 0 ..< bindings.len:
    if bindings[i].action == needle:
      return i
  -1

proc parseHotkeyAssignment*(assignment: string): HotkeyBinding {.gcsafe.} =
  let eqIdx = assignment.find('=')
  if eqIdx <= 0:
    raise newException(ValueError, "Expected hotkey assignment 'action=spec' (got '" & assignment & "').")
  let act = assignment[0 ..< eqIdx].strip().toLowerAscii()
  let rhs = assignment[eqIdx + 1 .. ^1].strip()
  let colonIdx = rhs.find(':')
  var spec = rhs
  var mode = if act == "voice_ptt": hkmHold else: hkmTrigger
  if colonIdx >= 0:
    spec = rhs[0 ..< colonIdx].strip()
    mode = parseHotkeyMode(rhs[colonIdx + 1 .. ^1])
  parseHotkeyBinding(act, spec, mode = mode)

proc toJson*(b: HotkeyBinding): JsonNode {.gcsafe.} =
  %*{
    "action": b.action,
    "spec": b.spec,
    "vk": b.vk,
    "mode": $b.mode,
    "enabled": b.enabled
  }

proc toJson*(bindings: openArray[HotkeyBinding]): JsonNode {.gcsafe.} =
  result = newJArray()
  for b in bindings:
    result.add(b.toJson())

proc parseHotkeyConfigJson*(node: JsonNode, base: seq[HotkeyBinding] = defaultHotkeyBindings()): seq[HotkeyBinding] {.gcsafe.} =
  result = base
  if node == nil:
    return
  case node.kind
  of JObject:
    for k, v in node.pairs:
      let defaultMode = if k.toLowerAscii() == "voice_ptt": hkmHold else: hkmTrigger
      if v.kind == JString:
        result.upsertBinding(parseHotkeyBinding(k, v.getStr(), mode = defaultMode))
      elif v.kind == JObject:
        let spec = if v.hasKey("spec") and v["spec"].kind == JString: v["spec"].getStr() else: ""
        let mode = if v.hasKey("mode") and v["mode"].kind == JString: parseHotkeyMode(v["mode"].getStr()) else: defaultMode
        let en = if v.hasKey("enabled") and v["enabled"].kind == JBool: v["enabled"].getBool() else: true
        result.upsertBinding(parseHotkeyBinding(k, spec, mode = mode, enabled = en))
  of JArray:
    for item in node:
      if item.kind != JObject or not item.hasKey("action") or item["action"].kind != JString:
        raise newException(ValueError, "Each hotkey entry must be an object with an 'action' string.")
      let act = item["action"].getStr()
      let defaultMode = if act.toLowerAscii() == "voice_ptt": hkmHold else: hkmTrigger
      let spec = if item.hasKey("spec") and item["spec"].kind == JString: item["spec"].getStr() else: "none"
      let mode = if item.hasKey("mode") and item["mode"].kind == JString: parseHotkeyMode(item["mode"].getStr()) else: defaultMode
      let en = if item.hasKey("enabled") and item["enabled"].kind == JBool: item["enabled"].getBool() else: true
      result.upsertBinding(parseHotkeyBinding(act, spec, mode = mode, enabled = en))
  else:
    raise newException(ValueError, "Hotkey config JSON must be an object or array.")

proc loadHotkeyConfigFile*(path: string, base: seq[HotkeyBinding] = defaultHotkeyBindings()): seq[HotkeyBinding] {.gcsafe.} =
  if not fileExists(path):
    raise newException(ValueError, "Hotkey config file not found: " & path)
  parseHotkeyConfigJson(parseFile(path), base)

# ---------------------------------------------------------------------------
# Stateful Event Matcher
# ---------------------------------------------------------------------------

proc initHotkeyMatcher*(bindings: seq[HotkeyBinding] = defaultHotkeyBindings()): HotkeyMatcher {.gcsafe.} =
  HotkeyMatcher(
    bindings: bindings,
    activeHold: newSeq[bool](bindings.len),
    toggleState: newSeq[bool](bindings.len)
  )

proc setBindings*(m: var HotkeyMatcher, bindings: seq[HotkeyBinding]) {.gcsafe.} =
  m.bindings = bindings
  m.activeHold = newSeq[bool](bindings.len)
  m.toggleState = newSeq[bool](bindings.len)

proc updateModState(m: var HotkeyMatcher, vk: int32, isDown: bool, timestampMs: int64) {.inline, gcsafe, raises: [].} =
  case vk
  of VkLControl:
    if isDown:
      m.mods.lCtrl = true
      m.mods.lastLCtrlDownMs = timestampMs
      m.mods.altGrLCtrlSuppressed = false
    else:
      m.mods.lCtrl = false
      m.mods.altGrLCtrlSuppressed = false
  of VkRControl: m.mods.rCtrl = isDown
  of VkControl: m.mods.lCtrl = isDown
  of VkLMenu: m.mods.lAlt = isDown
  of VkRMenu:
    if isDown:
      if m.mods.lCtrl and (timestampMs - m.mods.lastLCtrlDownMs) <= 5'i64:
        m.mods.altGrLCtrlSuppressed = true
      m.mods.rAlt = true
    else:
      m.mods.rAlt = false
      if m.mods.altGrLCtrlSuppressed:
        m.mods.lCtrl = false
        m.mods.altGrLCtrlSuppressed = false
  of VkMenu: m.mods.lAlt = isDown
  of VkLShift: m.mods.lShift = isDown
  of VkRShift: m.mods.rShift = isDown
  of VkShift: m.mods.lShift = isDown
  of VkLWin: m.mods.lWin = isDown
  of VkRWin: m.mods.rWin = isDown
  else: discard

proc modifiersMatch(ms: ModifierState, req: set[HotkeyMod], triggerVk: int32): bool {.inline, gcsafe, raises: [].} =
  let effLCtrl = ms.lCtrl and not ms.altGrLCtrlSuppressed
  let anyCtrl = effLCtrl or ms.rCtrl
  let anyAlt = ms.lAlt or ms.rAlt
  let anyShift = ms.lShift or ms.rShift
  let anyWin = ms.lWin or ms.rWin

  for rm in req:
    case rm
    of hmCtrl:
      if not anyCtrl: return false
    of hmAlt:
      if not anyAlt: return false
    of hmShift:
      if not anyShift: return false
    of hmWin:
      if not anyWin: return false
    of hmLCtrl:
      if not effLCtrl: return false
    of hmRCtrl:
      if not ms.rCtrl: return false
    of hmLAlt:
      if not ms.lAlt: return false
    of hmRAlt:
      if not ms.rAlt: return false
    of hmLShift:
      if not ms.lShift: return false
    of hmRShift:
      if not ms.rShift: return false
    of hmLWin:
      if not ms.lWin: return false
    of hmRWin:
      if not ms.rWin: return false

  let allowLCtrl = hmCtrl in req or hmLCtrl in req or triggerVk == VkLControl
  let allowRCtrl = hmCtrl in req or hmRCtrl in req or triggerVk == VkRControl
  let allowLAlt = hmAlt in req or hmLAlt in req or triggerVk == VkLMenu
  let allowRAlt = hmAlt in req or hmRAlt in req or triggerVk == VkRMenu
  let allowLShift = hmShift in req or hmLShift in req or triggerVk == VkLShift
  let allowRShift = hmShift in req or hmRShift in req or triggerVk == VkRShift
  let allowLWin = hmWin in req or hmLWin in req or triggerVk == VkLWin
  let allowRWin = hmWin in req or hmRWin in req or triggerVk == VkRWin

  if effLCtrl and not allowLCtrl: return false
  if ms.rCtrl and not allowRCtrl: return false
  if ms.lAlt and not allowLAlt: return false
  if ms.rAlt and not allowRAlt: return false
  if ms.lShift and not allowLShift: return false
  if ms.rShift and not allowRShift: return false
  if ms.lWin and not allowLWin: return false
  if ms.rWin and not allowRWin: return false
  true

proc processKeyEvent*(m: var HotkeyMatcher, vk: int32, isDown: bool,
                      timestampMs: int64): seq[HotkeyEvent] {.gcsafe.} =
  if vk < 0 or vk >= 256:
    return @[]

  let wasDown = m.pressedKeys[vk]
  m.pressedKeys[vk] = isDown
  m.updateModState(vk, isDown, timestampMs)

  if isDown:
    if wasDown:
      return @[]
    for i in 0 ..< m.bindings.len:
      let b = m.bindings[i]
      if not b.enabled or b.vk != vk:
        continue
      if modifiersMatch(m.mods, b.modifiers, b.vk):
        case b.mode
        of hkmTrigger:
          result.add(HotkeyEvent(action: b.action, spec: b.spec, kind: heTriggered, timestampMs: timestampMs))
        of hkmHold:
          if not m.activeHold[i]:
            m.activeHold[i] = true
            result.add(HotkeyEvent(action: b.action, spec: b.spec, kind: hePressed, timestampMs: timestampMs))
        of hkmToggle:
          m.toggleState[i] = not m.toggleState[i]
          let kind = if m.toggleState[i]: heToggledOn else: heToggledOff
          result.add(HotkeyEvent(action: b.action, spec: b.spec, kind: kind, timestampMs: timestampMs))
  else:
    for i in 0 ..< m.bindings.len:
      if not m.activeHold[i]:
        continue
      let b = m.bindings[i]
      if b.vk == vk or not modifiersMatch(m.mods, b.modifiers, b.vk):
        m.activeHold[i] = false
        result.add(HotkeyEvent(action: b.action, spec: b.spec, kind: heReleased, timestampMs: timestampMs))
