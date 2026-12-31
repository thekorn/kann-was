// What the films share: the timeline, icons, stickers and the logo they end on.
gsap.config({ force3D: false });
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const el = (html) => {
  const d = document.createElement("div");
  d.innerHTML = html.trim();
  return d.firstElementChild;
};
// The film has two layouts on one timeline: P(16:9 value, 9:16 value).
const V = document.body.className === "v";
const P = (h, v) => (V ? v : h);
const W = P(1920, 1080),
  H = P(1080, 1920);
const tl = gsap.timeline({ paused: true });
const seen = new Set();
// fromTo whose target sits in its first `from` state until the tween starts.
function ft(targets, from, to, at) {
  const list = gsap.utils.toArray(targets);
  for (const x of list)
    if (!seen.has(x)) {
      seen.add(x);
      gsap.set(x, from);
    }
  tl.fromTo(targets, from, { immediateRender: false, ...to }, at);
}
const show = (s, a, b) => {
  tl.set(s, { visibility: "visible" }, a);
  if (b) tl.set(s, { visibility: "hidden" }, b);
};
const rnd = (i) => {
  const x = Math.sin(i * 127.1 + 11.7) * 43758.5453;
  return x - Math.floor(x);
};

const icon = (d, extra = "") => `<svg class="ic" ${extra} viewBox="0 0 24 24">${d}</svg>`;
const I = {
  home: '<path d="M4 10L12 3l8 7v9a1 1 0 0 1-1 1h-5v-6h-4v6H5a1 1 0 0 1-1-1z"/>',
  plus: '<path d="M12 5v14M5 12h14"/>',
  minus: '<path d="M5 12h14"/>',
  open: '<path d="M2 6a2 2 0 0 1 2-2h5l3 3h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2z"/>',
  layers: '<path d="M2 9l10-6 10 6-10 6zM6 12l-4 3 10 6 10-6-4-3"/>',
  undo: '<path d="M9 14L4 9l5-5"/><path d="M4 9h10.5a5.5 5.5 0 0 1 0 11H11"/>',
  redo: '<path d="M15 14l5-5-5-5"/><path d="M20 9H9.5a5.5 5.5 0 0 0 0 11H13"/>',
  out: '<path d="M6 18L18 6M7 6h11v11"/>',
  side: '<rect x="3" y="4" width="18" height="16" rx="3"/><path d="M16 7v10"/>',
  sel: '<path d="M5 3l14 8-6.5 1.5L10 19z"/>',
  rect: '<rect x="4" y="5" width="16" height="14" rx="2"/>',
  text: '<path d="M5 6V4h14v2M12 4v16M9 20h6"/>',
  oval: '<circle cx="12" cy="12" r="8"/>',
  hand: '<path d="M7 12V5a1.6 1.6 0 0 1 3.2 0v6-7.5a1.6 1.6 0 0 1 3.2 0V11 5a1.6 1.6 0 0 1 3.2 0v7-4a1.6 1.6 0 0 1 3.2 0v6a7 7 0 0 1-13 4L3 12a1.7 1.7 0 0 1 2.7-2z"/>',
  find: '<circle cx="10" cy="10" r="6.5"/><path d="M15 15l5 5"/>',
  branch:
    '<circle cx="6" cy="5" r="2"/><circle cx="6" cy="19" r="2"/><circle cx="18" cy="8" r="2"/><path d="M6 7v10M18 10c0 4-7 3-11 6"/>',
  sparkle:
    '<path d="M12 3l1.9 5.1L19 10l-5.1 1.9L12 17l-1.9-5.1L5 10l5.1-1.9zM19 16l.8 2.2L22 19l-2.2.8L19 22l-.8-2.2L16 19l2.2-.8z"/>',
  close: '<path d="M6 6l12 12M18 6L6 18"/>',
  send: '<path d="M12 19V5M6 11l6-6 6 6"/>',
};
const cursorSvg =
  '<svg viewBox="0 0 26 26" width="26" height="26"><path d="M3 2l18.5 9.6-8 2.1-4.4 7.4z" fill="#000" stroke="#fff" stroke-width="1.8" stroke-linejoin="round"/></svg>';

