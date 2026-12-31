// The Rex film as one paused GSAP timeline; window.seek(t) draws the frame at t.
// 96 BPM: a beat is 0.625 s, a bar 2.5 s, the film 17 bars.

const BLUE = "#2563eb",
  FILE = "Boarding Pass.kw",
  SHOW = `kann-was-cli terminal '${FILE}'`;
// Rex's window, 1160 × 660 or, in 9:16, 620 × 1000 with the design under the shell.
const WW = P(1160, 620),
  WH = P(660, 1000),
  MX = WW / 2,
  MY = WH / 2,
  SIDE = P("right", "down");
// The camera looks at a point of the window.
const FULL = { x: MX, y: MY, z: P(1.5, 1.66) },
  cam = { ...FULL };
const look = (to, at, duration = 0.65) =>
  tl.to(cam, { ...FULL, ...to, duration, ease: "power3.inOut" }, at);
const st = { open: 0, scroll: 0, blue: 0, yellow: 0, drawn1: 0, drawn2: 0, row: 2 };

// ---- Rex's window and panes, measured from Rex 1.0.2 on a Mac --------------
const camEl = $("#cam"),
  over = $("#over");
const G = {
  shell: '<path d="M4 6l6 6-6 6M12 19h8"/>',
  block:
    '<rect x="3" y="3" width="18" height="18" rx="5"/><circle cx="12" cy="12" r="2.4" fill="currentColor"/>',
  right: '<rect x="2" y="4" width="20" height="16" rx="2.5"/><path d="M12 4v16"/>',
  down: '<rect x="2" y="4" width="20" height="16" rx="2.5"/><path d="M2 12h20"/>',
  stack:
    '<rect x="7" y="8" width="15" height="12" rx="2.5"/><path d="M4 16a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h12a2 2 0 0 1 2 1"/>',
  grow: '<path d="M4 10V4h6M20 14v6h-6M4 4l6 6M20 20l-6-6"/>',
  sessions: '<rect x="3" y="9" width="18" height="13" rx="3"/><path d="M5 5.5h14M7 2h10"/>',
  eye: '<path d="M1.5 12C6 4.5 18 4.5 22.5 12 18 19.5 6 19.5 1.5 12z"/><circle cx="12" cy="12" r="3.2"/>',
  command: '<path d="M15 6v12a3 3 0 1 0 3-3H6a3 3 0 1 0 3 3V6a3 3 0 1 0-3 3h12a3 3 0 1 0-3-3"/>',
  file: '<path d="M5 2h9l5 5v15H5zM14 2v5h5"/>',
  check: '<path d="M4 12.5l5.5 5.5L20 6.5"/>',
  next: '<path d="M8 4l8 8-8 8"/>',
};
const at = (d, style) => icon(d, `style="${style}"`);
camEl.append(
  el('<div id="shade"></div>'),
  el(`<div id="win">
    ${["#ff6b60", "#f6b52e", "#52c22b"].map((c, i) => `<div class="light" style="left:${16.5 + i * 23}px;background:${c}"></div>`).join("")}
    ${at(G.sessions, "left:97px;top:14px;width:17px;height:17px")}
    <div id="tab"><i></i>${icon(G.shell)}<span></span></div>
    ${at(G.eye, `left:${WW - 100}px;top:14px;width:18px;height:18px`)}${at(G.command, `left:${WW - 65}px;top:14.5px;width:16px;height:16px`)}${at(I.plus, `left:${WW - 32}px;top:14px;width:18px;height:18px`)}
  </div>`),
);
const win = $("#win");

const ALL = { x: 8.5, y: 46.5, w: WW - 16.5, h: WH - 55 },
  GAP = 8.5;
// Rex's layout once a new pane took `size` of `box` on one side: [new, old].
function halves(box, side, size) {
  const [pos, len] = side === "left" || side === "right" ? ["x", "w"] : ["y", "h"],
    first = side === "left" || side === "up",
    a = { ...box },
    b = { ...box };
  a[len] = (box[len] - GAP) * size;
  b[len] = box[len] - GAP - a[len];
  (first ? b : a)[pos] += (first ? a : b)[len] + GAP;
  return [a, b];
}
const panes = [];
function pane(kind, title, inside, box) {
  const e =
    el(`<div class="pane">${icon(kind).replace('"ic"', '"ic kind"')}<div class="head">${title}</div>
    <div class="tools">${[G.right, G.down, G.stack, G.grow, I.close].map((d, i) => at(d, `left:${7 + i * 24}px`)).join("")}</div>
    <div class="view">${inside}</div></div>`);
  win.append(e);
  const p = { e, box: { ...box }, view: $(".view", e), on: () => true };
  panes.push(p);
  return p;
}
const move = (p, to, start, duration = 0.62, ease = "back.out(1.15)") =>
  tl.to(p.box, { ...to, duration, ease }, start);
