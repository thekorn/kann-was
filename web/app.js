// The web editor's shell, laid out as the desktop editor (src/app.zig): a
// full-window canvas with floating bars, a tool strip, the layers panel, the
// inspector that slides in from the right, a bar under the selection, and
// text editing in place. The document and canvas logic run in WebAssembly
// (bridge.js) and the canvas is drawn with WebGL (renderer.js). Every change
// goes through the editor, which reports it with onChange; one animation
// frame then redraws the canvas and updates the panels from editor.state().
import { loadEditor } from "./bridge.js";
import { createRenderer } from "./renderer.js";

const $ = (sel) => document.querySelector(sel);
const stage = $("#stage");
const canvasEl = $("#canvas");
const textEdit = $("#text-edit");
const layersEl = $("#layers");
const inspectorEl = $("#inspector");
const searchEl = $("#layer-search");
const isMac = /Mac|iPhone|iPad/.test(navigator.platform);

// The desktop's measures (src/theme.zig) that layout depends on.
const margin = 10;
const toolbarHeight = 44;
const layersWidth = 252;
const inspectorWidth = 300;

const fillPresets = ["#1F1B16", "#FFFFFF", "#D9D4CC", "#FF6B4A", "#F5B83D", "#3FB27F", "#3B82F6", "#8B5CF6"];

const kindIcons = {
  rect: '<svg viewBox="0 0 24 24"><rect x="5" y="5" width="14" height="14" rx="2.5"/></svg>',
  ellipse: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="8.5"/></svg>',
  // A pencil, as the desktop's icon for vectors.
  vector: '<svg viewBox="0 0 24 24"><path d="M4 20l1-5L16 4l4 4L9 19z"/><path d="M13.5 6.5l4 4"/></svg>',
  // A line-drawn "Aa", as the desktop's textformat icon.
  text: '<svg viewBox="0 0 24 24"><path d="M2 19L8 5l6 14M4.4 14h7.2"/><circle cx="18.6" cy="16.3" r="2.6"/><path d="M21.2 13v6"/></svg>',
};
const lockIcon = (locked) => locked
  ? '<svg viewBox="0 0 24 24"><rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>'
  : '<svg viewBox="0 0 24 24"><rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 7.5-2"/></svg>';
const eyeIcon = (visible) => visible
  ? '<svg viewBox="0 0 24 24"><path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/></svg>'
  : '<svg viewBox="0 0 24 24"><path d="M3 3l18 18M10.6 5.1A10 10 0 0 1 12 5c6.5 0 10 7 10 7a17 17 0 0 1-3 3.9M6.6 6.6A17 17 0 0 0 2 12s3.5 7 10 7a9.7 9.7 0 0 0 5.4-1.6M9.9 9.9a3 3 0 0 0 4.2 4.2"/></svg>';
const plusIcon = '<svg viewBox="0 0 24 24"><path d="M12 5v14M5 12h14"/></svg>';
const minusIcon = '<svg viewBox="0 0 24 24"><path d="M5 12h14"/></svg>';

// The arrange row of the layers panel and the selection bar, as panels.zig's
// arrangeBar.
const arrangeButtons = [
  ["front", "Bring to front", '<path d="M12 19V5M5 12l7-7 7 7"/>'],
  ["forward", "Bring forward", '<path d="M6 15l6-6 6 6"/>'],
  ["backward", "Send backward", '<path d="M6 9l6 6 6-6"/>'],
  ["back", "Send to back", '<path d="M12 5v14M19 12l-7 7-7-7"/>'],
  null,
  ["duplicate", "Duplicate (⌘D)", '<rect x="8" y="8" width="12" height="12" rx="2"/><path d="M16 8V6a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h2"/>'],
  ["delete", "Delete (⌫)", '<path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3"/>'],
];

// canvas.Cursor tag names as CSS cursors; CSS names pass through. Moving
// shows an open hand, as on the desktop.
const cursors = {
  move: "grab",
  resize_nwse: "nwse-resize",
  resize_nesw: "nesw-resize",
  resize_ns: "ns-resize",
  resize_ew: "ew-resize",
};

let editor;
let renderer;
let state;
let fileName = "Untitled.kw";
let frameQueued = false;
let statusText = "";
let layersOpen = false;
let inspectorOpen = false;
// Keep the artboard fitted between the panels until the user pans or zooms.
let fitted = true;
let fittedFor = "";
// The Pan tool: left drags pan until another tool is chosen.
let panTool = false;
let pressing = false;
// The pointer over the canvas, in canvas pixels; null off it.
let pointerAt = null;
// The layer whose bar asks how large to export it as PNG, or null, and the
// pixels a design unit gets, as last picked.
let exportingId = null;
let pngScale = 2;
// Whether the last frame paused the hover on the way to the selection bar.
let approached = false;

function setStatus(text) {
  statusText = text;
  schedule();
}

function schedule() {
  if (frameQueued) return;
  frameQueued = true;
  requestAnimationFrame(frame);
}

// Below this width, as on a phone, the panels float over the canvas instead
// of narrowing it. The desktop window never gets this narrow.
const overlayWidth = 600;

// The canvas area between the open panels, in window pixels.
function workspace() {
  const overlay = window.innerWidth < overlayWidth;
  const left = layersOpen && !overlay ? layersWidth + margin : 0;
  const right = window.innerWidth - (inspectorOpen && !overlay ? inspectorWidth : 0);
  return { x: left, w: Math.max(0, right - left), h: window.innerHeight };
}

// The view size centered on the workspace, for the bridge's zoom calls,
// which zoom about the center of the view they are given.
function zoomView() {
  const ws = workspace();
  return [2 * ws.x + ws.w, ws.h];
}

// Fits the artboard in the workspace, clear of the tool strip, artboard label
// and bottom bar, as the desktop does.
function fitArtboard() {
  const ws = workspace();
  const area = { x: ws.x + 20, y: 40, w: ws.w - 40, h: ws.h - 80 };
  if (area.w <= 0 || area.h <= 0) return;
  editor.zoomToFit(area.w, area.h);
  // A wheel without modifiers only pans: it moves the fit into the area.
  editor.wheel(0, 0, -area.x, -area.y, {});
}

function frame() {
  frameQueued = false;
  if (fitted) {
    const key = `${window.innerWidth}x${window.innerHeight}:${layersOpen}:${inspectorOpen}:${editor.state().doc.width}x${editor.state().doc.height}`;
    if (key !== fittedFor) {
      fittedFor = key;
      fitArtboard(); // fires onChange, which queues the next frame
    }
  }
  state = editor.state();
  approached = approachingBar();
  // On the way from the selection to its bar, layers below would flash
  // guides, as on the desktop.
  if (approached) state = { ...state, feedback: { ...state.feedback, hover: null, measure: null } };
  renderer.render(state);
  canvasEl.style.cursor = panTool && !pressing ? "grab" : cursors[state.feedback.cursor] ?? state.feedback.cursor ?? "default";
  updateBars();
  updatePages();
  updateLayers();
  updateInspector();
  updateSelectionBar();
  updateGuides();
  updateTextEdit();
}

