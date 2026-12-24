// The boarding pass film as one paused GSAP timeline; window.seek(t) draws the frame at t.
// 96 BPM: a beat is 0.625 s, a bar 2.5 s, the film 10 bars.

// ---- the design, exported from kann-was as boarding-pass.svg ---------------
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
// The two edits of the chat, as the app applied them.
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
const holder = (...svgs) => {
  const e = el('<div class="design"></div>');
  e.append(...svgs);
  return e;
};

const S = P(0.56, 0.76),
  CX = P(640, 432),
  BX = CX - 490 * S,
  BY = P(76, 340); // the artboard in the 1280 × 720 or 864 × 1536 window
const ay = (y) => BY + y * S;
const cam = P({ x: 640, y: 360, z: 1.5 }, { x: 432, y: 768, z: 1.25 }),
  FULL = { ...cam };
const AT = [CX, P(352, 722)]; // where the card opens
const cur = { x: P(1000, 780), y: P(640, 1080), s: 0 },
  card = { x: 0, y: 0, s: P(1, 1.2), sx: 1, sy: 1, r: 9 };
const st = { open: 0, layers: 0, type: 0, ask: 0, turn: 0, scroll: 0, wave: 0, press: 1, msg: 0 };
const ASKS = [
  [
    "Swap the burgundy for sunny yellow",
    "Swapped the burgundy for sunny yellow, with dark text on top.",
  ],
  ["Upgrade Mr. Jackson to First, seat 1A", "Mr. Jackson now flies First, in seat 1A."],
];
const MSG = "Sunny yellow, First class";

// ---- 1 · hook, 0 to 2.5 ---------------------------------------------------
gsap.set("#s1", { visibility: "visible" });
tl.set("#s1", { visibility: "hidden" }, 2.52);
const w1 = $("#w1"),
  w2 = $("#w2"),
  w3 = $("#w3");
{
  const space = 48,
    line = w2.offsetWidth + space + w3.offsetWidth,
    left = (W - P(line + 90 + 420, line)) / 2;
  gsap.set([w1, w2], { left });
  gsap.set(w3, { left: left + w2.offsetWidth + space });
  gsap.set(w1, { top: P(350, 400) });
  gsap.set([w2, w3], { top: P(538, 588) });
  // The card lives in the camera's window, which is FULL.z times smaller.
  Object.assign(card, { x: P((left + line + 90 + 210) / FULL.z, CX), y: P(352, 928) });
}
[
  [w1, 0.02],
  [w2, 0.3125],
  [w3, 0.625],
].forEach(([w, at]) => {
  ft(
    w,
    { y: 90, scaleY: 1.5, scaleX: 0.7, opacity: 0, transformOrigin: "0 100%" },
    { y: 0, scaleX: 1, scaleY: 1, duration: 0.45, ease: "back.out(2.2)" },
    at,
  );
  tl.set(w, { opacity: 1 }, at);
});
const rest = card.y;
card.y = -400;
tl.fromTo(
  card,
  { y: -400, sx: 0.85, sy: 1.25 },
  { y: rest, duration: 0.24, ease: "power2.in", immediateRender: false },
  0.7,
);
tl.to(card, { sx: 1.18, sy: 0.8, duration: 0.07 }, 0.94).to(
  card,
  { sx: 1, sy: 1, duration: 0.55, ease: "elastic.out(1.1,.4)" },
  1.01,
);
tl.to([w1, w2, w3], { y: 14, duration: 0.07, stagger: 0.02 }, 0.94).to(
  [w1, w2, w3],
  { y: 0, duration: 0.45, ease: "elastic.out(1,.4)" },
  1.02,
);
tl.to(card, { r: -7, duration: 0.22, ease: "back.out(3)" }, 1.25).to(
  card,
  { r: 6, duration: 0.22, ease: "back.out(3)" },
  1.5625,
);
tl.to([w1, w2, w3], { x: 46, duration: 0.2, ease: "power2.out" }, 1.72).to(
  [w1, w2, w3],
  { x: -1700, duration: 0.42, ease: "power3.in", stagger: 0.03 },
  1.92,
);
tl.to(card, { x: AT[0], y: AT[1], r: 0, s: 0.84, duration: 0.56, ease: "power3.inOut" }, 1.94);