// Comes in from outside the window's edge on `side`.
function enter(p, box, side, start, duration, ease) {
  const from = { ...box };
  if (side === "right") from.x = WW + 15;
  if (side === "down") from.y = WH + 15;
  if (side === "left") from.x = -box.w - 15;
  tl.set(p.box, from, start);
  move(p, box, start, duration, ease);
}
const AWAY = { ...ALL, x: 1300 },
  OUT = P({ x: WW + 15 }, { y: WH + 15 }); // where the design's pane leaves to

const [B1, A1] = halves(ALL, SIDE, 0.6),
  [C1, A2] = halves(A1, "left", 0.5),
  [B2, D2] = halves(ALL, SIDE, 0.5);

// The shell, which the agent runs in later.
const shell = pane(
  G.shell,
  "",
  '<div id="roll"><div class="cells" id="typed"></div></div><div id="agent"></div>',
  ALL,
);
// The design beside it. Three copies: as it is, after the shell's edit and after the agent's.
const burgundy = design(),
  blue = design(),
  yellow = recolor(design());
const paint = (svg) => {
  for (const e of $$('[fill="#5c0931"]', svg)) e.setAttribute("fill", BLUE);
  return svg;
};
paint(blue);
const show2 = pane(G.block, FILE, '<div class="pic"></div><div class="cells status"></div>', AWAY);
const layers = holder(burgundy, blue, yellow);
$(".pic", show2.e).append(layers);
// Only its second phone.
const phone = () => {
  const d = holder(paint(design())),
    pic = el('<div class="pic" style="width:390px;height:844px"></div>');
  Object.assign(d.style, { left: "-510px", top: "-80px" });
  pic.append(d);
  return pic;
};
const show3 = pane(
  G.block,
  FILE,
  '<div class="cells status">Watching Boarding Pass.kw. Ctrl+C stops.</div>',
  AWAY,
);
show3.view.prepend(phone());
const flying = phone(),
  fly = { x: 0, y: 0, s: 0.5, o: 0, r: 0 };
// The first picture, in the shell's own scrollback.
const inline = el('<div class="pic" style="top:14px"></div>');
inline.append(holder(design()));
$("#roll").append(inline);

// The file browser.
const FILES = [
  [FILE, "267k", "12:34"],
  ["components.kw", "1.8k", "12:34"],
  ["dialog.kw", "972", "12:34"],
  ["figma-sample.fig", "108k", "12:32"],
  ["long.kw", "1.7k", "12:34"],
  ["pages.kw", "3.1k", "12:34"],
  ["poster.kw", "1.6k", "12:34"],
];
const cell = (n) => `left:${9.5 + n * 7}px`;
const files = pane(
  G.block,
  "~/examples",
  `<div id="files"><div class="row" style="top:0"><span style="${cell(0)}"><small>~/</small><b>examples</b></span></div><div id="bar"></div>
  ${FILES.map(
    (
      [name, size, time],
      i,
    ) => `<div class="row file" style="top:${14 + i * 14}px">${at(G.file, cell(2))}<span style="${cell(4)}">${name}</span><span style="${cell(34)};transform:translateX(-100%)">${size}</span>
    <span style="${cell(36)};opacity:.6">Dec 31 ${time}</span><span style="${cell(50)};opacity:.75">rw-r--r--</span></div>`,
  ).join("")}
  <div class="row" style="top:auto;bottom:7.5px"><span style="${cell(0)};color:#85888c">${[
    ["enter", "open"],
    ["h", "up"],
    ["/", "filter"],
    ["y", "copy path"],
    ["q", "close"],
    ["?", "help"],
  ]
    .map(([k, what]) => `<b style="color:#212326">${k}</b> ${what}`)
    .join(" · ")}</span></div></div>`,
  AWAY,
);
$("#bar").innerHTML = at(G.next, "left:9.5px;color:#fff");
const palette =
  el(`<div id="palette"><div id="query">${at(I.find, "left:11px;color:#6d7074")}<span style="margin-left:22px"></span></div>
  <div style="top:41px;color:#85888c;font-size:12px">Actions</div>
  <div id="hit"><b>Open Design</b> in kann-was<span style="position:absolute;right:12px;opacity:.75;display:flex;align-items:center;height:28px;gap:1px">${[
    '<path d="M6 14l6-6 6 6"/>',
    '<path d="M12 4l8 8h-4v7H8v-7H4z"/>',
  ]
    .map((d) => at(d, "position:static;color:#fff;width:13px;height:13px"))
    .join("")}O</span></div>
  <div style="top:106px;color:#6d7074;font-size:12px;text-align:right">Action<span style="margin-left:6px;border:1px solid #c9cbce;border-radius:5px;padding:2px 5px">return</span></div></div>`);
