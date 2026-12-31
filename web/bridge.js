// The JavaScript face of the editor core in kann-was.wasm (src/wasm.zig).
//
//     import { loadEditor } from './bridge.js';
//     const editor = await loadEditor();     // kann-was.wasm next to this file
//     editor.onChange(() => draw(editor.state()));
//
// The core keeps the design, the selection, the undo history and every
// gesture, with the native editor's rules. The UI sends it input and
// commands, and draws `state()`. Coordinates are CSS pixels from the canvas
// element's top left: screen = doc * zoom + pan. Modifiers are
// `{shift, alt, ctrl, space}`, with ⌘ passed as ctrl (`meta` counts as ctrl
// too). A call that fails throws an Error with the core's message.

const tools = ['select', 'rect', 'ellipse', 'text'];
const selectModes = ['replace', 'add', 'toggle', 'range'];
const arrangements = ['forward', 'backward', 'front', 'back'];
const aligns = ['left', 'center', 'right'];
const keyActions = [null, null, 'new', 'open', 'save', 'saveAs', 'exportSvg', 'exportPng'];

// Property numbers of `Prop` in src/wasm.zig, by their state() names.
const props = {
  name: [0, 'string'],
  text: [1, 'string'],
  x: [2, 'number'],
  y: [3, 'number'],
  w: [4, 'number'],
  h: [5, 'number'],
  cornerRadius: [6, 'number'],
  opacity: [7, 'number'],
  fontSize: [8, 'number'],
  strokeWidth: [9, 'number'],
  fill: [10, 'color'],
  stroke: [11, 'color'],
  textAlign: [12, 'align'],
  visible: [13, 'flag'],
  locked: [14, 'flag'],
};

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// What the core asks of the fonts an exported layer is drawn in, which
// svg.zig names: the width of `text`, and how far below the top of a line
// `line` high the baseline is, the glyphs centered in it as renderer.js does.
let measureCtx;
function setFont(family, size, weight, italic) {
  measureCtx ??= document.createElement('canvas').getContext('2d');
  const font = (families) => `${italic ? 'italic ' : ''}${weight} ${size}px ${families}`;
  measureCtx.font = font('Inter, Helvetica, Arial, sans-serif');
  // A family that isn't valid CSS leaves the font as it is.
  if (family) measureCtx.font = font(`${family}, Inter, Helvetica, Arial, sans-serif`);
}
function measureText(text, family, size, weight, italic) {
  setFont(family, size, weight, italic);
  return measureCtx.measureText(text).width;
}
function baseline(family, size, weight, italic, line) {
  // Browsers round these to whole pixels, so measure them large.
  setFont(family, 1000, weight, italic);
  const m = measureCtx.measureText('Hg');
  const ascent = (m.fontBoundingBoxAscent * size) / 1000;
  const descent = (m.fontBoundingBoxDescent * size) / 1000;
  return (line - Math.ceil(ascent + descent)) / 2 + ascent;
}

/** Loads the core. `source` is a URL of kann-was.wasm (default: next to
 * this module), its bytes, or a compiled WebAssembly.Module. */
export async function loadEditor(source = new URL('kann-was.wasm', import.meta.url)) {
  let instance;
  // An empty text's pointer may lie outside the memory.
  const read = (ptr, len) => (len === 0 ? '' : decoder.decode(new Uint8Array(instance.exports.memory.buffer, ptr, len)));
  const imports = {
    env: {
      kw_measure: (text, len, family, familyLen, size, weight, italic) => measureText(read(text, len), read(family, familyLen), size, weight, italic),
      kw_baseline: (family, familyLen, size, weight, italic, line) => baseline(read(family, familyLen), size, weight, italic, line),
    },
  };
  if (source instanceof WebAssembly.Module) {
    instance = await WebAssembly.instantiate(source, imports);
  } else if (source instanceof ArrayBuffer || ArrayBuffer.isView(source)) {
    ({ instance } = await WebAssembly.instantiate(source, imports));
  } else {
    const response = fetch(source);
    if (WebAssembly.instantiateStreaming) {
      try {
        ({ instance } = await WebAssembly.instantiateStreaming(response, imports));
      } catch {
        // Served without the application/wasm type: compile the bytes instead.
        ({ instance } = await WebAssembly.instantiate(await (await response).arrayBuffer(), imports));
      }
    } else {
      ({ instance } = await WebAssembly.instantiate(await (await response).arrayBuffer(), imports));
    }
  }
  return new Editor(instance.exports);
}

