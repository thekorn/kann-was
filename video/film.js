// The "Coming soon" film as one paused GSAP timeline; window.seek(t) draws the frame at t.
// 96 BPM: a beat is 0.625 s, a bar 2.5 s, the film 8 bars.
// ---- the poster from examples/poster.kw -----------------------------------
function board() {
  return el(`<div class="board"><div class="b-card"></div>
    <svg class="b-halo" viewBox="0 0 440 440"><circle pathLength="1" cx="220" cy="220" r="219" fill="none" stroke="#ff6b4a" stroke-width="2" opacity=".4"/></svg>
    <div class="b-sun"></div><div class="b-hill"></div><div class="b-moon"></div>
    <div class="b-eyebrow">KANN WAS · DESIGN STUDIO</div>
    <div class="b-title">${[..."Design anything."].map((c) => `<span>${c}</span>`).join("")}</div>
    <div class="b-body">Draw shapes, set type, then move,\nrestyle and reorder every layer.</div>
    <div class="b-button">Start editing</div><div class="b-foot">Made with Zig and NanoUI</div></div>`);
}
const S = P(0.6547, 0.9),
  BX = P(221, 72),
  BY = P(88, 250); // the artboard in the 1280 × 720 or 864 × 1536 window
const SX = P(760, 240),
  SY = P(180, 130); // where the sun is drawn
const ax = (x) => BX + x * S,
  ay = (y) => BY + y * S;
const sun = { x: SX, y: SY, d: 0, c: 0 };
const CAM0 = P({ x: 800, y: 300, z: 3.4 }, { x: 432, y: 545, z: 2.9 }),
  FULL = P({ x: 640, y: 360, z: 1.5 }, { x: 432, y: 768, z: 1.25 });
const cam = { ...CAM0 };
const cur = { x: ax(SX), y: ay(SY), s: 0 };
const dot = { x: 0, y: 0, r: 0 };
const st = { type: 0, sent: 0, turn: 0, msg: 0, agent: 0, selOn: 0, press: 1, press4: 1 };
const PROMPT = "Make the sun amber and bigger",
  MSG = "Warmer sun",
  AGENT = "make every button taller";

// ---- 1 · hook, 0 to 2.5 ---------------------------------------------------
const w1 = $("#w1"),
  w2 = $("#w2"),
  q = $("#q"),
  qDot = $("#q-dot"),
  hook = $("#hook");
function layoutHook() {
  const w = w2.offsetWidth,
    qs = P(1010, 1150),
    gx = 0.2 * qs,
    gw = 0.41 * qs,
    gap = 34,
    left = (W - P(w + gap + gw, w)) / 2;
  gsap.set(w1, { left, top: P(338, 400) });
  gsap.set(w2, { left, top: P(526, 588) });
  const qx = P(left + w + gap, (W - gw) / 2) - gx,
    qy = P(545, 1205) - 0.49 * qs;
  gsap.set(q, { left: qx, top: qy, width: qs, height: qs });
  const r = (66 / 1024) * qs,
    cx = qx + (424 / 1024) * qs,
    cy = qy + (718 / 1024) * qs;
  gsap.set(qDot, { left: cx - r, top: cy - r, width: 2 * r, height: 2 * r });
  gsap.set(hook, { transformOrigin: `${cx}px ${cy}px` });
  Object.assign(dot, { x: cx, y: cy, r });
  return { cx, cy, r };
}
const hookDot = layoutHook();
gsap.set("#s1", { visibility: "visible" });
tl.set("#s1", { visibility: "hidden" }, 2.5);
ft(
  w1,
  { y: 90, scaleY: 1.5, scaleX: 0.7, opacity: 0, transformOrigin: "0 100%" },
  { y: 0, scaleX: 1, scaleY: 1, duration: 0.45, ease: "back.out(2.2)" },
  0.02,
);
tl.set(w1, { opacity: 1 }, 0.02);
ft(
  w2,
  { y: 90, scaleY: 1.5, scaleX: 0.7, opacity: 0, transformOrigin: "0 100%" },
  { y: 0, scaleX: 1, scaleY: 1, duration: 0.45, ease: "back.out(2.2)" },
  0.3125,
);
tl.set(w2, { opacity: 1 }, 0.3125);
gsap.set("#q-hook", { strokeDasharray: "1 2", strokeDashoffset: 1, opacity: 0 });
tl.set("#q-hook", { opacity: 1 }, 0.625);
tl.to("#q-hook", { strokeDashoffset: 0, duration: 0.34, ease: "power2.inOut" }, 0.625);
ft(
  qDot,
  { y: -900, scaleY: 1.5, scaleX: 0.75, transformOrigin: "50% 100%" },
  { y: 0, duration: 0.24, ease: "power2.in" },
  0.7,
);
tl.to(qDot, { scaleY: 0.6, scaleX: 1.35, duration: 0.07 }, 0.94).to(
  qDot,
  { scaleY: 1, scaleX: 1, duration: 0.5, ease: "elastic.out(1.1,.4)" },
  1.01,
);
tl.to([w1, w2], { y: 14, duration: 0.07, stagger: 0.02 }, 0.94).to(
  [w1, w2],
  { y: 0, duration: 0.45, ease: "elastic.out(1,.4)" },
  1.02,
);
tl.to(q, { rotation: -9, transformOrigin: "42% 70%", duration: 0.22, ease: "back.out(3)" }, 1.25)
  .to(q, { rotation: 7, duration: 0.22, ease: "back.out(3)" }, 1.5625)
  .to(q, { rotation: 0, duration: 0.2 }, 1.8);
