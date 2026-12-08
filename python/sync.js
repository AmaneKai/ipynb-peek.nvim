// Line-level scroll sync, loaded only with line_sync on: interpolates inside and
// between the line anchors, glides instead of jumping, keeps hands off for a
// moment after the reader scrolls and marks the cursor line. With line_sync =
// "both" the reader's own scrolls and clicks move the editor cursor back, and a
// double click asks the editor to take focus at that line.
(() => {
  const nb = document.getElementById("notebook");
  const bar = document.querySelector("header.bar");
  const still = matchMedia("(prefers-reduced-motion:reduce)");
  const TAU = 40; // glide time constant, ms
  const HOLD = 1000; // hands off this long after the reader scrolls, ms
  const GAP = 40; // at most one reader position per this many ms, one request in flight
  const TRIPLE = 300; // a double click waits this long for the third press of a triple click, ms
  const token = new URLSearchParams(location.search).get("token") || "";
  let cur, cell, pos = 0, last = 0, raf = 0, own = -1, held = 0, synced = false;
  // follow: the editor takes reader positions; rho: the editor cursor's height in its
  // window, kept through a scroll so the probe does not drift with the echoes; tap: the
  // height of a click nvim has not taken yet
  let follow = false, rho = .5, tap = null, input = 0, shifted = 0, sent = "", busy = false, again = false, timer = 0, sentAt = 0;
  // where the last press landed, to tell a double click from a double-click drag;
  // pending: a double click's focus request until no third press can follow
  let down = [0, 0], pending = 0;

  // a code line's highlight spans the code box, an empty line included
  document.head.append(Object.assign(document.createElement("style"), {
    textContent: ".on{background:color-mix(in srgb,var(--accent) 13%,transparent);border-radius:2px}" +
      ".ln.on{display:inline-block;width:100%;min-height:1lh;vertical-align:top}",
  }));

  const span = a => [+a.dataset.l, +(a.dataset.e || a.dataset.l)];

  // Visible anchors around line n: p starts at or before it, q after it.
  // Anchors without a box (present mode, closed details) do not count.
  const around = n => {
    let p = null, q = null;
    for (const a of cell.querySelectorAll("[data-l]")) {
      if (!a.getClientRects().length) continue;
      if (+a.dataset.l > n) { q = a; break; }
      p = a;
    }
    return [p, q];
  };

  // Viewport y of the middle of the cursor line. Lines without an anchor (cell
  // marker, blank, trailing) are interpolated between the neighboring anchors
  // or the cell edges, so the outputs under a cell get their share of the travel.
  const lineY = () => {
    const n = cur.line, [p, q] = around(n), box = cell.getBoundingClientRect();
    let s0 = 0, y0 = box.top, s1 = Math.max(cur.lines, n) + 1, y1 = box.bottom;
    if (p) {
      const [a, b] = span(p), r = p.getBoundingClientRect();
      if (n <= b) return r.top + (n + .5 - a) / (b + 1 - a) * r.height;
      s0 = b + 1; y0 = r.bottom;
    }
    if (q) { s1 = +q.dataset.l; y1 = q.getBoundingClientRect().top; }
    return y0 + (n + .5 - s0) / (s1 - s0) * (y1 - y0);
  };

  const head = () => bar ? bar.getBoundingClientRect().bottom : 0;

  const goal = () => {
    const top = head();
    const y = scrollY + lineY() - top - cur.ratio * (innerHeight - top);
    return Math.max(0, Math.min(y, document.documentElement.scrollHeight - innerHeight));
  };

  const put = y => { scrollTo({ top: y, behavior: "instant" }); own = scrollY; };

  const stop = () => { cancelAnimationFrame(raf); raf = 0; };

  const jump = () => { stop(); put(pos = goal()); synced = true; };

  const step = t => {
    raf = 0;
    if (!cell.isConnected) return;
    const to = goal(), far = innerHeight * .6;
    let d = to - pos;
    // long trips skip ahead so the glide never takes more than a few frames
    if (Math.abs(d) > far) { pos = to - Math.sign(d) * far; d = to - pos; }
    if (Math.abs(d) < .75) { put(to); synced = true; return; }
    pos += d * (1 - Math.exp(-Math.max(1, Math.min(t - last, 100)) / TAU));
    last = t;
    put(pos);
    raf = requestAnimationFrame(step);
  };

  const glide = () => {
    synced = false;
    if (raf) return;
    pos = scrollY;
    last = performance.now() - 16;
    step(performance.now());
  };

  const locate = () => {
    cell = cur && nb.querySelector(":scope>#cell-" + cur.index);
    if (!cell) return false;
    nb.querySelectorAll(".on").forEach(e => e.classList.remove("on"));
    const [p] = around(cur.line);
    if (p && cur.line <= span(p)[1]) p.classList.add("on");
    return true;
  };

  const hold = () => { held = performance.now() + HOLD; synced = false; stop(); };

  // Cell-level sync: no line to mark, reveal the cell the way the core does.
  const drop = d => {
    cur = null;
    stop();
    nb.querySelectorAll(".on").forEach(e => e.classList.remove("on"));
    const c = nb.querySelector(":scope>#cell-" + d.index);
    if (c) c.scrollIntoView({ block: "nearest" });
    own = scrollY;
  };

  // Called by the page's cursor handler instead of its own scroll. A move the
  // reader asked for (from: "preview" or "click") is marked but never scrolled to.
  self.lineSync = d => {
    if (!d) return;
    follow = !!d.follow;
    if (d.ratio == null) return drop(d);
    const first = !cur;
    if (first || !d.from) { rho = d.ratio; sent = ""; tap = null; }
    // nvim took the click: probe from the clicked height, and since scrolloff may have
    // put the cursor elsewhere in its window, keep re-renders from pinning the page to it
    else if (d.from == "click" && tap != null) { rho = tap; tap = null; sent = ""; stop(); synced = false; }
    cur = d;
    if (!locate() || (d.from && !first) || performance.now() < held) return;
    first || document.hidden || still.matches ? jump() : glide();
  };

  // Source position at viewport y, the inverse of lineY: the cell, the offset from
  // its marker and, below its last anchor, how far into that stretch y lies.
  const at = y => {
    let c;
    for (c of nb.children) if (c.getBoundingClientRect().bottom > y) break;
    if (!c || c.dataset.index == null) return null;
    const box = c.getBoundingClientRect();
    let s0 = 0, y0 = box.top;
    y = Math.max(y, y0);
    for (const a of c.querySelectorAll("[data-l]")) {
      if (!a.getClientRects().length) continue;
      const [l, e] = span(a), r = a.getBoundingClientRect();
      if (y < r.top) return { c, line: l > s0 ? s0 + Math.floor((y - y0) / (r.top - y0) * (l - s0)) : s0 - 1 };
      if (y < r.bottom) return { c, line: l + Math.min(e - l, Math.floor((y - r.top) / r.height * (e + 1 - l))) };
      s0 = e + 1; y0 = r.bottom;
    }
    return { c, line: s0, tail: Math.round(Math.min(.999, Math.max(0, (y - y0) / (box.bottom - y0) || 0)) * 1000) / 1000 };
  };

  const ask = (action, hit, ratio) => {
    const b = { action, index: +hit.c.dataset.index, line: hit.line, ratio };
    if (hit.tail != null) b.tail = hit.tail;
    return b;
  };

  const post = b => fetch("/action?token=" + encodeURIComponent(token), {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(b),
  });

  // The line at the editor cursor's height becomes the cursor line. Newest wins:
  // a position that lands while a request is out goes when it returns.
  const probe = () => {
    timer = 0;
    if (busy) { again = true; return; }
    const top = head(), hit = at(top + rho * (innerHeight - top));
    if (!hit) return;
    const b = ask("scroll", hit, rho), key = JSON.stringify(b);
    if (key == sent) return;
    sent = key; busy = true; sentAt = performance.now();
    post(b).catch(() => {}).finally(() => {
      busy = false;
      if (again) { again = false; queue(); }
    });
  };
  const queue = () => { timer ||= setTimeout(probe, Math.max(0, sentAt + GAP - performance.now())); };

  // Input on the page, or a scroll well clear of any re-render or reflow (a
  // scrollbar drag sends no input event): only these move the editor. Find in
  // page and other scrolls the page did not make count as the reader's too.
  const user = () => follow && cur && (performance.now() < input || performance.now() - shifted > 150);
  const touch = () => { input = performance.now() + 800; };

  // A re-render or a streamed output keeps a pinned line pinned, but never
  // grabs the page back from a reader who scrolled away.
  const repin = () => { shifted = performance.now(); cur && locate() && synced && !raf && jump(); };
  new MutationObserver(repin).observe(nb, { childList: true });
  nb.addEventListener("load", repin, true);
  addEventListener("resize", repin);
  addEventListener("wheel", () => { touch(); hold(); }, { passive: true });
  addEventListener("touchmove", () => { touch(); hold(); }, { passive: true });
  addEventListener("pointerdown", e => { touch(); down = [e.clientX, e.clientY]; }, { passive: true });
  addEventListener("keydown", e => /^(Arrow|Page|Home|End| $)/.test(e.key) && (touch(), hold()));
  addEventListener("scroll", () => {
    if (Math.abs(scrollY - own) < 2) return;
    // Wheel, touch and keys stop a glide before their scroll lands, so a shift
    // mid-glide (scroll anchoring under streamed output) is layout: glide on
    // from there. So is a shift that left a pinned line in place.
    if (raf) pos = own = scrollY;
    else if (synced && cell && cell.isConnected && Math.abs(goal() - scrollY) < 2) own = scrollY;
    else {
      hold();
      if (user()) queue();
    }
  }, { passive: true });

  // A click on a code line or markdown block puts the cursor there, at the height
  // it was clicked, and once nvim confirms it the next scroll probes from that height.
  // Links, buttons, outputs and selections keep the cursor; a double click moves it once.
  const skip = "a,button,input,select,textarea,summary,label";
  nb.addEventListener("click", e => {
    if (!follow || e.button || e.detail > 1 || !getSelection().isCollapsed) return;
    if (e.target.closest(skip + ",.cell-outputs")) return;
    const hit = at(e.clientY), top = head();
    if (!hit || !hit.c.contains(e.target)) return;
    tap = Math.min(1, Math.max(0, (e.clientY - top) / (innerHeight - top)));
    post(ask("click", hit, tap)).catch(() => {});
  });

  // With line_sync = "both" a double click on the same targets, or on an output for
  // its cell's first code line, moves the cursor like a click and asks the editor to
  // take focus there.
  // Its first click has already moved the cursor in mode both, so nvim stays put.
  // Any press before the request goes drops it, so a triple click only selects.
  addEventListener("mousedown", () => { clearTimeout(pending); pending = 0; });
  nb.addEventListener("dblclick", e => {
    if (!follow || e.button || Math.hypot(e.clientX - down[0], e.clientY - down[1]) > 4 || e.target.closest(skip)) return;
    let hit = at(e.clientY), y = e.clientY;
    if (!hit || !hit.c.contains(e.target)) return;
    if (e.target.closest(".cell-outputs")) {
      const a = hit.c.querySelector("[data-l]");
      hit = { c: hit.c, line: 1 };
      if (a && a.getClientRects().length) { const r = a.getBoundingClientRect(); y = r.top + r.height / 2; }
    }
    const top = head(), ratio = Math.min(1, Math.max(0, (y - top) / (innerHeight - top))), b = ask("focus", hit, ratio);
    clearTimeout(pending);
    pending = setTimeout(() => {
      pending = 0;
      getSelection().removeAllRanges();
      tap = ratio;
      post(b).catch(() => {});
    }, TRIPLE);
  });
})();
