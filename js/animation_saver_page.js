/* __CDB_ANIMATION_SAVER_PAGE__
 * Page half of patches/community/add_feature_animation_saver.nim, injected into
 * the claude.ai main frame by js/animation_saver_main.js.
 *
 * Infinite CSS animations (the shimmering "working" text, the working-dot halo,
 * spinners) make Chromium repaint and recomposite on every display refresh. With
 * the switch on, each such animation is paused and its currentTime is advanced
 * by this script at FOCUS_FPS while the window has focus and BLUR_FPS while it
 * does not (animationSaverFps in claude-desktop-extra.json(c), default 12; the
 * background rate is a quarter of it): the motion stays, at a fraction of the
 * frames. Finite animations
 * (transitions, enter/leave effects) are never touched. Switching off resumes
 * every animation from where it stands.
 *
 * Inert unless window.cdbExtra.animationSaverState() answers enabled:true; it
 * re-asks every STATE_POLL_MS, so the switch applies live.
 */
(function () {
  "use strict";
  if (window.__cdbAnimSaver) return;

  // Defaults; state() carries the configured rates (animationSaverFps).
  var FOCUS_FPS = 12;
  var BLUR_FPS = 3;
  var STATE_POLL_MS = 5000;

  // animation -> { origin: performance.now() at currentTime 0, rate }
  var managed = new Map();
  var enabled = false;
  var timer = null;

  function isInfinite(a) {
    try {
      if (typeof CSSAnimation === "undefined" || !(a instanceof CSSAnimation)) return false;
      var t = a.effect && a.effect.getComputedTiming && a.effect.getComputedTiming();
      return !!t && t.iterations === Infinity;
    } catch (e) { return false; }
  }

  function adopt(a, now) {
    // Only animations the page itself is running: one the stylesheet holds
    // paused (animation-play-state: paused) stays the page's business.
    if (a.playState !== "running") return;
    var rate = a.playbackRate || 1;
    var cur = typeof a.currentTime === "number" ? a.currentTime : 0;
    a.pause();
    managed.set(a, { origin: now - cur / rate, rate: rate });
  }

  function release(a) {
    try { if (a.playState === "paused") a.play(); } catch (e) {}
  }

  function tick() {
    var now = performance.now();
    var list;
    try { list = document.getAnimations(); } catch (e) { return; }
    var live = new Set();
    for (var i = 0; i < list.length; i++) {
      var a = list[i];
      if (!isInfinite(a)) continue;
      live.add(a);
      if (!managed.has(a)) adopt(a, now);
    }
    managed.forEach(function (m, a) {
      // Gone from the document (element removed, animation-name changed):
      // forget it. A page that resumed it itself keeps it running.
      if (!live.has(a) || a.playState !== "paused") { managed.delete(a); return; }
      try { a.currentTime = (now - m.origin) * m.rate; } catch (e) { managed.delete(a); }
    });
  }

  function interval() {
    return Math.round(1000 / (document.hasFocus() ? FOCUS_FPS : BLUR_FPS));
  }
  function schedule() {
    if (timer) clearTimeout(timer);
    timer = null;
    if (!enabled || document.visibilityState === "hidden") return;
    timer = setTimeout(function () { tick(); schedule(); }, interval());
  }

  function setEnabled(on) {
    if (on === enabled) return;
    enabled = on;
    if (!on) {
      managed.forEach(function (_m, a) { release(a); });
      managed.clear();
    }
    schedule();
  }

  function poll() {
    var api = window.cdbExtra;
    if (!api || typeof api.animationSaverState !== "function") { setEnabled(false); return; }
    Promise.resolve(api.animationSaverState()).then(function (res) {
      if (res && typeof res.fps === "number" && res.fps >= 1 && res.fps <= 30) FOCUS_FPS = res.fps;
      if (res && typeof res.blurFps === "number" && res.blurFps >= 1 && res.blurFps <= 30) BLUR_FPS = res.blurFps;
      setEnabled(!!(res && res.ok && res.enabled === true));
    }, function () { setEnabled(false); });
  }

  window.__cdbAnimSaver = {
    get enabled() { return enabled; },
    get managed() { return managed.size; },
    fps: function () { return { focus: FOCUS_FPS, blur: BLUR_FPS }; }
  };
  window.addEventListener("focus", schedule);
  window.addEventListener("blur", schedule);
  document.addEventListener("visibilitychange", schedule);
  poll();
  setInterval(poll, STATE_POLL_MS);
})();