tl.to(hook, { scale: 0.94, duration: 0.3, ease: "power2.out" }, 1.6).to(
  hook,
  { scale: 9, duration: 0.6, ease: "expo.in" },
  1.9,
);
tl.set("#dot", { visibility: "visible" }, 1.9).set("#dot", { visibility: "hidden" }, 3.05);
tl.set(qDot, { visibility: "hidden" }, 1.9);
tl.fromTo(
  dot,
  { r: hookDot.r * 0.94 },
  { r: 1750, duration: 0.6, ease: "expo.in", immediateRender: false },
  1.9,
);

// ---- 2 · draw it, 2.5 to 6.25 --------------------------------------------
show("#s2", 2.4, 10.6);
const camEl = $("#cam"),
  b2 = board();
gsap.set(b2, { x: BX, y: BY, scale: S });
camEl.append(b2);
const isl = (cls, style, html) => {
  const e = el(`<div class="island ${cls}" style="${style}">${html}</div>`);
  camEl.append(e);
  return e;
};
const ib = (d, c = "") => `<div class="ib ${c}">${icon(d)}</div>`;
const label = el(`<div class="board-label" style="left:${BX}px;top:${BY - 22}px">poster</div>`);
camEl.append(label);
const nav = isl(
  "bar",
  "left:10px;top:10px",
  `<div class="chip">${icon(I.home)}kann-was</div>${ib(I.plus)}${ib(I.open)}${ib(I.layers)}`,
);
const doc = isl(
  "bar",
  `left:${P(480, 272)}px;top:10px;width:320px`,
  `${ib(I.undo, "off")}${ib(I.redo, "off")}<div class="tab">poster.kw</div>`,
);
const act = isl(
  "bar",
  "right:10px;top:10px",
  `${ib(I.branch)}<div class="chip" style="border-radius:8px">Save</div><div class="chip dark">${icon(I.out)}Export SVG</div><div style="width:8px"></div>${ib(I.side)}`,
);
const tools = isl(
  "",
  `left:10px;top:${P(257, 665)}px;width:44px;padding:6px;display:flex;flex-direction:column;align-items:center;gap:2px`,
  `${ib(I.sel, "on")}${ib(I.rect)}${ib(I.text)}${ib(I.oval)}<div style="width:18px;height:1px;background:var(--border)"></div>${ib(I.hand)}`,
);
const sum = isl(
  "bar",
  "left:10px;bottom:10px;padding:0 14px;gap:8px;color:var(--muted);font-size:12px",
  `${icon(I.layers)}11 layers<div style="width:1px;height:16px;background:var(--border)"></div>${P("1280 × 800", "800 × 1080")}`,
);
const find = isl(
  "bar",
  `left:${P(429, 221)}px;bottom:10px;width:318px;border-radius:22px;padding:0 9px 0 16px;color:var(--muted)`,
  `<div style="flex:1">Search all pages…</div>${icon(I.find)}`,
);
const ask = isl(
  "bar",
  `left:${P(757, 549)}px;bottom:10px;border-radius:22px;padding:0 17px 0 12px;gap:7px;font-weight:500`,
  `${icon(I.sparkle, 'style="color:#3b82f6"')}Ask AI`,
);
const zoom = isl(
  "bar",
  "right:10px;bottom:10px;width:138px;justify-content:space-between;color:var(--muted)",
  `${ib(I.minus)}${P(66, 90)}%${ib(I.plus)}`,
);
const selEl = el(
  `<div id="sel">${[
    [0, 0],
    [50, 0],
    [100, 0],
    [100, 50],
    [100, 100],
    [50, 100],
    [0, 100],
    [0, 50],
  ]
    .map(([x, y]) => `<i style="left:${x}%;top:${y}%"></i>`)
    .join("")}</div>`,
);
const work = el(`<div id="work"><b></b>AI is working…</div>`);
const burst = el(
  `<div style="position:absolute;left:${ax(SX + 160)}px;top:${ay(SY + 160)}px;transform:scale(${P(1, 1.5)})"></div>`,
);
camEl.append(burst, selEl, work);
const chat = isl(
  "",
  "",
  `<div class="head">${icon(I.sparkle)}AI edits<span style="flex:1"></span>${icon(I.close, 'style="width:16px;height:16px;color:var(--muted)"')}</div>
  <div id="turn"><div class="asked">${PROMPT}<small>About “Sun”</small></div><div class="answer"><div id="a1" style="color:var(--muted);font-size:12px"><span class="dot" style="background:var(--blue)"></span>Working…</div><div id="a2"><span class="dot" style="background:#1a7f37"></span><span style="color:#1a7f37;font-size:12px">Applied as one undo step</span><br><span style="line-height:1.7">Made the sun amber and 25% bigger.</span></div></div></div>
  <div id="composer"><span id="typed"></span><span class="caret"></span><span id="ph" style="color:var(--muted)">Describe a change…</span><small>About “Sun”</small><div id="send">${icon(I.send)}</div></div>`,
);
chat.id = "chat";
const ring = el('<div class="ring"></div>'),
  curEl = el(`<div class="cursor">${cursorSvg}</div>`);
