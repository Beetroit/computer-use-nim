## Windows synthetic stylus / pen input injection (PT_PEN with pressure 0..1024 and tilt -90..90).
## Dynamically loads CreateSyntheticPointerDevice / InjectSyntheticPointerInput / DestroySyntheticPointerDevice
## from user32.dll (Windows 10 1809+) with compile-time ABI size guards.

import std/[monotimes, os, times]
import winim/lean
import winim/inc/[winuser, mmsystem]

const
  PtPen* = 3'u32
  PointerFeedbackDefault = 1'u32
  PointerFlagInRange = 0x00000002'u32
  PointerFlagInContact = 0x00000004'u32
  PointerFlagPrimary = 0x00002000'u32
  PointerFlagDown = 0x00010000'u32
  PointerFlagUpdate = 0x00020000'u32
  PointerFlagUp = 0x00040000'u32
  PenMaskPressure = 0x00000001'u32
  PenMaskTiltX = 0x00000004'u32
  PenMaskTiltY = 0x00000008'u32

type
  HSYNTHETICPOINTERDEVICE = HANDLE

  WinPointerInfo {.packed.} = object
    pointerType: uint32
    pointerId: uint32
    frameId: uint32
    pointerFlags: uint32
    sourceDevice: HANDLE
    hwndTarget: HWND
    ptPixelLocation: windef.POINT
    ptHimetricLocation: windef.POINT
    ptPixelLocationRaw: windef.POINT
    ptHimetricLocationRaw: windef.POINT
    dwTime: DWORD
    historyCount: uint32
    inputData: int32
    dwKeyStates: DWORD
    performanceCount: uint64
    buttonChangeType: int32
    padEnd: uint32

  WinPointerPenInfo {.packed.} = object
    pointerInfo: WinPointerInfo
    penFlags: uint32
    penMask: uint32
    pressure: uint32
    rotation: uint32
    tiltX: int32
    tiltY: int32

  WinPointerTypeInfo {.packed.} = object
    pointerType: uint32
    pad0: uint32
    penInfo: WinPointerPenInfo
    tailPad: array[16, uint8] # Union size matches POINTER_TOUCH_INFO (144 bytes on x64)

static:
  doAssert sizeof(WinPointerInfo) == 96, "WinPointerInfo ABI mismatch: " & $sizeof(WinPointerInfo)
  doAssert sizeof(WinPointerPenInfo) == 120, "WinPointerPenInfo ABI mismatch: " & $sizeof(WinPointerPenInfo)
  doAssert sizeof(WinPointerTypeInfo) == 144, "WinPointerTypeInfo ABI mismatch: " & $sizeof(WinPointerTypeInfo)

type
  CreateSyntheticPointerDeviceFn = proc(pointerType: uint32, maxCount: uint32, mode: uint32): HSYNTHETICPOINTERDEVICE {.stdcall.}
  InjectSyntheticPointerInputFn = proc(device: HSYNTHETICPOINTERDEVICE, pointerInfo: ptr WinPointerTypeInfo, count: uint32): WINBOOL {.stdcall.}
  DestroySyntheticPointerDeviceFn = proc(device: HSYNTHETICPOINTERDEVICE) {.stdcall.}

  PenApi = object
    loaded: bool
    createFn: CreateSyntheticPointerDeviceFn
    injectFn: InjectSyntheticPointerInputFn
    destroyFn: DestroySyntheticPointerDeviceFn

  PenSample* = object
    x*: int32
    y*: int32
    pressure*: int32   ## 0..1024
    tiltX*: int32      ## -90..90
    tiltY*: int32      ## -90..90

  PenStrokeResult* = object
    ok*: bool
    pointsSent*: int
    elapsedMs*: int
    errorCode*: int32
    errorMsg*: string

var
  gPenApi: PenApi
  gPooledPenDev: HSYNTHETICPOINTERDEVICE = 0

proc closePenDevice*() {.gcsafe.} =
  {.gcsafe.}:
    if gPooledPenDev != 0 and gPenApi.destroyFn != nil:
      gPenApi.destroyFn(gPooledPenDev)
      gPooledPenDev = 0