function unfit() {
  fitted = false;
  fittedFor = "";
}

function refit() {
  fitted = true;
  fittedFor = "";
  schedule();
}

// ---- bars ------------------------------------------------------------------

function updateBars() {
  for (const b of document.querySelectorAll("[data-tool]")) b.classList.toggle("on", !panTool && b.dataset.tool === state.tool);
  $('[data-cmd="pan"]').classList.toggle("on", panTool);
  $('[data-cmd="layers"]').classList.toggle("on", layersOpen);
  for (const b of document.querySelectorAll('[data-cmd="inspector"]')) b.classList.toggle("on", inspectorOpen);
  $('[data-cmd="undo"]').disabled = !state.canUndo;
  $('[data-cmd="redo"]').disabled = !state.canRedo;
  $("#zoom").textContent = `${Math.round(state.view.zoom * 100)}%`;
  const any = state.selection.length > 0;
  for (const b of document.querySelectorAll(".arrange button")) b.disabled = !any;
  const name = `${state.dirty ? "• " : ""}${displayName()}`;
  $("#file-name").textContent = name;
  document.title = `${name} — kann-was`;

  // Artboard label: the file name just above the top left of the artboard.
  const label = $("#artboard-label");
  label.textContent = displayName();
  label.style.left = `${state.view.panX}px`;
  label.style.top = `${state.view.panY - 21}px`;
  label.style.width = `${state.doc.width * state.view.zoom}px`;

  // Bottom: the summary, the find pill (or the last status) and the zoom.
  const n = state.selection.length;
  $("#count").textContent = n > 0 ? `${n} selected` : `${state.shapes.length} layers`;
  $("#artboard-size").textContent = `${Math.round(state.doc.width)} × ${Math.round(state.doc.height)}`;
  const right = workspace().x + workspace().w;
  const bottom = $("#bottom");
  bottom.classList.toggle("narrow", right < 680);
  bottom.classList.toggle("tiny", right - 172 < 40);
  $("#status").textContent = statusText || "Search all pages…";
  $("#find").title = statusText || "Find a layer or component on any page";
  $("#find-hint").hidden = statusText !== "" || $("#find").clientWidth < 200;
}

function displayName() {
  return fileName.replace(/\.(kw|kannwas)$/, "");
}

function chooseTool(tool) {
  commitText();
  setPanTool(false);
  editor.setTool(tool);
}

function setPanTool(on) {
  if (panTool === on) return;
  panTool = on;
  editor.setSpace(on);
  schedule();
}

function toggleLayers() {
  layersOpen = !layersOpen;
  if (layersOpen && window.innerWidth < 900 && inspectorOpen) toggleInspector();
  if (!layersOpen) {
    searchEl.value = "";
    layersKey = "";
    pagesKey = "";
    if (document.activeElement && $("#layers-panel").contains(document.activeElement)) document.activeElement.blur();
  }
  $("#layers-panel").hidden = !layersOpen;
  document.body.classList.toggle("layers-open", layersOpen);
  schedule();
}

function toggleInspector() {
  inspectorOpen = !inspectorOpen;
  if (inspectorOpen && window.innerWidth < 900 && layersOpen) toggleLayers();
  if (!inspectorOpen) {
    if (document.activeElement && inspectorEl.contains(document.activeElement)) document.activeElement.blur();
    endSession();
  }
  document.body.classList.toggle("inspector-open", inspectorOpen);
  inspectorEl.setAttribute("aria-hidden", String(!inspectorOpen));
  schedule();
}


function zoomBy(factor) {
  unfit();
  editor.zoomBy(factor, ...zoomView());
}

const commands = {
  fit: refit,
  new: () => runAction("new"),
  open: () => runAction("open"),
  save: () => runAction("save"),
  exportSvg: () => runAction("exportSvg"),
  choosePngScale: () => {
    exportingId = exportingId === null ? state.selection[0] : null;
    schedule();
  },
  layers: toggleLayers,
  inspector: toggleInspector,
  undo: () => { commitText(); editor.undo(); },
  redo: () => { commitText(); editor.redo(); },
  pan: () => { commitText(); editor.setTool("select"); setPanTool(!panTool); },
  zoomIn: () => zoomBy(1.25),
  zoomOut: () => zoomBy(1 / 1.25),
  duplicate: () => editor.duplicateSelection(),
  delete: () => editor.deleteSelection(),
};

function arrangeRow(container) {
  for (const b of arrangeButtons) {
    if (!b) {
      container.append(el("div", "spacer"));
      continue;
    }
    const [what, title, path] = b;
    const button = el("button");
    button.title = title;
    button.innerHTML = `<svg viewBox="0 0 24 24">${path}</svg>`;
    button.addEventListener("click", () => {
      if (what in commands) commands[what]();
      else editor.arrange(null, what);
    });
    container.append(button);
  }
}

function wireBars() {
  arrangeRow($("#layers-arrange"));
  arrangeRow($("#selection-arrange"));
  for (const b of document.querySelectorAll("[data-tool]")) b.addEventListener("click", () => chooseTool(b.dataset.tool));
  for (const b of document.querySelectorAll("[data-cmd]")) b.addEventListener("click", () => commands[b.dataset.cmd]());
  for (const b of document.querySelectorAll("[data-scale]")) b.addEventListener("click", () => {
    pngScale = Number(b.dataset.scale);
    runAction("exportPng");
  });
  $("#find").addEventListener("click", openSearch);
  // Buttons never keep the keyboard, so shortcuts keep working after a click.
  for (const b of document.querySelectorAll("button")) b.addEventListener("mousedown", (e) => e.preventDefault());
}

// ---- files -----------------------------------------------------------------

