// Draws the film's frames in Chrome: CHROME, or the one agent-browser installed.
// It draws the teaser, index.html, or with FILM=boarding-pass or FILM=rex that film, each
// in 9:16 with VERTICAL=1. Each goes into its own folder: out/wide, out/vertical,
// out/boarding-pass, out/boarding-pass-vertical, out/rex or out/rex-vertical.
//   node render.mjs stills 0.5 1.2 …    → stills/*.jpg, at these seconds
//   node render.mjs frames from to  →    frames/*.jpg, 8 samples a frame
//   node render.mjs smooth from to      → smooth/*.jpg, 32 samples a frame
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import puppeteer from "puppeteer-core";
const here = import.meta.dirname;
function installedChrome() {
  const root = path.join(os.homedir(), ".agent-browser/browsers");
  return path.join(
    root,
    fs
      .readdirSync(root)
      .filter((d) => d.startsWith("chrome-"))
      .sort()
      .at(-1),
    "chrome",
  );
}
const chrome = process.env.CHROME || installedChrome();
const film = process.env.FILM,
  vertical = !!process.env.VERTICAL,
  out = path.join(
    here,
    "out",
    film ? film + (vertical ? "-vertical" : "") : vertical ? "vertical" : "wide",
  );
// The letters as classes, so nothing on the page shares an id with them.
const wordmark = fs
  .readFileSync(path.join(here, "../assets/wordmark-mono.svg"), "utf8")
  .replace(/<title>.*?<\/title>/, "")
  .replace(/id="/g, 'class="')
  .replaceAll("#111111", "#000000")
  .replace('width="2180" height="500"', 'width="100%"')
  .replace('fill="#FFFFFF" d="M1217', 'fill="#FFE3A8" d="M1217');
const pass = fs.readFileSync(path.join(here, "boarding-pass.svg"), "utf8");
const FPS = 60,
  SUB = 8,
  SHUTTER = 0.5;
const [mode, ...args] = process.argv.slice(2);

async function open() {
  const browser = await puppeteer.launch({
    executablePath: chrome,
    headless: true,
    args: [
      "--no-sandbox",
      "--allow-file-access-from-files",
      "--force-color-profile=srgb",
      "--hide-scrollbars",
    ],
    defaultViewport: vertical ? { width: 1080, height: 1920 } : { width: 1920, height: 1080 },
  });
  const page = await browser.newPage();
  await page.evaluateOnNewDocument(
    (wordmark, pass) => {
      window.WORDMARK = wordmark;
      window.PASS = pass;
    },
    wordmark,
    pass,
  );
  page.on("pageerror", (e) => console.error("page error:", e.message));
  await page.goto("file://" + here + `/${film || "index"}.html` + (vertical ? "?vertical" : ""));
  await page.evaluate(() => window.ready);
  const session = await page.createCDPSession();
  const shot = async (t, quality = 95) => {
    await page.evaluate((t) => {
      window.seek(t);
    }, t);
    const { data } = await session.send("Page.captureScreenshot", {
      format: "jpeg",
      quality,
      optimizeForSpeed: true,
    });
    return Buffer.from(data, "base64");
  };
  return { browser, page, shot };
}

if (mode === "stills") {
  fs.mkdirSync(out + "/stills", { recursive: true });
  const { browser, shot } = await open();
  for (const t of args.map(Number).sort((a, b) => a - b))
    fs.writeFileSync(`${out}/stills/${t.toFixed(3).padStart(6, "0")}.jpg`, await shot(t, 90));
  await browser.close();
} else if (mode === "smooth") {
  // The fastest shots again with 32 samples a frame, which blend.py prefers.
  fs.mkdirSync(out + "/smooth", { recursive: true });
  const { browser, shot } = await open();
  for (let f = Number(args[0]); f < Number(args[1]); f++)
    for (let k = 0; k < 32; k++)
      fs.writeFileSync(`${out}/smooth/${f}-${k}.jpg`, await shot((f + (k / 32) * SHUTTER) / FPS));
  await browser.close();
} else {
  const from = Number(args[0]),
    to = Number(args[1]),
    dir = out + "/frames";
  fs.mkdirSync(dir, { recursive: true });
  const { browser, shot } = await open();
  const name = (f, k) => `${dir}/${String(f * SUB + k).padStart(6, "0")}.jpg`;
  const put = (p, b) => {
    fs.rmSync(p, { force: true });
    fs.writeFileSync(p, b);
  };
  for (let f = from; f < to; f++) {
    const at = (k) => (f + (k / SUB) * SHUTTER) / FPS;
    const first = await shot(at(0)),
      mid = await shot(at(4)),
      last = await shot(at(7));
    if (first.equals(last) && first.equals(mid)) {
      put(name(f, 0), first);
      for (let k = 1; k < SUB; k++) {
        fs.rmSync(name(f, k), { force: true });
        fs.linkSync(name(f, 0), name(f, k));
      }
    } else
      for (let k = 0; k < SUB; k++)
        put(name(f, k), k === 0 ? first : k === 4 ? mid : k === 7 ? last : await shot(at(k)));
    if (f % 50 === 0) console.log(f);
  }
  await browser.close();
}