// ---- stickers -------------------------------------------------------------
function sticker(text, x, y, rot, size, a, b) {
  const e =
    el(`<div class="sticker" style="left:${x}px;top:${y}px;font-size:${size}px"><span style="visibility:hidden">${text}</span><svg style="position:absolute;left:0;top:0" width="10" height="10" stroke-linejoin="round"><g font-family="Gabarito" font-weight="900" font-size="${size}" letter-spacing="${-0.02 * size}">
    <text y="${size * 0.82}" fill="#fff" stroke="#fff" stroke-width="${size * 0.33}">${text}</text><text y="${size * 0.82}" fill="#ffc83d" stroke="#000" stroke-width="${size * 0.19}" paint-order="stroke">${text}</text></g></svg></div>`);
  $("#stickers").append(e);
  tl.set(e, { visibility: "visible" }, a - 0.16);
  ft(
    e,
    { scale: 2.6, rotation: rot + 16, opacity: 0 },
    { scale: 0.9, rotation: rot, opacity: 1, duration: 0.16, ease: "power3.in" },
    a - 0.16,
  );
  tl.to(e, { scale: 1, duration: 0.55, ease: "elastic.out(1.3,.4)" }, a);
  tl.to(e, { rotation: rot + 2, duration: b - a - 0.5, ease: "sine.inOut" }, a + 0.4);
  tl.to(e, { scale: 0, rotation: rot - 20, duration: 0.24, ease: "back.in(2)" }, b);
  tl.set(e, { visibility: "hidden" }, b + 0.25);
}

