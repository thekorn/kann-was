// Paints the design canvas with WebGL2, as src/render.zig paints it in the
// desktop editor: the artboard with its shadow, every visible shape bottom to
// top, and the hover, selection, handle, marquee and distance-guide overlay on
// top. The canvas is transparent around the artboard, so the page draws the
// workspace backdrop (a gradient) behind it.
//
//   import { createRenderer } from "./renderer.js";
//   const r = createRenderer(canvas, imageOf);   // a shape's picture by its id
//   r.render(state);              // after every change
//   r.textLayout(shape, view);    // where a text shape's lines are drawn
//   r.dispose();
//
// `state` is the scene the WebAssembly bridge produces: `doc`, `shapes` in
// paint order (bottom first), `view {zoom, panX, panY}` and `feedback` as
// canvas.zig's Feedback. Shapes are in document units, everything else in
// CSS pixels from the canvas element's top left, with
// `screen = doc * zoom + pan`. Colors are [r, g, b, a] from 0 to 255, or null.
//
// The canvas fills whatever box the page gives it: each render sizes its
// drawing buffer from that box times devicePixelRatio. Box edges and line
// widths land on whole device pixels, as native does, so the artboard,
// rectangles, outlines and handles stay sharp at every zoom and density.
//
// Shapes are signed-distance quads drawn in one instanced pass per layer.
// Text is laid out as SVG export does it (no wrapping, a line per "\n",
// lines 1.2 × font size apart, hanging from the top of the box and anchored
// left, center or right in it), rasterized by the browser into a texture
// and drawn between the shape layers in document order, as vectors are.
// Pictures are textures too, decoded once and drawn when they are ready.
// Shadows of boxes and ellipses, and gradients, are worked out per pixel; a
// vector's shadow is rasterized as the vector is. Backdrop blur isn't drawn.

const theme = {
  accent: [0x3b, 0x82, 0xf6, 255],
  handleFill: [255, 255, 255, 255],
  artboardShadow: [0, 0, 0, 26],
  // Outline of an artboard with no background.
  artboardEdge: [0xdf, 0xe2, 0xe4, 255],
  // Distance guides; their labels are the page's.
  measure: [0xe5, 0x48, 0x4d, 255],
  // Text with no fill of its own.
  text: [0x11, 0x11, 0x11, 255],
};

// svg.zig's font family and line spacing, unless the scene says otherwise.
const defaultFont = "Inter, Helvetica, Arial, sans-serif";
const defaultLineHeight = 1.2;
// Text smaller than this on screen, in CSS pixels, is left out.
const minTextSize = 1;
// The artboard shadow: 2 down, blurred with a Gaussian of this sigma.
const shadowSigma = 8;

const KIND_BOX = 0;
const KIND_ELLIPSE = 1;
const KIND_SHADOW = 2;
const KIND_ELLIPSE_SHADOW = 3;

// Distances, and how much of a pixel at `pos` the frames around a shape let
// show: u_clip in CSS pixels, no wider than 0 for none.
const commonFS = `
uniform vec4 u_clip;
uniform float u_clip_radius;
uniform float u_dpr;

// Distance to a box with circular corners, as SVG and CSS round them.
float box_sdf(vec2 p, vec2 h, float r) {
  r = min(r, min(h.x, h.y));
  vec2 q = abs(p) - h + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

// Distance to an ellipse, to first order: exact for circles and close
// enough near the outline of any other for antialiasing and strokes.
float ellipse_sdf(vec2 p, vec2 h) {
  h = max(h, vec2(1e-4));
  float k0 = length(p / h);
  float k1 = length(p / (h * h));
  return k1 > 0.0 ? k0 * (k0 - 1.0) / k1 : -min(h.x, h.y);
}

float clipped(vec2 pos) {
  if (u_clip.z <= 0.0) return 1.0;
  vec2 h = u_clip.zw * 0.5;
  return clamp(0.5 - box_sdf(pos - u_clip.xy - h, h, u_clip_radius) * u_dpr, 0.0, 1.0);
}
`;

const shapeVS = `#version 300 es
// One quad per instance: a box, ellipse or the shadow of one in CSS pixels.
layout(location = 0) in vec2 a_corner;
layout(location = 1) in vec4 a_rect;
layout(location = 2) in vec4 a_fill;
layout(location = 3) in vec4 a_border;
// border width, corner radius, kind, shadow sigma
layout(location = 4) in vec4 a_params;
// How far the fill fades in from each edge: top, bottom, left, right.
layout(location = 5) in vec4 a_fade;
uniform vec2 u_size;
uniform float u_dpr;
out vec2 v_p;
out vec2 v_pos;
flat out vec2 v_half;
flat out vec4 v_fill;
flat out vec4 v_border;
flat out vec4 v_params;
flat out vec4 v_fade;
void main() {
  vec2 half_size = a_rect.zw * 0.5;
  // Room for the antialiased edge, or for the blur around a shadow.
  float grow = a_params.z >= 2.0 ? 3.0 * a_params.w : 1.0 / u_dpr;
  vec2 local = (a_corner * 2.0 - 1.0) * (half_size + grow);
  vec2 pos = a_rect.xy + half_size + local;
  gl_Position = vec4(pos.x / u_size.x * 2.0 - 1.0, 1.0 - pos.y / u_size.y * 2.0, 0.0, 1.0);
  v_p = local;
  v_pos = pos;
  v_half = half_size;
  v_fill = a_fill;
  v_border = a_border;
  v_params = a_params;
  v_fade = a_fade;
}`;

