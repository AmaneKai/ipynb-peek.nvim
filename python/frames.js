// Keeps local app frames (Gradio, IFrame) running while the page re-renders the
// cells around them. A frame from the same kernel output (same data-frame and
// src) is moved into the new markup with moveBefore, which keeps its document,
// instead of being torn down and reloaded.
(() => {
  const nb = document.getElementById("notebook");
  if (!nb || !Element.prototype.moveBefore) return;
  const inner = Object.getOwnPropertyDescriptor(Element.prototype, "innerHTML");
  const outer = Object.getOwnPropertyDescriptor(Element.prototype, "outerHTML");
  const frames = root => root.querySelectorAll("iframe[data-frame]");
  const key = f => f.dataset.frame + " " + f.getAttribute("src");

  // The new markup is parsed inert, so matched frames never start loading: they
  // become placeholders, the old frames move over them, then the old nodes go.
  const swap = (root, html, insert, drop) => {
    const live = new Map([...frames(root)].map(f => [key(f), f]));
    const t = document.createElement("template");
    t.innerHTML = html;
    const moves = [];
    for (const f of frames(t.content)) {
      const old = live.get(key(f));
      if (!old) continue;
      const spot = document.createComment("");
      f.replaceWith(spot);
      moves.push([spot, old]);
    }
    insert(t.content);
    for (const [spot, old] of moves) {
      spot.parentNode.moveBefore(old, spot);
      spot.remove();
    }
    drop();
  };

  Object.defineProperty(nb, "innerHTML", {
    configurable: true,
    get() { return inner.get.call(this); },
    set(html) {
      if (!frames(this).length) return inner.set.call(this, html);
      const prev = [...this.childNodes];
      swap(this, html, f => this.append(f), () => prev.forEach(n => n.remove()));
    },
  });
  // the page replaces a single cell through outerHTML
  Object.defineProperty(Element.prototype, "outerHTML", {
    configurable: true,
    get() { return outer.get.call(this); },
    set(html) {
      if (this.parentNode !== nb || !frames(this).length) return outer.set.call(this, html);
      swap(this, html, f => this.after(f), () => this.remove());
    },
  });
})();
