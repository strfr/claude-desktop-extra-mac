# @patch-target: app.asar.contents/.vite/build/index.js
# @patch-type: nim
#
# "Power-saving animations" switch in Settings -> Extra -> Community Features
# (key animationSaver, default off).
#
# While an agent works, claude.ai runs infinite CSS animations (the shimmering
# "working" text, the working-dot halo, spinners) that make Chromium repaint and
# recomposite the whole window on every display refresh. With the switch on, the
# page script (js/animation_saver_page.js) pauses those animations and advances
# them itself at 12 fps with focus, 3 fps without: the motion stays, the frames
# drop. Finite animations are never touched.
#
# Injects js/animation_saver_main.js (pref, cdb-anim:* IPC, dom-ready injection)
# at the head of the main bundle, with the page script spliced in as a string.
#
# Break risk: VERY LOW - no regex on minified app code, only the bundle-head
# anchor and standard Electron / Web Animations APIs. claude.ai can rename its
# animations freely: the page acts on every infinite CSSAnimation, whatever its
# name.

import std/[os, strutils]

const MAIN_JS = staticRead("../../js/animation_saver_main.js")
const PAGE_JS = staticRead("../../js/animation_saver_page.js")

const MARKER = "__CDB_ANIMATION_SAVER__"
const PLACEHOLDER = "\"__CDB_ANIM_PAGE_SRC__\""

proc escapeJs(s: string): string =
  result = s
  result = result.replace("\\", "\\\\")
  result = result.replace("\"", "\\\"")
  result = result.replace("\n", "\\n")
  result = result.replace("\r", "")

proc buildInjection(): string =
  if PLACEHOLDER notin MAIN_JS:
    raise newException(ValueError, "animation_saver_main.js lost its page-src placeholder")
  "\n" & MAIN_JS.replace(PLACEHOLDER, "\"" & escapeJs(PAGE_JS) & "\"") & "\n"

proc apply*(input: string): string =
  result = input
  # Idempotency: positive end-state assertion (Rule 6).
  let present = result.count(MARKER)
  if present == 1:
    echo "  [OK] animation saver: injection already present (idempotent)"
    return
  if present != 0:
    echo "  [FAIL] animation saver: marker found " & $present & " times - re-audit"
    quit(1)
  let injection = buildInjection()
  let strictPrefix = "\"use strict\";"
  if result.startsWith(strictPrefix):
    result = strictPrefix & injection & result[strictPrefix.len .. ^1]
    echo "  [OK] animation saver injected after \"use strict\""
  else:
    result = injection & result
    echo "  [OK] animation saver prepended"
  if result.count(MARKER) != 1:
    echo "  [FAIL] animation saver: injection not present exactly once after patching"
    quit(1)

when isMainModule:
  if paramCount() != 1:
    echo "Usage: add_feature_animation_saver <path_to_index.js>"
    quit(1)
  let filePath = paramStr(1)
  echo "=== Patch: add_feature_animation_saver ==="
  echo "  Target: " & filePath
  if not fileExists(filePath):
    echo "  [FAIL] File not found: " & filePath
    quit(1)
  let input = readFile(filePath)
  let output = apply(input)
  if output != input:
    writeFile(filePath, output)
  echo "  [PASS] animation saver applied"