const shapeFS = `#version 300 es
precision highp float;
in vec2 v_p;
in vec2 v_pos;
flat in vec2 v_half;
flat in vec4 v_fill;
flat in vec4 v_border;
flat in vec4 v_params;
flat in vec4 v_fade;
out vec4 frag;
${commonFS}
vec2 erf2(vec2 x) {
  vec2 s = sign(x), a = abs(x);
  x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
  x *= x;
  return s - s / (x * x);
}

// How much of the span from -h to h a Gaussian around p covers.
float blurred(float p, float h, float sigma) {
  vec2 e = erf2((p + vec2(h, -h)) * (sqrt(0.5) / sigma));
  return 0.5 * (e.x - e.y);
}

// A box's or ellipse's coverage blurred by a Gaussian: exact for square
// corners, else summed over rows, each as wide as the shape is there.
float shadow_alpha(vec2 p, vec2 h, float radius, bool ellipse, float sigma) {
  // Clear of the corners' rows a rounded box blurs as a square one does.
  if (!ellipse && (radius <= 0.0 || abs(p.y) + 3.0 * sigma < h.y - radius)) return blurred(p.x, h.x, sigma) * blurred(p.y, h.y, sigma);
  const int rows = 24;
  float from = max(p.y - 3.0 * sigma, -h.y);
  float to = min(p.y + 3.0 * sigma, h.y);
  if (to <= from) return 0.0;
  float row = (to - from) / float(rows);
  float sum = 0.0;
  for (int i = 0; i < rows; i++) {
    float y = from + (float(i) + 0.5) * row;
    float half_width;
    if (ellipse) half_width = h.x * sqrt(max(1.0 - y * y / (h.y * h.y), 0.0));
    else {
      float into = max(abs(y) - h.y + radius, 0.0);
      half_width = h.x - radius + sqrt(max(radius * radius - into * into, 0.0));
    }
    sum += blurred(p.x, half_width, sigma) * blurred(p.y - y, 0.5 * row, sigma);
  }
  return sum;
}

// The fill's opacity at t across an axis whose ends fade over a and b,
// as Shape.fadeStops in src/document.zig has it.
float fade(float t, float a, float b) {
  t = clamp(t, 0.0, 1.0);
  float o = 1.0;
  if (a > 0.0) o = min(o, t / a);
  if (b > 0.0) o = min(o, (1.0 - t) / b);
  return o;
}

void main() {
  float kind = v_params.z;
  if (kind >= 2.0) {
    // At least as soft as an antialiased edge.
    float a = shadow_alpha(v_p, v_half, v_params.y, kind == 3.0, max(v_params.w, 0.3 / u_dpr)) * v_fill.a;
    frag = vec4(v_fill.rgb * a, a) * clipped(v_pos);
    return;
  }
  float d = kind == 1.0 ? ellipse_sdf(v_p, v_half) : box_sdf(v_p, v_half, v_params.y);
  // Coverage over one device pixel: a pixel whose center lies half a pixel
  // inside an edge on the pixel grid is fully covered.
  float coverage = clamp(0.5 - d * u_dpr, 0.0, 1.0);
  vec2 t = (v_p + v_half) / max(2.0 * v_half, vec2(1e-4));
  float a = v_fill.a * fade(t.y, v_fade.x, v_fade.y) * fade(t.x, v_fade.z, v_fade.w);
  vec4 c = vec4(v_fill.rgb * a, a);
  float bw = v_params.x;
  if (bw > 0.0 && v_border.a > 0.0) {
    // The border lies inside the edge, over the fill.
    float inner = clamp(0.5 + (d + bw) * u_dpr, 0.0, 1.0);
    vec4 b = vec4(v_border.rgb * v_border.a, v_border.a);
    c = mix(c, b + c * (1.0 - b.a), inner);
  }
  frag = c * coverage * clipped(v_pos);
}`;

const textureVS = `#version 300 es
// A texture in a box: text and vectors on whole device pixels, a picture cut
// to its shape. u_part is the part of the texture it shows (x0, y0, x1, y1),
// or for a gradient the shape's box in document units.
layout(location = 0) in vec2 a_corner;
uniform vec4 u_rect;
uniform vec4 u_part;
uniform vec2 u_size;
out vec2 v_uv;
out vec2 v_pos;
void main() {
  v_pos = u_rect.xy + a_corner * u_rect.zw;
  gl_Position = vec4(v_pos.x / u_size.x * 2.0 - 1.0, 1.0 - v_pos.y / u_size.y * 2.0, 0.0, 1.0);
  v_uv = mix(u_part.xy, u_part.zw, a_corner);
}`;

const textureFS = `#version 300 es
precision highp float;
in vec2 v_uv;
in vec2 v_pos;
uniform vec4 u_rect;
uniform sampler2D u_tex;
uniform float u_opacity;
// The shape the box is cut to: its own box, corners and kind.
uniform vec4 u_cut;
uniform float u_radius;
uniform bool u_ellipse;
// A gradient's line (x1, y1, x2, y2) or ellipse (cx, cy, rx, ry), and how
// many stops the texture holds: a color, not premultiplied, over a position.
uniform int u_stops;
uniform bool u_radial;
uniform vec4 u_axis;
out vec4 frag;
${commonFS}
vec4 gradient(vec2 p) {
  vec2 along = u_axis.zw - u_axis.xy;
  float t = u_radial ? length((p - u_axis.xy) / u_axis.zw) : dot(p - u_axis.xy, along) / max(dot(along, along), 1e-9);
  vec4 c = texelFetch(u_tex, ivec2(0, 0), 0);
  float at = texelFetch(u_tex, ivec2(0, 1), 0).r;
  for (int i = 1; i < u_stops && t >= at; i++) {
    vec4 next = texelFetch(u_tex, ivec2(i, 0), 0);
    float to = texelFetch(u_tex, ivec2(i, 1), 0).r;
    c = t < to ? mix(c, next, (t - at) / (to - at)) : next;
    at = to;
  }
  return vec4(c.rgb * c.a, c.a);
}

void main() {
  vec2 h = u_rect.zw * 0.5;
  vec2 cut = u_cut.zw * 0.5;
  vec2 p = v_pos - u_cut.xy - cut;
  float d = max(box_sdf(v_pos - u_rect.xy - h, h, 0.0), u_ellipse ? ellipse_sdf(p, cut) : box_sdf(p, cut, u_radius));
  vec4 c = u_stops > 0 ? gradient(v_uv) : texture(u_tex, v_uv);
  frag = c * u_opacity * clamp(0.5 - d * u_dpr, 0.0, 1.0) * clipped(v_pos);
}`;