// ---- 2 · import it, 2.5 to 6.25 ------------------------------------------
show("#s2", 2.15, 15.1);
const open2 = { r: 0 };
tl.to(open2, { r: P(1150, 1400), duration: 0.36, ease: "expo.in" }, 2.15);
const camEl = $("#cam"),
  over = $("#over"),
  before = design(),
  after = recolor(design());
const upgraded = Object.keys(upgrade).map((words) => {
  const old = text(after, words),
    t = old.cloneNode(true);
  upgrade[words](t);
  old.after(t);
  return [old, t];
});
const b2 = holder(before),
  b2b = holder(after);
for (const b of [b2, b2b]) gsap.set(b, { x: BX, y: BY, scale: S });
b2b.style.boxShadow = "none";
camEl.append(b2, b2b);
const isl = (cls, style, html) => {
  const e = el(`<div class="island ${cls}" style="${style}">${html}</div>`);
  camEl.append(e);
  return e;
};
const ib = (d, c = "") => `<div class="ib ${c}">${icon(d)}</div>`;
const label = el(
  `<div class="board-label" style="left:${BX}px;top:${BY - 21}px;font-size:12px">Boarding Pass</div>`,
);
camEl.append(label);
const nav = isl(
  "bar",
  "left:10px;top:10px",
  `<div class="chip">${icon(I.home)}kann-was</div>${ib(I.plus)}${ib(I.open)}${ib(I.layers)}`,
);
const doc = isl(
  "bar",
  `left:${P(480, 272)}px;top:10px;width:320px`,
  `${ib(I.undo, "off")}${ib(I.redo, "off")}<div class="tab" style="display:grid"><span id="fig">• Boarding Pass.fig</span><span id="kw"></span></div>`,
);
const act = isl(
  "bar",
  "right:10px;top:10px",
  `<div id="branch" class="ib" style="position:relative">${icon(I.branch)}<div id="unsaved"></div></div><div id="save" class="chip" style="border-radius:8px">Save</div><div class="chip dark">${icon(I.out)}Export SVG</div><div style="width:8px"></div>${ib(I.side)}`,
);
const tools = isl(
  "",
  `left:10px;top:${P(257, 665)}px;width:44px;padding:6px;display:flex;flex-direction:column;align-items:center;gap:2px`,
  `${ib(I.sel, "on")}${ib(I.rect)}${ib(I.text)}${ib(I.oval)}<div style="width:18px;height:1px;background:var(--border)"></div>${ib(I.hand)}`,
);
const sum = isl(
  "bar",
  "left:10px;bottom:10px;padding:0 14px;gap:8px;color:var(--muted);font-size:12px",
  `${icon(I.layers)}<span id="count" style="width:56px"></span><div style="width:1px;height:16px;background:var(--border)"></div>980 × 1004`,
);
const find = isl(
  "bar",
  `left:${P(429, 221)}px;bottom:10px;width:318px;border-radius:22px;padding:0 9px 0 16px;color:var(--muted)`,
  `<div style="flex:1;white-space:nowrap">Search all pages…</div>${icon(I.find)}`,
);
const ask = isl(
  "bar",
  `left:${P(757, 549)}px;bottom:10px;border-radius:22px;padding:0 17px 0 12px;gap:7px;font-weight:500`,
  `${icon(I.sparkle, 'style="color:#3b82f6"')}Ask AI`,
);
const zoom = isl(
  "bar",
  "right:10px;bottom:10px;width:138px;justify-content:space-between;color:var(--muted)",
  `${ib(I.minus)}${Math.round(S * 100)}%${ib(I.plus)}`,
);
const burst = el(
  `<div style="position:absolute;left:${CX}px;top:${ay(190)}px;transform:scale(${P(1, 1.4)})"></div>`,
);
camEl.append(burst);
const chat = isl(
  "",
  "",
  `<div class="head">${icon(I.sparkle)}AI edits<span style="flex:1"></span>${icon(I.close, 'style="width:16px;height:16px;color:var(--muted)"')}</div>
  <div id="turn"><div id="turns">${ASKS.map(([asked, answer]) => `<div><div class="asked">${asked}<small>About the whole design</small></div><div class="answer"><div class="a1" style="color:var(--muted);font-size:12px"><span class="dot" style="background:var(--blue)"></span>Working…</div><div class="a2"><span class="dot" style="background:#1a7f37"></span><span style="color:#1a7f37;font-size:12px">Applied as one undo step</span><br><span style="line-height:1.7;white-space:nowrap">${answer}</span></div></div></div>`).join("")}</div></div>
  <div id="composer"><span id="typed"></span><span class="caret"></span><span id="ph" style="color:var(--muted)">Describe a change, or ask about the selection…</span><small>About the whole design</small><div id="send">${icon(I.send)}</div></div>`,
);
chat.id = "chat";
const ring = el('<div class="ring" style="width:44px;height:44px;margin:-22px"></div>'),
  curEl = el(`<div class="cursor">${cursorSvg}</div>`);