camEl.append(ring, curEl);
const click = (x, y, at, size = 1) => {
  tl.set(ring, { x, y }, at);
  tl.fromTo(
    ring,
    { scale: 0.1 * size, opacity: 0.9 },
    { scale: size, opacity: 0, duration: 0.45, ease: "power2.out", immediateRender: false },
    at,
  );
  tl.to(st, { press: 0.8, duration: 0.06 }, at - 0.06).to(
    st,
    { press: 1, duration: 0.25, ease: "back.out(3)" },
    at,
  );
};

const start = { x: W / 2 + (ax(SX) - CAM0.x) * CAM0.z, y: H / 2 + (ay(SY) - CAM0.y) * CAM0.z };
tl.to(dot, { r: 0, x: start.x, y: start.y, duration: 0.5, ease: "expo.out" }, 2.5);
tl.fromTo(
  cur,
  { s: 0 },
  { s: 1, duration: 0.3, ease: "back.out(2)", immediateRender: false },
  2.62,
);
tl.set(st, { selOn: 1 }, 2.86);
tl.to(sun, { d: 320, duration: 0.72, ease: "power3.inOut" }, 2.86);
tl.to(cur, { x: ax(SX + 320), y: ay(SY + 320), duration: 0.72, ease: "power3.inOut" }, 2.86);
tl.to(
  cam,
  {
    ...P({ x: 780, y: 330, z: 2.5 }, { x: 432, y: 570, z: 2.2 }),
    duration: 1.1,
    ease: "power2.inOut",
  },
  2.8,
);
tl.to(cam, { ...FULL, duration: 1.15, ease: "power3.inOut" }, 3.85);
tl.set(st, { selOn: 0 }, 3.72);
ft(
  $(".b-hill", b2),
  { y: 330, scaleY: 1.4, opacity: 0, transformOrigin: "50% 100%" },
  { y: 0, scaleY: 1, duration: 0.55, ease: "back.out(1.7)" },
  3.75,
);
tl.set($(".b-hill", b2), { opacity: 1 }, 3.75);
gsap.set($(".b-halo circle", b2), {
  strokeDasharray: "1 1",
  strokeDashoffset: 1,
  rotation: -60,
  svgOrigin: "220 220",
});
tl.to(
  $(".b-halo circle", b2),
  { strokeDashoffset: 0, rotation: 0, duration: 0.8, ease: "power2.inOut" },
  3.9,
);
ft(
  $(".b-moon", b2),
  { scale: 0 },
  { scale: 1, duration: 0.6, ease: "elastic.out(1.2,.45)" },
  4.0625,
);
ft(
  $(".b-eyebrow", b2),
  { x: -40, opacity: 0 },
  { x: 0, opacity: 1, duration: 0.4, ease: "power3.out" },
  4.3,
);
ft(
  $$(".b-title span", b2),
  { y: 70, opacity: 0, rotation: 14 },
  { y: 0, opacity: 1, rotation: 0, duration: 0.45, ease: "back.out(2)", stagger: 0.022 },
  4.375,
);
ft(
  $(".b-body", b2),
  { y: 30, opacity: 0 },
  { y: 0, opacity: 1, duration: 0.4, ease: "power3.out" },
  4.6,
);
ft($(".b-button", b2), { scale: 0 }, { scale: 1, duration: 0.55, ease: "back.out(2.4)" }, 4.6875);
ft($(".b-foot", b2), { opacity: 0 }, { opacity: 1, duration: 0.3 }, 4.8);
ft(label, { opacity: 0 }, { opacity: 1, duration: 0.3 }, 4.7);
const inn = { duration: 0.6, ease: "back.out(1.5)" };
[
  [nav, { y: -90 }],
  [doc, { y: -90 }],
  [act, { y: -90 }],
  [tools, { x: -90 }],
  [sum, { y: 90 }],
  [find, { y: 90 }],
  [ask, { y: 90 }],
  [zoom, { y: 90 }],
].forEach(([e, from], i) => ft(e, from, { x: 0, y: 0, ...inn }, 4.36 + i * 0.045));
tl.to(cur, { x: P(610, 700), y: P(560, 1290), duration: 0.8, ease: "power2.inOut" }, 3.8);