// Floats per shape instance: rect 4, fill 4, border 4, params 4, fade 4.
const STRIDE = 20;
const NO_FADE = [0, 0, 0, 0];

export function createRenderer(canvas, imageOf) {
  const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, premultipliedAlpha: true });
  if (!gl) throw new Error("WebGL2 is not available");

  const shapeProg = program(gl, shapeVS, shapeFS);
  const textureProg = program(gl, textureVS, textureFS);
  const uShape = uniforms(gl, shapeProg, ["u_size", "u_dpr", "u_clip", "u_clip_radius"]);
  const uTexture = uniforms(gl, textureProg, ["u_rect", "u_part", "u_size", "u_dpr", "u_tex", "u_opacity", "u_cut", "u_radius", "u_ellipse", "u_stops", "u_radial", "u_axis", "u_clip", "u_clip_radius"]);

  const maxSide = gl.getParameter(gl.MAX_TEXTURE_SIZE);

  const cornerBuf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, cornerBuf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 0, 1, 0, 0, 1, 1, 1]), gl.STATIC_DRAW);

  const instanceBuf = gl.createBuffer();
  const shapeVao = gl.createVertexArray();
  gl.bindVertexArray(shapeVao);
  gl.bindBuffer(gl.ARRAY_BUFFER, cornerBuf);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  gl.bindBuffer(gl.ARRAY_BUFFER, instanceBuf);
  for (let i = 0; i < 5; i++) {
    gl.enableVertexAttribArray(1 + i);
    gl.vertexAttribPointer(1 + i, 4, gl.FLOAT, false, STRIDE * 4, i * 16);
    gl.vertexAttribDivisor(1 + i, 1);
  }
  const textureVao = gl.createVertexArray();
  gl.bindVertexArray(textureVao);
  gl.bindBuffer(gl.ARRAY_BUFFER, cornerBuf);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  gl.bindVertexArray(null);

  const measure = document.createElement("canvas").getContext("2d");
  const raster = document.createElement("canvas");
  const rasterCtx = raster.getContext("2d", { willReadFrequently: false });
  // What casts a vector's shadow, in one color.
  const cast = document.createElement("canvas");
  const castCtx = cast.getContext("2d");

  // The stops of the gradient being drawn.
  const stopsTex = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, stopsTex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);

  // Textures of text and vectors by what they show; the ones a frame doesn't
  // use are freed.
  let rasters = new Map();
  // The pictures of the shapes on the page, by `image`: {tex, w, h} once
  // decoded, {} before that or when one can't be read.
  const pictures = new Map();
  let instances = new Float32Array(STRIDE * 256);
  let lastState = null;
  let disposed = false;

  // A web font arriving changes how text looks: draw it again.
  const fonts = document.fonts;
  const onFonts = () => {
    for (const t of rasters.values()) gl.deleteTexture(t.tex);
    rasters = new Map();
    metricsCache.clear();
    if (lastState && !disposed) render(lastState);
  };
  fonts?.addEventListener?.("loadingdone", onFonts);

  function size() {
    const box = canvas.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    const w = Math.max(1, Math.round(box.width * dpr));
    const h = Math.max(1, Math.round(box.height * dpr));
    if (canvas.width !== w) canvas.width = w;
    if (canvas.height !== h) canvas.height = h;
    return { w: box.width, h: box.height, dpr };
  }

  function render(state) {
    if (disposed) return;
    lastState = state;
    const { w, h, dpr } = size();
    const p = painter(dpr, state.view || {});
    const fontFamily = state.textStyle?.fontFamily || defaultFont;
    const lineHeight = state.textStyle?.lineHeight || defaultLineHeight;
    const fb = state.feedback || {};

    gl.viewport(0, 0, canvas.width, canvas.height);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    gl.enable(gl.BLEND);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);

    // What the frames around the shapes being drawn let show, or null.
    let clip = null;
    const setClip = (c) => {
      if (c === clip || (c && clip && ["x", "y", "w", "h", "radius"].every((k) => c[k] === clip[k]))) return;
      flush();
      clip = c;
    };
    const clipUniforms = (u) => {
      const c = clip ? p.snapRect(p.toScreen(clip)) : { x: 0, y: 0, w: 0, h: 0 };
      gl.uniform4f(u.u_clip, c.x, c.y, c.w, c.h);
      gl.uniform1f(u.u_clip_radius, clip ? clip.radius * p.zoom : 0);
    };

    // Shapes collect into a layer until a texture, which goes above it.
    let count = 0;
    const push = (x, y, rw, rh, fill, border, bw, radius, kind, sigma = 0, fade = NO_FADE) => {
      if (count * STRIDE + STRIDE > instances.length) {
        const grown = new Float32Array(instances.length * 2);
        grown.set(instances);
        instances = grown;
      }
      instances.set([x, y, rw, rh, ...fill, ...border, bw, radius, kind, sigma, ...fade], count * STRIDE);
      count++;
    };
    const flush = () => {
      if (count === 0) return;
      gl.useProgram(shapeProg);
      gl.uniform2f(uShape.u_size, w, h);
      gl.uniform1f(uShape.u_dpr, dpr);
      clipUniforms(uShape);
      gl.bindVertexArray(shapeVao);
      gl.bindBuffer(gl.ARRAY_BUFFER, instanceBuf);
      gl.bufferData(gl.ARRAY_BUFFER, instances.subarray(0, count * STRIDE), gl.STREAM_DRAW);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, count);
      count = 0;
    };
    const quad = (r, fill, border, bw, radius, fade) =>
      push(r.x, r.y, r.w, r.h, fill, bw > 0 ? border : CLEAR, bw, radius, KIND_BOX, 0, fade);
    const ellipse = (r, fill, border, bw, fade) =>
      push(r.x, r.y, r.w, r.h, fill, bw > 0 ? border : CLEAR, bw, 0, KIND_ELLIPSE, 0, fade);

    const texture = (tex, r, { part = [0, 0, 1, 1], opacity = 1, cut = r, radius = 0, ellipse = false, gradient = null } = {}) => {
      flush();
      gl.useProgram(textureProg);
      gl.uniform2f(uTexture.u_size, w, h);
      gl.uniform1f(uTexture.u_dpr, dpr);
      clipUniforms(uTexture);
      gl.uniform4f(uTexture.u_rect, r.x, r.y, r.w, r.h);
      gl.uniform4f(uTexture.u_part, ...part);
      gl.uniform1f(uTexture.u_opacity, opacity);
      gl.uniform4f(uTexture.u_cut, cut.x, cut.y, cut.w, cut.h);
      gl.uniform1f(uTexture.u_radius, radius);
      gl.uniform1i(uTexture.u_ellipse, ellipse ? 1 : 0);
      gl.uniform1i(uTexture.u_stops, gradient ? gradient.stops.length : 0);
      if (gradient) {
        const g = gradient;
        gl.uniform1i(uTexture.u_radial, g.radial ? 1 : 0);
        gl.uniform4f(uTexture.u_axis, ...(g.radial ? [g.cx, g.cy, g.rx, g.ry] : [g.x1, g.y1, g.x2, g.y2]));
      }
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, tex);
      gl.uniform1i(uTexture.u_tex, 0);
      gl.bindVertexArray(textureVao);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    };
    // The gradients of `s` over its box `r`, `cut` to its shape.
    const gradients = (s, r, cut) => {
      for (const g of s.gradients) {
        const colors = g.stops.flatMap(({ color: c }) => [c.r / 255, c.g / 255, c.b / 255, c.a / 255]);
        gl.bindTexture(gl.TEXTURE_2D, stopsTex);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA32F, g.stops.length, 2, 0, gl.RGBA, gl.FLOAT, new Float32Array([...colors, ...g.stops.flatMap((stop) => [stop.at, 0, 0, 0])]));
        texture(stopsTex, r, { ...cut, part: [0, 0, s.w, s.h], opacity: clamp01(s.opacity), gradient: g });
      }
    };

    const used = new Set();
    const drawRaster = (t, opacity) => {
      if (!t) return;
      used.add(t.key);
      texture(t.tex, { x: t.x / dpr, y: t.y / dpr, w: t.w / dpr, h: t.h / dpr }, { opacity });
    };
    const text = (s) => {
      const lines = layoutText(measure, s, p, fontFamily, lineHeight);
      if (lines) drawRaster(textRaster(s, lines, p, w, h, fontFamily));
    };

    // The artboard, with a shadow under its background or an outline
    // where it has none.
    const doc = state.doc || { width: 0, height: 0, background: null };
    const art = p.snapRect(p.toScreen({ x: 0, y: 0, w: doc.width, h: doc.height }));
    if (doc.background) {
      push(art.x, art.y + 2, art.w, art.h, unit(theme.artboardShadow), CLEAR, 0, 0, KIND_SHADOW, shadowSigma);
      quad(art, color(doc.background, 1), CLEAR, 0, 0);
    } else {
      quad(art, CLEAR, unit(theme.artboardEdge), p.snapWidth(1), 0);
    }

    const shapes = state.shapes || [];
    for (const s of shapes) {
      if (s.visible === false || s.shown === false) continue;
      setClip(s.clip ?? null);
      if (s.kind === "vector") {
        const { shadow, body } = vectorRasters(s, p, w, h);
        drawRaster(shadow, color(s.shadow, s.opacity)[3]);
        drawRaster(body, clamp01(s.opacity));
        continue;
      }
      if (s.kind === "text") {
        if (fb.editText == null || fb.editText !== s.id) text(s);
        continue;
      }
      const r = p.box(s);
      const fill = color(s.fill, s.opacity);
      const bw = p.strokeWidth(s, r);
      const picture = s.image && pictureOf(s);
      const stroke = color(s.stroke, s.opacity);
      const round = s.kind === "ellipse";
      const radius = round ? 0 : Math.min((s.cornerRadius || 0) * p.zoom, Math.min(r.w, r.h) / 2);
      const shape = (f, b, width) => {
        if (round) ellipse(r, f, b, width, s.fade);
        else quad(r, f, b, width, radius, s.fade);
      };
      // The shadow of the whole shape, whatever its fill.
      const shade = color(s.shadow, s.opacity);
      if (shade[3] > 0) {
        const at = { ...r, x: r.x + s.shadowX * p.zoom, y: r.y + s.shadowY * p.zoom };
        const sigma = (s.shadowBlur * p.zoom) / 2;
        if (sigma > 0) push(at.x, at.y, at.w, at.h, shade, CLEAR, 0, radius, round ? KIND_ELLIPSE_SHADOW : KIND_SHADOW, sigma);
        else if (round) ellipse(at, shade, CLEAR, 0);
        else quad(at, shade, CLEAR, 0, radius);
      }
      if (picture?.tex || s.gradients.length > 0) {
        // The fill, the gradients and picture over it, the stroke above all.
        if (fill[3] > 0) shape(fill, CLEAR, 0);
        const cut = { cut: r, radius, ellipse: round };
        gradients(s, r, cut);
        if (picture?.tex) {
          const fit = fitPicture(s.imageFit, picture, r);
          texture(picture.tex, fit.box, { ...cut, part: fit.part, opacity: clamp01(s.opacity) });
        }
        if (bw > 0) shape(CLEAR, stroke, bw);
      } else if (fill[3] > 0 || bw > 0) shape(fill, stroke, bw);
    }
    setClip(null);
    flush();

    // The overlay: hover outline, marquee, selection box and handles.
    const accent = unit(theme.accent);
    const hair = p.snapWidth(1);
    if (fb.hover != null) {
      const s = shapes.find((x) => x.id === fb.hover);
      if (s) {
        const r = p.box(s);
        const bw = Math.min(p.snapWidth(1.5), Math.min(r.w, r.h) / 2);
        if (s.kind === "ellipse") ellipse(r, CLEAR, accent, bw);
        else quad(r, CLEAR, accent, bw, s.kind === "rect" ? Math.min((s.cornerRadius || 0) * p.zoom, Math.min(r.w, r.h) / 2) : 0);
      }
    }
    if (fb.marquee) quad(p.snapRect(upright(fb.marquee)), [accent[0], accent[1], accent[2], 0.12], accent, hair, 0);
    if (fb.selection) quad(p.snapRect(upright(fb.selection)), CLEAR, accent, hair, 0);
    const handles = fb.handles || [];
    const showHandles = fb.showHandles ?? handles.length > 0;
    if (showHandles) for (const hd of handles) quad(p.snapRect(upright(hd)), unit(theme.handleFill), accent, hair, hd.w / 2);
    measurement(fb.measure, p, quad);
    flush();

    for (const [key, t] of rasters) {
      if (!used.has(key)) {
        gl.deleteTexture(t.tex);
        rasters.delete(key);
      }
    }
    if (pictures.size > 0) {
      const kept = new Set(shapes.map((s) => String(s.image)));
      for (const [key, t] of pictures) {
        if (kept.has(key)) continue;
        if (t.tex) gl.deleteTexture(t.tex);
        pictures.delete(key);
      }
    }
  }

  // The picture of shape `s`, which is drawn once it is decoded.
  function pictureOf(s) {
    const key = String(s.image);
    const known = pictures.get(key);
    if (known) return known;
    const picture = {};
    pictures.set(key, picture);
    const image = new Image();
    image.src = imageOf(s.id);
    image.decode().then(() => {
      if (disposed || pictures.get(key) !== picture) return;
      picture.w = image.naturalWidth;
      picture.h = image.naturalHeight;
      picture.tex = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, picture.tex);
      upload(atMost(image, maxSide));
      // Smaller copies, for a picture shown smaller than it is.
      gl.generateMipmap(gl.TEXTURE_2D);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
      render(lastState);
    }, () => {}); // one that can't be read shows its shape's fill
    return picture;
  }

  // Fills the bound texture with a canvas or image, as the blending wants it.
  function upload(source) {
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, source);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  }

  // The texture `key` names, `w` × `h` device pixels with its corner at `x`,
  // `y` of the canvas: kept from the last frame, or drawn by `draw`.
  function rasterOf(key, x, y, w, h, draw) {
    let t = rasters.get(key);
    if (!t) {
      raster.width = w;
      raster.height = h;
      draw(rasterCtx);
      t = { key, tex: gl.createTexture(), w, h };
      gl.bindTexture(gl.TEXTURE_2D, t.tex);
      upload(raster);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
      rasters.set(key, t);
    }
    return { ...t, x, y };
  }

  // A vector's path in its box and its shadow, or null for one there isn't,
  // both without their opacity.
  function vectorRasters(s, p, w, h) {
    const seen = (c) => c && (c[3] ?? 255) > 0;
    const stroked = seen(s.stroke) && s.strokeWidth > 0;
    if (!s.path || (!seen(s.fill) && !stroked)) return { shadow: null, body: null };
    const r = p.box(s);
    const [x, y, bw, bh] = [r.x, r.y, r.w, r.h].map((v) => Math.round(v * p.dpr));
    const unitPx = p.zoom * p.dpr;
    const line = stroked ? s.strokeWidth * unitPx : 0;
    // A miter reaches out four times half the line, as in SVG.
    const room = Math.ceil(2 * line) + 1;
    const dash = s.strokeDash > 0 && s.strokeGap > 0 ? [s.strokeDash * unitPx, s.strokeGap * unitPx] : [];
    const look = [s.path, bw, bh, line, dash, s.strokeRound];
    // Draws it into a canvas whose corner is at `left`, `top`.
    const draw = (ctx, left, top, fill, stroke) => {
      const path = new Path2D();
      path.addPath(new Path2D(s.path), new DOMMatrix([bw, 0, 0, bh, x - left, y - top]));
      if (fill) {
        ctx.fillStyle = fill;
        ctx.fill(path);
      }
      if (stroke) {
        ctx.strokeStyle = stroke;
        ctx.lineWidth = line;
        ctx.miterLimit = 4;
        ctx.setLineDash(dash);
        ctx.lineCap = s.strokeRound ? "round" : "butt";
        ctx.lineJoin = s.strokeRound ? "round" : "miter";
        ctx.stroke(path);
      }
    };
    // Where the vector with `more` around it goes, moved by `dx`, `dy`: all of
    // it, to keep while the view pans, or what shows of one much larger than
    // the canvas.
    const shown = (more, dx, dy) => {
      let left = Math.floor(x - room - more + dx);
      let top = Math.floor(y - room - more + dy);
      let right = Math.ceil(x + bw + room + more + dx);
      let bottom = Math.ceil(y + bh + room + more + dy);
      const [cw, ch] = [Math.round(w * p.dpr), Math.round(h * p.dpr)];
      if (right <= 0 || bottom <= 0 || left >= cw || top >= ch) return null;
      if ((right - left) * (bottom - top) > 2 * cw * ch || Math.max(right - left, bottom - top) > maxSide) {
        left = Math.max(0, left);
        top = Math.max(0, top);
        right = Math.min(cw, right);
        bottom = Math.min(ch, bottom);
      }
      return { left, top, tw: right - left, th: bottom - top };
    };

    let shadow = null;
    const blur = s.shadowBlur * unitPx;
    const spread = Math.ceil(1.5 * blur);
    const [dx, dy] = [s.shadowX * unitPx, s.shadowY * unitPx];
    const under = seen(s.shadow) && shown(spread, dx, dy);
    if (under) {
      const { left, top, tw, th } = under;
      // The part of the vector whose shadow reaches there.
      const x0 = Math.max(x - room, Math.floor(left - dx) - spread);
      const y0 = Math.max(y - room, Math.floor(top - dy) - spread);
      const x1 = Math.min(x + bw + room, Math.ceil(left + tw - dx) + spread);
      const y1 = Math.min(y + bh + room, Math.ceil(top + th - dy) + spread);
      const tint = colorCss(unit(s.shadow.slice(0, 3)));
      const key = JSON.stringify(["shadow", ...look, x - left, y - top, tw, th, tint, seen(s.fill), stroked, dx, dy, blur]);
      if (x1 > x0 && y1 > y0) shadow = rasterOf(key, left, top, tw, th, (ctx) => {
        cast.width = x1 - x0;
        cast.height = y1 - y0;
        draw(castCtx, x0, y0, seen(s.fill) && tint, stroked && tint);
        // Drawn out of sight, so only its shadow shows.
        const away = tw + cast.width;
        ctx.shadowColor = tint;
        ctx.shadowBlur = blur;
        ctx.shadowOffsetX = dx + away;
        ctx.shadowOffsetY = dy;
        ctx.drawImage(cast, x0 - left - away, y0 - top);
      });
    }

    let body = null;
    const on = shown(0, 0, 0);
    if (on) {
      const { left, top, tw, th } = on;
      const fill = seen(s.fill) && colorCss(unit(s.fill));
      const stroke = stroked && colorCss(unit(s.stroke));
      const key = JSON.stringify([...look, x - left, y - top, tw, th, fill, stroke]);
      body = rasterOf(key, left, top, tw, th, (ctx) => draw(ctx, left, top, fill, stroke));
    }
    return { shadow, body };
  }

  // A texture with a text shape's lines, clipped to the canvas, its corner
  // on a device pixel so each texel lands on one pixel.
  function textRaster(s, lines, p, w, h, fontFamily) {
    const dpr = p.dpr;
    const size = lines.size;
    // Room for glyphs that reach past their advance or line.
    const pad = Math.ceil(size * 0.5 * dpr) + 2;
    let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
    for (const l of lines) {
      x0 = Math.min(x0, l.x * dpr);
      y0 = Math.min(y0, l.y * dpr);
      x1 = Math.max(x1, (l.x + l.w) * dpr);
      y1 = Math.max(y1, (l.y + l.h) * dpr);
    }
    const left = Math.max(0, Math.floor(x0) - pad);
    const top = Math.max(0, Math.floor(y0) - pad);
    const right = Math.min(Math.round(w * dpr), Math.ceil(x1) + pad);
    const bottom = Math.min(Math.round(h * dpr), Math.ceil(y1) + pad);
    if (right <= left || bottom <= top) return null;
    const tw = right - left;
    const th = bottom - top;
    const css = colorCss(s.fill ? color(s.fill, s.opacity) : color(theme.text, s.opacity));
    const font = `${size * dpr}px ${fontFamily}`;
    const key = JSON.stringify([font, css, left, top, tw, th, lines.map((l) => [l.text, l.x, l.baseline])]);
    return rasterOf(key, left, top, tw, th, (ctx) => {
      ctx.font = font;
      ctx.fillStyle = css;
      ctx.textBaseline = "alphabetic";
      ctx.textAlign = "left";
      for (const l of lines) ctx.fillText(l.text, l.x * dpr - left, l.baseline * dpr - top);
    });
  }

  return {
    render,

    // Where `shape`'s lines are drawn at `view`, in CSS pixels from the
    // canvas's top left: [{text, x, y, w, h, baseline}], `y` the top of each
    // line's box, `h` its height. Empty lines are left out; text too small
    // to show gives [].
    textLayout(shape, view) {
      const st = lastState?.textStyle;
      const p = painter(window.devicePixelRatio || 1, view || lastState?.view || {});
      const lines = layoutText(measure, shape, p, st?.fontFamily || defaultFont, st?.lineHeight || defaultLineHeight);
      return lines ? lines.map(({ text, x, y, w, h, baseline }) => ({ text, x, y, w, h, baseline })) : [];
    },

    dispose() {
      disposed = true;
      fonts?.removeEventListener?.("loadingdone", onFonts);
      for (const t of [...rasters.values(), ...pictures.values()]) if (t.tex) gl.deleteTexture(t.tex);
      rasters.clear();
      pictures.clear();
      gl.deleteTexture(stopsTex);
      gl.deleteBuffer(cornerBuf);
      gl.deleteBuffer(instanceBuf);
      gl.deleteVertexArray(shapeVao);
      gl.deleteVertexArray(textureVao);
      gl.deleteProgram(shapeProg);
      gl.deleteProgram(textureProg);
    },
  };
}