over.append(ring, curEl);
const click = (x, y, at) => {
  tl.set(ring, { x, y }, at);
  tl.fromTo(
    ring,
    { scale: 0.1, opacity: 0.9 },
    { scale: 1, opacity: 0, duration: 0.45, ease: "power2.out", immediateRender: false },
    at,
  );
  tl.to(st, { press: 0.8, duration: 0.06 }, at - 0.06).to(
    st,
    { press: 1, duration: 0.25, ease: "back.out(3)" },
    at,
  );
};
const mid = (e) => [
  e.parentElement.offsetLeft + e.offsetLeft + e.offsetWidth / 2,
  e.parentElement.offsetTop + e.offsetTop + e.offsetHeight / 2 + 2,
];
const onSave = mid($("#save")),
  onBranch = mid($("#branch")),
  onAsk = P([806, 690], [600, 1506]);

// The card lands, is clicked, and lets the design out.
tl.to(card, { sx: 1.14, sy: 0.86, duration: 0.07 }, 2.5).to(
  card,
  { sx: 1, sy: 1, duration: 0.5, ease: "elastic.out(1.1,.4)" },
  2.57,
);
tl.to(cam, { y: AT[1], z: P(1.72, 1.42), duration: 0.6, ease: "power2.out" }, 2.52);
tl.to(cur, { s: 1, duration: 0.2, ease: "back.out(2)" }, 2.62).to(
  cur,
  { x: AT[0] + 50, y: AT[1] + 48, duration: 0.46, ease: "power3.out" },
  2.62,
);
click(AT[0] + 50, AT[1] + 48, 3.125);
tl.to(card, { s: 0.72, duration: 0.09, ease: "power2.out" }, 3.05).to(
  card,
  { s: 0.98, duration: 0.12, ease: "power2.out" },
  3.14,
);
tl.to(
  card,
  { x: P(590, 382), y: 32, s: 0.07, r: -20, duration: 0.6, ease: "power3.inOut" },
  3.26,
).to(card, { s: 0, duration: 0.12, ease: "power2.in" }, 3.84);
tl.to(cam, { ...FULL, duration: 1.05, ease: "power3.inOut" }, 3.1);
gsap.set("#fig", { opacity: 0 });
gsap.set("#kw", { opacity: 0 });
gsap.set("#unsaved", { scale: 0 });
ft("#fig", { scale: 0.3 }, { scale: 1, duration: 0.45, ease: "back.out(2.6)" }, 3.86);
tl.set("#fig", { opacity: 1 }, 3.86);
tl.fromTo(
  st,
  { open: 0 },
  { open: 1, duration: 0.6, ease: "back.out(1.25)", immediateRender: false },
  3.14,
);
const layers = $$(".layer", before),
  seat = { left: 0, right: 0 };