// ---- the logo, landing at `at` for 3.75 s, over a pill with `words` ---------
const reveal = { r: 0, shake: 0 };
function logo(at, words = "Coming soon") {
  $("#s6").innerHTML = `
    <svg id="rays"></svg>
    <div id="confetti"></div>
    <div id="mark"><svg viewBox="0 0 1024 1024" width="640" height="640">
      <g id="bubble"><g fill="#000" stroke="#000" stroke-width="60" stroke-linejoin="round"><ellipse cx="512" cy="468" rx="412" ry="372"/><path d="M232 720C226 800 196 868 150 930C246 916 334 878 398 818Z"/></g><g fill="#fff"><ellipse cx="512" cy="468" rx="412" ry="372"/><path d="M232 720C226 800 196 868 150 930C246 916 334 878 398 818Z"/></g></g>
      <g><path id="m-hook" pathLength="1" d="M262 372C262 236 544 210 548 362C551 462 424 470 424 584" fill="none" stroke="#000" stroke-width="114" stroke-linecap="round" stroke-linejoin="round"/><circle id="m-dot" cx="424" cy="718" r="66"/></g>
      <g id="m-pencil"><g transform="translate(688 508) rotate(12)"><path d="M-56 100V-236Q-56 -272 -20 -272H20Q56 -272 56 -236V100Z"/><path d="M18 -214V62" stroke="#fff" stroke-width="16" stroke-linecap="round"/><path d="M-56 100H56L0 242Z" fill="#FFE3A8" stroke="#000" stroke-width="24" stroke-linejoin="round"/><path d="M-22 186H22L0 242Z" stroke="#000" stroke-width="24" stroke-linejoin="round"/></g></g>
    </svg></div>
    <div id="word"></div>
    <div id="soon"></div>`;
  show("#s6", at - 0.35);
  tl.to(reveal, { r: 1150, duration: 0.4, ease: "expo.in" }, at - 0.38);
  $("#rays").innerHTML = Array.from({ length: 14 }, (_, i) => {
    const a = (i / 14) * Math.PI * 2,
      b = a + Math.PI / 14;
    return `<path fill="#ffd566" d="M0 0L${1700 * Math.cos(a)} ${1700 * Math.sin(a)}L${1700 * Math.cos(b)} ${1700 * Math.sin(b)}Z"/>`;
  }).join("");
  ft(
    "#rays",
    { scale: 0, rotation: 0, transformOrigin: "0 0" },
    { scale: 1, duration: 0.5, ease: "power3.out" },
    at,
  );
  tl.to("#rays", { rotation: 22, duration: 3.75, ease: "none" }, at);
  const mark = $("#mark");
  const MX = W / 2 - 320,
    big = P(1.12, 1.35),
    end = P(0.63, 0.9);
  ft(
    mark,
    { x: MX, y: P(210, 610), scale: 0, rotation: -25 },
    { scale: big, rotation: 0, duration: 0.6, ease: "elastic.out(1.1,.5)" },
    at,
  );
  gsap.set("#m-hook", { strokeDasharray: "1 2", strokeDashoffset: 1, opacity: 0 });
  tl.set("#m-hook", { opacity: 1 }, at + 0.17).to(
    "#m-hook",
    { strokeDashoffset: 0, duration: 0.26, ease: "power2.inOut" },
    at + 0.17,
  );
  ft(
    "#m-dot",
    { scale: 0, transformOrigin: "50% 50%" },
    { scale: 1, duration: 0.35, ease: "back.out(3)" },
    at + 0.37,
  );
  ft(
    "#m-pencil",
    { y: -1500, rotation: 40, transformOrigin: "50% 50%" },
    { y: 0, rotation: 0, duration: 0.27, ease: "power2.in" },
    at + 0.355,
  );
  tl.to(
    mark,
    { scaleY: P(0.96, 1.16), scaleX: P(1.2, 1.44), y: P(235, 638), duration: 0.06 },
    at + 0.625,
  ).to(
    mark,
    { x: MX, y: P(-33, 300), scaleX: end, scaleY: end, duration: 0.5, ease: "back.out(1.5)" },
    at + 0.7,
  );
  tl.fromTo(
    reveal,
    { shake: 1 },
    { shake: 0, duration: 0.4, ease: "power2.out", immediateRender: false },
    at + 0.625,
  );
  $("#word").innerHTML = WORDMARK; // assets/wordmark-mono.svg, from render.mjs
  const letters = [...$("#word .wordmark").children];
  ft(
    letters,
    { y: 420, scaleY: 0.2, opacity: 0, transformOrigin: "50% 100%" },
    { y: 0, scaleY: 1, duration: 0.5, ease: "back.out(2)", stagger: 0.045 },
    at + 0.78,
  );
  letters.forEach((l, i) => tl.set(l, { opacity: 1 }, at + 0.78 + i * 0.045));
  const soon = $("#soon");
  soon.innerHTML = [...words].map((c) => `<span>${c}</span>`).join("");
  ft(
    soon,
    { xPercent: -50, scale: 3.2, rotation: 9, opacity: 0 },
    { scale: 0.92, rotation: -3, opacity: 1, duration: 0.17, ease: "power3.in" },
    at + 1.08,
  );
  tl.to(soon, { scale: 1, duration: 0.7, ease: "elastic.out(1.3,.4)" }, at + 1.25);
  tl.fromTo(
    reveal,
    { shake: 1.3 },
    { shake: 0, duration: 0.45, ease: "power2.out", immediateRender: false },
    at + 1.25,
  );
  const lag = 0.28 / (words.length - 1); // so that long words land before the end too
  [at + 2.5, at + 3.125].forEach((hop) =>
    $$("span", soon).forEach((s, i) =>
      tl
        .to(s, { y: -20, duration: 0.11, ease: "power2.out" }, hop + i * lag)
        .to(s, { y: 0, duration: 0.32, ease: "bounce.out" }, hop + i * lag + 0.11),
    ),
  );
  tl.to("#m-pencil", { rotation: 10, duration: 0.12, ease: "power2.out" }, at + 2.5).to(
    "#m-pencil",
    { rotation: 0, duration: 0.5, ease: "elastic.out(1.2,.35)" },
    at + 2.62,
  );
  for (let i = 0; i < 46; i++) {
    const s = 26 + rnd(i + 7) * 44,
      k = i % 4;
    const c = el(
      `<div class="conf" style="width:${k === 1 ? s * 1.8 : s}px;height:${k === 1 ? s * 0.45 : s}px;border-radius:${k === 0 ? "50%" : k === 1 ? "20px" : "6px"};background:${["#ff6b4a", "#000", "#fff", "#2d4a3e", "#3b82f6"][i % 5]}"></div>`,
    );
    $("#confetti").append(c);
    gsap.set(c, { opacity: 0 });
    tl.set(c, { opacity: 1 }, at + 1.25);
    // Beside the logo and text, not over them; above and below them in 9:16.
    const x = P((i % 2 ? 1 : -1) * (590 + rnd(i + 21) * 420), -500 + rnd(i + 21) * 1000),
      y = P(-480 + rnd(i + 55) * 900, i % 2 ? -900 + rnd(i + 55) * 260 : 520 + rnd(i + 55) * 360);
    tl.fromTo(
      c,
      { x: 0, y: 330, rotation: 0, scale: 0.3 },
      {
        x,
        rotation: 200 + rnd(i + 3) * 500,
        scale: 1,
        duration: 2.4,
        ease: "expo.out",
        immediateRender: false,
      },
      at + 1.25,
    );
    tl.fromTo(
      c,
      { y: 330 },
      { y: y - 60, duration: 0.75, ease: "expo.out", immediateRender: false },
      at + 1.25,
    ).to(c, { y: y + P(1100, 2300), duration: 1.75, ease: "power1.in" }, at + 1.95);
  }
}
function applyLogo(t) {
  const s6 = $("#s6");
  s6.style.clipPath = reveal.r < 1149 ? `circle(${reveal.r}px at ${W / 2}px ${H / 2}px)` : "none";
  s6.style.transform =
    reveal.shake > 0.001
      ? `translate(${Math.sin(t * 95) * 16 * reveal.shake}px, ${Math.cos(t * 120) * 20 * reveal.shake}px)`
      : "none";
}

// ---- running a film --------------------------------------------------------
// Films measure text as they lay out, so one runs once the fonts are in.
const loadFilm = (src) =>
  Promise.all(
    ["800 100px Gabarito", "500 20px Inter", "500 20px Mono"].map((f) => document.fonts.load(f)),
  ).then((faces) => {
    if (faces.some((f) => !f.length)) throw new Error("a font is missing; run pnpm install");
    return new Promise((resolve, reject) =>
      document.body.append(
        Object.assign(document.createElement("script"), { src, onload: resolve, onerror: reject }),
      ),
    );
  });