const CLEAR = [0, 0, 0, 0];

// The guides between the selection and the hovered shape, as render.zig's
// measurement: overlaps shaded, alignments as faint lines, extensions dashed,
// and distances as solid lines with end ticks. The page puts the distance
// labels over them.
function measurement(m, p, quad) {
  if (!m) return;
  const red = unit(theme.measure);
  const faint = [red[0], red[1], red[2], 0.55];
  const hair = p.snapWidth(1);
  const line = (a, b, c) => {
    const r = Math.abs(b.x - a.x) >= Math.abs(b.y - a.y)
      ? { x: Math.min(a.x, b.x), y: a.y - hair / 2, w: Math.abs(b.x - a.x), h: hair }
      : { x: a.x - hair / 2, y: Math.min(a.y, b.y), w: hair, h: Math.abs(b.y - a.y) };
    quad(p.snapRect(r), c, CLEAR, 0, 0);
  };
  if (m.overlap) quad(p.snapRect(upright(m.overlap)), [red[0], red[1], red[2], 0.14], red, hair, 0);
  for (const g of m.guides || []) {
    if (g.kind === "alignment") line(g.a, g.b, faint);
    else if (g.kind === "extension") {
      const len = Math.abs(g.b.x - g.a.x) + Math.abs(g.b.y - g.a.y);
      const dx = (g.b.x - g.a.x) / Math.max(len, 1e-6);
      const dy = (g.b.y - g.a.y) / Math.max(len, 1e-6);
      for (let t = 0; t < len; t += 7) {
        const e = Math.min(t + 4, len);
        line({ x: g.a.x + dx * t, y: g.a.y + dy * t }, { x: g.a.x + dx * e, y: g.a.y + dy * e }, red);
      }
    } else {
      line(g.a, g.b, red);
      const across = Math.abs(g.b.x - g.a.x) >= Math.abs(g.b.y - g.a.y) ? { x: 0, y: 4 } : { x: 4, y: 0 };
      for (const end of [g.a, g.b]) line({ x: end.x - across.x, y: end.y - across.y }, { x: end.x + across.x, y: end.y + across.y }, red);
    }
  }
}