for (const layer of layers) {
  const box = layer.getBBox(),
    cx = box.x + box.width / 2,
    cy = box.y + box.height / 2,
    i = seat[cx < 490 ? "left" : "right"]++,
    k = layers.indexOf(layer);
  const at = 3.22 + i * 0.031;
  ft(
    layer,
    {
      x: 490 - cx,
      y: 470 - cy,
      scale: 0.12,
      rotation: (rnd(k) - 0.5) * 130,
      opacity: 0,
      transformOrigin: "50% 50%",
    },
    { x: 0, y: 0, scale: 1, rotation: 0, duration: 0.72, ease: "back.out(1.15)" },
    at,
  );
  tl.set(layer, { opacity: 1 }, at);
}
tl.to(st, { layers: 82, duration: 1.7, ease: "power1.inOut" }, 3.25);
ft(label, { opacity: 0 }, { opacity: 1, duration: 0.3 }, 4.3);
const inn = { duration: 0.6, ease: "back.out(1.5)" };
[
  [doc, { y: -90 }, 3.3],
  [nav, { y: -90 }, 4.0],
  [act, { y: -90 }, 4.05],
  [tools, { x: -90 }, 4.1],
  [sum, { y: 90 }, 4.14],
  [find, { y: 90 }, 4.19],
  [ask, { y: 90 }, 4.23],
  [zoom, { y: 90 }, 4.28],
].forEach(([e, from, at]) => ft(e, from, { x: 0, y: 0, ...inn }, at));
tl.to(cur, { x: P(985, 780), y: P(470, 1080), duration: 0.7, ease: "power2.inOut" }, 3.4);
// Saving makes it a .kw file.
const saveAs = (at) => {
  tl.to("#save", { backgroundColor: "#dfe4e8", scale: 0.93, duration: 0.07 }, at - 0.04).to(
    "#save",
    { backgroundColor: "#f1f3f4", scale: 1, duration: 0.35, ease: "back.out(3)" },
    at + 0.05,
  );
};
tl.to(cur, { x: onSave[0], y: onSave[1], duration: 0.42, ease: "power3.inOut" }, 5.18);
click(...onSave, 5.625);
saveAs(5.625);
tl.to("#fig", { y: -22, opacity: 0, duration: 0.16, ease: "power2.in" }, 5.63);
ft("#kw", { y: 22 }, { y: 0, opacity: 1, duration: 0.35, ease: "back.out(2)" }, 5.77);