function modBits(m = {}) {
  return (m.shift ? 1 : 0) | (m.alt ? 2 : 0) | (m.ctrl || m.meta ? 4 : 0) | (m.space ? 8 : 0);
}

function indexOf(list, value, what) {
  const i = list.indexOf(value);
  if (i < 0) throw new TypeError(`Unknown ${what}: ${value}`);
  return i;
}

/** null, [r, g, b] or [r, g, b, a] with 0–255 channels, or '#rrggbb' /
 * '#rrggbbaa', as [present, r, g, b, a]. */
function colorArgs(c) {
  if (c === null || c === undefined) return [0, 0, 0, 0, 0];
  if (typeof c === 'string') {
    const m = /^#?([0-9a-f]{6})([0-9a-f]{2})?$/i.exec(c);
    if (!m) throw new TypeError(`Not a color: ${c}`);
    const n = parseInt(m[1], 16);
    return [1, n >> 16, (n >> 8) & 255, n & 255, m[2] ? parseInt(m[2], 16) : 255];
  }
  const [r, g, b, a = 255] = c;
  return [1, r, g, b, a];
}

class Editor {
  #x;
  #listeners = new Set();
  #state = null;
  #stateRevision = -1;
  /** The last view size a zoom call named, for zoom shortcuts without one. */
  #view = [0, 0];

  constructor(exports) {
    this.#x = exports;
    this.#check(exports.kw_init());
  }

  // ---- plumbing ------------------------------------------------------------

  #out(len = this.#x.kw_out_len()) {
    return new Uint8Array(this.#x.memory.buffer, this.#x.kw_out_ptr(), len);
  }

  #check(rc) {
    if (rc < 0) throw new Error(decoder.decode(this.#out()));
    return rc;
  }

  #changed() {
    for (const f of this.#listeners) f(this);
  }

  /** Calls the export `name`, throws on failure, and tells listeners. */
  #run(name, ...args) {
    const rc = this.#check(this.#x[name](...args));
    this.#changed();
    return rc;
  }

  /** Calls `f(ptr, len)` with `text` (a string or bytes) in wasm memory. */
  #withBytes(text, f) {
    const bytes = typeof text === 'string' ? encoder.encode(text) : new Uint8Array(text.buffer ?? text, text.byteOffset ?? 0, text.byteLength);
    const ptr = this.#x.kw_alloc(bytes.length);
    if (!ptr) throw new Error('Out of memory');
    try {
      new Uint8Array(this.#x.memory.buffer, ptr, bytes.length).set(bytes);
      return f(ptr, bytes.length);
    } finally {
      this.#x.kw_free(ptr, bytes.length);
    }
  }

  /** The text the export `name` left in the output buffer. */
  #produce(name) {
    const len = this.#run(name);
    return decoder.decode(this.#out(len));
  }

  /** Calls `f` after every call that changed the state. Returns a function
   * that stops it. */
  onChange(f) {
    this.#listeners.add(f);
    return () => this.#listeners.delete(f);
  }

  /** The design, view, selection and canvas feedback as one object; the
   * same object until something changes. */
  state() {
    const rev = this.#x.kw_revision();
    if (rev !== this.#stateRevision) {
      this.#state = JSON.parse(decoder.decode(this.#out(this.#check(this.#x.kw_state()))));
      this.#stateRevision = rev;
    }
    return this.#state;
  }

