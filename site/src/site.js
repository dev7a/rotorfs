// The home page's motion. Every part of it starts from markup that already reads well without this script,
// and under Reduce Motion: the drawing, the tour's steps and screenshots, the race's last frame, the
// routes diagram's first state and the pairing code. This script brings them to life:
// - the Pause button under the drawing;
// - the drawing and the tour (.see): with room and motion, the stage stays pinned while the page
//   scrolls; the view follows the cables onto the board of the Mac that opens the folder, which becomes
//   the screenshot of the app's window, and then moves from stop to stop on it while the scroll plays the
//   map: a panel opens, and the view turns to the cables at the back;
// - the race (.race), which plays when it comes into view, from memory or from disk, and again on Replay;
// - the routes (.roam), whose diagram shows the step in the middle of the screen;
// - the pairing codes (.pair), which settle when they come into view, and again on Replay;
// - PageDown, PageUp and Space, which go from one stop of a pinned sequence to the next.
// Nothing moves for more than five seconds on its own, except the drawing, which the Pause button stops.
(function () {
  'use strict';
  var still = window.matchMedia('(prefers-reduced-motion: reduce)');
  var IO = 'IntersectionObserver' in window;

  function each(list, fn) { for (var i = 0; i < list.length; i++) fn(list[i], i); }
  function clamp(v, lo, hi) { return v < lo ? lo : v > hi ? hi : v; }
  // 0 before a, 1 after b, eased in between.
  function ramp(v, a, b) { var t = clamp((v - a) / (b - a), 0, 1); return t * t * (3 - 2 * t); }
  function onChange(mq, fn) {
    if (mq.addEventListener) mq.addEventListener('change', fn);
    else if (mq.addListener) mq.addListener(fn);
  }
  // Restarts the CSS animations that `name` turns on.
  function replayClass(el, name) {
    el.classList.remove(name);
    void el.offsetWidth;
    el.classList.add(name);
  }
  // Calls fn when `share` of el is on screen, or that share of the screen where el is too tall for it, and
  // stops watching unless fn returns false.
  function whenSeen(el, share, fn) {
    var steps = [];
    for (var i = 0; i <= 20; i++) steps.push(share * i / 20);
    var io = new IntersectionObserver(function (entries) {
      var e = entries[entries.length - 1];
      if (!e.isIntersecting || e.intersectionRect.height < share * Math.min(e.boundingClientRect.height, window.innerHeight) - 1) return;
      if (fn() !== false) io.disconnect();
    }, { threshold: steps });
    io.observe(el);
  }

  // PageDown, PageUp and Space while a sequence is on screen: a page at a time would skip some of its
  // stops, so the keys go from one stop to the next instead, and past the last as usual. A sequence
  // registers a function that gives its stops' scroll positions, first to last, or null while it has none.
  // A key pressed while the last one's smooth scroll is still on its way counts from where it is going.
  var stops = [], aim = null, aimAt = 0;
  document.addEventListener('keydown', function (e) {
    var space = e.key === ' ';
    var dir = e.key === 'PageDown' || (space && !e.shiftKey) ? 1 : e.key === 'PageUp' || (space && e.shiftKey) ? -1 : 0;
    if (!dir || e.defaultPrevented || e.altKey || e.ctrlKey || e.metaKey || e.isComposing) return;
    // Keys that type, and Space on anything it presses, stay theirs.
    var mine = space ? 'a, button, input, select, textarea, summary, [contenteditable], [tabindex]' : 'input, select, textarea, [contenteditable]';
    if (e.target && e.target.closest && e.target.closest(mine)) return;
    var y = window.scrollY, h = window.innerHeight;
    if (aim !== null && performance.now() - aimAt < 1200 && Math.abs(y - aim) > 2) y = aim;
    aim = null;
    for (var i = 0; i < stops.length; i++) {
      var b = stops[i]();
      if (!b || y < b[0] - h || y > b[b.length - 1] + h) continue;
      var to = null;
      b.forEach(function (v) { if (dir > 0 ? to === null && v > y + 2 : v < y - 2) to = v; });
      if (to === null) return;
      e.preventDefault();
      aim = to;
      aimAt = performance.now();
      window.scrollTo({ top: to, behavior: still.matches ? 'auto' : 'smooth' });
      return;
    }
  });

  // The Pause button under the drawing. Without this script the drawing simply keeps moving, and under
  // Reduce Motion it never moves, so styles.css hides the button there.
  function pause() {
    each(document.querySelectorAll('[data-pause]'), function (button) {
      var art = document.getElementById(button.getAttribute('data-pause'));
      if (!art) return;
      button.hidden = false;
      button.addEventListener('click', function () {
        button.textContent = art.classList.toggle('is-paused') ? 'Play animation' : 'Pause animation';
      });
    });
  }

  // The drawing and the tour. .is-live turns on the pinned layout in styles.css, only where `room`
  // matches. .see is then as tall as the stage plus the scroll that drives it, in screen heights: DIVE
  // for the dive, then the parts of PARTS: STOP for the whole Connections view and for each of the five
  // stops, and between some of them a stretch where the scroll plays the map (below).
  // The dive: the drawing scales about the place on its right board where the screenshot lands (SCREEN)
  // and carries it to the middle of the screenshot's frame, while the screenshot, drawn onto that place by
  // an affine matrix, fades in and then settles into the frame as the drawing fades out. Every number
  // comes from where the drawing and the frame are laid out (measure), read again whenever either changes
  // size.
  // The stops: each is a box in the screenshot to frame. The screenshot scales (at most 1.5 times, which
  // its resolution allows) and moves to center the box, without showing past its edges; a spotlight rings
  // the box and a label names it. CSS transitions do the moving.
  // The map: a canvas over the Connections screenshot draws frames of the app's window as the scroll goes,
  // so the panel of the other Mac Studio opens before the Open stop, then closes, and the view turns to the
  // cables at the back before the Watch stop. The screenshot is the first frame: where the scroll needs it,
  // the canvas hides. Until a later frame the scroll needs has loaded, the canvas shows the loaded frame
  // nearest to it in the order the map plays, or hides where the screenshot is nearer. The frames load for
  // the color scheme in use and only while the stage is pinned: the two that stops hold when it pins, the
  // rest once the dive starts.
  // The screenshots show the window on a Mac Studio, so "this Mac" in the labels, as in the app, is that Mac Studio.
  function see() {
    var track = document.querySelector('.see');
    if (!track || !IO || !('ResizeObserver' in window)) return;
    var pin = track.querySelector('.see-pin');
    var art = track.querySelector('.see-art');
    var zoom = track.querySelector('.lab-zoom');
    var text = track.querySelector('.see-text');
    var frame = track.querySelector('.see-frame');
    var screen = track.querySelector('.see-screen');
    var shots = track.querySelectorAll('.see-shot');
    var img = track.querySelector('.see-shot img');
    var spot = track.querySelector('.see-spot');
    var chip = track.querySelector('.see-chip');
    var items = track.querySelectorAll('.see-steps > li');
    var canvas = track.querySelector('.see-turn');
    if (!pin || !art || !zoom || !text || !frame || !screen || shots.length !== 2 || !img || !spot || !chip || items.length !== 5 || !canvas) return;
    var room = window.matchMedia('(prefers-reduced-motion: no-preference) and (min-width: 1024px) and (min-height: 600px) and (orientation: landscape)');

    var DIVE = 1.2, STOP = 0.6, REVEAL = 0.5, TURN = 1.0;
    // Where the screenshot lands on the drawing's right board, in the window's shape: the top-left, top-right
    // and bottom-left corners of DIVE_FACE in site/hero.py, in viewBox units. check.py holds these to it.
    var SCREEN = [[836, 168.5], [1164, 168.5], [836, 391.5]];
    // The same place as a corner and the vectors along its top and left edges.
    var P0 = SCREEN[0];
    var EU = [SCREEN[1][0] - SCREEN[0][0], SCREEN[1][1] - SCREEN[0][1]];
    var EV = [SCREEN[2][0] - SCREEN[0][0], SCREEN[2][1] - SCREEN[0][1]];
    // The window inside each screenshot, which also holds its shadow: left, top, width, height, in the
    // screenshot's pixels. The frame takes the window's shape, and styles.css crops the screenshots to it,
    // from the --win-* properties set below. The map's frames are the window alone, WIN's size. The boxes
    // below are in the screenshots' pixels too, measured on the frame each stop holds (PARTS): new
    // screenshots or frames need WIN and the boxes measured again (site/README.md).
    var WIN = [75, 51, 1490, 1013];
    var STOPS = [
      { img: 0, s: 1, x: 0, y: 0, spot: [0, 0, 100, 100], chip: '', at: [0, 0] },
      frameBox(0, [1188, 144, 1545, 470], 'This Mac shares Documents, Downloads and hub'),
      frameBox(0, [1188, 856, 1545, 1026], 'Other computers · both paired over Thunderbolt'),
      frameBox(0, [100, 236, 506, 540], 'Folders on the other Mac Studio · Show in Finder'),
      frameBox(0, [100, 455, 510, 820], 'Thunderbolt · 2 links · about 9 GB/s each way'),
      frameBox(1, [129, 156, 1511, 674], 'Reads and writes over the last minute'),
    ];
    // The map's frames: `count` of them, the first the screenshot itself, so its folder starts at 001.
    // Frames 1 to `opened` open the panel, and the rest turn the view from the first frame's to the one at
    // the back, the last.
    var count = Number(canvas.getAttribute('data-frames')) || 1, opened = Number(canvas.getAttribute('data-opened')) || 0;
    var last = count - 1;
    // Frames a to b, either way.
    function run(a, b) {
      var list = [a];
      while (a !== b) list.push(a += a < b ? 1 : -1);
      return list;
    }
    // Every frame once, in the order the map plays them after the panel opens: it closes as it opened,
    // backwards, then the view turns.
    var POSE = run(opened, 0).concat(run(opened + 1, last));
    // The scroll after the dive, in order: each part shows stop n on frame f, or, where it plays the map
    // through the frames in `clip`, only stop n's step, with the screenshot whole and no box. `at` is where
    // each part starts, in screen heights after the dive.
    var PARTS = [
      { n: 0, len: STOP, f: 0 },
      { n: 1, len: STOP, f: 0 },
      { n: 2, len: STOP, f: 0 },
      { n: 3, len: REVEAL, clip: run(0, opened) },
      { n: 3, len: STOP, f: opened },
      { n: 4, len: TURN, clip: POSE },
      { n: 4, len: STOP, f: last },
      { n: 5, len: STOP, f: last },
    ];
    var END = 0;
    each(PARTS, function (part) { part.at = END; END += part.len; });
    // The stop part i shows. A box on a later frame of the map holds only once that frame is there to
    // draw; until then, as when the frames can't load, the stop shows the whole view.
    function stopOf(i) {
      var part = PARTS[i], st = STOPS[part.n];
      if (part.clip) return STOPS[0];
      return st.img || !part.f || frames[part.f] ? st : STOPS[0];
    }
    // The part q screen heights after the dive, and the frame it shows there.
    function partAt(q) {
      var i = 0;
      while (i < PARTS.length - 1 && q >= PARTS[i + 1].at) i++;
      return i;
    }
    function frameAt(i, q) {
      var part = PARTS[i];
      return part.clip ? part.clip[Math.round(clamp((q - part.at) / part.len, 0, 1) * (part.clip.length - 1))] : part.f;
    }
    var shotWidth = Number(img.getAttribute('width'));
    frame.style.setProperty('--win-ratio', String(WIN[2] / WIN[3]));
    frame.style.setProperty('--win-left', -WIN[0] / WIN[2] * 100 + '%');
    frame.style.setProperty('--win-top', -WIN[1] / WIN[3] * 100 + '%');
    frame.style.setProperty('--win-width', shotWidth / WIN[2] * 100 + '%');
    // A box in screenshot pixels as a stop, in percent of the frame. The dark and light screenshots were taken
    // moments apart and their rates differ a little, so the labels round them to a figure true of both.
    function frameBox(img, box, label) {
      var x0 = (box[0] - WIN[0]) / WIN[2] * 100, y0 = (box[1] - WIN[1]) / WIN[3] * 100;
      var w = (box[2] - box[0]) / WIN[2] * 100, h = (box[3] - box[1]) / WIN[3] * 100;
      var s = Math.min(1.5, 86 / w, 78 / h);
      var x = clamp(50 - s * (x0 + w / 2), 100 - 100 * s, 0), y = clamp(44 - s * (y0 + h / 2), 100 - 100 * s, 0);
      var r = [x + s * x0 - 1.2, y + s * y0 - 1.8, s * w + 2.4, s * h + 3.6];
      var below = r[1] + r[3] + 2;
      return { img: img, s: s, x: x, y: y, spot: r, chip: label, at: [r[0], below < 90 ? below : r[1] - 8] };
    }

    // The map's frames, WIN's size and opaque over the page's panel color. `frames` holds those loaded for
    // the color scheme in use, `asked` those requested, and `gen` counts the scheme's changes, so a frame
    // that arrives for the other scheme is dropped. `todo` is the frames still to load: the two that stops
    // hold first, then, unless the reader saves data, the rest, every 16th, 8th, 4th and so on, so the scroll
    // always has a frame near the one it needs. Four load at a time, only while the stage is pinned. If one
    // of the two can't be decoded, none of the rest load. `want` is the frame the scroll needs, `drawn` the
    // one on the canvas.
    var ctx = canvas.getContext('2d'), light = window.matchMedia('(prefers-color-scheme: light)');
    var frames, asked, todo, rest, loading, failed, gen = 0, want = 0, drawn = -1;
    canvas.width = WIN[2];
    canvas.height = WIN[3];
    function reset() {
      frames = [];
      asked = [];
      todo = [opened, last];
      rest = false;
      loading = 0;
      failed = false;
      drawn = -1;
    }
    reset();
    function load(all) {
      if (!live || !ctx || failed) return;
      if (all && !rest && !(navigator.connection && navigator.connection.saveData)) {
        rest = true;
        for (var step = 16; step >= 1; step /= 2) {
          for (var i = step; i < count; i += step) todo.push(i);
        }
      }
      while (loading < 4 && todo.length) fetchFrame(todo.shift());
    }
    function fetchFrame(i) {
      if (asked[i]) return;
      asked[i] = true;
      var g = gen, pic = new Image(), n = String(i), key = i === opened || i === last;
      loading++;
      pic.fetchPriority = key ? 'auto' : 'low';
      pic.src = canvas.getAttribute(light.matches ? 'data-light' : 'data-dark') + '000'.slice(n.length) + n + '.avif';
      function done(ok) {
        if (g !== gen) return;
        loading--;
        if (ok) {
          frames[i] = pic;
          if (live) paint();
          // The stop on show may have waited for this frame to put its box on.
          if (live && k >= 0 && stopOf(k) !== shown) redo();
        } else if (key) {
          failed = true;
          todo = [];
        }
        load(false);
      }
      pic.decode().then(function () { done(true); }, function () { done(false); });
    }
    // Draws the loaded frame nearest to `want` in POSE, or hides the canvas, so the screenshot under it shows,
    // where frame 0, the screenshot, is nearest.
    function paint() {
      if (!ctx) return;
      var at = POSE.indexOf(want), best = -1;
      for (var d = 0; best < 0; d++) {
        var a = POSE[at - d], b = POSE[at + d];
        best = a === 0 || frames[a] ? a : b === 0 || frames[b] ? b : -1;
      }
      if (!frames[best]) best = -1;
      else if (best !== drawn) ctx.drawImage(frames[best], 0, 0, canvas.width, canvas.height);
      drawn = best;
      canvas.style.opacity = best >= 0 ? '1' : '0';
    }
    // Shows the part on show again, after the frames it depends on changed.
    function redo() {
      var i = k;
      k = -1;
      go(i);
    }
    // A new color scheme starts again, with the other set of frames.
    onChange(light, function () {
      var all = rest;
      gen++;
      reset();
      if (!live) return;
      if (k >= 0 && stopOf(k) !== shown) redo();
      paint();
      load(all);
    });

    // k is the part on show and `shown` the stop it shows; `resume` is the one to go back to when the stage
    // pins again; `seen` is the sequence's top as update() last saw it.
    var live = false, geo = null, lastP = -1, k = -1, shown = null, queued = false, chipTimer = 0, resume = -1, seen = 0;

    function measure() {
      var vh = window.innerHeight;
      pin.style.height = vh + 'px';
      track.style.height = Math.round((1 + DIVE + END) * vh) + 'px';
      // Where the stage starts on the page, which styles.css sizes the drawing by.
      track.style.setProperty('--see-top', Math.round(track.getBoundingClientRect().top + window.scrollY) + 'px');
      var pr = pin.getBoundingClientRect(), ar = art.getBoundingClientRect(), fr = frame.getBoundingClientRect();
      var a = [ar.left - pr.left + zoom.offsetLeft, ar.top - pr.top + zoom.offsetTop], u = zoom.offsetWidth / 1200;
      var f = [fr.left - pr.left, fr.top - pr.top, fr.width, fr.height];
      var c = [a[0] + u * (P0[0] + (EU[0] + EV[0]) / 2), a[1] + u * (P0[1] + (EU[1] + EV[1]) / 2)];
      geo = {
        vw: window.innerWidth, vh: vh, a: a, u: u, f: f, c: c, to: [f[0] + f[2] / 2, f[1] + f[3] / 2],
        // Close enough that the place on the board is about as tall as the frame.
        z: Math.max(1.5, 0.94 * f[3] / (u * (EU[1] + EV[1]))),
      };
      lastP = -1;
    }

    // p runs from 0, as the stage pins, to 1, with the screenshot flat in its frame.
    function dive(p) {
      if (p === lastP) return;
      lastP = p;
      // Safari repaints the scaled drawing for every frame of its own animations, which makes the dive's
      // frames uneven, so they wait once the camera has visibly moved, past a zoom of about 1.01
      // (styles.css); below that they cost what they cost at rest. The Pause button's pause holds either
      // way.
      art.classList.toggle('is-diving', p > 0.04);
      var g = geo, f = g.f, e = ramp(p, 0, 0.6), z = 1 + (g.z - 1) * e;
      // The camera: a stage point q goes to z * q + o, which takes the screen's center c to its place on the way to `to`.
      var ox = g.c[0] + (g.to[0] - g.c[0]) * e - z * g.c[0], oy = g.c[1] + (g.to[1] - g.c[1]) * e - z * g.c[1];
      zoom.style.transform = e ? 'translate(' + (ox + (z - 1) * g.a[0]) + 'px, ' + (oy + (z - 1) * g.a[1]) + 'px) scale(' + z + ')' : '';
      // The frame's box, drawn onto the board through the camera, then settled into place.
      var zu = z * g.u;
      var iso = [zu * EU[0] / f[2], zu * EU[1] / f[2], zu * EV[0] / f[3], zu * EV[1] / f[3],
        z * (g.a[0] + g.u * P0[0]) + ox - f[0], z * (g.a[1] + g.u * P0[1]) + oy - f[1]];
      var m = ramp(p, 0.52, 1), flat = [1, 0, 0, 1, 0, 0];
      screen.style.transform = m < 1 ? 'matrix(' + iso.map(function (v, i) { return v + (flat[i] - v) * m; }).join(', ') + ')' : '';
      screen.style.opacity = String(ramp(p, 0.04, 0.2));
      // The frame's corners and shadow arrive only as the screenshot lands.
      frame.style.setProperty('--chrome', String(ramp(p, 0.88, 1)));
      var shown = 1 - ramp(p, 0.6, 0.9);
      art.style.opacity = String(shown);
      art.style.visibility = shown ? '' : 'hidden';
      var t = ramp(p, 0.8, 1);
      text.style.opacity = String(t);
      text.style.transform = t < 1 ? 'translateY(' + (1 - t) * 24 + 'px)' : '';
    }

    // The label goes below its box, or above it near the bottom, and moves left and up as far as it must to
    // stay inside the frame. One wider than 90% of the frame wraps, so a larger font never cuts it short.
    function placeChip(st) {
      chip.style.left = st.at[0] + '%';
      chip.style.top = st.at[1] + '%';
      var over = chip.offsetLeft + chip.offsetWidth - (screen.clientWidth - 8);
      if (over > 0) chip.style.left = Math.max(8, chip.offsetLeft - over) + 'px';
      var under = chip.offsetTop + chip.offsetHeight - (screen.clientHeight - 8);
      if (under > 0) chip.style.top = Math.max(8, chip.offsetTop - under) + 'px';
    }

    function go(i) {
      if (i === k) return;
      k = i;
      var n = PARTS[i].n, st = shown = stopOf(i);
      each(items, function (li, j) { li.classList.toggle('is-active', j + 1 === n); });
      track.style.setProperty('--see-p', String(n / 5));
      each(shots, function (el, i) {
        el.style.transform = st.img === i && st.s !== 1 ? 'translate(' + st.x + '%, ' + st.y + '%) scale(' + st.s + ')' : '';
        el.style.opacity = st.img === i ? '1' : '0';
      });
      spot.style.left = st.spot[0] + '%';
      spot.style.top = st.spot[1] + '%';
      spot.style.width = st.spot[2] + '%';
      spot.style.height = st.spot[3] + '%';
      spot.style.opacity = st.chip ? '1' : '0';
      // The label fades out, and back in at its new place once the move is under way.
      clearTimeout(chipTimer);
      chip.style.opacity = '0';
      if (!st.chip) return;
      chipTimer = setTimeout(function () {
        chip.textContent = st.chip;
        placeChip(st);
        chip.style.opacity = '1';
      }, 350);
    }

    function update() {
      queued = false;
      if (!live) return;
      seen = track.getBoundingClientRect().top;
      var y = -seen, d = DIVE * geo.vh, q = (y - d) / geo.vh, i = y < d ? 0 : partAt(q);
      // A stop at the pin lands a fraction of a pixel past it, which is still the drawing at rest.
      dive(y < 2 ? 0 : clamp(y / d, 0, 1));
      go(i);
      if (y > 0) load(true);
      want = frameAt(i, q);
      paint();
    }
    function queue() {
      if (queued || !live) return;
      queued = true;
      requestAnimationFrame(update);
    }
    // The block that crosses a line 40% down the screen: the reader's place on the page.
    function place() {
      var line = window.innerHeight * 0.4, kids = document.querySelectorAll('main > *');
      for (var i = 0; i < kids.length; i++) {
        if (kids[i].getBoundingClientRect().bottom > line) return kids[i];
      }
      return null;
    }
    // Where the reader is in the tour without the pinned stage: -1 above its heading, 0 past it, and 1 once the
    // top of the Monitoring screenshot has passed the 40% line. Noted as they scroll, because when the stage
    // pins again on a wider window, the page has already reflowed at the new width, with a larger drawing and
    // screenshots, so setLive can't look for itself. A scroll at a new size only notes the size: it can be the
    // browser's own, keeping the reader's place as the page reflows.
    var size = window.innerWidth + 'x' + window.innerHeight, unpinned = -1;
    function note(now) {
      var was = size;
      size = window.innerWidth + 'x' + window.innerHeight;
      if (now || size === was) {
        unpinned = text.getBoundingClientRect().top >= 32 ? -1 : shots[1].getBoundingClientRect().top < window.innerHeight * 0.4 ? 1 : 0;
      }
    }

    // A new window size changes how much scroll the sequence takes, so a reader inside it, as update() last
    // saw them, is kept at the same point in it. Past its end, the browser has already kept the reader's
    // place while the page above it reflowed, so only the sequence's own change of height is made up for:
    // the reader's block (place), or the one after the sequence, stays where it is. Only on a new size: any
    // scroll here would also stop a smooth scroll under way, such as a PageDown's.
    function remeasure() {
      if (!live) return;
      var vw = geo.vw, vh = geo.vh, at = -seen / vh, ref = null, top = 0, by = 0;
      if (at >= DIVE + END) {
        ref = place();
        if (ref === track) ref = track.nextElementSibling;
        if (ref) top = ref.getBoundingClientRect().top;
      }
      measure();
      if (geo.vw !== vw || geo.vh !== vh) {
        if (ref) by = ref.getBoundingClientRect().top - top;
        else if (at > 0 && at < DIVE + END) by = at * geo.vh + track.getBoundingClientRect().top;
      }
      if (Math.abs(by) >= 1) window.scrollBy(0, by);
      update();
      if (k >= 0 && stopOf(k).chip) placeChip(stopOf(k));
    }

    // Turning the pinned layout on or off changes the page's height above the reader, so the block that
    // crosses a line 40% down the screen is put back where it was. Inside the tour the reader goes to the
    // same place in the other layout instead: past the dive, while the stage is pinned, to the tour's
    // heading, where the stops are listed without it, and from past the heading to a stop when it pins
    // again: the one they left, or the last where the Monitoring screenshot is in view (unpinned). Where the
    // tour's end is on screen, the block after it stays put.
    function setLive(on) {
      if (on === live) return;
      var ref = place(), leaving = false, back = -1;
      if (live) resume = -1;
      if (ref === track) {
        var r = track.getBoundingClientRect(), past = live && -r.top > DIVE * geo.vh;
        // A part that plays the map comes back as the stop it leads to.
        if (past && k >= 0) resume = PARTS[k].clip ? k + 1 : k;
        if (r.bottom < window.innerHeight && track.nextElementSibling) ref = track.nextElementSibling;
        else if (past) leaving = true;
        else if (!live && unpinned >= 0) back = unpinned ? PARTS.length - 1 : Math.max(resume, 0);
      }
      var top = ref ? ref.getBoundingClientRect().top : 0;
      live = on;
      track.classList.toggle('is-live', on);
      k = -1;
      clearTimeout(chipTimer);
      if (on) {
        measure();
        load(false);
      } else {
        art.classList.remove('is-diving');
        each([pin, track, zoom, screen, art, text, spot, chip, canvas], function (el) { el.removeAttribute('style'); });
        each(shots, function (el) { el.removeAttribute('style'); });
        each(items, function (li) { li.classList.remove('is-active'); });
        frame.style.removeProperty('--chrome');
        chip.textContent = '';
      }
      if (leaving) {
        window.scrollBy(0, text.getBoundingClientRect().top - 24);
      } else if (back >= 0) {
        var start = window.scrollY + track.getBoundingClientRect().top;
        window.scrollTo(0, start + (DIVE + PARTS[back].at + 0.1 * STOP) * geo.vh);
      } else if (ref) {
        window.scrollBy(0, ref.getBoundingClientRect().top - top);
      }
      if (on) {
        resume = -1;
        update();
      } else {
        note(true);
      }
    }

    window.addEventListener('scroll', queue, { passive: true });
    window.addEventListener('scroll', function () { if (!live) note(false); }, { passive: true });
    window.addEventListener('resize', remeasure);
    // A printed page gets the steps and screenshots, not a pinned stage several pages long.
    window.addEventListener('beforeprint', function () { setLive(false); });
    window.addEventListener('afterprint', function () { setLive(room.matches); });
    new ResizeObserver(remeasure).observe(text);
    onChange(room, function () { setLive(room.matches); });
    setLive(room.matches);

    // Tabbing to the Pause button scrolls it into view, which on the pinned stage lands inside the dive, where
    // the drawing's animations wait. So a frame later, once Safari has made that scroll, the stage goes back to
    // the top. Not for a click, or for focus that comes back to the window inside the dive.
    var hold = art.querySelector('.pause');
    if (hold) hold.addEventListener('focus', function () {
      if (!live || art.classList.contains('is-diving')) return;
      requestAnimationFrame(function () {
        var y = -track.getBoundingClientRect().top;
        if (live && y > 0 && y < DIVE * geo.vh && hold.matches(':focus-visible')) window.scrollBy(0, -y);
      });
    });

    stops.push(function () {
      if (!live) return null;
      var top = window.scrollY + track.getBoundingClientRect().top, vh = geo.vh, list = [top];
      each(PARTS, function (part) { if (!part.clip) list.push(top + (DIVE + part.at + 0.1 * STOP) * vh); });
      return list;
    });
  }

  // The race. Without the script both races show their last frame. With it, one shows at a time, In
  // memory first, and plays from the start when it comes into view, or shows its last frame at once
  // under Reduce Motion. Screen readers get each lane's time for all 32 GB, not the frames in between.
  function race() {
    var sec = document.querySelector('.race');
    if (!sec) return;
    var controls = sec.querySelector('.race-controls');
    var clock = sec.querySelector('.race-clock-value');
    var label = sec.querySelector('.race-clock-label');
    var buttons = sec.querySelectorAll('.segmented button');
    var replay = sec.querySelector('.race-replay');
    var figures = sec.querySelectorAll('.race-group');
    if (!controls || !clock || !label || buttons.length !== 2 || !replay || figures.length !== 2) return;
    var groups = [];
    each(figures, function (fig) {
      var lanes = [];
      each(fig.querySelectorAll('.lane'), function (li) {
        var big = li.querySelector('.lane-big');
        var result = li.querySelector('.lane-result');
        var time = big.getAttribute('data-time');
        var spoken = document.createElement('span');
        spoken.className = 'sr-only';
        spoken.textContent = time + ' for all 32 GB';
        result.setAttribute('aria-hidden', 'true');
        li.appendChild(spoken);
        lanes.push({
          fill: li.querySelector('.lane-fill'), big: big, small: li.querySelector('.lane-small'),
          rate: parseFloat(li.style.getPropertyValue('--rate')), time: time,
        });
      });
      groups.push({ fig: fig, end: parseFloat(fig.getAttribute('data-end')), speed: parseFloat(fig.getAttribute('data-speed') || '1'), lanes: lanes });
    });

    var mode = 0, raf = 0, played = false, printing = false;
    controls.hidden = false;
    sec.classList.add('is-live');

    function paint(g, t) {
      var ended = t >= g.end;
      clock.textContent = (t < 10 ? t.toFixed(1) : t.toFixed(0)) + ' s';
      g.lanes.forEach(function (l) {
        var read = Math.min(32, l.rate * t), done = read >= 32;
        l.fill.style.width = (read / 32 * 100) + '%';
        l.big.textContent = done ? l.time : read.toFixed(1) + ' GB';
        l.small.textContent = done ? '32 GB read' : ended ? l.time + ' for all 32 GB' : 'reading…';
      });
    }
    // Shows race n: from the start when `play` is set (at once under Reduce Motion), at its first frame
    // when `play` is false, waiting to come into view.
    function show(n, play) {
      mode = n;
      cancelAnimationFrame(raf);
      raf = 0;
      each(figures, function (fig, i) { fig.hidden = i !== n; });
      each(buttons, function (b, i) { b.setAttribute('aria-pressed', i === n ? 'true' : 'false'); });
      var g = groups[n];
      label.textContent = g.speed > 1 ? 'Elapsed, shown at ' + g.speed + '× speed' : 'Elapsed';
      if (!play) { paint(g, 0); return; }
      played = true;
      if (still.matches) { paint(g, g.end); return; }
      var t0 = performance.now();
      (function tick(now) {
        var t = Math.min(g.end, (now - t0) / 1000 * g.speed);
        paint(g, t);
        raf = t < g.end ? requestAnimationFrame(tick) : 0;
      })(t0);
    }

    // Reduce Motion turned on during a run ends it at its last frame.
    onChange(still, function () {
      if (!still.matches || !raf) return;
      cancelAnimationFrame(raf);
      raf = 0;
      paint(groups[mode], groups[mode].end);
    });
    // On paper both races show their last frame, as they do without the script.
    window.addEventListener('beforeprint', function () {
      printing = true;
      cancelAnimationFrame(raf);
      raf = 0;
      controls.hidden = true;
      sec.classList.remove('is-live');
      each(groups, function (g) { g.fig.hidden = false; paint(g, g.end); });
    });
    window.addEventListener('afterprint', function () {
      printing = false;
      controls.hidden = false;
      sec.classList.add('is-live');
      each(groups, function (g, i) { g.fig.hidden = i !== mode; });
      paint(groups[mode], played ? groups[mode].end : 0);
    });

    each(buttons, function (b, i) { b.addEventListener('click', function () { show(i, true); }); });
    replay.addEventListener('click', function () { show(mode, true); });
    if (!IO || still.matches) { show(0, true); return; }
    show(0, false);
    // While printing, it waits to be seen again, so that it doesn't start on paper.
    whenSeen(sec.querySelector('.race-groups'), 0.35, function () {
      if (printing) return false;
      if (!played) show(mode, true);
    });
  }

  // The routes. Where the window is tall enough, .is-live holds the diagram in view (styles.css): beside
  // the steps, or at the top of a narrow screen. The step whose top has passed a line across the screen
  // (the middle, or lower down where the diagram sits on top of the steps) is then the one the diagram
  // shows. The line is an IntersectionObserver root shrunk to it, so the step is worked out again when one
  // of the steps' edges crosses it, and also when the diagram comes into view, after a jump that crossed
  // no edge (End, a link). In a shorter window the diagram scrolls away with the page, so it shows the
  // first step, as it does without the script. Data moves on the diagram's links for a few seconds
  // whenever it changes or comes into view (.is-flowing).
  function roam() {
    var sec = document.querySelector('.roam');
    if (!sec || !IO) return;
    var stage = sec.querySelector('.roam-stage');
    var items = sec.querySelectorAll('.roam-steps > li');
    if (!stage || items.length !== 4) return;
    var room = window.matchMedia('(min-height: 600px)');
    var narrow = window.matchMedia('(max-width: 899px)');
    var live = false, active = -1, io = null;

    // The line, in pixels from the top of the window.
    function line() { return Math.round(window.innerHeight * (narrow.matches ? 0.7 : 0.5)); }
    function flow() { if (!still.matches) replayClass(stage, 'is-flowing'); }
    function show(n) {
      if (n === active) return;
      active = n;
      stage.setAttribute('data-state', String(n));
      each(items, function (li, i) { li.classList.toggle('is-active', i === n); });
      flow();
    }
    function update() {
      if (!live) return;
      var y = line(), n = 0;
      each(items, function (li, i) { if (li.getBoundingClientRect().top <= y) n = i; });
      show(n);
    }
    // The margins are in pixels, built again when the window changes size: the spec resolves a margin's
    // percentages against the window's width, even at the top and bottom.
    function refresh() {
      live = room.matches;
      sec.classList.toggle('is-live', live);
      if (io) io.disconnect();
      io = null;
      if (!live) { show(0); return; }
      var y = line();
      io = new IntersectionObserver(update, { rootMargin: -y + 'px 0px ' + (y - window.innerHeight) + 'px 0px' });
      each(items, function (li) { io.observe(li); });
      update();
    }

    window.addEventListener('resize', refresh);
    refresh();
    new IntersectionObserver(function (entries) {
      if (!entries[0].isIntersecting) return;
      update();
      flow();
    }, { threshold: 0.4 }).observe(stage);
    stops.push(function () {
      if (!live) return null;
      var y = window.scrollY - line() + 1;
      return [].map.call(items, function (li) { return li.getBoundingClientRect().top + y; });
    });
  }

  // The pairing codes. styles.css shows them settled; .is-armed (only with motion) puts the reels back at
  // their first letter and hides what comes after, and .is-run plays them to the end.
  function pair() {
    var sec = document.querySelector('.pair');
    var scene = sec && sec.querySelector('.pair-scene');
    var replay = sec && sec.querySelector('.pair-replay');
    if (!scene || !replay || !IO || still.matches) return;
    sec.classList.add('is-armed');
    replay.hidden = false;
    replay.addEventListener('click', function () { replayClass(sec, 'is-run'); });
    whenSeen(scene, 0.6, function () { replayClass(sec, 'is-run'); });
  }

  pause();
  see();
  race();
  roam();
  pair();
})();