// ---- 3 · just ask, 6.25 to 14.4 ------------------------------------------
tl.to(cur, { x: onAsk[0], y: onAsk[1], duration: 0.5, ease: "power3.inOut" }, 6.02);
click(...onAsk, 6.5625);
tl.to(ask, { backgroundColor: "#e4edfe", duration: 0.12 }, 6.5625);
ft(
  chat,
  { scale: 0, opacity: 0 },
  { scale: 1, opacity: 1, duration: 0.5, ease: "back.out(1.6)" },
  6.6,
);
tl.to(
  cam,
  {
    ...P({ x: 655, y: 575, z: 3.1 }, { x: 432, y: 1230, z: 2.15 }),
    duration: 0.75,
    ease: "power3.inOut",
  },
  6.44,
);
tl.to(cur, { x: P(880, 640), y: P(700, 1522), duration: 0.5, ease: "power2.inOut" }, 6.78);
const turnEls = $$("#turns > div");
gsap.set([".a1", ".a2"], { opacity: 0 });
function send(i, typeAt, at, done) {
  tl.set(st, { ask: i, type: 0 }, typeAt - 0.01)
    .to(st, { type: 1, duration: at - typeAt - 0.12, ease: "none" }, typeAt)
    .set(st, { type: 0 }, at);
  tl.fromTo(
    "#send",
    { scale: 1 },
    { scale: 0.75, duration: 0.08, immediateRender: false },
    at - 0.05,
  ).to("#send", { scale: 1, duration: 0.4, ease: "back.out(3)" }, at + 0.03);
  ft(
    $(".asked", turnEls[i]),
    { scale: 0.8, y: 60, transformOrigin: "0 100%" },
    { scale: 1, y: 0, duration: 0.4, ease: "back.out(1.6)" },
    at,
  );
  tl.to($(".a1", turnEls[i]), { opacity: 1, duration: 0.12 }, at + 0.16);
  tl.set($(".a1", turnEls[i]), { opacity: 0 }, done).set(
    $(".a2", turnEls[i]),
    { opacity: 1 },
    done,
  );
}
send(0, 7.1875, 8.125, 8.75);
tl.to(st, { turn: 1, duration: 0.35, ease: "back.out(1.3)" }, 8.125);
tl.to(
  cam,
  {
    ...P({ x: 640, y: 340, z: 1.95 }, { x: 432, y: 860, z: 1.32 }),
    duration: 0.62,
    ease: "power3.inOut",
  },
  8.14,
);
tl.to(cam, { z: P(2.02, 1.36), duration: 0.9, ease: "sine.inOut" }, 8.8);
// The yellow spreads from the header over the whole design.
tl.to(st, { wave: 1100, duration: 0.7, ease: "power2.out" }, 8.75);
[b2, b2b].forEach((b) =>
  tl
    .to(b, { scale: S * 0.985, x: BX + 490 * S * 0.015, duration: 0.1, ease: "power2.out" }, 8.6)
    .to(b, { scale: S, x: BX, duration: 0.8, ease: "elastic.out(1.2,.4)" }, 8.75),
);
for (let i = 0; i < 26; i++) {
  const a = (i / 26) * Math.PI * 2,
    r1 = 90,
    r2 = 270 + rnd(i) * 110,
    p = el(
      `<div style="position:absolute;width:${i % 2 ? 6 : 28}px;height:6px;margin:-3px;border-radius:3px;background:${["#ffc83d", "#1f1b16", "#ff6b4a"][i % 3]}"></div>`,
    );
  burst.append(p);
  gsap.set(p, { rotation: (a * 180) / Math.PI, opacity: 0 });
  tl.set(p, { opacity: 1 }, 8.76);
  tl.fromTo(
    p,
    { x: Math.cos(a) * r1, y: Math.sin(a) * r1 * 0.6, scale: 1 },
    {
      x: Math.cos(a) * r2,
      y: Math.sin(a) * r2 * 0.7,
      scale: 0,
      duration: 0.6 + rnd(i + 40) * 0.25,
      ease: "power3.out",
      immediateRender: false,
    },
    8.76,
  );
}
// The second message, read closely where it changes the pass.
tl.to(
  cam,
  {
    ...P({ x: 655, y: 545, z: 2.75 }, { x: 432, y: 1215, z: 2.15 }),
    duration: 0.7,
    ease: "power3.inOut",
  },
  9.7,
);
send(1, 10.3125, 11.25, 11.875);
tl.to(st, { scroll: 1, duration: 0.35, ease: "back.out(1.3)" }, 11.25);
tl.to(
  cam,
  {
    ...P({ x: 750, y: 316, z: 3.1 }, { x: 595, y: 722, z: 2.85 }),
    duration: 0.6,
    ease: "power3.inOut",
  },
  11.27,
);
tl.to(cam, { z: P(3.26, 3), duration: 0.7, ease: "sine.inOut" }, 11.9);
upgraded.forEach(([old, t], i) => {
  const at = 11.875 + i * 0.3125,
    box = t.getBBox(),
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
  tl.to(old, { scale: 0, transformOrigin: "50% 50%", duration: 0.1, ease: "power2.in" }, at - 0.1);
  ft(
    t,
    { scale: 0, transformOrigin: "50% 50%" },
    { scale: 1, duration: 0.7, ease: "elastic.out(1.3,.4)" },
    at,
  );
  ft(
    glow,
    { scale: 0, transformOrigin: "50% 50%" },
    { scale: 1, duration: 0.35, ease: "back.out(2.5)" },
    at,
  );
  tl.to(glow, { opacity: 0, duration: 0.4 }, 13.0);
});
tl.to(chat, { scale: 0, opacity: 0, duration: 0.25, ease: "back.in(1.5)" }, 12.62).to(
  ask,
  { backgroundColor: "#fff", duration: 0.2 },
  12.62,
);
tl.to(cam, { ...FULL, duration: 0.8, ease: "power3.inOut" }, 12.55);
// Saved again, it has changes to commit.
const LAST = P({ x: 772, y: 292, z: 1.88 }, { x: 520, y: 600, z: 1.6 });
tl.to(cam, { ...LAST, duration: 0.8, ease: "power3.inOut" }, 13.5);
tl.to(cur, { x: onSave[0], y: onSave[1], duration: 0.6, ease: "power3.inOut" }, 13.1);
click(...onSave, 13.75);
saveAs(13.75);
tl.to("#unsaved", { scale: 1, duration: 0.4, ease: "back.out(4)" }, 13.86);
tl.to(cur, { x: onBranch[0], y: onBranch[1], duration: 0.36, ease: "power3.inOut" }, 13.96);
click(...onBranch, 14.375);
tl.to("#branch", { backgroundColor: "#dfe4e8", duration: 0.08 }, 14.375);
tl.to(cur, { s: 0, duration: 0.15 }, 14.6);

// ---- 4 · commit it, 14.4 to 18.6 -----------------------------------------
show("#s4", 14.5, 21.4);
const finished = recolor(design());
for (const words in upgrade) upgrade[words](text(finished, words));
const b4 = holder(finished),
  b0 = holder(design());