function download(name, data, type) {
  const url = URL.createObjectURL(new Blob([data], { type }));
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  a.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

// Draws layer `id` with everything in it on a clear ground, cut to its box
// and whatever shows around that, as png.zig does on the desktop.
async function layerPng(id) {
  const { width, height, box, svg } = editor.exportLayer(id, pngScale);
  const url = URL.createObjectURL(new Blob([svg], { type: "image/svg+xml" }));
  const canvas = document.createElement("canvas");
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext("2d", { willReadFrequently: true });
  try {
    const image = new Image();
    image.src = url;
    await image.decode();
    ctx.drawImage(image, 0, 0, width, height);
  } finally {
    URL.revokeObjectURL(url);
  }
  let [x0, y0, x1, y1] = box;
  const { data } = ctx.getImageData(0, 0, width, height);
  for (let y = 0, i = 3; y < height; y++) {
    for (let x = 0; x < width; x++, i += 4) {
      if (data[i] === 0) continue;
      if (x < x0) x0 = x;
      if (x >= x1) x1 = x + 1;
      if (y < y0) y0 = y;
      if (y >= y1) y1 = y + 1;
    }
  }
  const cut = document.createElement("canvas");
  cut.width = x1 - x0;
  cut.height = y1 - y0;
  cut.getContext("2d").drawImage(canvas, -x0, -y0);
  const blob = await new Promise((done) => cut.toBlob(done, "image/png"));
  if (!blob) throw new Error("the picture is too large for this browser");
  return { blob, width: cut.width, height: cut.height };
}

// The bar keeps asking for a size after an export, so that a second click
// doesn't land on an action the choice covers, such as Delete.
async function exportPng() {
  const { selection, shapes } = editor.state();
  if (selection.length !== 1) return setStatus("Select one layer to export it as PNG");
  const layer = shapes.find((s) => s.id === selection[0]);
  // Without what a file's name can't hold on every system.
  const name = `${layer.name.replace(/[\x00-\x1f\x7f/\\:*?"<>|]/g, "-")}.png`;
  try {
    const { blob, width, height } = await layerPng(layer.id);
    download(name, blob, "image/png");
    setStatus(`Exported ${name} (${width} × ${height})`);
  } catch (e) {
    setStatus(`Couldn't export ${name}: ${e.message}`);
  }
}

function discardOk() {
  return !editor.state().dirty || confirm("Discard unsaved changes?");
}

function runAction(action) {
  commitText();
  switch (action) {
    case "new":
      if (!discardOk()) return;
      editor.newDocument();
      fileName = "Untitled.kw";
      refit();
      setStatus("New design");
      break;
    case "open":
      if (!discardOk()) return;
      $("#open-file").value = "";
      $("#open-file").click();
      break;
    case "save":
    case "saveAs": {
      // A design opened as .kannwas, the older extension, keeps its name.
      const name = /\.(kw|kannwas)$/.test(fileName) ? fileName : `${fileName}.kw`;
      download(name, editor.save(), "application/octet-stream");
      editor.markSaved();
      fileName = name;
      setStatus(`Saved ${name}`);
      break;
    }
    case "exportSvg": {
      const name = `${displayName()}.svg`;
      download(name, editor.exportSvg(), "image/svg+xml");
      setStatus(`Exported ${name}`);
      break;
    }
    case "exportPng":
      exportPng();
      break;
  }
  schedule();
}

async function openFile(file) {
  const text = await file.text();
  try {
    editor.load(text, file.name);
  } catch (e) {
    setStatus(e.message);
    return;
  }
  fileName = file.name;
  layersKey = "";
  pagesKey = "";
  refit();
  setStatus(`Opened ${file.name}`);
}

function wireFiles() {
  $("#open-file").addEventListener("change", (e) => {
    const f = e.target.files[0];
    if (f) openFile(f);
  });
  // Dropping a .kw or .kannwas file on the window opens it.
  window.addEventListener("dragover", (e) => {
    if (e.dataTransfer.types.includes("Files")) e.preventDefault();
  });
  window.addEventListener("drop", (e) => {
    const f = e.dataTransfer.files[0];
    if (!f) return;
    e.preventDefault();
    if (discardOk()) openFile(f);
  });
  window.addEventListener("beforeunload", (e) => {
    if (editor?.state().dirty) e.preventDefault();
  });
}

// ---- canvas input ------------------------------------------------------------

let spaceDown = false;

function mods(e) {
  return { shift: e.shiftKey, alt: e.altKey, ctrl: e.ctrlKey || e.metaKey, meta: e.metaKey, space: spaceDown || panTool };
}

function local(e) {
  const r = canvasEl.getBoundingClientRect();
  return [e.clientX - r.left, e.clientY - r.top];
}

function wireCanvas() {
  canvasEl.addEventListener("pointerdown", (e) => {
    e.preventDefault();
    // A click on the canvas ends typing in a panel field or the text field.
    if (document.activeElement instanceof HTMLElement) document.activeElement.blur();
    statusText = "";
    exportingId = null;
    canvasEl.setPointerCapture(e.pointerId);
    pressing = true;
    // DOM buttons are 0 left, 1 middle, 2 right; the core takes 1 right, 2 middle.
    const button = [0, 2, 1][e.button] ?? e.button;
    const m = mods(e);
    if (button === 2 || m.space) unfit();
    editor.pointerDown(...local(e), button, m);
  });
  canvasEl.addEventListener("pointermove", (e) => {
    pointerAt = local(e);
    editor.pointerMove(...pointerAt, mods(e));
    // The core's feedback may not change where the pause starts or ends.
    if (state && approachingBar() !== approached) schedule();
  });
  canvasEl.addEventListener("pointerup", (e) => {
    pressing = false;
    editor.pointerUp(...local(e), mods(e));
  });
  canvasEl.addEventListener("pointercancel", () => {
    pressing = false;
    editor.cancel();
  });
  // Over a panel or bar the canvas shows no hover outline or guides.
  canvasEl.addEventListener("pointerleave", (e) => {
    if (pressing) return;
    pointerAt = null;
    editor.pointerMove(-1e6, -1e6, mods(e));
  });
  canvasEl.addEventListener("dblclick", (e) => editor.doubleClick(...local(e)));
  canvasEl.addEventListener("contextmenu", (e) => e.preventDefault());
  canvasEl.addEventListener("wheel", (e) => {
    e.preventDefault();
    unfit();
    const unit = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? stage.clientHeight : 1;
    // Browsers report a trackpad pinch as a wheel with ctrl held.
    editor.wheel(...local(e), e.deltaX * unit, e.deltaY * unit, mods(e));
  }, { passive: false });
  // Safari's own pinch events.
  let lastScale = 1;
  canvasEl.addEventListener("gesturestart", (e) => { e.preventDefault(); lastScale = 1; });
  canvasEl.addEventListener("gesturechange", (e) => {
    e.preventDefault();
    unfit();
    editor.pinch(...local(e), e.scale / lastScale);
    lastScale = e.scale;
  });
  window.addEventListener("resize", schedule);
}

// ---- keyboard ----------------------------------------------------------------

function inField(e) {
  const t = e.target;
  return t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement || t?.isContentEditable;
}

function wireKeys() {
  window.addEventListener("keydown", (e) => {
    const cmd = e.ctrlKey || e.metaKey;
    const key = e.key.toLowerCase();
    // ⌘K searches every page and ⌘1 fits the artboard between the panels,
    // from anywhere, as on the desktop.
    if (cmd && !e.shiftKey && !e.altKey && (key === "k" || key === "1")) {
      e.preventDefault();
      if (key === "k") openSearch();
      else refit();
      return;
    }
    // A focused field keeps plain keys; file shortcuts still work there.
    if (inField(e) && !(cmd && /^[sone]$/.test(key))) return;
    // Shift+S and Shift+E open and close the panels.
    if (e.shiftKey && !cmd && !e.altKey && (key === "s" || key === "e")) {
      e.preventDefault();
      if (key === "s") toggleLayers();
      else toggleInspector();
      return;
    }
    if (e.key === "Escape" && exportingId !== null && !pressing) {
      e.preventDefault();
      exportingId = null;
      schedule();
      return;
    }
    if (e.key === " ") spaceDown = true;
    const r = editor.keyDown(e.key, mods(e), ...zoomView());
    if (!r.handled) return;
    e.preventDefault();
    if (cmd && ["0", "=", "+", "-"].includes(key)) unfit();
    // Escape and the tool keys end the Pan tool, as choosing a tool does.
    if (!cmd && ["escape", "v", "r", "o", "e", "t"].includes(key)) setPanTool(false);
    if (r.action) runAction(r.action);
  });
  window.addEventListener("keyup", (e) => {
    if (e.key === " ") spaceDown = false;
    editor.keyUp(e.key);
    // Releasing Space doesn't end the Pan tool.
    if (e.key === " " && panTool) editor.setSpace(true);
  });
  window.addEventListener("blur", () => {
    if (!spaceDown) return;
    spaceDown = false;
    editor.keyUp(" ");
    if (panTool) editor.setSpace(true);
  });
}

// ---- selection bar and distance labels -----------------------------------------

// Where the bar under the selection goes, as the desktop places it: centered
// under the selection within the workspace, above it when there's no room
// below; null while drawing, panning or typing, or off screen.
function selectionBarAt() {
  const sel = state.feedback.selection;
  if (pressing || state.editing || panTool || spaceDown || state.tool !== "select" || !sel) return null;
  const ws = workspace();
  const width = 272;
  const left = ws.x + 64;
  const right = ws.x + ws.w - margin;
  if (right - left < width || sel.x > right || sel.x + sel.w < left) return null;
  const x = Math.min(Math.max(sel.x + (sel.w - width) / 2, left), right - width);
  const below = sel.y + sel.h + 10;
  const y = below < ws.h - 100 ? below : sel.y - 46;
  if (y < 64 || y > ws.h - 100) return null;
  return { x, y, w: width, h: 36 };
}

// Whether the pointer is on its way from the selection to the bar: outside
// the selection, in the box spanning both and a little around the bar.
function approachingBar() {
  const bar = pointerAt && selectionBarAt();
  if (!bar) return false;
  const [px, py] = pointerAt;
  const sel = state.feedback.selection;
  const inside = (r) => px >= r.x && px <= r.x + r.w && py >= r.y && py <= r.y + r.h;
  if (inside(sel)) return false;
  const slack = 16;
  const x = Math.min(sel.x, bar.x - slack);
  const y = Math.min(sel.y, bar.y - slack);
  const w = Math.max(sel.x + sel.w, bar.x + bar.w + slack) - x;
  const h = Math.max(sel.y + sel.h, bar.y + bar.h + slack) - y;
  return inside({ x, y, w, h });
}

function updateSelectionBar() {
  const bar = $("#selection-bar");
  const at = selectionBarAt();
  const one = state.selection.length === 1;
  if (!one || state.selection[0] !== exportingId) exportingId = null;
  const asking = exportingId !== null;
  $("#selection-arrange").hidden = asking;
  $("#png-scales").hidden = !asking;
  const png = $('[data-cmd="choosePngScale"]');
  png.disabled = !one;
  png.classList.toggle("on", asking);
  png.title = one ? "Export PNG" : "Select one layer to export it as PNG";
  for (const b of document.querySelectorAll("[data-scale]")) {
    const n = Number(b.dataset.scale);
    b.classList.toggle("on", n === pngScale);
    b.title = `${n} pixel${n === 1 ? "" : "s"} per unit${n === pngScale ? " (⇧⌘E)" : ""}`;
  }
  bar.hidden = !at;
  if (at) {
    bar.style.left = `${at.x}px`;
    bar.style.top = `${at.y}px`;
  }
}

function updateGuides() {
  const box = $("#guides");
  const guides = (state.feedback.measure?.guides || []).filter((g) => g.kind === "distance");
  while (box.children.length > guides.length) box.lastChild.remove();
  while (box.children.length < guides.length) box.append(el("div", "guide-label"));
  guides.forEach((g, i) => {
    const label = box.children[i];
    label.textContent = String(Math.round(g.value * 100) / 100);
    label.style.left = `${(g.a.x + g.b.x) / 2}px`;
    label.style.top = `${(g.a.y + g.b.y) / 2}px`;
  });
}

// ---- text editing in place -----------------------------------------------------

let editingId = null;

function updateTextEdit() {
  const ed = state.editing;
  if (!ed) {
    if (editingId !== null) {
      editingId = null;
      textEdit.hidden = true;
    }
    return;
  }
  const shape = state.shapes.find((s) => s.id === ed.id);
  if (!shape) return;
  const { zoom, panX, panY } = state.view;
  const size = Math.min(Math.max(shape.fontSize * zoom, 8), 160);
  const lineHeight = shape.lineHeight ?? state.textStyle?.lineHeight ?? 1.2;
  textEdit.style.left = `${shape.x * zoom + panX - 4}px`;
  textEdit.style.top = `${shape.y * zoom + panY - 4}px`;
  textEdit.style.width = `${Math.max(shape.w * zoom, 60) + 11}px`;
  textEdit.style.fontSize = `${size}px`;
  textEdit.style.lineHeight = String(lineHeight);
  textEdit.style.fontFamily = state.textStyle?.fontFamily ?? "Inter, Helvetica, Arial, sans-serif";
  textEdit.style.textAlign = shape.textAlign;
  if (editingId !== ed.id) {
    editingId = ed.id;
    textEdit.value = ed.text;
    textEdit.hidden = false;
    textEdit.focus();
    textEdit.select();
  }
  fitTextEdit();
}

function fitTextEdit() {
  const lines = textEdit.value.split("\n").length;
  textEdit.style.height = `calc(${lines} * 1em * ${textEdit.style.lineHeight || 1.2} + 8px)`;
}

function commitText() {
  if (editingId === null) return;
  editingId = null;
  textEdit.hidden = true;
  editor.clearEditText();
}

function wireTextEdit() {
  textEdit.addEventListener("input", () => {
    editor.setEditText(textEdit.value);
    fitTextEdit();
  });
  textEdit.addEventListener("keydown", (e) => {
    if ((e.key === "Enter" && !e.shiftKey) || e.key === "Escape") {
      e.preventDefault();
      commitText();
    }
  });
  textEdit.addEventListener("blur", commitText);
}

// ---- layers ------------------------------------------------------------------

let layersKey = "";
let renaming = false;
let dragId = null;

// Layers whose name holds the search text, top of the paint order first.
function listedLayers() {
  const q = searchEl.value.toLowerCase();
  const out = [];
  for (let i = state.shapes.length - 1; i >= 0; i--) {
    if (state.shapes[i].name.toLowerCase().includes(q)) out.push(i);
  }
  return out;
}

function updateLayers() {
  if (!layersOpen) return;
  const key = JSON.stringify([state.shapes.map((s) => [s.id, s.name, s.kind, s.visible, s.locked]), state.selection, searchEl.value]);
  if (key === layersKey || renaming) return revealLayer();
  layersKey = key;
  $("#layer-count").textContent = String(state.shapes.length);
  layersEl.replaceChildren();
  if (state.shapes.length === 0) {
    const empty = el("li", "empty");
    empty.append(el("p", "", "No layers yet"), el("p", "", "Draw a rectangle, ellipse or text on the canvas."));
    layersEl.append(empty);
    return;
  }
  const sel = new Set(state.selection);
  const listed = listedLayers();
  for (const i of listed) layersEl.append(layerRow(state.shapes[i], sel.has(state.shapes[i].id)));
  if (listed.length === 0) layersEl.append(el("li", "no-match", "No matching layers"));
  revealLayer();
}

// Scrolls the row of the layer a search went to into view, once.
let revealId = null;
function revealLayer() {
  if (revealId === null) return;
  layersEl.querySelector(`li[data-id="${revealId}"]`)?.scrollIntoView({ block: "nearest" });
  revealId = null;
}

function wireSearch() {
  searchEl.addEventListener("input", schedule);
  searchEl.addEventListener("keydown", (e) => {
    if (e.key === "Enter") {
      // Enter selects the first match.
      e.preventDefault();
      const first = listedLayers()[0];
      if (first !== undefined) editor.select(state.shapes[first].id, "replace");
      searchEl.blur();
    } else if (e.key === "Escape") {
      e.preventDefault();
      searchEl.value = "";
      schedule();
    }
  });
}

function layerRow(s, selected) {
  const li = el("li");
  li.dataset.id = s.id;
  li.draggable = true;
  li.classList.toggle("selected", selected);
  li.classList.toggle("hidden-layer", !s.visible);
  li.innerHTML = `<span class="kind">${kindIcons[s.kind]}</span><span class="name"></span>`;
  li.querySelector(".name").textContent = s.name;
  li.title = s.name;

  const lock = el("button", `toggle${s.locked ? " on" : ""}`);
  lock.title = s.locked ? "Unlock" : "Lock";
  lock.innerHTML = lockIcon(s.locked);
  lock.addEventListener("click", (e) => { e.stopPropagation(); editor.update(s.id, { locked: !s.locked }); });
  const eye = el("button", `toggle${s.visible ? "" : " on"}`);
  eye.title = s.visible ? "Hide" : "Show";
  eye.innerHTML = eyeIcon(s.visible);
  eye.addEventListener("click", (e) => { e.stopPropagation(); editor.update(s.id, { visible: !s.visible }); });
  for (const b of [lock, eye]) b.addEventListener("mousedown", (e) => e.preventDefault());
  li.append(lock, eye);

  li.addEventListener("click", (e) => {
    if (e.detail > 1) return;
    commitText();
    const mode = e.metaKey || e.ctrlKey ? "toggle" : e.shiftKey ? "range" : "replace";
    editor.select(s.id, mode);
  });
  li.addEventListener("dblclick", () => startRename(li, s.name, "Layer name", (name) => editor.update(s.id, { name })));

  li.addEventListener("dragstart", (e) => {
    dragId = s.id;
    li.classList.add("dragging");
    e.dataTransfer.effectAllowed = "move";
    e.dataTransfer.setData("text/plain", String(s.id));
  });
  li.addEventListener("dragend", () => {
    dragId = null;
    li.classList.remove("dragging");
    clearDropMarks();
  });
  li.addEventListener("dragover", (e) => {
    if (dragId === null || dragId === s.id) return;
    e.preventDefault();
    const r = li.getBoundingClientRect();
    clearDropMarks();
    li.classList.add(e.clientY < r.top + r.height / 2 ? "drop-above" : "drop-below");
  });
  li.addEventListener("dragleave", () => li.classList.remove("drop-above", "drop-below"));
  li.addEventListener("drop", (e) => {
    if (dragId === null || dragId === s.id) return;
    e.preventDefault();
    e.stopPropagation();
    const r = li.getBoundingClientRect();
    const above = e.clientY < r.top + r.height / 2;
    const target = state.shapes.findIndex((x) => x.id === s.id);
    clearDropMarks();
    editor.moveLayer(dragId, target, above);
    editor.select(dragId, "replace");
    dragId = null;
  });
  return li;
}

function clearDropMarks() {
  for (const x of layersEl.querySelectorAll(".drop-above, .drop-below")) x.classList.remove("drop-above", "drop-below");
}

// Renames in place: Enter or leaving the field keeps the new name, Escape
// the old one. `apply` gets a changed, non-empty name.
function startRename(li, current, label, apply) {
  renaming = true;
  const input = el("input", "rename");
  input.value = current;
  input.setAttribute("aria-label", label);
  li.draggable = false;
  li.querySelector(".name").replaceWith(input);
  input.focus();
  input.select();
  let done = false;
  const finish = (keep) => {
    if (done) return;
    done = true;
    renaming = false;
    layersKey = "";
    pagesKey = "";
    const name = input.value.trim();
    if (keep && name && name !== current) apply(name);
    schedule();
  };
  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") { e.preventDefault(); finish(true); input.blur(); }
    if (e.key === "Escape") { e.preventDefault(); finish(false); input.blur(); }
  });
  input.addEventListener("blur", () => finish(true));
}