win.append(flying, palette);

// ---- 1 · hook, 0 to 2.5 ---------------------------------------------------
// The card is where the window opens from, and what is left of it later.
const card = { x: MX, y: MY, s: 1, sx: 1, sy: 1, r: 8 };
const cardEl = el('<div id="card"><span>&gt;_</span></div>');
over.append(cardEl);
gsap.set("#s2", { visibility: "visible" });
const words = $$("#hook .w");
{
  const line = words[0].offsetWidth + 62 + words[1].offsetWidth,
    left = (W - line - P(100 + 340, 0)) / 2;
  gsap.set(words, { left: (i) => left + (i === 1 ? words[0].offsetWidth + 62 : 0) });
  gsap.set(words, { top: (i) => (i < 2 ? P(268, 330) : P(528, 590)) });
  if (!V) card.x = (left + line + 100 + 170 - 90) / 1.5;
}
words.forEach((w, i) => {
  const start = 0.02 + i * 0.3;
  ft(
    w,
    { y: 90, scaleY: 1.5, scaleX: 0.7, opacity: 0, transformOrigin: "0 100%" },
    { y: 0, scaleX: 1, scaleY: 1, duration: 0.45, ease: "back.out(2.2)" },
    start,
  );
  tl.set(w, { opacity: 1 }, start);
});
card.y = -200;
tl.fromTo(
  card,
  { y: -200, sx: 0.85, sy: 1.25 },
  { y: P(330, 624), duration: 0.24, ease: "power2.in", immediateRender: false },
  0.7,
);
const squash = (start) =>
  tl
    .to(card, { sx: 1.18, sy: 0.8, duration: 0.07 }, start)
    .to(card, { sx: 1, sy: 1, duration: 0.55, ease: "elastic.out(1.1,.4)" }, start + 0.07);
squash(0.94);
tl.to(words, { y: 14, duration: 0.07, stagger: 0.02 }, 0.94).to(
  words,
  { y: 0, duration: 0.45, ease: "elastic.out(1,.4)" },
  1.02,
);
tl.to(card, { r: -7, duration: 0.22, ease: "back.out(3)" }, 1.25).to(
  card,
  { r: 6, duration: 0.22, ease: "back.out(3)" },
  1.5625,
);
tl.to(words, { x: 46, duration: 0.2, ease: "power2.out" }, 1.72).to(
  words,
  { x: -1900, duration: 0.42, ease: "power3.in", stagger: 0.03 },
  1.92,
);
tl.to(card, { x: MX, y: MY, r: 0, duration: 0.5, ease: "power3.inOut" }, 1.96);

// ---- 2 · show it, 2.5 to 6.25 --------------------------------------------
tl.to(st, { open: 1, duration: 0.6, ease: "back.out(1.3)" }, 2.5);
look(P({ x: 222, y: 126, z: 4 }, { x: 176, y: 180, z: 3.1 }), 2.85);
look({ z: P(1.52, 1.68) }, 4.3);
tl.to(st, { drawn1: 1, duration: 0.42, ease: "power1.inOut" }, 4.58);
if (!V) tl.to(st, { scroll: 14, duration: 0.08 }, 4.96); // the taller window has room
tl.to(cam, { z: P(1.57, 1.71), duration: 1.1, ease: "sine.inOut" }, 5);
sticker("Show it.", ...P([1000, 420, -6, 230], [150, 1320, -6, 210]), 5, 6.02);
tl.to(st, { scroll: P(640, 830), duration: 0.3, ease: "power2.in" }, 6.12).set(
  st,
  { scroll: 0 },
  6.43,
);