// Screen transform and device-pixel snapping, as render.zig's Painter.
function painter(dpr, view) {
  const zoom = view.zoom ?? 1;
  const panX = view.panX ?? 0;
  const panY = view.panY ?? 0;
  const px = 1 / dpr;
  const snap = (v) => Math.round(v / px) * px;
  const p = {
    dpr,
    zoom,
    snap,
    toScreen: (r) => upright({ x: r.x * zoom + panX, y: r.y * zoom + panY, w: r.w * zoom, h: r.h * zoom }),
    // `r` with its edges on device pixels, at least one pixel each way.
    snapRect(r) {
      const x0 = snap(r.x);
      const y0 = snap(r.y);
      const x1 = Math.max(snap(r.x + r.w), x0 + px);
      const y1 = Math.max(snap(r.y + r.h), y0 + px);
      return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
    },
    // A line `w` CSS pixels wide, in whole device pixels and at least one.
    snapWidth: (w) => Math.max(1, Math.round(w / px)) * px,
    box: (s) => p.snapRect(p.toScreen(s)),
    // The stroke width of `s` on screen, 0 for none, at most half of `r`.
    strokeWidth(s, r) {
      if (!s.stroke || !(s.strokeWidth > 0)) return 0;
      return Math.min(p.snapWidth(s.strokeWidth * zoom), Math.min(r.w, r.h) / 2);
    },
  };
  return p;
}