// ---- pages -------------------------------------------------------------------

let pagesKey = "";
let dragPage = null;

// After the page in view changed: back to where it was left, or fitted
// when it was never shown.
function enteredPage(hadView) {
  layersKey = "";
  searchEl.value = "";
  if (hadView) unfit();
  else refit();
}

function showPage(i) {
  if (i === state.page) return;
  commitText();
  endSession();
  enteredPage(editor.showPage(i));
  setStatus(`Showing ${state.pages[i].name}`);
}

function addPage() {
  commitText();
  endSession();
  editor.addPage();
  enteredPage(false);
  const s = editor.state();
  setStatus(`Added ${s.pages[s.page].name}`);
}

function removePage(i) {
  const name = state.pages[i].name;
  if (!confirm(`Delete ${name} and its layers?`)) return;
  commitText();
  endSession();
  const active = i === state.page;
  const hadView = editor.removePage(i);
  if (active) enteredPage(hadView);
  setStatus(`Deleted ${name}`);
}

function renamePage(i, name) {
  try {
    editor.renamePage(i, name);
  } catch (e) {
    setStatus(e.message);
  }
}

function updatePages() {
  const many = state.pages.length > 1;
  const pageName = $("#page-name");
  pageName.hidden = !many;
  pageName.textContent = state.pages[state.page].name;
  if (!layersOpen) return;
  const key = JSON.stringify([state.pages, state.page]);
  if (key === pagesKey || renaming) return;
  pagesKey = key;
  $("#pages").replaceChildren(...state.pages.map((p, i) => pageRow(p, i, many)));
}