  /** The `data:` URL of the picture on shape `id`. Shapes with the same
   * picture have the same `image` in state(), which is null without one. */
  image(id) {
    return decoder.decode(this.#out(this.#check(this.#x.kw_image(id))));
  }

  // ---- canvas input --------------------------------------------------------

  /** `button`: 0 left, 1 right, 2 middle. */
  pointerDown(x, y, button = 0, mods) { this.#run('kw_pointer_down', x, y, button, modBits(mods)); }
  pointerMove(x, y, mods) { this.#run('kw_pointer_move', x, y, modBits(mods)); }
  pointerUp(x, y, mods) { this.#run('kw_pointer_up', x, y, modBits(mods)); }
  /** Opens the text shape under the point for editing. */
  doubleClick(x, y) { this.#run('kw_double_click', x, y); }
  /** Scroll in pixels pans; with ctrl it zooms about (x, y), which covers
   * trackpad pinches in browsers. */
  wheel(x, y, dx, dy, mods) { this.#run('kw_wheel', x, y, dx, dy, modBits(mods)); }
  pinch(x, y, factor) { this.#run('kw_pinch', x, y, factor); }
  /** Abandons the gesture under way and undoes what it changed. */
  cancel() { this.#run('kw_cancel'); }
  /** Space held turns left drags into panning. */
  setSpace(down) { this.#run('kw_set_space', down ? 1 : 0); }

  // ---- keys ----------------------------------------------------------------

  /** The native shortcut table for one key press. `key` is
   * `KeyboardEvent.key`; the view size is for zoom shortcuts, by default the
   * last one passed to a zoom call. Returns
   * `{handled, action}`, where `action` is 'new', 'open', 'save', 'saveAs',
   * 'exportSvg' or 'exportPng' for a file action the UI runs. */
  keyDown(key, mods, viewW = this.#view[0], viewH = this.#view[1]) {
    const r = this.#check(this.#withBytes(key, (p, n) => this.#x.kw_key_down(p, n, modBits(mods), viewW, viewH)));
    if (r !== 0) this.#changed();
    return { handled: r !== 0, action: keyActions[r] ?? null };
  }

  /** Returns whether the core used the key release (Space). */
  keyUp(key) {
    const used = this.#withBytes(key, (p, n) => this.#x.kw_key_up(p, n)) === 1;
    if (used) this.#changed();
    return used;
  }

  // ---- commands ------------------------------------------------------------

  setTool(tool) { this.#run('kw_set_tool', indexOf(tools, tool, 'tool')); }
  nudge(dx, dy) { this.#run('kw_nudge', dx, dy); }
  deleteSelection() { this.#run('kw_delete_selection'); }
  selectAll() { this.#run('kw_select_all'); }
  duplicateSelection() { this.#run('kw_duplicate_selection'); }
  clearSelection() { this.#run('kw_clear_selection'); }
  undo() { this.#run('kw_undo'); }
  redo() { this.#run('kw_redo'); }
  /** Zooms by `factor` about the center of a viewW × viewH view. */
  zoomBy(factor, viewW, viewH) { this.#view = [viewW, viewH]; this.#run('kw_zoom_by', factor, viewW, viewH); }
  /** The whole artboard in view, never past 100% (native ⌘1). */
  zoomToFit(viewW, viewH) { this.#view = [viewW, viewH]; this.#run('kw_zoom_to_fit', viewW, viewH); }
  /** 100% about the center (native ⌘0). */
  resetZoom(viewW, viewH) { this.#view = [viewW, viewH]; this.#run('kw_reset_zoom', viewW, viewH); }

  // ---- layers and inspector -------------------------------------------------

  /** `mode`: 'replace', 'add', 'toggle', or 'range' (shift-click in a
   * layer list: from the primary selection to `id`). */
  select(id, mode = 'replace') { this.#run('kw_select', id, indexOf(selectModes, mode, 'selection mode')); }
  moveToIndex(id, index) { this.#run('kw_move_to_index', id, index); }
  /** Puts layer `id` directly above or below the layer at paint index
   * `target`: a drop in a layer list, as native. */
  moveLayer(id, target, above) { this.#run('kw_move_layer', id, target, above ? 1 : 0); }
  /** One layer, or the whole selection when `id` is null. */
  arrange(id, how) { this.#run('kw_arrange', id ?? 0, indexOf(arrangements, how, 'arrangement')); }
  remove(id) { this.#run('kw_remove', id); }

  /** Sets shape properties, named as in state(), on shape `id`, or on every
   * selected shape that has them when `id` is null. Values are clamped as
   * the native inspector clamps them. One undo step, or part of the one
   * that `beginEdit` opened. */
  update(id, changes) {
    const target = id ?? 0;
    const x = this.#x;
    try {
      for (const [key, value] of Object.entries(changes)) {
        const prop = props[key];
        if (!prop) throw new TypeError(`Unknown property: ${key}`);
        const [n, type] = prop;
        switch (type) {
          case 'number': this.#check(x.kw_set_number(target, n, value)); break;
          case 'color': this.#check(x.kw_set_color(target, n, ...colorArgs(value))); break;
          case 'string': this.#check(this.#withBytes(String(value), (p, len) => x.kw_set_string(target, n, p, len))); break;
          case 'align': this.#check(x.kw_set_text_align(target, indexOf(aligns, value, 'alignment'))); break;
          case 'flag': this.#check(x.kw_set_flag(target, n, value ? 1 : 0)); break;
        }
      }
    } finally {
      x.kw_end_update();
      this.#changed();
    }
  }

  /** Groups the updates until `endEdit` into one undo step: a slider drag,
   * a typing burst. A group that changes nothing records nothing. */
  beginEdit() { this.#run('kw_begin_edit'); }
  endEdit() { this.#run('kw_end_edit'); }

  /** Artboard size and background (a color, or null for none). */
  setDocument({ width, height, background } = {}) {
    const keep = background === undefined;
    const c = keep ? [0, 0, 0, 0, 0] : colorArgs(background);
    try {
      this.#check(this.#x.kw_set_document(width ?? 0, height ?? 0, keep ? 0 : 1, ...c));
    } finally {
      this.#x.kw_end_update();
      this.#changed();
    }
  }

  // ---- text in place --------------------------------------------------------

  /** The live text of the field over `state().editing.id`. */
  setEditText(text) { this.#withBytes(text, (p, n) => this.#run('kw_set_edit_text', p, n)); }
  /** Commits the edited text (one undo step; an emptied text shape is
   * removed) and closes the field. */
  clearEditText() { this.#run('kw_clear_edit_text'); }

  // ---- pages ---------------------------------------------------------------
  // state().pages lists every page as {id, name} and state().page is the
  // index of the one in view; everything else in state() is that page's.
  // Each page keeps its own undo history and the canvas view it was left at.

  /** Shows page `index`. Returns whether it had a view to return to; when
   * not, the UI should zoom to fit, as after load. */
  showPage(index) { return this.#run('kw_show_page', index) === 1; }
  /** Adds a "Page N" after the others and shows it; zoom to fit after. */
  addPage() { this.#run('kw_add_page'); }
  /** Throws on an empty name, a line break, or a name another page has. */
  renamePage(index, name) { this.#withBytes(name, (p, n) => this.#run('kw_rename_page', index, p, n)); }
  /** Throws on the last page. Returns, like showPage, whether the page now
   * in view had a view to return to. */
  removePage(index) { return this.#run('kw_remove_page', index) === 1; }
  movePage(from, to) { this.#run('kw_move_page', from, to); }

  // ---- search --------------------------------------------------------------

  /** The layers on every page whose name, or the component an instance
   * places, holds `query` (ignoring case), best first: `{total, hits}`,
   * at most `limit` hits. Each hit is `{page, id, kind, name, role,
   * component, path, hidden, nth, of}`: `role` is 'component', 'instance',
   * 'layer' or 'part' (copied into an instance), `component` what an
   * instance places, `path` the layers it sits in joined by ' / ', and
   * `nth` of `of` its place among hits alike in page, path and name (0 of 0
   * for none). Reads only: no change is reported. */
  search(query, limit = 200) {
    const len = this.#check(this.#withBytes(query, (p, n) => this.#x.kw_search(p, n, limit)));
    return JSON.parse(decoder.decode(this.#out(len)));
  }
  /** Pans so layer `id` (on the page in view) sits at (x, y), at the same
   * zoom. */
  centerOn(id, x, y) { this.#run('kw_center_on', id, x, y); }

  // ---- files ---------------------------------------------------------------

  /** An empty design. Call zoomToFit afterwards, as after load. */
  newDocument() { this.#run('kw_new_document'); }
  exampleDocument() { this.#run('kw_example_document'); }

  /** Opens a .kw (or .kannwas) design (a string or bytes). Throws with the native
   * message, such as "Couldn't open a.kw: damaged (line 3)", and keeps
   * the current design. */
  load(text, name = 'the design') {
    const rc = this.#withBytes(name, (np, nn) => this.#withBytes(text, (p, n) => this.#x.kw_load(p, n, np, nn)));
    this.#changed();
    this.#check(rc);
  }

  /** The design as kannwas 2 text. Call markSaved once it is written. */
  save() { return this.#produce('kw_save'); }
  markSaved() { this.#run('kw_mark_saved'); }
  /** The design as a standalone SVG document. */
  exportSvg() { return this.#produce('kw_export_svg'); }
  /** Layer `id` with everything in it, to be drawn as a picture `scale`
   * pixels a design unit: `{width, height, box, svg}`. The SVG has room for
   * all the layer draws; `box` is the layer's own [left, top, right, bottom]
   * in it, in pixels. */
  exportLayer(id, scale) {
    const len = this.#run('kw_export_layer', id, scale);
    return JSON.parse(decoder.decode(this.#out(len)));
  }
}