// A text shape's lines on screen, as SVG export lays them out and native
// paints them: a line per "\n" (a trailing "\r" dropped), lines
// `lineHeight` × size apart from the top of the box, each anchored at the
// left, middle or right of the box, the glyphs centered in their line.
// Null when there is nothing to draw.
function layoutText(measure, s, p, fontFamily, lineHeight) {
  const size = (s.fontSize ?? 16) * p.zoom;
  if (size < minTextSize || !s.text) return null;
  const r = p.toScreen(s);
  const lh = size * (s.lineHeight ?? lineHeight);
  const align = s.textAlign ?? s.align ?? "left";
  const anchor = align === "center" ? r.x + r.w / 2 : align === "right" ? r.x + r.w : r.x;
  const metrics = fontMetrics(measure, fontFamily);
  const ascent = metrics.ascent * size;
  // The font's own line, rounded up to a whole CSS pixel as NanoUI does.
  const fontLine = Math.ceil((metrics.ascent + metrics.descent) * size);
  // Widths measured at the device size the text is drawn at.
  measure.font = `${size * p.dpr}px ${fontFamily}`;
  const out = [];
  out.size = size;
  // Strong runs are drawn in the text's own weight here and underlined runs
  // without their underline, their markers left out; an inline mark's room
  // is two no-break spaces.
  let plain = s.strongWeight > 0 ? s.text.replaceAll("**", "") : s.text;
  if (s.underlineThickness > 0) plain = plain.replaceAll("__", "");
  plain = plain.replace(/\{\{[^{}]*\}\}/g, "\u00a0\u00a0");
  const width = (t) => measure.measureText(t).width / p.dpr;
  const raw = s.wrap ? wrapLines(plain, r.w, width) : plain.split("\n");
  for (let i = 0; i < raw.length; i++) {
    const text = raw[i].replace(/\r$/, "");
    if (!text) continue;
    const w = width(text);
    const x = p.snap(align === "center" ? anchor - w / 2 : align === "right" ? anchor - w : anchor);
    const y = p.snap(r.y + i * lh);
    // The line's extra height goes half above, half below the glyphs.
    const baseline = p.snap(y + (lh - fontLine) / 2 + ascent);
    out.push({ text, x, y, w, h: lh, baseline });
  }
  return out.length ? out : null;
}