function pageRow(p, i, removable) {
  const li = el("li");
  li.draggable = true;
  li.classList.toggle("selected", i === state.page);
  li.innerHTML = '<span class="kind"><svg viewBox="0 0 24 24"><path d="M6 3h8l4 4v14H6z"/><path d="M14 3v4h4"/></svg></span><span class="name"></span>';
  li.querySelector(".name").textContent = p.name;
  li.title = p.name;
  if (removable) {
    const del = el("button", "toggle");
    del.title = "Delete page";
    del.innerHTML = '<svg viewBox="0 0 24 24"><path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3"/></svg>';
    del.addEventListener("mousedown", (e) => e.preventDefault());
    del.addEventListener("click", (e) => { e.stopPropagation(); removePage(i); });
    li.append(del);
  }
  li.addEventListener("click", (e) => { if (e.detail === 1) showPage(i); });
  li.addEventListener("dblclick", () => startRename(li, p.name, "Page name", (name) => renamePage(i, name)));

  li.addEventListener("dragstart", (e) => {
    dragPage = i;
    li.classList.add("dragging");
    e.dataTransfer.effectAllowed = "move";
    e.dataTransfer.setData("text/plain", p.name);
  });
  li.addEventListener("dragend", () => {
    dragPage = null;
    li.classList.remove("dragging");
    for (const x of $("#pages").querySelectorAll(".drop-above, .drop-below")) x.classList.remove("drop-above", "drop-below");
  });
  li.addEventListener("dragover", (e) => {
    if (dragPage === null || dragPage === i) return;
    e.preventDefault();
    li.classList.remove("drop-above", "drop-below");
    li.classList.add(dragPage > i ? "drop-above" : "drop-below");
  });
  li.addEventListener("dragleave", () => li.classList.remove("drop-above", "drop-below"));
  li.addEventListener("drop", (e) => {
    if (dragPage === null || dragPage === i) return;
    e.preventDefault();
    editor.movePage(dragPage, i);
    dragPage = null;
  });
  return li;
}