$("#stage").prepend(b0, b4);
ft("#dark4", { yPercent: 100 }, { yPercent: 0, duration: 0.5, ease: "power4.inOut" }, 14.5);
ft(
  b4,
  {
    x: W / 2 + (BX - LAST.x) * LAST.z,
    y: H / 2 + (BY - LAST.y) * LAST.z,
    scale: S * LAST.z,
    rotationY: 0,
    rotationX: 0,
    borderRadius: 0,
    boxShadow: "0 40px 90px rgba(0,0,0,0)",
  },
  {
    x: P(1112, 262),
    y: P(150, 118),
    scale: P(0.7, 0.56),
    rotationY: -20,
    rotationX: 4,
    borderRadius: 40,
    boxShadow: "0 40px 90px rgba(0,0,0,.5)",
    duration: 0.8,
    ease: "power4.inOut",
  },
  14.5,
);
tl.set([b2, b2b, label], { visibility: "hidden" }, 14.5);
tl.to(b4, { rotationY: -10, x: P(1108, 258), duration: 2.9, ease: "sine.inOut" }, 15.3);
ft(
  "#code",
  { x: -1250, rotationY: 50, transformOrigin: "50% 50%" },
  { x: 0, rotationY: 7, duration: 0.75, ease: "back.out(1.1)" },
  14.75,
);
tl.to("#code", { rotationY: 3, duration: 2.6, ease: "sine.inOut" }, 15.5);
const sw = (c) => `<span class="sw" style="background:${c}"></span>`,
  key = (k) => `<span class="p">${k}</span>`,
  str = (s) => `<span class="st">"${s}"</span>`;
const gap = '<span style="color:#6b645a">  ⋯</span>';
// Lines of the committed diff; "⋯" stands for what is left out.
const L = [
  ["", '<span class="n">iPhone-13-13-Pro-2</span> = <span class="k">frame</span> {'],
  ["del", `  ${key("fill")}: ${sw("#5c0931")}#5C0931,`],
  ["add", `  ${key("fill")}: ${sw("#ffc83d")}#FFC83D,`],
  ["", gap],
  ["", '  <span class="n">Business</span> = <span class="k">text</span> {'],
  ["del", `    ${key("contents")}: ${str("Business")},`],
  ["add", `    ${key("contents")}: ${str("First")},`],
  ["", gap],
  ["", '  <span class="n">_4E</span> = <span class="k">text</span> {'],
  ["del", `    ${key("contents")}: ${str("4E")},`],
  ["add", `    ${key("contents")}: ${str("1A")},`],
];
L.forEach(([c, html], i) => {
  const ln = el(
      `<div class="ln ${c}"><s>${c === "del" ? "−" : c === "add" ? "+" : ""}</s><span>${html}</span></div>`,
    ),
    change = Math.floor(i / 4);
  $("#lines").append(ln);
  const at = c === "add" ? 15.9375 + change * 0.3125 : 15.05 + i * 0.045;
  ft(
    $("span", ln),
    { x: -60, opacity: 0 },
    { x: 0, opacity: 1, duration: 0.35, ease: "power3.out" },
    at,
  );
  if (c === "del") {
    const flash = 15.86 + change * 0.3125;
    gsap.set(ln, { backgroundColor: "rgba(255,107,74,0)" });
    gsap.set($("s", ln), { opacity: 0 });
    tl.to(ln, { backgroundColor: "rgba(255,107,74,.5)", duration: 0.08 }, flash)
      .to(ln, { backgroundColor: "rgba(255,107,74,.17)", duration: 0.4 }, flash + 0.08)
      .to($("s", ln), { opacity: 1, duration: 0.05 }, flash);
  }
  if (c === "add") {
    ft(ln, { height: 0 }, { height: 52, duration: 0.3, ease: "back.out(1.6)" }, at);
    tl.fromTo(
      ln,
      { backgroundColor: "rgba(80,200,130,.6)" },
      { backgroundColor: "rgba(80,200,130,.17)", duration: 0.5, immediateRender: false },
      at,
    );
  }
});
ft(
  "#stat",
  { scale: 0, transformOrigin: "100% 50%" },
  { scale: 1, duration: 0.4, ease: "back.out(2.5)" },
  16.5625,
);
ft("#commit", { y: 160 }, { y: 0, duration: 0.5, ease: "back.out(1.4)" }, 16.3);
tl.to(st, { msg: 1, duration: 0.62, ease: "none" }, 16.72);
const cur4 = $("#cur4");
cur4.innerHTML = `<div class="cursor">${cursorSvg}</div>`;
gsap.set(cur4, { position: "absolute", left: 0, top: 0 });
gsap.set("#cur4 .cursor", { scale: 2.1, transformOrigin: "0 0" });
ft(
  cur4,
  { x: P(1240, 1000), y: P(1150, 1990) },
  { x: P(905, 868), y: P(872, 1466), duration: 0.6, ease: "power3.out" },
  16.8,
);
tl.to("#cur4 .cursor", { scale: 1.7, duration: 0.07 }, 17.43).to(
  "#cur4 .cursor",
  { scale: 2.1, duration: 0.3, ease: "back.out(3)" },
  17.5,
);
tl.to("#go", { scale: 0.92, duration: 0.07 }, 17.43)
  .to("#go", { scale: 1, duration: 0.5, ease: "elastic.out(1.2,.4)" }, 17.5)
  .to("#go", { backgroundColor: "#50c882", duration: 0.1 }, 17.5);