proc acquirePenDevice(): tuple[dev: HSYNTHETICPOINTERDEVICE, err: int32] {.gcsafe.} =
  {.gcsafe.}:
    if gPooledPenDev != 0:
      return (gPooledPenDev, 0'i32)
    let d = gPenApi.createFn(PtPen, 1'u32, PointerFeedbackDefault)
    if d == 0:
      return (0, int32(GetLastError()))
    gPooledPenDev = d
    (d, 0'i32)

proc ensurePenApi(): bool {.gcsafe.} =
  {.gcsafe.}:
    if gPenApi.loaded:
      return gPenApi.createFn != nil and gPenApi.injectFn != nil and gPenApi.destroyFn != nil
    gPenApi.loaded = true
    let u32 = GetModuleHandleW("user32.dll")
    if u32 != 0:
      gPenApi.createFn = cast[CreateSyntheticPointerDeviceFn](GetProcAddress(u32, "CreateSyntheticPointerDevice"))
      gPenApi.injectFn = cast[InjectSyntheticPointerInputFn](GetProcAddress(u32, "InjectSyntheticPointerInput"))
      gPenApi.destroyFn = cast[DestroySyntheticPointerDeviceFn](GetProcAddress(u32, "DestroySyntheticPointerDevice"))
    gPenApi.createFn != nil and gPenApi.injectFn != nil and gPenApi.destroyFn != nil

proc isPenInjectionAvailable*(): bool {.gcsafe.} =
  ensurePenApi()

proc makePenPacket(x, y: int32, pressure, tiltX, tiltY: int32, flags: uint32): WinPointerTypeInfo =
  result.pointerType = PtPen
  result.penInfo.pointerInfo.pointerType = PtPen
  result.penInfo.pointerInfo.pointerId = 0'u32
  result.penInfo.pointerInfo.pointerFlags = flags
  result.penInfo.pointerInfo.ptPixelLocation = windef.POINT(x: LONG(x), y: LONG(y))
  result.penInfo.penMask = PenMaskPressure or PenMaskTiltX or PenMaskTiltY
  result.penInfo.pressure = uint32(clamp(pressure, 0, 1024))
  result.penInfo.tiltX = clamp(tiltX, -90, 90)
  result.penInfo.tiltY = clamp(tiltY, -90, 90)

proc injectPenStroke*(samples: openArray[PenSample], scheduleMs: openArray[float64] = [],
                      cancelCheck: proc(): bool {.gcsafe.} = nil): PenStrokeResult =
  ## Inject a single continuous PT_PEN stroke with pressure and tilt.
  if samples.len == 0:
    return PenStrokeResult(ok: true, pointsSent: 0)
  if not ensurePenApi():
    return PenStrokeResult(ok: false, errorMsg: "Synthetic pointer injection API not available on this Windows version.")

  let (dev, createErr) = acquirePenDevice()
  if dev == 0:
    return PenStrokeResult(ok: false, errorCode: createErr, errorMsg: "CreateSyntheticPointerDevice failed (error " & $createErr & ").")

  discard timeBeginPeriod(1)
  defer: discard timeEndPeriod(1)

  let t0 = getMonoTime()
  var sent = 0

  proc sendPkt(pkt: var WinPointerTypeInfo): bool =
    var ok: WINBOOL = 0
    {.gcsafe.}:
      ok = gPenApi.injectFn(dev, addr pkt, 1'u32)
    if ok == 0:
      let err = int32(GetLastError())
      result = false
      if err != 0:
        raise newException(OSError, "InjectSyntheticPointerInput failed (error " & $err & ")")
    return true

  var inContact = false
  var lastSample = samples[0]

  try:
    # Hover at start point
    var hover = makePenPacket(samples[0].x, samples[0].y, 0, samples[0].tiltX, samples[0].tiltY,
                              PointerFlagInRange or PointerFlagUpdate or PointerFlagPrimary)
    discard sendPkt(hover)
    sleep(8)

    # Contact down
    var down = makePenPacket(samples[0].x, samples[0].y, max(1'i32, samples[0].pressure), samples[0].tiltX, samples[0].tiltY,
                             PointerFlagInRange or PointerFlagInContact or PointerFlagDown or PointerFlagPrimary)
    discard sendPkt(down)
    inContact = true
    inc sent

    let useSched = scheduleMs.len == samples.len
    for i in 1 ..< samples.len:
      if cancelCheck != nil and cancelCheck():
        var upCancel = makePenPacket(lastSample.x, lastSample.y, 0, lastSample.tiltX, lastSample.tiltY,
                                     PointerFlagInRange or PointerFlagUp or PointerFlagPrimary)
        discard sendPkt(upCancel)
        inContact = false
        return PenStrokeResult(ok: false, pointsSent: sent,
                               elapsedMs: int((getMonoTime() - t0).inMilliseconds),
                               errorMsg: "cancelled")
      if useSched:
        let targetMs = scheduleMs[i]
        while true:
          if cancelCheck != nil and cancelCheck():
            var upCancel = makePenPacket(lastSample.x, lastSample.y, 0, lastSample.tiltX, lastSample.tiltY,
                                         PointerFlagInRange or PointerFlagUp or PointerFlagPrimary)
            discard sendPkt(upCancel)
            inContact = false
            return PenStrokeResult(ok: false, pointsSent: sent,
                                   elapsedMs: int((getMonoTime() - t0).inMilliseconds),
                                   errorMsg: "cancelled")
          let elapsed = float64((getMonoTime() - t0).inMicroseconds) / 1000.0
          let waitMs = targetMs - elapsed
          if waitMs < 1.5:
            break
          sleep(min(10, int(waitMs)))
      else:
        sleep(2)
      let s = samples[i]
      lastSample = s
      var upd = makePenPacket(s.x, s.y, max(1'i32, s.pressure), s.tiltX, s.tiltY,
                              PointerFlagInRange or PointerFlagInContact or PointerFlagUpdate or PointerFlagPrimary)
      discard sendPkt(upd)
      inc sent

    var up = makePenPacket(lastSample.x, lastSample.y, 0, lastSample.tiltX, lastSample.tiltY,
                           PointerFlagInRange or PointerFlagUp or PointerFlagPrimary)
    discard sendPkt(up)
    inContact = false
    PenStrokeResult(ok: true, pointsSent: sent, elapsedMs: int((getMonoTime() - t0).inMilliseconds))
  except OSError as e:
    if inContact:
      try:
        var upErr = makePenPacket(lastSample.x, lastSample.y, 0, lastSample.tiltX, lastSample.tiltY,
                                  PointerFlagInRange or PointerFlagUp or PointerFlagPrimary)
        {.gcsafe.}:
          discard gPenApi.injectFn(dev, addr upErr, 1'u32)
      except Exception:
        discard
    closePenDevice()
    PenStrokeResult(ok: false, pointsSent: sent,
                    elapsedMs: int((getMonoTime() - t0).inMilliseconds),
                    errorCode: int32(GetLastError()),
                    errorMsg: e.msg)