// ---- 3 · just ask, 6.25 to 10 --------------------------------------------
const onSun = P([800, 285], [445, 490]),
  onAsk = P([806, 690], [600, 1506]);
tl.to(cur, { x: onSun[0], y: onSun[1], duration: 0.45, ease: "power3.inOut" }, 5.8);
click(...onSun, 6.25);
tl.set(st, { selOn: 1 }, 6.25);
tl.to(cur, { x: onAsk[0], y: onAsk[1], duration: 0.36, ease: "power3.inOut" }, 6.36);
click(...onAsk, 6.74);
tl.to(ask, { backgroundColor: "#e4edfe", duration: 0.12 }, 6.74);
ft(
  chat,
  { scale: 0, opacity: 0 },
  { scale: 1, opacity: 1, duration: 0.5, ease: "back.out(1.6)" },
  6.77,
);
tl.to(
  cam,
  {
    ...P({ x: 655, y: 575, z: 3.1 }, { x: 432, y: 1290, z: 2.15 }),
    duration: 0.75,
    ease: "power3.inOut",
  },
  P(6.66, 6.36),
);
tl.to(cur, { x: P(880, 640), y: P(700, 1522), duration: 0.5, ease: "power2.inOut" }, 6.95);
tl.to(st, { type: 1, duration: 0.86, ease: "none" }, 7.2);
tl.fromTo("#send", { scale: 1 }, { scale: 0.75, duration: 0.08, immediateRender: false }, 8.08).to(
  "#send",
  { scale: 1, duration: 0.4, ease: "back.out(3)" },
  8.16,
);
tl.set(st, { sent: 1 }, 8.125).to(st, { turn: 1, duration: 0.35, ease: "back.out(1.3)" }, 8.125);
ft(
  ".asked",
  { scale: 0.8, y: 60, transformOrigin: "0 100%" },
  { scale: 1, y: 0, duration: 0.4, ease: "back.out(1.6)" },
  8.125,
);
ft(
  work,
  { scale: 0, xPercent: -50, yPercent: -50 },
  { scale: 1, duration: 0.35, ease: "back.out(2)" },
  8.25,
);
tl.to(work, { scale: 0, duration: 0.14, ease: "back.in(2)" }, 8.62);
tl.to(
  cam,
  {
    ...P({ x: 745, y: 395, z: 2.25 }, { x: 432, y: 950, z: 1.35 }),
    duration: 0.62,
    ease: "power3.inOut",
  },
  8.14,
);
gsap.set(["#a1", "#a2"], { opacity: 0 });
tl.to("#a1", { opacity: 1, duration: 0.12 }, 8.32);
tl.set("#a1", { opacity: 0 }, 8.75).set("#a2", { opacity: 1 }, 8.75);
tl.to(sun, { x: SX - 12, y: SY - 12, d: 344, duration: 0.1, ease: "power2.out" }, 8.4).to(
  sun,
  { x: SX + 15, y: SY + 15, d: 290, duration: 0.2, ease: "power2.inOut" },
  8.53,
);
tl.to(
  sun,
  { x: SX - 40, y: SY - 40, d: 400, duration: 0.95, ease: "elastic.out(1.15,.42)" },
  8.75,
).to(sun, { c: 1, duration: 0.22, ease: "power2.out" }, 8.75);
for (let i = 0; i < 18; i++) {
  const a = (i / 18) * Math.PI * 2,
    r1 = 100,
    r2 = 190 + rnd(i) * 70,
    p = el(
      `<div style="position:absolute;width:${i % 2 ? 5 : 26}px;height:5px;margin:-2.5px;border-radius:3px;background:${["#f2a541", "#ffc83d", "#ff6b4a"][i % 3]}"></div>`,
    );
  burst.append(p);
  gsap.set(p, { rotation: (a * 180) / Math.PI, opacity: 0 });
  tl.set(p, { opacity: 1 }, 8.76);
  tl.fromTo(
    p,
    { x: Math.cos(a) * r1, y: Math.sin(a) * r1, scale: 1 },
    {
      x: Math.cos(a) * r2,
      y: Math.sin(a) * r2,
      scale: 0,
      duration: 0.6 + rnd(i + 40) * 0.25,
      ease: "power3.out",
      immediateRender: false,
    },
    8.76,
  );
}
tl.to(cam, { ...FULL, duration: 0.85, ease: "power3.inOut" }, 9.0);
tl.to(chat, { scale: 0, opacity: 0, duration: 0.25, ease: "back.in(1.5)" }, 9.5);
tl.to(ask, { backgroundColor: "#fff", duration: 0.2 }, 9.5);
tl.to(cur, { s: 0, duration: 0.2 }, 9.4).set(st, { selOn: 0 }, 9.6);

