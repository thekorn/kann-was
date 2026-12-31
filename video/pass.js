// The boarding pass, exported from kann-was as boarding-pass.svg, and the edits the films make to it.
const YELLOW = "#ffc83d",
  INK = "#1f1b16";
const svgG = () => document.createElementNS("http://www.w3.org/2000/svg", "g");
let copies = 0;
// A copy of the design with ids of its own. Each layer sits in a group that
// brings its clip along, so it can fly in from outside its frame.
function design() {
  const own = `d${++copies}-`;
  const svg = el(PASS.slice(PASS.indexOf("<svg")).replace(/(\bid="|url\(#)/g, `$1${own}`));
  $("rect", svg).remove(); // the artboard, which .design paints
  for (const g of $$("g[clip-path]", svg)) {
    // The loop moves the shapes out of g, and g.children shrinks as it does.
    // oxlint-disable-next-line unicorn/no-useless-spread
    for (const shape of [...g.children]) {
      if (shape.tagName === "filter") {
        svg.prepend(shape);
        continue;
      }
      if (shape.tagName === "rect" && shape.getAttribute("fill") === "none") continue;
      const layer = svgG(),
        clip = svgG();
      clip.setAttribute("clip-path", g.getAttribute("clip-path"));
      clip.append(shape);
      layer.append(clip);
      layer.setAttribute("class", "layer");
      g.before(layer);
    }
    g.remove();
  }
  // The two phones. Without the part another layer covers, which would show as a hairline around it.
  for (const phone of $$("svg > rect", svg)) {
    const layer = svgG();
    phone.style.clipPath = "polygon(0 0, 390px 0, 390px 262px, 0 125px)";
    layer.setAttribute("class", "layer");
    phone.before(layer);
    layer.append(phone);
  }
  return svg;
}
// The two edits, as the app applied them.
function recolor(svg) {
  for (const e of $$("[fill]", svg)) {
    const fill = e.getAttribute("fill");
    if (fill === "#5c0931") e.setAttribute("fill", e.tagName === "rect" ? YELLOW : INK);
    if (fill === "#f8f8f8" || fill === "#ffffff") e.setAttribute("fill", INK);
  }
  return svg;
}
const text = (svg, words) => $$("text", svg).find((t) => t.textContent === words);
const upgrade = {
  Business: (t) => {
    t.textContent = "First";
    t.setAttribute("x", 596);
    t.setAttribute("text-anchor", "middle");
  },
  "4E": (t) => {
    t.textContent = "1A";
  },
};
// The upgrade on the film's timeline: "First" pops up at `at` and "1A" half a
// beat later, on a yellow glow that fades at `fade`.
function upgradeAt(svg, at, fade) {
  Object.keys(upgrade).forEach((words, i) => {
    const old = text(svg, words),
      t = old.cloneNode(true),
      pop = at + i * 0.3125;
    upgrade[words](t);
    old.after(t);
    const box = t.getBBox(),
      glow = document.createElementNS("http://www.w3.org/2000/svg", "rect");
    for (const [k, v] of Object.entries({
      x: box.x - 11,
      y: box.y - 4,
      width: box.width + 22,
      height: box.height + 8,
      rx: 9,
      fill: YELLOW,
    }))
      glow.setAttribute(k, v);
    t.before(glow);
    const origin = { transformOrigin: "50% 50%" };
    tl.to(old, { scale: 0, ...origin, duration: 0.1, ease: "power2.in" }, pop - 0.1);
    ft(t, { scale: 0, ...origin }, { scale: 1, duration: 0.7, ease: "elastic.out(1.3,.4)" }, pop);
    ft(glow, { scale: 0, ...origin }, { scale: 1, duration: 0.35, ease: "back.out(2.5)" }, pop);
    tl.to(glow, { opacity: 0, duration: 0.4 }, fade);
  });
}
const holder = (...svgs) => {
  const e = el('<div class="design"></div>');
  e.append(...svgs);
  return e;
};
