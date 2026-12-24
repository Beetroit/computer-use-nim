## Unit tests for pure-Nim high-speed vision primitives (frame diff,
## hex color parsing, and clustered RGB color locator).

import std/unittest
import ../src/cu_server/vision_fast

proc makeSolidBgra(w, h: int, r, g, b: uint8): seq[uint8] =
  result = newSeq[uint8](w * h * 4)
  for i in 0 ..< w * h:
    result[i * 4] = b
    result[i * 4 + 1] = g
    result[i * 4 + 2] = r
    result[i * 4 + 3] = 255'u8

proc paintRect(buf: var seq[uint8], w, h, x0, y0, rw, rh: int, r, g, b: uint8) =
  for y in y0 ..< min(h, y0 + rh):
    for x in x0 ..< min(w, x0 + rw):
      let off = (y * w + x) * 4
      buf[off] = b
      buf[off + 1] = g
      buf[off + 2] = r
      buf[off + 3] = 255'u8

suite "vision_fast pure-Nim perception primitives":
  test "computeFrameDiff detects dirty bounding box and zero-change baseline":
    let a = makeSolidBgra(100, 80, 30, 30, 30)
    var b = a
    let d0 = computeFrameDiff(a, b, 100, 80, channelThreshold = 10, stride = 2)
    check not d0.hasChange
    check d0.changedPixels == 0

    paintRect(b, 100, 80, 40, 20, 20, 16, 240, 240, 240)
    let d1 = computeFrameDiff(a, b, 100, 80, channelThreshold = 10, stride = 2)
    check d1.hasChange
    check d1.changedRatio > 0.03
    check d1.maxChannelDiff == 210
    check d1.diffLeft >= 38 and d1.diffLeft <= 42
    check d1.diffTop >= 18 and d1.diffTop <= 22
    check d1.diffRight >= 58 and d1.diffRight <= 62
    check d1.diffBottom >= 34 and d1.diffBottom <= 38

  test "parseHexColor parses valid hex and rejects malformed strings":
    let (r, g, b) = parseHexColor("#FF3B30")
    check r == 0xFF'u8 and g == 0x3B'u8 and b == 0x30'u8
    let (r2, g2, b2) = parseHexColor("00aaff")
    check r2 == 0x00'u8 and g2 == 0xAA'u8 and b2 == 0xFF'u8
    expect ValueError:
      discard parseHexColor("#123")

  test "findColorMatches locates multiple distinct color clusters sorted by size":
    var img = makeSolidBgra(160, 120, 18, 18, 22)
    paintRect(img, 160, 120, 100, 50, 20, 20, 250, 40, 35)
    paintRect(img, 160, 120, 20, 15, 8, 8, 255, 45, 38)

    let matches = findColorMatches(img, 160, 120, 252, 42, 36, tolerance = 12, minClusterDist = 10)
    check matches.len == 2
    check matches[0].pixelCount > matches[1].pixelCount
    check abs(matches[0].x - 110) <= 1 and abs(matches[0].y - 60) <= 1
    check abs(matches[1].x - 24) <= 1 and abs(matches[1].y - 19) <= 1