// ---- 4 · just text, 10 to 13.1 -------------------------------------------
show("#s4", 9.9, 15.95);
const b4 = board();
$("#stage").prepend(b4);
gsap.set(b4, { borderRadius: 0, transformOrigin: "0 0" });
ft("#dark4", { yPercent: 100 }, { yPercent: 0, duration: 0.5, ease: "power4.inOut" }, 9.9);
ft(
  b4,
  {
    x: BX * FULL.z,
    y: BY * FULL.z,
    scale: S * FULL.z,
    rotationY: 0,
    rotationX: 0,
    borderRadius: 0,
  },
  {
    x: P(1112, 348),
    y: P(262, 115),
    scale: P(0.53, 0.48),
    rotationY: -20,
    rotationX: 5,
    borderRadius: 34,
    duration: 0.8,
    ease: "power4.inOut",
  },
  9.9,
);
tl.to(b4, { rotationY: -11, x: P(1108, 344), duration: 2.4, ease: "sine.inOut" }, 10.7);
ft(
  "#code",
  { x: -1250, rotationY: 50, transformOrigin: "50% 50%" },
  { x: 0, rotationY: 7, duration: 0.75, ease: "back.out(1.1)" },
  10.15,
);
tl.to("#code", { rotationY: 3, duration: 2.2, ease: "sine.inOut" }, 10.9);
const sw = (c) => `<span class="sw" style="background:${c}"></span>`;
const L = [
  ["", '<span class="k">kannwas</span> 2'],
  ["", ""],
  ["", '<span class="n">sun</span> = <span class="k">ellipse</span> {'],
  ["", '  <span class="p">name</span>: <span class="st">"Sun"</span>,'],
  ["del", `  <span class="p">left</span>: ${SX}, <span class="p">top</span>: ${SY},`],
  ["del", '  <span class="p">width</span>: 320, <span class="p">height</span>: 320,'],
  ["del", `  <span class="p">fill</span>: ${sw("#ff6b4a")}#FF6B4A`],
  ["add", `  <span class="p">left</span>: ${SX - 40}, <span class="p">top</span>: ${SY - 40},`],
  ["add", '  <span class="p">width</span>: 400, <span class="p">height</span>: 400,'],
  ["add", `  <span class="p">fill</span>: ${sw("#f2a541")}#F2A541`],
  ["", "}"],
];
L.forEach(([c, html], i) => {
  const ln = el(
    `<div class="ln ${c}"><s>${c === "del" ? "−" : c === "add" ? "+" : ""}</s><span>${html}</span></div>`,
  );
  $("#lines").append(ln);
  ft(
    $("span", ln),
    { x: -60, opacity: 0 },
    { x: 0, opacity: 1, duration: 0.35, ease: "power3.out" },
    c === "add" ? 11.0 : 10.45 + i * 0.045,
  );
  if (c === "del") {
    gsap.set(ln, { backgroundColor: "rgba(255,107,74,0)" });
    gsap.set($("s", ln), { opacity: 0 });
    tl.to(ln, { backgroundColor: "rgba(255,107,74,.5)", duration: 0.08 }, 10.94 + (i - 4) * 0.05)
      .to(ln, { backgroundColor: "rgba(255,107,74,.17)", duration: 0.4 }, 11.02 + (i - 4) * 0.05)
      .to($("s", ln), { opacity: 1, duration: 0.05 }, 10.94 + (i - 4) * 0.05);
  }
  if (c === "add") {
    ft(
      ln,
      { height: 0 },
      { height: 52, duration: 0.3, ease: "back.out(1.6)" },
      11.09 + (i - 7) * 0.05,
    );
    tl.fromTo(
      ln,
      { backgroundColor: "rgba(80,200,130,.6)" },
      { backgroundColor: "rgba(80,200,130,.17)", duration: 0.5, immediateRender: false },
      11.09 + (i - 7) * 0.05,
    );
  }
});
ft(
  "#stat",
  { scale: 0, transformOrigin: "100% 50%" },
  { scale: 1, duration: 0.4, ease: "back.out(2.5)" },
  11.25,
);
ft("#commit", { y: 160 }, { y: 0, duration: 0.5, ease: "back.out(1.4)" }, 11.5);
tl.to(st, { msg: 1, duration: 0.42, ease: "none" }, 11.88);
const cur4 = $("#cur4");
cur4.innerHTML = `<div class="cursor">${cursorSvg}</div>`;
gsap.set(cur4, { position: "absolute", left: 0, top: 0 });
gsap.set("#cur4 .cursor", { scale: 2.1, transformOrigin: "0 0" });
ft(
  cur4,
  { x: P(1240, 1000), y: P(1150, 1990) },
  { x: P(905, 868), y: P(872, 1466), duration: 0.55, ease: "power3.out" },
  11.9,
);
tl.to("#cur4 .cursor", { scale: 1.7, duration: 0.07 }, 12.43).to(
  "#cur4 .cursor",
  { scale: 2.1, duration: 0.3, ease: "back.out(3)" },
  12.5,
);
tl.to("#go", { scale: 0.92, duration: 0.07 }, 12.43)
  .to("#go", { scale: 1, duration: 0.5, ease: "elastic.out(1.2,.4)" }, 12.5)
  .to("#go", { backgroundColor: "#50c882", duration: 0.1 }, 12.5);
