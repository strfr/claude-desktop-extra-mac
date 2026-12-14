/* __CDB_ANIMATION_SAVER__
 * Main-process half of patches/community/add_feature_animation_saver.nim: the
 * Settings -> Extra -> Community Features switch "Power-saving animations".
 *
 * While an agent works, claude.ai keeps infinite CSS animations running (the
 * shimmering "working" text, the working-dot halo, spinners). Each one makes
 * Chromium repaint and recomposite the window on every display refresh: on a
 * MacBook that measured ~8-16% renderer + ~15-25% GPU process + ~30-45%
 * WindowServer CPU for a window doing nothing else. The page half
 * (js/animation_saver_page.js) keeps those animations moving but advances them
 * at a few frames per second instead of 60-120.
 *
 * Owns the opt-in pref (key animationSaver, default off, in
 * claude-desktop-extra.json; a boolean in the .jsonc locks it) and injects the
 * page script on dom-ready, in both pref states: the page asks state() itself,
 * so the switch applies live.
 *
 * Channels (through window.cdbExtra, js/extra_settings_bridge.js):
 *   cdb-anim:state     -> { ok, enabled, source }
 *   cdb-anim:pref-read -> { ok, enabled, lockedByJsonc, source }
 *   cdb-anim:pref-set  <- boolean
 */