// ---- 3 · split it, 6.25 to 12.5 ------------------------------------------
look(P({ x: 270, y: 142, z: 3.45 }, { x: 200, y: 180, z: 2.7 }), 6.1);
// In 9:16 the camera follows a long command to its end.
const along = (x, start, duration) => V && tl.to(cam, { x, duration, ease: "sine.inOut" }, start);
along(302, 6.9, 0.95);
look({}, 7.98);
enter(show2, B1, SIDE, 8.125);
move(shell, A1, 8.125);
tl.to(st, { drawn2: 1, duration: 0.3, ease: "power1.inOut" }, 8.45);
sticker("Split it.", ...P([70, 800, -6, 190], [90, 520, -6, 190]), 8.75, 9.75);
// Then on every side in turn.
const SIDES = [
  [10, P("left", "up")],
  [10.625, P("up", "left")],
  [11.25, P("down", "right")],
  [11.875, SIDE],
];
for (const [start, side] of SIDES) {
  const [b, a] = halves(ALL, side, 0.6);
  move(show2, b, start - 0.05, 0.45, "back.out(1.1)");
  move(shell, a, start - 0.05, 0.45, "back.out(1.1)");
}
const pill = $("#pill"),
  pillSide = $("span", pill);
show(pill, 9.8, 12.6);
ft(
  pill,
  { xPercent: -50, scale: 0, rotation: 8 },
  { scale: 1, rotation: -2, duration: 0.4, ease: "back.out(2)" },
  9.84,
);
for (const [start] of SIDES)
  tl.to(pill, { scale: 1.1, duration: 0.07, ease: "power2.out" }, start - 0.02).to(
    pill,
    { scale: 1, duration: 0.4, ease: "back.out(3)" },
    start + 0.05,
  );
tl.to(pill, { scale: 0, duration: 0.22, ease: "back.in(2)" }, 12.35);

// ---- 4 · edit it, 12.5 to 16.25 ------------------------------------------
look(P({ x: 246, y: 140, z: 3.7 }, { x: 176, y: 195, z: 3.1 }), 12.3);
const CLOSE = P(1.8, 2);
look({ ...P({ x: 790, y: 320 }, { x: 263, y: 738 }), z: CLOSE }, 13.72);
tl.to(st, { blue: 1200, duration: 0.6, ease: "power2.out" }, 14.375);
const pulse = (start) =>
  tl
    .to(cam, { z: CLOSE + 0.04, duration: 0.09, ease: "power2.out" }, start)
    .to(cam, { z: CLOSE, duration: 0.6, ease: "elastic.out(1.2,.4)" }, start + 0.09);
pulse(14.375);
look({}, 14.98, 0.6);
sticker("Edit it.", ...P([70, 800, -5, 210], [90, 520, -5, 210]), 15.3125, 16.2);

// ---- 5 · frame it, 16.25 to 20 -------------------------------------------
look(P({ x: 246, y: 150, z: 3.7 }, { x: 207, y: 200, z: 2.6 }), 16.05);
along(400, 16.6, 0.75);
look({}, 17.35);
enter(show3, C1, "left", 17.5);
move(shell, A2, 17.5);
const sizeIn = (box, w, h) => Math.max(0.01, Math.min((box.w - 19) / w, (box.h - 59) / h));
{
  // The second phone rises out of the page and lands in the new pane.
  const s = sizeIn(B1, 980, 1004),
    from = { x: B1.x + 9.5 + 510 * s, y: B1.y + 37.5 + 80 * s, s },
    to = { x: C1.x + 9.5, y: C1.y + 37.5, s: sizeIn(C1, 390, 844) };
  tl.set(fly, { ...from, o: 1, r: 0 }, 17.5);
  tl.to(fly, { s: s * 1.12, y: from.y - 30, r: 3, duration: 0.2, ease: "power2.out" }, 17.52);
  tl.to(fly, { ...to, r: 0, duration: 0.42, ease: "power3.inOut" }, 17.71);
  tl.set(fly, { o: 0 }, 18.14);
}
tl.set($(".pic", show3.e), { visibility: "visible" }, 18.125);
gsap.set($(".pic", show3.e), { visibility: "hidden" });
tl.to(show3.box, { y: C1.y + 7, duration: 0.07 }, 18.125).to(
  show3.box,
  { y: C1.y, duration: 0.45, ease: "elastic.out(1.2,.4)" },
  18.2,
);
sticker("Frame it.", ...P([590, 820, -5, 190], [330, 640, -5, 170]), 18.75, 19.8);
tl.to(cam, { z: P(1.54, 1.7), duration: 1.1, ease: "sine.inOut" }, 18.8);