gsap.set("#go2", { opacity: 0 });
gsap.set("#go2 path", { strokeDasharray: "1 2", strokeDashoffset: 1 });
tl.set("#go1", { opacity: 0 }, 17.52)
  .set("#go2", { opacity: 1 }, 17.52)
  .to("#go2 path", { strokeDashoffset: 0, duration: 0.3, ease: "power2.out" }, 17.52);
tl.to("#code", { x: -1250, rotationY: 40, duration: 0.42, ease: "power3.in" }, 18.4);
tl.to(cur4, { y: P(1200, 2040), duration: 0.3, ease: "power2.in" }, 18.4);

// ---- 5 · both versions in git, 18.6 to 21.25 ------------------------------
// Side by side above their commits in 16:9, one below the other beside them in 9:16.
const K = P(0.6, 0.46),
  OLD = P({ x: 580 - 490 * K, y: 226 }, { x: 195, y: 575 }),
  NEW = P({ x: 1340 - 490 * K, y: 226 }, { x: 195, y: 1070 });
const NODES = [
  [...P([580, 888], [120, 806]), "7b01a0a", "Import from Figma"],
  [...P([1340, 888], [120, 1301]), "81d5c3a", MSG],
];
tl.to(
  b4,
  { ...NEW, scale: K, rotationY: 0, rotationX: 0, duration: 0.7, ease: "power3.inOut" },
  18.4,
);
ft(
  b0,
  { ...OLD, x: -900, scale: K, rotationY: 50, borderRadius: 40 },
  { x: OLD.x, rotationY: 0, duration: 0.65, ease: "back.out(1.1)" },
  18.62,
);
const h2 = $("#log h2");
h2.innerHTML = "Every version, in git."
  .split(" ")
  .map(
    (w, i) =>
      `${V && i === 2 ? "<br>" : ""}<span${i > 1 ? ' style="color:var(--yellow)"' : ""}>${w} </span>`,
  )
  .join("");
// In 9:16 the second line pops up, as it would fall through the first.
ft(
  $$("span", h2),
  { y: (i) => P(-210, i > 1 ? 0 : -620), scale: (i) => P(1, i > 1 ? 0 : 1), rotation: 10 },
  { y: 0, scale: 1, rotation: 0, duration: 0.5, ease: "back.out(1.7)", stagger: 0.07 },
  18.75,
);
$("#log svg").innerHTML =
  `<path id="trunk" pathLength="1" d="${P("M-20 888H1340", "M120 806V1301")}" fill="none" stroke="#ffc83d" stroke-width="10" stroke-linecap="round"/>${NODES.map(([x, y]) => `<circle class="commit" cx="${x}" cy="${y}" r="21" fill="#15120e" stroke="#ffc83d" stroke-width="12"/>`).join("")}`;
