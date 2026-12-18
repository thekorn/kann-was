// The web editor's shell: toolbar, layers, inspector, status bar, text
// editing in place and file actions. The document and canvas logic run in
// WebAssembly (bridge.js) and the canvas is drawn with WebGL (renderer.js).
// Every change goes through the editor, which reports it with onChange; one
// animation frame then redraws the canvas and updates the panels from
// editor.state().
import { loadEditor } from "./bridge.js";
import { createRenderer } from "./renderer.js";

const $ = (sel) => document.querySelector(sel);
const stage = $("#stage");
const canvasEl = $("#canvas");
const textEdit = $("#text-edit");
const layersEl = $("#layers");
const inspectorEl = $("#inspector");
const isMac = /Mac|iPhone|iPad/.test(navigator.platform);

const fillPresets = ["#1F1B16", "#FFFFFF", "#D9D4CC", "#FF6B4A", "#F5B83D", "#3FB27F", "#3B82F6", "#8B5CF6"];

const kindIcons = {
  rect: '<svg viewBox="0 0 24 24"><rect x="4" y="5" width="16" height="14" rx="2"/></svg>',
  ellipse: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="8"/></svg>',
  text: '<svg viewBox="0 0 24 24"><path d="M5 6V4h14v2M12 4v16M9 20h6"/></svg>',
};
const lockIcon = (locked) => locked
  ? '<svg viewBox="0 0 24 24"><rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>'
  : '<svg viewBox="0 0 24 24"><rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 7.5-2"/></svg>';
const eyeIcon = (visible) => visible
  ? '<svg viewBox="0 0 24 24"><path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/></svg>'
  : '<svg viewBox="0 0 24 24"><path d="M3 3l18 18M10.6 5.1A10 10 0 0 1 12 5c6.5 0 10 7 10 7a17 17 0 0 1-3 3.9M6.6 6.6A17 17 0 0 0 2 12s3.5 7 10 7a9.7 9.7 0 0 0 5.4-1.6M9.9 9.9a3 3 0 0 0 4.2 4.2"/></svg>';

// canvas.Cursor tag names as CSS cursors; CSS names pass through.
const cursors = {
  resize_nwse: "nwse-resize",
  resize_nesw: "nesw-resize",
  resize_ns: "ns-resize",
  resize_ew: "ew-resize",
};

let editor;
let renderer;
let state;
let fileName = "Untitled.kannwas";
let fitted = false;
let frameQueued = false;
let statusText = "";

function setStatus(text) {
  statusText = text;
  $("#status").textContent = text;
}

function viewSize() {
  return [stage.clientWidth, stage.clientHeight];
}

function schedule() {
  if (frameQueued) return;
  frameQueued = true;
  requestAnimationFrame(frame);
}

function frame() {
  frameQueued = false;
  const [w, h] = viewSize();
  if (!fitted && w > 0 && h > 0) {
    fitted = true;
    editor.zoomToFit(w, h); // fires onChange, which queues the next frame
  }
  state = editor.state();
  renderer.render(state);
  canvasEl.style.cursor = cursors[state.feedback.cursor] ?? state.feedback.cursor ?? "default";
  updateToolbar();
  updateLayers();
  updateInspector();
  updateTextEdit();
  updateStatus();
}

// ---- toolbar ---------------------------------------------------------------

function updateToolbar() {
  for (const b of document.querySelectorAll("[data-tool]")) b.classList.toggle("on", b.dataset.tool === state.tool);
  $('[data-cmd="undo"]').disabled = !state.canUndo;
  $('[data-cmd="redo"]').disabled = !state.canRedo;
  $("#zoom").textContent = `${Math.round(state.view.zoom * 100)}%`;
  const any = state.selection.length > 0;
  for (const b of document.querySelectorAll("[data-arrange], [data-cmd=duplicate], [data-cmd=delete]")) b.disabled = !any;
  $("#file-name").textContent = displayName();
  $("#edited").hidden = !state.dirty;
  document.title = `${state.dirty ? "• " : ""}${displayName()} — kann-was`;
}

function displayName() {
  return fileName.replace(/\.kannwas$/, "");
}