gsap.set("#go2", { opacity: 0 });
gsap.set("#go2 path", { strokeDasharray: "1 2", strokeDashoffset: 1 });
tl.set("#go1", { opacity: 0 }, 12.52)
  .set("#go2", { opacity: 1 }, 12.52)
  .to("#go2 path", { strokeDashoffset: 0, duration: 0.3, ease: "power2.out" }, 12.52);
tl.to("#code", { x: -1250, rotationY: 40, duration: 0.42, ease: "power3.in" }, 12.86);
tl.to(b4, { x: 2200, rotationY: -60, duration: 0.42, ease: "power3.in" }, 12.86);
tl.to(cur4, { y: P(1200, 2040), duration: 0.3, ease: "power2.in" }, 12.86);

// ---- 5 · tiles, 13.125 to 16.25 ------------------------------------------
show("#s5", 13.0, 16.4);
const s5 = $("#s5");
// Where 9:16 puts each 16:9 cell: two columns, four rows, art at three quarters.
const PLACE = {
  "0,0": [0, 0],
  "2,0": [0, 1],
  "3,0": [1, 1],
  "0,1": [0, 2],
  "3,1": [1, 2],
  "1,1": [0, 3],
};
const tile = (c, r, w, bg, title, art, color = "#000") => {
  if (V) [c, r] = PLACE[[c, r]];
  const box = P(
    [48 + c * 462, 48 + r * 504, 438 + (w - 1) * 462, 480],
    [48 + c * 504, 62 + r * 384, 480 + (w - 1) * 504, 360],
  );
  const e = el(
    `<div class="tile" style="left:${box[0]}px;top:${box[1]}px;width:${box[2]}px;height:${box[3]}px;background:${bg};color:${color}"><div class="art">${art}</div><h3>${title}</h3></div>`,
  );
  if (V) gsap.set($(".art", e), { scale: 0.75, x: r === 3 ? 0 : w === 2 ? 154 : 76 });
  s5.append(e);
  return e;
};
const pill = (x, y, w, h, bg, t, c, cls) =>
  `<div class="${cls}" style="left:${x}px;top:${y}px;width:${w}px;height:${h}px;border-radius:99px;background:${bg};color:${c};display:grid;place-items:center;font:600 26px Inter">${t}</div>`;