// Lines of `text` `maxWidth` wide, as text_layout.zig breaks them: at each
// "\n", and before a word that no longer fits, after spaces, after a hyphen
// inside a word, or at a soft hyphen, drawn as "-" where a line breaks at it.
// A wrapped line's last spaces are dropped.
function wrapLines(text, maxWidth, width) {
  const lines = [];
  const shown = (t) => t.replaceAll("\u00ad", "");
  for (const para of text.split("\n")) {
    let line = "";
    for (const atom of para.match(/ +|[^ \u00ad-]*(?:-(?=[A-Za-z])|\u00ad(?=[^ ]))| *[^ ]+ */g) || []) {
      const content = atom.trimEnd();
      const drawn = content.endsWith("\u00ad") ? shown(content) + "-" : shown(content);
      if (line && /\S/.test(line) && width(shown(line) + drawn) > maxWidth + 0.01) {
        lines.push(line.trimEnd().endsWith("\u00ad") ? shown(line.trimEnd()) + "-" : shown(line.trimEnd()));
        line = atom.trimStart();
      } else line += atom;
    }
    lines.push(shown(line));
  }
  return lines;
}

// A font's ascent and descent per pixel of size. Browsers round these to
// whole pixels at the size measured, so measure them once, large.
const metricsCache = new Map();
function fontMetrics(measure, fontFamily) {
  let m = metricsCache.get(fontFamily);
  if (m) return m;
  measure.font = `1000px ${fontFamily}`;
  const t = measure.measureText("Hg");
  m = { ascent: (t.fontBoundingBoxAscent ?? 800) / 1000, descent: (t.fontBoundingBoxDescent ?? 200) / 1000 };
  metricsCache.set(fontFamily, m);
  return m;
}