const commands = {
  undo: () => editor.undo(),
  redo: () => editor.redo(),
  zoomIn: () => editor.zoomBy(1.25, ...viewSize()),
  zoomOut: () => editor.zoomBy(1 / 1.25, ...viewSize()),
  fit: () => editor.zoomToFit(...viewSize()),
  duplicate: () => editor.duplicateSelection(),
  delete: () => editor.deleteSelection(),
  new: () => runAction("new"),
  open: () => runAction("open"),
  save: () => runAction("save"),
  exportSvg: () => runAction("exportSvg"),
};

function wireToolbar() {
  for (const b of document.querySelectorAll("[data-tool]")) b.addEventListener("click", () => editor.setTool(b.dataset.tool));
  for (const b of document.querySelectorAll("[data-cmd]")) b.addEventListener("click", () => commands[b.dataset.cmd]());
  for (const b of document.querySelectorAll("[data-arrange]")) b.addEventListener("click", () => editor.arrange(null, b.dataset.arrange));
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

function discardOk() {
  return !editor.state().dirty || confirm("Discard unsaved changes?");
}

function runAction(action) {
  switch (action) {
    case "new":
      if (!discardOk()) return;
      editor.newDocument();
      fileName = "Untitled.kannwas";
      editor.zoomToFit(...viewSize());
      setStatus("New design");
      break;
    case "open":
      if (!discardOk()) return;
      $("#open-file").value = "";
      $("#open-file").click();
      break;
    case "save":
    case "saveAs": {
      const name = fileName.endsWith(".kannwas") ? fileName : `${fileName}.kannwas`;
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
  }
  schedule();
}

async function openFile(file) {
  const text = await file.text();
  try {
    editor.load(text, file.name);
  } catch (e) {
    setStatus(e.message);
    schedule();
    return;
  }
  fileName = file.name;
  editor.zoomToFit(...viewSize());
  setStatus(`Opened ${file.name}`);
  schedule();
}

function wireFiles() {
  $("#open-file").addEventListener("change", (e) => {
    const f = e.target.files[0];
    if (f) openFile(f);
  });
  // Dropping a .kannwas file on the window opens it.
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
  return { shift: e.shiftKey, alt: e.altKey, ctrl: e.ctrlKey || e.metaKey, meta: e.metaKey, space: spaceDown };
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
    canvasEl.setPointerCapture(e.pointerId);
    // DOM buttons are 0 left, 1 middle, 2 right; the core takes 1 right, 2 middle.
    editor.pointerDown(...local(e), [0, 2, 1][e.button] ?? e.button, mods(e));
  });
  canvasEl.addEventListener("pointermove", (e) => editor.pointerMove(...local(e), mods(e)));
  canvasEl.addEventListener("pointerup", (e) => editor.pointerUp(...local(e), mods(e)));
  canvasEl.addEventListener("pointercancel", () => editor.cancel());
  canvasEl.addEventListener("dblclick", (e) => editor.doubleClick(...local(e)));
  canvasEl.addEventListener("contextmenu", (e) => e.preventDefault());
  canvasEl.addEventListener("wheel", (e) => {
    e.preventDefault();
    const unit = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? stage.clientHeight : 1;
    // Browsers report a trackpad pinch as a wheel with ctrl held.
    editor.wheel(...local(e), e.deltaX * unit, e.deltaY * unit, mods(e));
  }, { passive: false });
  // Safari's own pinch events.
  let lastScale = 1;
  canvasEl.addEventListener("gesturestart", (e) => { e.preventDefault(); lastScale = 1; });
  canvasEl.addEventListener("gesturechange", (e) => {
    e.preventDefault();
    editor.pinch(...local(e), e.scale / lastScale);
    lastScale = e.scale;
  });
}

// ---- keyboard ----------------------------------------------------------------

function inField(e) {
  const t = e.target;
  return t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement || t?.isContentEditable;
}