gsap.set("#trunk", { strokeDasharray: "1 2", strokeDashoffset: 1.02 });
tl.to("#trunk", { strokeDashoffset: 0, duration: 0.7, ease: "power2.inOut" }, 18.8);
NODES.forEach(([x, y, hash, message], i) => {
  const at = 19.0625 + i * 0.3125,
    node = el(
      `<div class="node" style="left:${P(x, 682)}px;top:${y + P(50, -62)}px"><b>${hash}</b>${message}</div>`,
    );
  $("#log").append(node);
  ft(
    $$(".commit")[i],
    { scale: 0, transformOrigin: "50% 50%" },
    { scale: 1, duration: 0.5, ease: "elastic.out(1.3,.4)" },
    at,
  );
  ft(
    node,
    { y: 40, opacity: 0 },
    { y: 0, opacity: 1, duration: 0.4, ease: "back.out(2)" },
    at + 0.05,
  );
});
tl.to($$(".commit")[1], { fill: "#ffc83d", duration: 0.15 }, 19.6875);
tl.to(b4, { y: NEW.y - 16, duration: 0.14, ease: "power2.out" }, 19.6875).to(
  b4,
  { y: NEW.y, duration: 0.5, ease: "bounce.out" },
  19.83,
);

// ---- stickers and the logo, 21.25 to 25 ------------------------------------
sticker("Import it.", ...P([70, 800, -6, 190], [90, 1340, -6, 190]), 5.0, 6.02);
sticker("Just ask.", ...P([70, 800, -5, 200], [90, 1335, -5, 200]), 12.5 + 0.3125 * 2, 14.1);
sticker("Commit it.", ...P([1120, 862, -4, 150], [205, 582, -4, 140]), 17.5, 18.36);
logo(21.25);
tl.set({}, {}, 25);

// ---- drawing what isn't a plain tween --------------------------------------
const typed = $("#typed"),
  ph = $("#ph"),
  caret = $(".caret"),
  turn = $("#turn"),
  turns = $("#turns"),
  msgText = $("#msg-text"),
  cardEl = $("#card"),
  count = $("#count"),
  s2 = $("#s2"),
  kw = $("#kw");
function apply(t) {
  camEl.style.transform =
    over.style.transform = `translate(${W / 2 - cam.x * cam.z}px, ${H / 2 - cam.y * cam.z}px) scale(${cam.z})`;
  s2.style.clipPath =
    open2.r < P(1149, 1399) ? `circle(${open2.r}px at ${P("960px 528px", "540px 902px")})` : "none";
  over.style.visibility = t < 15 ? "visible" : "hidden";
  cardEl.style.transform = `translate(${card.x}px, ${card.y}px) rotate(${card.r}deg) scale(${card.s * card.sx}, ${card.s * card.sy})`;
  // The artboard opens from the card; the layers fly out of it unscaled.
  const cut = (1 - st.open) * 50;
  b2.style.backgroundColor = "transparent";
  b2.style.boxShadow = "none";
  paper.style.inset = `${cut}%`;
  b2b.style.clipPath = `circle(${st.wave}px at 490px 200px)`;
  curEl.style.transform = `translate(${cur.x}px, ${cur.y}px) scale(${(2.2 / cam.z) * cur.s * st.press})`;
  curEl.style.transformOrigin = "0 0";
  count.textContent = `${Math.round(st.layers)} layers`;
  // A dot marks unsaved edits, from the first reply until Save.
  kw.textContent = (t >= 8.75 && t < 13.8 ? "• " : "") + "boarding-pass.kw";
  const words = ASKS[st.ask][0],
    n = Math.round(st.type * words.length);
  typed.textContent = words.slice(0, n);
  ph.style.display = n ? "none" : "inline";
  caret.style.opacity = n && n < words.length ? 1 : Math.floor(t / 0.3125) % 2 ? 0 : 1;
  turn.style.height = st.turn * 96 + "px";
  turn.style.marginTop = (st.turn - 1) * 10 + "px";
  turns.style.transform = `translateY(${-106 * st.scroll}px)`;
  msgText.textContent =
    MSG.slice(0, Math.round(st.msg * MSG.length)) + (t > 16.5 && t < 17.5 ? "|" : "");
}
const paper = el(
  '<div style="position:absolute;background:#e5e5e5;box-shadow:0 10px 40px rgba(0,0,0,.09)"></div>',
);
b2.prepend(paper);
window.seek = (t) => {
  tl.seek(t, true);
  apply(t);
  applyLogo(t);
};
seek(0);