function wirePages() {
  $("#add-page").addEventListener("click", addPage);
  $("#page-name").addEventListener("click", () => { if (!layersOpen) toggleLayers(); });
}

// ---- inspector ---------------------------------------------------------------

// The inspector is rebuilt when the selection or the primary shape's kind
// changes; otherwise each frame only refreshes the fields not being typed in.
let inspectorKey = "";
let fieldSync = [];
// An undo step held open by a typing burst, slider drag or label scrub.
let session = false;

function beginSession() {
  if (session) return;
  session = true;
  editor.beginEdit();
}

function endSession() {
  if (!session) return;
  session = false;
  editor.endEdit();
}

function primaryShape() {
  const id = state.selection[state.selection.length - 1];
  return id === undefined ? null : state.shapes.find((s) => s.id === id) ?? null;
}

function updateInspector() {
  const p = primaryShape();
  const key = p ? `${state.selection.join(",")}:${p.kind}:${p.fill === null}` : `none:${state.doc.width}x${state.doc.height}`;
  if (key !== inspectorKey) {
    inspectorKey = key;
    endSession();
    buildInspector(p);
  }
  for (const sync of fieldSync) sync(p);
}

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

function buildInspector(p) {
  fieldSync = [];
  inspectorEl.replaceChildren();
  const n = state.selection.length;
  const header = el("div", "panel-header");
  header.append(el("span", "", p ? (n > 1 ? `${n} layers` : { rect: "Rectangle", ellipse: "Ellipse", text: "Text", vector: "Vector" }[p.kind]) : "Inspector"));
  inspectorEl.append(header);
  if (!p) {
    const empty = el("div", "inspector-empty");
    empty.append(
      el("p", "", "Nothing selected"),
      el("p", "", "Select a layer to edit its position, size, fill and text."),
      el("p", "", `Artboard ${Math.round(state.doc.width)} × ${Math.round(state.doc.height)}`),
    );
    inspectorEl.append(empty);
    return;
  }
  const body = el("div", "inspector-body");
  inspectorEl.append(body);

  if (n === 1) {
    const name = el("div", "field name");
    name.append(textInput("name", "Name", false));
    body.append(row(el("span", "label", "Name"), el("div", "spacer"), name));
  }
  body.append(el("div", "section", "Size"), numberRow("w", "Width"), numberRow("h", "Height"));
  body.append(el("div", "section", "Position"), numberRow("x", "X"), numberRow("y", "Y"));
  body.append(el("div", "section", "Appearance"), opacityRow());
  if (p.kind === "rect") body.append(numberRow("cornerRadius", "Radius"));
  body.append(el("div", "section", p.kind === "text" ? "Color" : "Fill"));
  for (const r of fillRows(p)) body.append(r);
  if (p.kind === "text") {
    const text = el("div", "field multiline");
    text.append(textInput("text", "Text", true));
    body.append(el("div", "section", "Text"), text, numberRow("fontSize", "Font size"), alignRow());
  }
}

function row(...children) {
  const r = el("div", "row");
  r.append(...children);
  return r;
}

// As panels.zig formats numbers: at most two decimals.
function fmt(v) {
  return String(Math.round(v * 100) / 100);
}