// ---- 6 · ask for it, 20 to 29.375 -----------------------------------------
// The panes close, and the design opens again for agents.
move(show3, { x: -C1.w - 20 }, 19.95, 0.35, "power3.in");
move(show2, OUT, 19.95, 0.35, "power3.in");
move(shell, ALL, 19.98, 0.4, "power3.inOut");
look(P({ x: 292, y: 142, z: 3.2 }, { x: 332, y: 195, z: 2.6 }), 19.9);
look(P({ x: 800, y: 500, z: 2.1 }, { x: 300, y: 839, z: 2.1 }), 21.15);
enter(show2, B1, SIDE, 21.25, 0.55);
move(shell, A1, 21.25, 0.55);

const agent = $("#agent");
const use = (tool, what) =>
  `<div class="use">${icon(G.check)}<span><u>${tool}</u>  ${what}</span></div>`;
const arrow = at(
  '<path d="M3 12h17M14 6l6 6-6 6"/>',
  "display:inline;color:#6d7175;stroke-width:2.4;vertical-align:-2px",
);
// Each line of the chat, how high it is and when it comes.
const CHAT = [
  ['<div class="me">Make it sunny yellow</div>', 18, 23.4375],
  [use("get_design", "82 layers"), 22, 23.65],
  [use("apply_batch", "19 edits"), 20, 24.0625],
  ['<div class="say">Sunny yellow, with dark text on top.</div>', 26, 24.6875],
  ['<div class="me">Upgrade Mr. Jackson to First, seat 1A</div>', 18, 26.5625],
  [use("update_layer", `Business ${arrow} First`), 22, 26.875],
  [use("update_layer", `4E ${arrow} 1A`), 20, 27.1875],
  [use("save_design", FILE), 20, 28.4375],
  ['<div class="say">Mr. Jackson now flies First.</div>', 26, 28.75],
];
agent.append(
  el(
    '<div style="color:#85888c;height:30px"><span style="color:#1f9d50">●</span> kann-was tools are connected</div>',
  ),
);
for (const [html, height, start] of CHAT) {
  const line = el(html);
  agent.append(line);
  ft(
    line,
    { height: 0, opacity: 0 },
    { height, opacity: 1, duration: 0.22, ease: "power2.out" },
    start,
  );
}
agent.append(el('<div id="box"></div>'));
const ASKS = [
  { a: 22.5, b: 23.25, run: 23.4375, words: "Make it sunny yellow" },
  { a: 25.45, b: 26.4, run: 26.5625, words: "Upgrade Mr. Jackson to First, seat 1A" },
];
look(P({ x: 226, y: 130, z: 3.6 }, { x: 180, y: 210, z: 3.1 }), 22);
const CHATTING = P(1.6, 1.7);
look({ ...P({ x: 592, y: 322 }, {}), z: CHATTING }, 23.5);
tl.to(st, { yellow: 1200, duration: 0.65, ease: "power2.out" }, 24.375);
tl.to(cam, { z: CHATTING + 0.04, duration: 0.09, ease: "power2.out" }, 24.375).to(
  cam,
  { z: CHATTING, duration: 0.6, ease: "elastic.out(1.2,.4)" },
  24.465,
);
look(P({ x: 226, y: 175, z: 3.6 }, { x: 180, y: 270, z: 3.1 }), 24.95);
look(P({ x: 905, y: 330, z: 3.1 }, { x: 370, y: 700, z: 3.4 }), 26.55);
tl.to(cam, { z: P(3.25, 3.55), duration: 0.8, ease: "sine.inOut" }, 27.2);
look({}, 27.95);
upgradeAt(yellow, 27.1875, 28.6);
sticker("Ask for it.", ...P([70, 810, -5, 180], [90, 1350, -5, 180]), 28.125, 29.2);