// Where a picture goes in its box `r`, and the part of it that shows, as
// native and preserveAspectRatio in SVG place it.
function fitPicture(fit, picture, r) {
  const wide = picture.w / picture.h / (r.w / r.h);
  if (fit === "contain") {
    const w = wide > 1 ? r.w : r.w * wide;
    const h = wide > 1 ? r.h / wide : r.h;
    return { box: { x: r.x + (r.w - w) / 2, y: r.y + (r.h - h) / 2, w, h }, part: [0, 0, 1, 1] };
  }
  if (fit === "stretch") return { box: r, part: [0, 0, 1, 1] };
  const x = wide > 1 ? (1 - 1 / wide) / 2 : 0;
  const y = wide > 1 ? 0 : (1 - wide) / 2;
  return { box: r, part: [x, y, 1 - x, 1 - y] };
}

// `image`, or a smaller copy when a side is longer than `side` pixels.
function atMost(image, side) {
  const k = side / Math.max(image.naturalWidth, image.naturalHeight);
  if (k >= 1) return image;
  const canvas = document.createElement("canvas");
  canvas.width = Math.max(1, Math.floor(image.naturalWidth * k));
  canvas.height = Math.max(1, Math.floor(image.naturalHeight * k));
  canvas.getContext("2d").drawImage(image, 0, 0, canvas.width, canvas.height);
  return canvas;
}

function clamp01(v) {
  return Math.min(1, Math.max(0, v ?? 1));
}

function upright(r) {
  return { x: Math.min(r.x, r.x + r.w), y: Math.min(r.y, r.y + r.h), w: Math.abs(r.w), h: Math.abs(r.h) };
}

// A document color as 0–1 floats, its alpha times `opacity`; clear for none.
function color(c, opacity = 1) {
  if (!c) return CLEAR;
  const o = Math.min(1, Math.max(0, opacity ?? 1));
  return [c[0] / 255, c[1] / 255, c[2] / 255, ((c[3] ?? 255) / 255) * o];
}

function unit(c) {
  return color(c, 1);
}

function colorCss(c) {
  return `rgba(${Math.round(c[0] * 255)}, ${Math.round(c[1] * 255)}, ${Math.round(c[2] * 255)}, ${c[3]})`;
}

function program(gl, vs, fs) {
  const p = gl.createProgram();
  for (const [type, src] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(sh));
    gl.attachShader(p, sh);
    gl.deleteShader(sh);
  }
  gl.linkProgram(p);
  if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p));
  return p;
}

function uniforms(gl, p, names) {
  return Object.fromEntries(names.map((n) => [n, gl.getUniformLocation(p, n)]));
}