/// A number with a label that scrubs it and a "pt" unit, as the desktop
/// inspector has: dragging the label moves the value a step per 2 pixels,
/// ten with Shift.
function numberRow(field, label) {
  const scrub = el("span", "scrub label", label);
  const box = el("div", "field number");
  const input = el("input");
  input.inputMode = "decimal";
  input.setAttribute("aria-label", label);
  box.append(input);
  fieldSync.push((p) => {
    if (document.activeElement !== input && p) input.value = fmt(p[field]);
  });
  input.addEventListener("input", () => {
    const v = Number.parseFloat(input.value.replace(",", "."));
    if (!Number.isFinite(v)) return;
    beginSession();
    editor.update(null, { [field]: v });
  });
  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") input.blur();
    if (e.key === "ArrowUp" || e.key === "ArrowDown") {
      e.preventDefault();
      const step = (e.shiftKey ? 10 : 1) * (e.key === "ArrowUp" ? 1 : -1);
      const v = (Number.parseFloat(input.value) || 0) + step;
      beginSession();
      editor.update(null, { [field]: v });
      input.value = fmt(primaryShape()?.[field] ?? v);
    }
  });
  input.addEventListener("blur", () => { endSession(); schedule(); });
  scrub.addEventListener("pointerdown", (e) => {
    e.preventDefault();
    if (document.activeElement instanceof HTMLElement) document.activeElement.blur();
    scrub.setPointerCapture(e.pointerId);
    scrub.classList.add("active");
    const start = primaryShape()?.[field] ?? 0;
    const fromX = e.clientX;
    const move = (m) => {
      const v = start + Math.round((m.clientX - fromX) / 2) * (m.shiftKey ? 10 : 1);
      if (v === primaryShape()?.[field]) return;
      beginSession();
      editor.update(null, { [field]: v });
    };
    const up = () => {
      scrub.removeEventListener("pointermove", move);
      scrub.removeEventListener("pointerup", up);
      scrub.classList.remove("active");
      endSession();
    };
    scrub.addEventListener("pointermove", move);
    scrub.addEventListener("pointerup", up);
  });
  return row(scrub, el("div", "spacer"), box, el("div", "unit", "pt"));
}

function textInput(field, placeholder, multiline) {
  const input = el(multiline ? "textarea" : "input");
  input.placeholder = placeholder;
  input.setAttribute("aria-label", placeholder);
  input.spellcheck = false;
  fieldSync.push((p) => {
    if (document.activeElement !== input && p) input.value = p[field];
  });
  input.addEventListener("input", () => {
    beginSession();
    editor.update(null, { [field]: input.value });
  });
  if (!multiline) input.addEventListener("keydown", (e) => { if (e.key === "Enter") input.blur(); });
  input.addEventListener("blur", () => { endSession(); schedule(); });
  return input;
}

function opacityRow() {
  const slider = el("input");
  slider.type = "range";
  slider.min = "0";
  slider.max = "1";
  slider.step = "0.01";
  slider.setAttribute("aria-label", "Opacity");
  const value = el("div", "percent");
  fieldSync.push((p) => {
    if (!p) return;
    if (!session) slider.value = String(p.opacity);
    slider.style.setProperty("--fill", `${slider.value * 100}%`);
    value.textContent = `${Math.round(p.opacity * 100)}%`;
  });
  slider.addEventListener("input", () => {
    beginSession();
    editor.update(null, { opacity: Math.round(Number(slider.value) * 100) / 100 });
  });
  slider.addEventListener("change", endSession);
  slider.addEventListener("pointerup", endSession);
  const r = row(el("span", "label", "Opacity"), slider, value);
  r.classList.add("opacity");
  return r;
}

// As panels.zig: six digits, or eight when the color isn't opaque.
function toHex(c) {
  const parts = c[3] === 255 ? c.slice(0, 3) : c;
  return parts.map((v) => v.toString(16).padStart(2, "0")).join("").toUpperCase();
}