// ---- 7 · open it, 29.375 to 33.75 -----------------------------------------
move(shell, { x: -A1.w - 20 }, 29.2, 0.35, "power3.in");
move(show2, OUT, 29.2, 0.35, "power3.in");
tl.set(files.box, { ...ALL, y: WH + 20 }, 29.3);
move(files, ALL, 29.375, 0.5, "back.out(1.1)");
look(P({ x: 262, y: 160, z: 2.8 }, { x: 222, y: 230, z: 2.4 }), 29.4);
tl.to(st, { row: 1, duration: 0.12, ease: "power2.out" }, 30).to(
  st,
  { row: 0, duration: 0.12, ease: "power2.out" },
  30.3125,
);
look(P({ x: 458, y: 214, z: 2.12 }, { x: 302, y: 235, z: 2.1 }), 30.35, 0.55);
gsap.set(palette, { visibility: "hidden" });
show(palette, 30.625, 31.7);
ft(
  palette,
  { scale: 0.8, opacity: 0 },
  { scale: 1, opacity: 1, duration: 0.3, ease: "back.out(1.8)" },
  30.625,
);
ft("#hit", { opacity: 0 }, { opacity: 1, duration: 0.1 }, 31.0);
tl.to("#hit", { scale: 0.96, duration: 0.07 }, 31.5).to(
  palette,
  { scale: 0.85, opacity: 0, duration: 0.14 },
  31.56,
);
look({}, 31.45);
enter(show2, B2, SIDE, 31.5625);
move(files, D2, 31.5625);
sticker("Open it.", ...P([70, 800, -5, 200], [90, 560, -5, 200]), 32.1875, 33.4);

// ---- 8 · quit, and it comes back, 33.75 to 38.4 ----------------------------
const keys = $("#keys");
keys.append(el(`<div class="cap">${icon(G.command)}</div>`), el('<div class="cap">Q</div>'));
show(keys, 33.6, 34.5);
gsap.set(keys, { xPercent: -50 });
$$(".cap").forEach((c, i) => {
  const press = 33.75 + i * 0.3125;
  ft(
    c,
    { y: 260, scale: 0.6, boxShadow: "0 22px 0 #000" },
    { y: 0, scale: 1, duration: 0.3, ease: "back.out(2)" },
    33.6 + i * 0.05,
  );
  tl.to(c, { y: 18, boxShadow: "0 4px 0 #000", duration: 0.06 }, press);
  tl.to(c, { y: 420, opacity: 0, duration: 0.25, ease: "power2.in" }, 34.2);
});
tl.to(st, { open: 0, duration: 0.34, ease: "power3.in" }, 34.0625);
squash(34.4);
const cur = { x: P(900, 540), y: P(760, 950), s: 1 },
  curEl = el(`<div class="cursor">${cursorSvg}</div>`),
  ring = el('<div class="ring" style="border-color:#000"></div>');
over.append(ring, curEl);
const CLICK = { x: MX + 30, y: MY + 32 };
tl.to(cur, { ...CLICK, duration: 0.42, ease: "power3.out" }, 34.5);
tl.to(cur, { s: 0.8, duration: 0.06 }, 34.94).to(
  cur,
  { s: 1, duration: 0.25, ease: "back.out(3)" },
  35,
);
gsap.set(ring, CLICK);
tl.fromTo(
  ring,
  { scale: 0.2, opacity: 1 },
  { scale: 1.6, opacity: 0, duration: 0.45, ease: "power2.out", immediateRender: false },
  35,
);
tl.to(card, { sx: 0.86, sy: 0.86, duration: 0.08 }, 34.94).to(
  card,
  { sx: 1, sy: 1, duration: 0.12 },
  35.02,
);
tl.to(st, { open: 1, duration: 0.6, ease: "back.out(1.3)" }, 35.06);
tl.to(cur, { x: P(1000, 560), y: P(800, 1150), duration: 0.6, ease: "power2.in" }, 35.2);
sticker("It’s back.", ...P([70, 800, -5, 190], [90, 560, -5, 190]), 35.9375, 37.9);
tl.to(cam, { z: P(1.56, 1.72), duration: 2.4, ease: "sine.inOut" }, 35.9);

// ---- the logo, 38.75 to 42.5 -----------------------------------------------
logo(38.75, "www.kann-was.design");
tl.set({}, {}, 42.5);