function wireKeys() {
  window.addEventListener("keydown", (e) => {
    // A focused field keeps plain keys; file shortcuts still work there.
    if (inField(e) && !((e.ctrlKey || e.metaKey) && /^[sone]$/i.test(e.key))) return;
    if (e.key === " ") spaceDown = true;
    const r = editor.keyDown(e.key, mods(e), ...viewSize());
    if (!r.handled) return;
    e.preventDefault();
    if (r.action) runAction(r.action);
  });
  window.addEventListener("keyup", (e) => {
    if (e.key === " ") spaceDown = false;
    editor.keyUp(e.key);
  });
  window.addEventListener("blur", () => {
    if (!spaceDown) return;
    spaceDown = false;
    editor.keyUp(" ");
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
  const lineHeight = state.textStyle?.lineHeight ?? 1.2;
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
let renamingId = null;
let dragId = null;

function updateLayers() {
  const sel = new Set(state.selection);
  const key = JSON.stringify([state.shapes.map((s) => [s.id, s.name, s.kind, s.visible, s.locked]), state.selection]);
  if (key === layersKey || renamingId !== null) return;
  layersKey = key;
  $("#layer-count").textContent = String(state.shapes.length);
  layersEl.replaceChildren();
  if (state.shapes.length === 0) {
    const empty = document.createElement("li");
    empty.className = "empty";
    empty.innerHTML = "<p>No layers yet</p><p>Draw a rectangle, ellipse or text on the canvas.</p>";
    layersEl.append(empty);
    return;
  }
  // Top of the paint order first.
  for (let i = state.shapes.length - 1; i >= 0; i--) layersEl.append(layerRow(state.shapes[i], i, sel.has(state.shapes[i].id)));
}

function layerRow(s, index, selected) {
  const li = document.createElement("li");
  li.dataset.id = s.id;
  li.draggable = true;
  li.classList.toggle("selected", selected);
  li.classList.toggle("hidden-layer", !s.visible);
  li.innerHTML = `<span class="kind">${kindIcons[s.kind]}</span><span class="name"></span>`;
  li.querySelector(".name").textContent = s.name;
  li.title = s.name;

  const lock = document.createElement("button");
  lock.className = `toggle${s.locked ? " on" : ""}`;
  lock.title = s.locked ? "Unlock" : "Lock";
  lock.innerHTML = lockIcon(s.locked);
  lock.addEventListener("click", (e) => { e.stopPropagation(); editor.update(s.id, { locked: !s.locked }); });
  const eye = document.createElement("button");
  eye.className = `toggle${s.visible ? "" : " on"}`;
  eye.title = s.visible ? "Hide" : "Show";
  eye.innerHTML = eyeIcon(s.visible);
  eye.addEventListener("click", (e) => { e.stopPropagation(); editor.update(s.id, { visible: !s.visible }); });
  for (const b of [lock, eye]) b.addEventListener("mousedown", (e) => e.preventDefault());
  li.append(lock, eye);

  li.addEventListener("click", (e) => {
    if (e.detail > 1) return;
    const mode = e.metaKey || e.ctrlKey ? "toggle" : e.shiftKey ? "range" : "replace";
    editor.select(s.id, mode);
  });
  li.addEventListener("dblclick", () => startRename(li, s));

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
    const above = e.offsetY < li.clientHeight / 2 || e.clientY < li.getBoundingClientRect().top + li.clientHeight / 2;
    clearDropMarks();
    li.classList.add(above ? "drop-above" : "drop-below");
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
  for (const el of layersEl.querySelectorAll(".drop-above, .drop-below")) el.classList.remove("drop-above", "drop-below");
}

function startRename(li, s) {
  renamingId = s.id;
  const input = document.createElement("input");
  input.className = "rename";
  input.value = s.name;
  input.setAttribute("aria-label", "Layer name");
  li.draggable = false;
  li.querySelector(".name").replaceWith(input);
  input.focus();
  input.select();
  let done = false;
  const finish = (keep) => {
    if (done) return;
    done = true;
    renamingId = null;
    layersKey = "";
    const name = input.value.trim();
    if (keep && name && name !== s.name) editor.update(s.id, { name });
    schedule();
  };
  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") { e.preventDefault(); finish(true); input.blur(); }
    if (e.key === "Escape") { e.preventDefault(); finish(false); input.blur(); }
  });
  input.addEventListener("blur", () => finish(true));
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
  const header = el("div", "header");
  header.append(el("span", "", p ? (n > 1 ? `${n} layers` : { rect: "Rectangle", ellipse: "Ellipse", text: "Text" }[p.kind]) : "Inspector"));
  inspectorEl.append(header);
  if (!p) {
    const empty = el("div", "empty");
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

  if (n === 1) body.append(textField("name", "Name", false));
  body.append(el("div", "section", "Layout"));
  body.append(row(numberField("x", "X"), numberField("y", "Y")));
  body.append(row(numberField("w", "W"), numberField("h", "H")));
  if (p.kind === "rect") body.append(row(numberField("cornerRadius", "R"), el("div", "spacer")));
  body.append(el("div", "section", "Opacity"));
  body.append(opacityRow());
  body.append(el("div", "section", p.kind === "text" ? "Color" : "Fill"));
  for (const r of fillRows(p)) body.append(r);
  if (p.kind === "text") {
    body.append(el("div", "section", "Text"));
    body.append(textField("text", "Text", true));
    body.append(row(numberField("fontSize", "Size"), el("div", "spacer")));
    body.append(alignRow());
  }
}

function row(...children) {
  const r = el("div", "row");
  r.append(...children);
  return r;
}

function fmt(v) {
  return String(Math.round(v * 100) / 100);
}

/// A number with a label that scrubs it, as the native inspector has.
function numberField(field, label) {
  const box = el("div", "field");
  const lab = el("label", "", label);
  const input = el("input");
  input.inputMode = "decimal";
  input.setAttribute("aria-label", label);
  box.append(lab, input);
  fieldSync.push((p) => {
    if (document.activeElement !== input && p) input.value = fmt(p[field]);
  });
  input.addEventListener("input", () => {
    const v = Number.parseFloat(input.value);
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
      input.value = fmt(v);
      beginSession();
      editor.update(null, { [field]: v });
    }
  });
  input.addEventListener("blur", () => { endSession(); schedule(); });
  lab.addEventListener("pointerdown", (e) => {
    e.preventDefault();
    lab.setPointerCapture(e.pointerId);
    const start = primaryShape()?.[field] ?? 0;
    const fromX = e.clientX;
    const move = (m) => {
      beginSession();
      editor.update(null, { [field]: Math.round(start + (m.clientX - fromX)) });
    };
    const up = () => {
      lab.removeEventListener("pointermove", move);
      lab.removeEventListener("pointerup", up);
      endSession();
    };
    lab.addEventListener("pointermove", move);
    lab.addEventListener("pointerup", up);
  });
  return box;
}

function textField(field, placeholder, multiline) {
  const box = el("div", multiline ? "field multiline" : "field");
  const input = el(multiline ? "textarea" : "input");
  input.placeholder = placeholder;
  input.setAttribute("aria-label", placeholder);
  input.spellcheck = false;
  box.append(input);
  fieldSync.push((p) => {
    if (document.activeElement !== input && p) input.value = p[field];
  });
  input.addEventListener("input", () => {
    beginSession();
    editor.update(null, { [field]: input.value });
  });
  if (!multiline) input.addEventListener("keydown", (e) => { if (e.key === "Enter") input.blur(); });
  input.addEventListener("blur", () => { endSession(); schedule(); });
  return box;
}

function opacityRow() {
  const r = el("div", "row opacity");
  const slider = el("input");
  slider.type = "range";
  slider.min = "0";
  slider.max = "1";
  slider.step = "0.01";
  slider.setAttribute("aria-label", "Opacity");
  const value = el("span");
  r.append(slider, value);
  fieldSync.push((p) => {
    if (!p) return;
    if (!session) slider.value = String(p.opacity);
    value.textContent = `${Math.round(p.opacity * 100)}%`;
  });
  slider.addEventListener("input", () => {
    beginSession();
    editor.update(null, { opacity: Math.round(Number(slider.value) * 100) / 100 });
  });
  slider.addEventListener("change", endSession);
  slider.addEventListener("pointerup", endSession);
  return r;
}

function toHex(c) {
  return c.slice(0, 3).map((v) => v.toString(16).padStart(2, "0")).join("").toUpperCase();
}

function parseHex(s) {
  const m = /^#?([0-9a-f]{6})$/i.exec(s.trim());
  if (!m) return null;
  const n = Number.parseInt(m[1], 16);
  return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
}

function fillRows(p) {
  if (!p.fill) {
    const r = el("div", "row");
    r.style.height = "var(--row-height)";
    const add = el("button", "icon");
    add.title = "Add fill";
    add.innerHTML = '<svg viewBox="0 0 24 24"><path d="M12 5v14M5 12h14"/></svg>';
    add.addEventListener("click", () => editor.update(null, { fill: [0xd9, 0xd4, 0xcc, 255] }));
    r.append(el("span", "muted", "No fill"), el("div", "spacer"), add);
    return [r];
  }
  const box = el("div", "field mono");
  const swatch = el("div", "swatch");
  const input = el("input");
  input.setAttribute("aria-label", "Fill color");
  input.maxLength = 7;
  box.append(swatch, el("span", "muted", "#"), input);
  const remove = el("button", "icon");
  remove.title = "Remove fill";
  remove.innerHTML = '<svg viewBox="0 0 24 24"><path d="M5 12h14"/></svg>';
  remove.addEventListener("click", () => editor.update(null, { fill: null }));
  const presets = el("div", "presets");
  const presetEls = fillPresets.map((hex) => {
    const b = el("button", "preset");
    b.style.background = hex;
    b.title = hex;
    b.addEventListener("click", () => {
      const cur = primaryShape()?.fill;
      editor.update(null, { fill: [...parseHex(hex), cur ? cur[3] : 255] });
    });
    presets.append(b);
    return b;
  });
  fieldSync.push((s) => {
    if (!s?.fill) return;
    const hex = toHex(s.fill);
    swatch.style.background = `rgba(${s.fill[0]},${s.fill[1]},${s.fill[2]},${s.fill[3] / 255})`;
    if (document.activeElement !== input) input.value = hex;
    presetEls.forEach((b, i) => b.classList.toggle("current", fillPresets[i].slice(1) === hex));
  });
  input.addEventListener("input", () => {
    const rgb = parseHex(input.value);
    if (!rgb) return;
    beginSession();
    editor.update(null, { fill: [...rgb, primaryShape()?.fill?.[3] ?? 255] });
  });
  input.addEventListener("keydown", (e) => { if (e.key === "Enter") input.blur(); });
  input.addEventListener("blur", () => { endSession(); schedule(); });
  return [row(box, remove), presets];
}

function alignRow() {
  const r = el("div", "segmented");
  const buttons = ["left", "center", "right"].map((a) => {
    const b = el("button", "", a[0].toUpperCase() + a.slice(1));
    b.addEventListener("click", () => editor.update(null, { textAlign: a }));
    r.append(b);
    return [a, b];
  });
  fieldSync.push((p) => {
    for (const [a, b] of buttons) b.classList.toggle("on", p?.textAlign === a);
  });
  return r;
}

// ---- status bar ----------------------------------------------------------------

function updateStatus() {
  const n = state.selection.length;
  $("#selected-count").textContent = n > 0 ? `${n} selected` : "";
  $("#layers-total").textContent = `${state.shapes.length} layers`;
  $("#artboard-size").textContent = `${Math.round(state.doc.width)} × ${Math.round(state.doc.height)}`;
  if (state.status && state.status !== statusText) setStatus(state.status);
}

// ---- start -------------------------------------------------------------------

async function start() {
  try {
    editor = await loadEditor();
    renderer = createRenderer(canvasEl);
  } catch (e) {
    const box = $("#loading");
    box.classList.add("error");
    box.textContent = `The editor couldn't start: ${e.message}`;
    throw e;
  }
  $("#loading").hidden = true;
  wireToolbar();
  wireFiles();
  wireCanvas();
  wireKeys();
  wireTextEdit();
  editor.onChange(schedule);
  new ResizeObserver(schedule).observe(stage);
  setStatus(`Example design: draw with R, O and T, select with V${isMac ? "" : " (Ctrl for ⌘)"}`);
  schedule();
}

start();