function parseHex(s) {
  const t = s.trim().replace(/^#/, "");
  if (!/^[0-9a-f]+$/i.test(t)) return null;
  const n = Number.parseInt(t, 16);
  if (t.length === 3) return [((n >> 8) & 15) * 17, ((n >> 4) & 15) * 17, (n & 15) * 17, 255];
  if (t.length === 6) return [(n >> 16) & 255, (n >> 8) & 255, n & 255, 255];
  if (t.length === 8) return [(n >>> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255];
  return null;
}

function smallButton(title, icon, onClick) {
  const b = el("button", "small-button");
  b.title = title;
  b.innerHTML = icon;
  b.addEventListener("mousedown", (e) => e.preventDefault());
  b.addEventListener("click", onClick);
  return b;
}

function fillRows(p) {
  if (!p.fill) {
    return [row(el("span", "label", "No fill"), el("div", "spacer"), smallButton("Add fill", plusIcon, () => editor.update(null, { fill: [0xd9, 0xd4, 0xcc, 255] })))];
  }
  const box = el("div", "field grow mono");
  const swatch = el("div", "swatch");
  const input = el("input");
  input.setAttribute("aria-label", "Fill color");
  input.maxLength = 9;
  input.spellcheck = false;
  box.append(swatch, el("span", "muted", "#"), input);
  const remove = smallButton("Remove fill", minusIcon, () => editor.update(null, { fill: null }));
  const presets = el("div", "presets");
  const presetEls = fillPresets.map((hex) => {
    const b = el("button", "preset");
    b.style.background = hex;
    b.title = hex;
    b.addEventListener("mousedown", (e) => e.preventDefault());
    b.addEventListener("click", () => {
      const cur = primaryShape()?.fill;
      const [r, g, bl] = parseHex(hex);
      editor.update(null, { fill: [r, g, bl, cur ? cur[3] : 255] });
    });
    presets.append(b);
    return b;
  });
  fieldSync.push((s) => {
    if (!s?.fill) return;
    swatch.style.background = `rgba(${s.fill[0]},${s.fill[1]},${s.fill[2]},${s.fill[3] / 255})`;
    if (document.activeElement !== input) input.value = toHex(s.fill);
    const rgb = toHex([...s.fill.slice(0, 3), 255]);
    presetEls.forEach((b, i) => b.classList.toggle("current", fillPresets[i].slice(1) === rgb));
  });
  input.addEventListener("input", () => {
    const c = parseHex(input.value);
    if (!c) return;
    beginSession();
    editor.update(null, { fill: c });
  });
  input.addEventListener("keydown", (e) => { if (e.key === "Enter") input.blur(); });
  input.addEventListener("blur", () => { endSession(); schedule(); });
  return [row(box, remove), presets];
}

function alignRow() {
  const r = el("div", "segmented");
  const buttons = ["left", "center", "right"].map((a) => {
    const b = el("button", "", a[0].toUpperCase() + a.slice(1));
    b.addEventListener("mousedown", (e) => e.preventDefault());
    b.addEventListener("click", () => editor.update(null, { textAlign: a }));
    r.append(b);
    return [a, b];
  });
  fieldSync.push((p) => {
    for (const [a, b] of buttons) b.classList.toggle("on", p?.textAlign === a);
  });
  return r;
}

// ---- global search (⌘K) ------------------------------------------------------
// Layers and components on every page, found by the core (src/search.zig)
// and listed as the desktop's src/search_palette.zig lists them. ↑ and ↓
// move, Return or a click goes to the hit, Escape or a click outside
// closes. Only going to a hit changes anything: the page, the selection and
// the view.

const paletteEl = $("#search-palette");
const searchInput = $("#search-input");
const searchResults = $("#search-results");
let found = { total: 0, hits: [] };
let activeHit = 0;
// What had the keyboard before the search, to give it back on Escape.
let searchReturn = null;

function openSearch() {
  commitText();
  statusText = "";
  schedule();
  if (paletteEl.hidden) {
    searchReturn = document.activeElement;
    searchInput.value = "";
    $("#search-backdrop").hidden = false;
    paletteEl.hidden = false;
    runSearch();
  }
  searchInput.focus();
  searchInput.select();
}

function closeSearch(giveBack = true) {
  if (paletteEl.hidden) return;
  $("#search-backdrop").hidden = true;
  paletteEl.hidden = true;
  searchInput.value = "";
  found = { total: 0, hits: [] };
  searchResults.replaceChildren();
  searchInput.setAttribute("aria-expanded", "false");
  searchInput.removeAttribute("aria-activedescendant");
  if (giveBack && searchReturn && searchReturn !== document.body && document.contains(searchReturn)) searchReturn.focus();
  else searchInput.blur();
  searchReturn = null;
}

function runSearch() {
  const q = searchInput.value.trim();
  found = q ? editor.search(q) : { total: 0, hits: [] };
  const pages = editor.state().pages;
  searchResults.replaceChildren(...found.hits.map((h, i) => hitRow(h, i, pages)));
  searchInput.setAttribute("aria-expanded", String(found.hits.length > 0));
  const note = $("#search-note");
  if (!q) {
    note.textContent = pages.length > 1
      ? `Names of layers and components on all ${pages.length} pages. ↑ ↓ to move, Return to go there.`
      : "Names of layers and components. ↑ ↓ to move, Return to go there.";
  } else if (found.hits.length === 0) {
    note.textContent = `No layer or component is called “${q}”.`;
  } else if (found.total > found.hits.length) {
    note.textContent = `The first ${found.hits.length} of ${found.total} matches. Type more to narrow them.`;
  } else {
    note.textContent = "";
  }
  setActiveHit(0);
}

// One hit: its name and what it is, its page on the right, and the layers
// it sits in below.
function hitRow(h, i, pages) {
  const li = el("li");
  li.id = `hit-${i}`;
  li.setAttribute("role", "option");
  li.classList.toggle("hidden-layer", h.hidden);
  li.innerHTML = `<span class="kind">${kindIcons[h.kind] ?? kindIcons.rect}</span><span class="hit-lines"><span class="hit-top"><span class="hit-name"></span></span><span class="hit-path"></span></span>`;
  li.querySelector(".hit-name").textContent = h.name;
  const top = li.querySelector(".hit-top");
  const badge = (text, accent) => top.append(el("span", accent ? "badge accent" : "badge", text));
  if (h.of > 1) badge(`${h.nth} of ${h.of}`, false);
  if (h.role === "component") badge("Component", true);
  if (h.variants > 0) badge(`${h.variants} variant${h.variants === 1 ? "" : "s"}`, false);
  if (h.role === "variant") badge(`Variant of ${h.component}`, true);
  if (h.role === "instance") badge(`Instance of ${h.component}`, true);
  if (h.hidden) badge("Hidden", false);
  li.querySelector(".hit-path").textContent = h.path ? `in ${h.path}` : "Top level";
  if (pages.length > 1) {
    const page = el("span", `hit-page${h.page === editor.state().page ? " current" : ""}`, pages[h.page].name);
    li.append(page);
  }
  // The field keeps the keyboard.
  li.addEventListener("mousedown", (e) => e.preventDefault());
  li.addEventListener("click", () => goToHit(found.hits[i]));
  return li;
}

function setActiveHit(i) {
  const rows = searchResults.children;
  if (rows.length === 0) {
    searchInput.removeAttribute("aria-activedescendant");
    return;
  }
  activeHit = Math.min(Math.max(i, 0), rows.length - 1);
  for (const [k, row] of [...rows].entries()) row.setAttribute("aria-selected", String(k === activeHit));
  searchInput.setAttribute("aria-activedescendant", rows[activeHit].id);
  rows[activeHit].scrollIntoView({ block: "nearest" });
}

// Shows the hit's page, selects the hit alone, reveals it in Layers and
// centers it at the page's zoom, which fits the artboard on a page not
// looked at yet. The design and its undo history stay as they were.
function goToHit(hit) {
  closeSearch(false);
  commitText();
  endSession();
  if (hit.page !== state.page) {
    const hadView = editor.showPage(hit.page);
    if (!hadView) fitArtboard();
  }
  editor.select(hit.id, "replace");
  searchEl.value = "";
  layersKey = "";
  if (!layersOpen) toggleLayers();
  unfit();
  const ws = workspace();
  editor.centerOn(hit.id, ws.x + ws.w / 2, ws.h / 2);
  revealId = hit.id;
  schedule();
}

function wirePalette() {
  searchInput.addEventListener("input", runSearch);
  searchInput.addEventListener("keydown", (e) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      setActiveHit(activeHit + (e.key === "ArrowDown" ? 1 : -1));
    } else if (e.key === "Enter") {
      e.preventDefault();
      const hit = found.hits[activeHit];
      if (hit) goToHit(hit);
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      closeSearch();
    } else if (e.key === "Tab") {
      // The search is a dialog with one field: the keyboard stays in it.
      e.preventDefault();
    }
  });
  $("#search-backdrop").addEventListener("mousedown", (e) => {
    e.preventDefault();
    closeSearch();
  });
}

// ---- start -------------------------------------------------------------------

async function start() {
  try {
    editor = await loadEditor();
    renderer = createRenderer(canvasEl, (id) => editor.image(id));
  } catch (e) {
    const box = $("#loading");
    box.classList.add("error");
    box.textContent = `The editor couldn't start: ${e.message}`;
    throw e;
  }
  $("#loading").hidden = true;
  $("#find-hint").textContent = isMac ? "⌘K" : "Ctrl K";
  wireBars();
  wireFiles();
  wireCanvas();
  wireKeys();
  wireSearch();
  wirePalette();
  wirePages();
  wireTextEdit();
  editor.onChange(schedule);
  schedule();
}

start();