const T = [
  tile(
    0,
    0,
    2,
    "#ffc83d",
    "Opens Figma files.",
    `<div class="fig-file" style="left:70px;top:62px;width:190px;height:240px;border-radius:24px;background:#000;color:#ffc83d;display:grid;place-items:center;font:800 54px Gabarito">.fig</div>
    <div class="fig-board" style="left:470px;top:50px;width:380px;height:264px;border-radius:24px;background:#fff"></div>
    <div class="fp" style="left:500px;top:80px;width:150px;height:204px;border-radius:16px;background:#ff6b4a"></div><div class="fp" style="left:674px;top:80px;width:92px;height:92px;border-radius:50%;background:#2d4a3e"></div>
    <div class="fp" style="left:674px;top:192px;width:146px;height:34px;border-radius:17px;background:#000"></div><div class="fp" style="left:674px;top:246px;width:104px;height:34px;border-radius:17px;background:#f2c14e"></div>`,
  ),
  tile(
    2,
    0,
    1,
    "#f5f1ea",
    "Themes<br>built in.",
    `<div class="tog" style="left:119px;top:112px;width:200px;height:104px;border-radius:52px;background:#d9d0c2"></div><div class="knob" style="left:131px;top:124px;width:80px;height:80px;border-radius:50%;background:#fff;box-shadow:0 4px 12px rgba(0,0,0,.25)"></div>`,
  ),
  tile(
    3,
    0,
    1,
    "#ff6b4a",
    '<span class="pl">Linux.</span><span class="pl">Mac.</span><span class="pl">Web.</span>',
    "",
  ),
  tile(
    0,
    1,
    1,
    "#2d4a3e",
    "Components.",
    [0, 1, 2]
      .map((i) => pill(69, 46 + i * 98, 300, 78, "#fff", "Button", "#1f1b16", "cb"))
      .join(""),
    "#fff",
  ),
  tile(
    1,
    1,
    2,
    "#fff",
    "Agents welcome.",
    `<div style="left:48px;top:48px;width:${P(804, 1216)}px;height:112px;border-radius:24px;background:#15120e;color:#fff;font:500 ${P(33, 52)}px/112px Mono;padding-left:36px;white-space:pre"><span style="color:#ffc83d">› </span><span id="agent"></span></div>
    ${[0, 1, 2].map((i) => `<div class="ab" style="left:${48 + i * P(274, 411)}px;top:204px;width:${P(256, 394)}px;height:62px;border-radius:26px;background:${["#ff6b4a", "#ffc83d", "#3b82f6"][i]}"></div>`).join("")}`,
  ),
  tile(
    3,
    1,
    1,
    "#ffc83d",
    "Built in Zig.",
    `<svg style="left:44px;top:40px" width="350" height="270" viewBox="0 0 350 270"><path class="zz" pathLength="1" d="M30 40H300L50 230H320" fill="none" stroke="#000" stroke-width="46" stroke-linecap="round" stroke-linejoin="round"/></svg>`,
  ),
];
const T0 = [13.125, 13.4375, 13.75, 14.0625, 14.375, 14.6875];
T.forEach((e, i) => {
  ft(
    e,
    { scale: 0.2, opacity: 0, rotation: i % 2 ? 9 : -9 },
    { scale: 1, rotation: 0, duration: 0.55, ease: "back.out(1.7)" },
    T0[i],
  );
  tl.set(e, { opacity: 1 }, T0[i]);
});
ft(
  ".fig-file",
  { scale: 0.6, rotation: -14 },
  { scale: 1, rotation: -5, duration: 0.5, ease: "back.out(2)" },
  13.2,
);
ft(".fig-board", { scale: 0.9, opacity: 0 }, { scale: 1, opacity: 1, duration: 0.3 }, 13.35);
$$(".fp").forEach((e, i) =>
  ft(
    e,
    { x: 165 - parseFloat(e.style.left) - 40, y: 150 - parseFloat(e.style.top), scale: 0 },
    { x: 0, y: 0, scale: 1, duration: 0.55, ease: "back.out(1.3)" },
    13.45 + i * 0.09,
  ),
);
tl.to(
  ".knob",
  { x: 96, backgroundColor: "#ffc83d", duration: 0.3, ease: "back.inOut(1.6)" },
  14.0,
).to(".tog", { backgroundColor: "#4a4238", duration: 0.25 }, 14.05);
tl.to(T[1], { backgroundColor: "#2a2621", color: "#fff", duration: 0.2 }, 14.1);
gsap.set(".pl", { display: "block", fontSize: P(104, 92) });
$$(".pl").forEach((e, i) =>
  ft(e, { x: -420 }, { x: 0, duration: 0.42, ease: "back.out(1.5)" }, 13.82 + i * 0.156),
);
$$(".cb").forEach((e, i) => {
  tl.to(e, { backgroundColor: "#ffc83d", duration: 0.12 }, 14.6875 + i * 0.156);
  tl.fromTo(
    e,
    { scale: 1 },
    {
      keyframes: [
        { scale: 1.12, duration: 0.09 },
        { scale: 1, duration: 0.35, ease: "back.out(3)" },
      ],
      immediateRender: false,
    },
    14.6875 + i * 0.156,
  );
});
tl.to(st, { agent: 1, duration: 0.6, ease: "none" }, 14.5);
$$(".ab").forEach((e, i) =>
  tl.to(
    e,
    { height: 118, borderRadius: 34, duration: 0.45, ease: "back.out(2)" },
    15.16 + i * 0.08,
  ),
);
gsap.set(".zz", { strokeDasharray: "1 2", strokeDashoffset: 1 });
tl.to(".zz", { strokeDashoffset: 0, duration: 0.5, ease: "power3.inOut" }, 14.8);
T.forEach((e, i) =>
  tl.to(
    e,
    {
      scale: 0,
      rotation: i % 2 ? -14 : 14,
      x: (W / 2 - (e.offsetLeft + e.offsetWidth / 2)) * 0.7,
      y: (H / 2 - (e.offsetTop + e.offsetHeight / 2)) * 0.7,
      duration: 0.36,
      ease: "back.in(1.5)",
    },
    15.72 + i * 0.025,
  ),
);