// ---- drawing what isn't a plain tween --------------------------------------
// What the shell shows: a screen from `at` on, with commands typed from `a` to
// `b` and run at `run`. `up` brings back an earlier one with the arrow key.
const hex = (code, color) => ({ s: code, css: `background:${color}` });
const SCREENS = [
  { at: 0, cmds: [{ a: 3.32, b: 4.2, run: 4.375, parts: [SHOW], rows: P(39, 43) }] },
  {
    at: 6.43,
    cmds: [
      { a: 6.74, b: 7.95, run: 8.125, parts: [`${SHOW} --split `, "side", " --size 0.6"] },
      {
        a: 12.85,
        b: 13.6,
        run: 13.75,
        parts: ["sed -i '' 's/", hex("#5C0931", "#5c0931"), "/", hex("#2563EB", BLUE), "/' *.kw"],
      },
      {
        a: 16.5,
        b: 17.35,
        run: 17.5,
        parts: [`${SHOW} `, { s: "--frame iPhone-13-13-Pro-2" }, " --split left"],
      },
    ],
  },
  {
    at: 20.1,
    cmds: [
      {
        up: 20.46,
        a: 20.7,
        b: 21,
        run: 21.25,
        parts: [`${SHOW} --split ${SIDE} --size 0.6`, " --mcp"],
      },
    ],
  },
];
const sideAt = (t) => SIDES.findLast(([start]) => t >= start - 0.05)?.[1] ?? SIDE;
const typedPart = (parts, n) => {
  let out = "";
  for (const p of parts) {
    const s = (p.s ?? p).slice(0, Math.max(0, n));
    n -= s.length;
    out += p.css && s ? `<em style="${p.css}">${s}</em>` : s;
    if (n <= 0) break;
  }
  return out;
};
const blink = (t) => (Math.floor(t / 0.3125) % 2 ? "" : "<b></b>");
const PS1 = "% ";
function shellAt(t) {
  let out = "";
  for (const c of SCREENS.findLast((s) => t >= s.at).cmds) {
    const parts = c.parts.map((p) => (p === "side" ? { s: sideAt(t) } : p));
    if (parts[1]?.s && t > 9.8 && t < 12.6 && c.a < 7)
      parts[1].css = "background:#ffc83d;color:#000";
    const total = parts.reduce((n, p) => n + (p.s ?? p).length, 0),
      from = c.up ? parts[0].length : 0;
    const n =
      t < (c.up ?? c.a)
        ? 0
        : from + Math.round(gsap.utils.clamp(0, 1, (t - c.a) / (c.b - c.a)) * (total - from));
    out += PS1 + typedPart(parts, n);
    if (t < c.run) return out + (n && n < total ? "<b></b>" : blink(t));
    out += "\n".repeat(1 + (c.rows ?? 0));
  }
  return out + PS1 + blink(t);
}
function askAt(t) {
  const ask = ASKS.find((a) => t < a.run && t >= a.a - 0.6);
  const n = ask
    ? Math.round(gsap.utils.clamp(0, 1, (t - ask.a) / (ask.b - ask.a)) * ask.words.length)
    : 0;
  return n
    ? ask.words.slice(0, n) + "<b></b>"
    : `${blink(t) || '<b style="background:none"></b>'}<span style="color:#a3a6aa">Ask for a change</span>`;
}
function statusAt(t) {
  if (t < 21 || t > 29.6) return `Watching ${FILE}. Ctrl+C stops.`;
  const mcp = "MCP access is on";
  return `Watching ${FILE}${t >= 24.375 && t < 28.4375 ? ", with an agent's unsaved changes" : ""}. Ctrl+C stops. ${t > 21.6 && t < 23.4 ? `<em style="background:#ffc83d;color:#000">${mcp}</em>` : mcp} at /tmp/kann-was-501/3756.sock.`;
}
// Sets what changed only, so that nothing is laid out again for no reason.
const drawn = new Map();
const put = (e, html) => {
  if (drawn.get(e) !== html) {
    drawn.set(e, html);
    e.innerHTML = html;
  }
};
const typedEl = $("#typed"),
  roll = $("#roll"),
  box = $("#box"),
  statusEl = $(".status", show2.e),
  tab = $("#tab span"),
  query = $("#query span"),
  bar = $("#bar"),
  shade = $("#shade"),
  rows = $$(".file"),
  picture = $(".pic", show2.e),
  picture3 = $(".pic", show3.e);