;(function () {
  if (typeof process === "undefined" || (process.platform !== "linux" && process.platform !== "darwin")) return;
  if (globalThis.__cdbAnimationSaver) return;
  globalThis.__cdbAnimationSaver = true;

  var _electron = require("electron");
  var _app = _electron.app;
  var _ipc = _electron.ipcMain;
  var _fs = require("fs");
  var _path = require("path");
  var _URL = require("url").URL;

  var PAGE_SRC = "__CDB_ANIM_PAGE_SRC__";
  var PREF_KEY = "animationSaver";
  var PREF_DEFAULT = false;
  var JSONC_NAME = "claude-desktop-extra.jsonc";
  var JSON_NAME = "claude-desktop-extra.json";

  // __cdbDiag (claude-patches.log) is defined inside upstream's app "ready"
  // handler, which runs after this IIFE, and console.log is discarded by the
  // official build. So a line logged before the sink exists is queued and
  // flushed one tick after "ready"; console.log stays the last resort for a
  // build without the CU patch that defines the sink. Only WHERE a line goes
  // waits for "ready" - nothing here delays what this module installs.
  var logQueue = [];
  function emitLog(line) {
    try { (globalThis.__cdbDiag || console.log)(line); } catch (e) {}
  }
  function flushLog() {
    var q = logQueue;
    logQueue = null;
    for (var i = 0; q && i < q.length; i++) emitLog(q[i]);
  }
  function log(m) {
    var line = "[animation-saver] " + m;
    if (logQueue && typeof globalThis.__cdbDiag !== "function") { logQueue.push(line); return; }
    flushLog();
    emitLog(line);
  }
  try { _electron.app.whenReady().then(function () { setTimeout(flushLog, 0); }, function () {}); }
  catch (e) { setTimeout(flushLog, 0); }

  function userDir() {
    try { return _app.getPath("userData"); } catch (e) { return null; }
  }
  // Same as every other config consumer (js/panel_tabs_main.js, js/diff_views_main.js, extra_settings_main.js,
  // growthbook_overrides.js): the one-time
  // claude-desktop-bin.* -> claude-desktop-extra.* rename migration is installed by
  // the custom-themes patch and same-anchor prefix injections stack in reverse, so
  // it may not have run yet when we get here. Nudging it before every path
  // resolution is defence-in-depth against a write landing before the migration
  // runs and orphaning a user's legacy config.
  function pathFor(name) {
    try { (globalThis.__cdbCfgMigrate || function () {})(); } catch (e) {}
    var d = userDir();
    return d ? _path.join(d, name) : null;
  }

  // Comment/trailing-comma stripper for the .jsonc/.json config files, shared
  // in spirit with the diff-views pref reader (js/diff_views_main.js). A naive
  // "strip from // to end of line unless preceded by :" heuristic corrupts any
  // string VALUE that happens to contain "//" without a preceding colon (a
  // path fragment, not just a URL) - e.g. {"note":"see a//b for details"}
  // truncates mid-string and the file fails to parse. Matching whole quoted
  // strings FIRST and passing them through untouched is the only way to strip
  // comments without risking string contents, whatever they contain.
  function stripComments(s) {
    return String(s)
      .replace(/("(?:[^"\\]|\\.)*")|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, function (m, q) { return q ? q : ""; })
      .replace(/,(\s*[}\]])/g, "$1");
  }
  // LENIENT reader for the read-only paths (pref lookup / lock detection): any
  // problem - missing file, unparseable JSON, wrong shape - is reported the
  // same as "no pref set here" and falls through to the next source. This is
  // safe here because nothing is written back. writePref (below) does NOT use
  // this function for its own existing-file read: a write must distinguish
  // "absent" from "present but broken" instead of silently treating both as
  // empty, or a broken file gets overwritten and every other key in it is lost.
  function readFileJson(p) {
    try {
      if (!p || !_fs.existsSync(p)) return null;
      var stripped = stripComments(_fs.readFileSync(p, "utf8"));
      var v = stripped.trim() ? JSON.parse(stripped) : {};
      return (v && typeof v === "object" && !Array.isArray(v)) ? v : null;
    } catch (e) { return null; }
  }

  // The .jsonc is the HUMAN-OWNED file and wins the startup merge, so a value
  // found there is reported as locked and pref-set refuses to fight it instead
  // of writing a .json the merge would then ignore.
  function readPrefFromDisk() {
    var jsonc = readFileJson(pathFor(JSONC_NAME));
    if (jsonc && typeof jsonc[PREF_KEY] === "boolean") {
      return { value: jsonc[PREF_KEY], source: "jsonc-locked" };
    }
    var json = readFileJson(pathFor(JSON_NAME));
    if (json && typeof json[PREF_KEY] === "boolean") {
      return { value: json[PREF_KEY], source: "json" };
    }
    return { value: PREF_DEFAULT, source: "default" };
  }

  // Writes ONLY the .json (the .jsonc is never created or rewritten here), tmp +
  // rename so a crash cannot leave half a file, and every other key survives.
  //
  // Unlike readFileJson above, an existing-but-broken file is NOT silently
  // treated as empty here: that would make pref-set report success while
  // quietly discarding every other extra's settings the moment a user's
  // hand-edited file has a stray comma or an unbalanced brace. ENOENT (file
  // genuinely absent) is the only case that proceeds with an empty object;
  // every other read/parse/shape failure refuses and writes nothing.
  function writePref(value) {
    var p = pathFor(JSON_NAME);
    if (!p) return { ok: false, error: "no userData path" };
    var raw = null;
    try { raw = _fs.readFileSync(p, "utf8"); }
    catch (e) {
      if (e.code !== "ENOENT") return { ok: false, error: "cannot read " + p + ": " + ((e && e.message) || String(e)) };
    }
    var cfg = {};
    if (raw !== null) {
      var stripped = stripComments(raw);
      try { cfg = stripped.trim() ? JSON.parse(stripped) : {}; }
      catch (e2) {
        return { ok: false, error: p + " is not valid JSON (" + e2.message +
          ") - fix or remove it first; nothing was written" };
      }
      if (!cfg || typeof cfg !== "object" || Array.isArray(cfg)) {
        return { ok: false, error: p + " must contain a JSON object; nothing was written" };
      }
      if (stripped !== raw) {
        // Rewriting as plain JSON drops comments - keep the original once.
        try { _fs.writeFileSync(p + ".cdb-bak", raw, { flag: "wx" }); } catch (e3) {}
      }
    }
    // The default is FALSE, so "off" is the ABSENCE of the key: a fresh install
    // and one that switched the feature back off look the same on disk, and only
    // an explicit opt-in ever writes anything.
    if (value === PREF_DEFAULT) delete cfg[PREF_KEY];
    else cfg[PREF_KEY] = value;
    var tmp = p + ".cdb-tmp";
    try {
      _fs.writeFileSync(tmp, JSON.stringify(cfg, null, 2) + "\n", "utf8");
      _fs.renameSync(tmp, p);
    } catch (e4) {
      try { _fs.unlinkSync(tmp); } catch (e5) {}
      return { ok: false, error: "cannot write " + p + ": " + ((e4 && e4.message) || String(e4)) };
    }
    return { ok: true, path: p };
  }

  // The IPC sender validator is shared: js/sender_guard.js (issue #318). Looked up
  // at call time; a missing guard fails closed.
  function okSender(ev) { var g = globalThis.__cdbSenderGuard; return !!g && g.okSender(ev); }

  // The IPC sender validator is shared: js/sender_guard.js. Looked up at call
  // time; a missing guard fails closed.
  function okSender(ev) { var g = globalThis.__cdbSenderGuard; return !!g && g.okSender(ev); }

  // animationSaverFps: frames per second with focus (1-30, default 12); the
  // background rate is a quarter of it, at least 1. Read on every state() call,
  // so a hand edit applies within one page poll.
  var FPS_KEY = "animationSaverFps";
  var FPS_DEFAULT = 12;
  function readFps() {
    var v = null;
    var jsonc = readFileJson(pathFor(JSONC_NAME));
    if (jsonc && typeof jsonc[FPS_KEY] === "number") v = jsonc[FPS_KEY];
    else {
      var json = readFileJson(pathFor(JSON_NAME));
      if (json && typeof json[FPS_KEY] === "number") v = json[FPS_KEY];
    }
    if (typeof v !== "number" || !isFinite(v)) return FPS_DEFAULT;
    return Math.min(30, Math.max(1, Math.round(v)));
  }

  _ipc.handle("cdb-anim:state", function (ev) {
    if (!okSender(ev)) return { ok: false, error: "rejected: unrecognized sender" };
    var disk = readPrefFromDisk();
    var fps = readFps();
    return { ok: true, enabled: disk.value === true, source: disk.source,
      fps: fps, blurFps: Math.max(1, Math.round(fps / 4)) };
  });

  _ipc.handle("cdb-anim:pref-read", function (ev) {
    if (!okSender(ev)) return { ok: false, error: "rejected: unrecognized sender" };
    var disk = readPrefFromDisk();
    return { ok: true, enabled: disk.value === true,
      lockedByJsonc: disk.source === "jsonc-locked", source: disk.source };
  });

  _ipc.handle("cdb-anim:pref-set", function (ev, enabled) {
    if (!okSender(ev)) return { ok: false, error: "rejected: unrecognized sender" };
    if (typeof enabled !== "boolean") return { ok: false, error: "enabled must be a boolean" };
    var disk = readPrefFromDisk();
    if (disk.source === "jsonc-locked") {
      return { ok: false, error: PREF_KEY + " is set in " + JSONC_NAME +
        " - edit that file to change it" };
    }
    var w = writePref(enabled);
    if (!w.ok) return w;
    log(PREF_KEY + " set to " + enabled);
    return { ok: true, enabled: enabled, path: w.path };
  });

  // Same host test as js/panel_tabs_main.js: not a security boundary, only
  // where injecting is worth it. The page script itself is inert until
  // state() (sender-guarded above) says the switch is on.
  function injectHost(rawUrl) {
    var u;
    try { u = new _URL(String(rawUrl)); } catch (e) { return false; }
    if (u.protocol === "app:" && u.host === "localhost") {
      return !/^app:\/\/localhost\/setup-desktop-3p(?:[\/?#]|$)/i.test(String(rawUrl));
    }
    var host = u.hostname;
    return host === "claude.ai" || host.endsWith(".claude.ai") ||
      host === "claude.com" || host.endsWith(".claude.com");
  }
  _app.on("web-contents-created", function (_ev, wc) {
    wc.on("dom-ready", function () {
      try {
        var url = (wc.getURL && wc.getURL()) || "";
        if (injectHost(url)) wc.executeJavaScript(PAGE_SRC).catch(function () {});
      } catch (e) {}
    });
  });

  setTimeout(function () {
    var disk = readPrefFromDisk();
    log("installed (main); pref " + PREF_KEY + "=" + disk.value + " (source: " + disk.source + ")" +
      (disk.value ? "" : " - opt-in feature is off: animations run at full rate"));
  }, 0);
})();