// ---- stickers -------------------------------------------------------------
sticker("Draw it.", ...P([110, 790, -6, 210], [90, 1356, -6, 190]), 5.0, 6.05);
sticker("Or just ask.", ...P([90, 770, -5, 210], [90, 1338, -5, 170]), 9.375, 10.02);
sticker("It’s just text.", ...P([1112, 806, -4, 128], [165, 592, -4, 134]), 11.25, 12.85);

// ---- 6 · logo, 16.25 to 20 -----------------------------------------------
logo(16.25);
tl.set({}, {}, 20);

// ---- drawing what isn't a plain tween --------------------------------------
const suns = [$(".b-sun", b2), $(".b-sun", b4)],
  mix = gsap.utils.interpolate("#ff6b4a", "#f2a541");
const typed = $("#typed"),
  ph = $("#ph"),
  caret = $(".caret"),
  turn = $("#turn"),
  agent = $("#agent"),
  msgText = $("#msg-text"),
  dotEl = $("#dot");
function apply(t) {
  camEl.style.transform = `translate(${W / 2 - cam.x * cam.z}px, ${H / 2 - cam.y * cam.z}px) scale(${cam.z})`;
  for (const s of suns) {
    s.style.left = sun.x + "px";
    s.style.top = sun.y + "px";
    s.style.width = s.style.height = sun.d + "px";
    s.style.background = mix(sun.c);
  }
  selEl.style.display = st.selOn && sun.d > 2 ? "block" : "none";
  // Handles and outline keep one size on screen, as in the app.
  const k = 1.9 / cam.z;
  Object.assign(selEl.style, {
    left: ax(sun.x) + "px",
    top: ay(sun.y) + "px",
    width: sun.d * S + "px",
    height: sun.d * S + "px",
    borderWidth: 1.5 * k + "px",
  });
  for (const h of selEl.children) h.style.transform = `scale(${k * 1.25})`;
  work.style.left = ax(sun.x + sun.d / 2) + "px";
  work.style.top = ay(sun.y + sun.d / 2 - 20) + "px";
  curEl.style.transform = `translate(${cur.x}px, ${cur.y}px) scale(${(2.2 / cam.z) * cur.s * st.press})`;
  curEl.style.transformOrigin = "0 0";
  dotEl.style.cssText += `;left:${dot.x - dot.r}px;top:${dot.y - dot.r}px;width:${2 * dot.r}px;height:${2 * dot.r}px`;
  const n = st.sent ? 0 : Math.round(st.type * PROMPT.length);
  typed.textContent = PROMPT.slice(0, n);
  ph.style.display = n ? "none" : "inline";
  caret.style.opacity = n && n < PROMPT.length ? 1 : Math.floor(t / 0.3125) % 2 ? 0 : 1;
  turn.style.height = st.turn * 96 + "px";
  turn.style.marginTop = (st.turn - 1) * 10 + "px";
  agent.textContent = AGENT.slice(0, Math.round(st.agent * AGENT.length));
  msgText.textContent =
    MSG.slice(0, Math.round(st.msg * MSG.length)) + (t > 11.7 && t < 12.5 ? "|" : "");
}
window.seek = (t) => {
  tl.seek(t, true);
  apply(t);
  applyLogo(t);
};
seek(0);