Object.assign(picture.style, { width: "980px", height: "1004px" });
Object.assign(inline.style, { width: "980px", height: "1004px" });
shell.on = (t) => t < 29.4;
show2.on = (t) => t > 31.9;
show3.on = () => false;
files.on = (t) => t <= 31.9;
const TITLE = "zsh <small>~/examples</small>";
const mix = (a, b, p) => a + (b - a) * p;
function apply(t) {
  camEl.style.transform =
    over.style.transform = `translate(${W / 2 - cam.x * cam.z}px, ${H / 2 - cam.y * cam.z}px) scale(${cam.z})`;
  // The window opens from the card, which turns into it.
  const p = Math.min(1, st.open),
    w = mix(226, WW, p),
    h = mix(226, WH, p),
    r = mix(50, 15, p);
  win.style.clipPath = p < 1 ? `inset(${(WH - h) / 2}px ${(WW - w) / 2}px round ${r}px)` : "none";
  win.style.visibility = shade.style.visibility = p > 0 ? "visible" : "hidden";
  const over1 = 1 + Math.max(0, st.open - 1) * 0.3;
  win.style.transform =
    shade.style.transform = `scale(${over1 * mix(card.sx, 1, p)}, ${over1 * mix(card.sy, 1, p)})`;
  Object.assign(shade.style, {
    inset: `${(WH - h) / 2}px ${(WW - w) / 2}px`,
    borderRadius: `${r}px`,
  });
  Object.assign(cardEl.style, {
    left: `${card.x - w / 2}px`,
    top: `${card.y - h / 2}px`,
    width: `${w}px`,
    height: `${h}px`,
    borderRadius: `${r}px`,
    opacity: gsap.utils.clamp(0, 1, 1.25 - p * 2.2),
    transform: `rotate(${card.r}deg) scale(${card.sx}, ${card.sy})`,
  });
  curEl.style.transform = `translate(${cur.x}px, ${cur.y}px) scale(${1.5 * cur.s})`;
  curEl.style.transformOrigin = "0 0";
  curEl.style.visibility = t > 34.5 && t < 35.8 ? "visible" : "hidden";

  for (const q of panes) {
    const b = q.box,
      gone = b.x > WW + 5 || b.x + b.w < -5 || b.y > WH + 5;
    q.e.style.display = gone ? "none" : "block";
    Object.assign(q.e.style, {
      left: `${b.x}px`,
      top: `${b.y}px`,
      width: `${b.w}px`,
      height: `${b.h}px`,
    });
    q.e.classList.toggle("on", q.on(t));
  }
  const asAgent = t >= 21.9;
  put($(".head", shell.e), asAgent ? "agent <small>~/examples</small>" : TITLE);
  put(
    tab,
    t > 31.9 ? FILE : t > 29.4 ? "~/examples" : asAgent ? "agent <small>~/examples</small>" : TITLE,
  );
  roll.style.display = asAgent ? "none" : "block";
  agent.style.display = asAgent ? "block" : "none";
  if (asAgent) put(box, askAt(t));
  else {
    put(typedEl, shellAt(t));
    typedEl.style.width = `${Math.max(7, Math.floor((shell.box.w - 19) / 7) * 7)}px`;
    roll.style.transform = `translateY(${-st.scroll}px)`;
    inline.style.display = t < 6.43 ? "block" : "none";
    inline.style.transform = `scale(${sizeIn(ALL, 980, 1004)})`;
    inline.style.clipPath = `inset(0 0 ${(1 - st.drawn1) * 100}% 0)`;
  }
  put(statusEl, statusAt(t));
  picture.style.transform = `scale(${sizeIn(show2.box, 980, 1004)})`;
  picture.style.clipPath = `inset(0 0 ${(1 - st.drawn2) * 100}% 0)`;
  picture3.style.transform = `scale(${sizeIn(show3.box, 390, 844)})`;
  blue.style.clipPath = `circle(${st.blue}px at 490px 200px)`;
  yellow.style.clipPath = `circle(${st.yellow}px at 490px 200px)`;
  // A copy under another shows as a hairline around its shapes.
  burgundy.style.visibility = st.blue < 1200 ? "visible" : "hidden";
  blue.style.visibility = st.blue > 0 && st.yellow < 1200 ? "visible" : "hidden";
  yellow.style.visibility = st.yellow > 0 ? "visible" : "hidden";
  flying.style.visibility = fly.o ? "visible" : "hidden";
  flying.style.boxShadow = "0 50px 90px rgba(0,0,0,.45)";
  flying.style.left = flying.style.top = "0";
  flying.style.transform = `translate(${fly.x}px, ${fly.y}px) scale(${fly.s}) rotate(${fly.r}deg)`;

  bar.style.top = `${14 + st.row * 14}px`;
  rows.forEach((e, i) => {
    e.style.color = Math.abs(st.row - i) < 0.5 ? "#fff" : "";
  });
  const asked = "open design".slice(0, Math.round(gsap.utils.clamp(0, 1, (t - 30.8) / 0.5) * 11));
  put(query, `${asked}<b style="color:#0a5cff;font-weight:400">|</b>`);
  put(pillSide, sideAt(t));
}
window.seek = (t) => {
  tl.seek(t, true);
  apply(t);
  applyLogo(t);
};
seek(0);
