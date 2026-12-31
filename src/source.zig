//! Version 2 of the `.kw` format: the authored source of a design, with
//! named tokens, nested layers and reusable components.
//!
//!     kannwas 2
//!
//!     colors = tokens {
//!       ink: #1F1B16,
//!       coral: #FF6B4A,
//!       accent: coral
//!     }
//!
//!     artboard {width: 1280, height: 800, background: #F5F1EA}
//!
//!     // A component is any top-level layer; instances name it after `:`.
//!     export button = frame {
//!       left: 160, top: 460, width: 220, height: 64,
//!       fill: colors.ink,
//!       corner-radius: 32
//!
//!       label = text {top: 20, width: 220, height: 24, contents: "Start", align: .center}
//!     }
//!
//!     ok = frame : button {
//!       left: 420,
//!       label {contents: "OK"}
//!     }
//!
//! A layer is `name = frame|ellipse|text { ... }`. Its body holds properties
//! (`key: value`, commas optional) and, for frames, child layers, which are
//! drawn above their parent in the order written and placed relative to it.
//! `name = frame : base { ... }` is an instance of the top-level layer `base`:
//! it shows a copy of `base` and its children, and its body only lists what
//! differs: its own properties, and `child { ... }` blocks that override
//! properties of the copied children. Token groups hold colors, numbers and
//! strings that properties reference as `group.token`; a token may alias
//! another token. `name = mode { group.token: value }` gives tokens other
//! values in a mode, such as dark, and `mode: "name"` on the artboard draws
//! the design in it. `//` comments are kept with the item they precede.
//!
//! `@variants(danger, loading)` above a top-level layer registers its
//! variants: top-level instances of it in the same file, which may have
//! variants of their own. Files that can use the base can use its
//! variants, exported or not. `@with-variant(danger)` above an override
//! block makes a nested instance show another member of its component's
//! variant family, under the overrides it already has.
//!
//! `import "library/button.kw" as Button` reads another file, by its
//! path relative to this one, and makes what it exports available as
//! `Button.button` and `Button.colors.ink`; without `as`, under their own
//! names. Importing draws nothing; instances place imported components.
//! The design's modes include those its imported files export. Imported
//! files are read only: `write` writes the design's own file.
//!
//! `Source` keeps this structure beside the flat `Document` the editor edits.
//! `write` merges the document back into it, so a save keeps the references
//! the user did not change: tokens, nesting and instances.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const document = @import("document.zig");
const Document = document.Document;
const Shape = document.Shape;
const Color = document.Color;
const Kind = document.Kind;
const TextAlign = document.TextAlign;
const ImageFit = document.ImageFit;
const WrapStyle = document.WrapStyle;
const Id = document.Id;
const path_data = @import("path.zig");
const gradient = @import("gradient.zig");
const reflow = @import("reflow.zig");

pub const version: u32 = 2;

pub const Error = error{
    /// The text does not follow the grammar, or names a layer twice.
    Malformed,
    /// Valid Elyx-style syntax this version cannot keep, such as a
    /// variant in another file or a property it does not know, or an
    /// `import` read without access to files.
    Unsupported,
    /// `@variants` listing a layer that is no instance of the layer it is
    /// written above, or `@with-variant` naming a layer outside the nested
    /// instance's variant family.
    NotVariant,
    /// A token, base component or overridden child that does not exist.
    UnknownReference,
    /// Tokens or components that refer to themselves.
    CircularReference,
    /// A value of the wrong type, such as a number token used as a color.
    TypeMismatch,
    /// An imported file that does not exist or cannot be read.
    MissingFile,
    /// A file that imports itself, directly or through other files.
    ImportCycle,
    /// One name for two things in a file's scope, a file imported twice, or
    /// a token two modes of the same name both set.
    Conflict,
    /// A layer, or an artboard property other than `mode`, at the top level
    /// of a design that has pages: the subject names it.
    OutsidePage,
    /// What belongs to the whole design written inside a page: `mode` on
    /// the page's artboard, a token group, a mode or an import.
    InsidePage,
};

/// Where and why reading failed.
pub const Diagnostics = struct {
    /// 1-based line number of the failing line, or 0 when the failure is not
    /// tied to one line, such as running out of memory.
    line: usize = 0,
    subject_buf: [64]u8 = undefined,
    subject_len: usize = 0,
    file_buf: [256]u8 = undefined,
    file_len: usize = 0,

    /// The name the error is about, such as "colors.ivory", or "".
    pub fn subject(d: *const Diagnostics) []const u8 {
        return d.subject_buf[0..d.subject_len];
    }

    /// The imported file `line` is in, relative to the design's folder,
    /// such as "tokens/colors.kw"; "" for the design itself.
    pub fn file(d: *const Diagnostics) []const u8 {
        return d.file_buf[0..d.file_len];
    }

    pub fn set(d: *Diagnostics, line: usize, what: []const u8) void {
        d.line = line;
        d.subject_len = @min(what.len, d.subject_buf.len);
        @memcpy(d.subject_buf[0..d.subject_len], what[0..d.subject_len]);
    }

    fn setFile(d: *Diagnostics, path: []const u8) void {
        d.file_len = @min(path.len, d.file_buf.len);
        @memcpy(d.file_buf[0..d.file_len], path[0..d.file_len]);
    }
};

/// Layers one file may expand to, so a small file cannot exhaust memory
/// through nested instances.
const max_layers = 100_000;
const max_depth = 64;

// ---- syntax tree -------------------------------------------------------

/// A property a layer or the artboard can set. Shared with the language server.
pub const Key = enum {
    name,
    left,
    top,
    width,
    height,
    fill,
    gradient,
    stroke,
    stroke_width,
    stroke_dash,
    stroke_gap,
    stroke_round,
    opacity,
    corner_radius,
    clip,
    image,
    image_fit,
    path,
    contents,
    font_family,
    font_size,
    font_weight,
    italic,
    strong_weight,
    strong_family,
    strong_size,
    letter_spacing,
    line_height,
    text_indent,
    wrap,
    text_wrap_style,
    @"align",
    shadow,
    shadow_x,
    shadow_y,
    shadow_blur,
    backdrop_blur,
    reflow,
    underline_thickness,
    underline_offset,
    underline_color,
    @"inline",
    fade_top,
    fade_bottom,
    fade_left,
    fade_right,
    visible,
    locked,
    background,
    mode,

    pub const Type = enum { number, color, string, text_align, image_fit, wrap_style, boolean };

    /// The key as written: `stroke_width` is `stroke-width`.
    pub fn text(k: Key) []const u8 {
        return switch (k) {
            inline else => |t| comptime dashed(@tagName(t)),
        };
    }

    fn dashed(comptime s: []const u8) []const u8 {
        comptime {
            var buf: [s.len]u8 = s[0..s.len].*;
            for (&buf) |*c| if (c.* == '_') {
                c.* = '-';
            };
            const out = buf;
            return &out;
        }
    }

    pub fn parse(s: []const u8) ?Key {
        inline for (comptime std.enums.values(Key)) |k| {
            if (std.mem.eql(u8, s, k.text())) return k;
        }
        return null;
    }

    pub fn valueType(k: Key) Type {
        return switch (k) {
            .name, .contents, .font_family, .strong_family, .path, .image, .gradient, .mode => .string,
            .fill, .stroke, .background, .shadow, .underline_color => .color,
            .@"align" => .text_align,
            .image_fit => .image_fit,
            .text_wrap_style => .wrap_style,
            .visible, .locked, .clip, .italic, .stroke_round, .wrap, .reflow, .@"inline" => .boolean,
            else => .number,
        };
    }

    /// Whether a layer of `kind` may set this key; null is the artboard.
    pub fn allowed(k: Key, kind: ?Kind) bool {
        const layer = kind orelse return k == .width or k == .height or k == .background or k == .mode;
        for (fields(layer)) |f| if (f == k) return true;
        return false;
    }

    /// The fields a layer of `kind` has, in the order they are written.
    pub fn fields(kind: Kind) []const Key {
        return switch (kind) {
            .rect => &.{ .name, .left, .top, .width, .height, .fill, .gradient, .stroke, .stroke_width, .opacity, .corner_radius, .clip, .image, .image_fit, .shadow, .shadow_x, .shadow_y, .shadow_blur, .backdrop_blur, .fade_top, .fade_bottom, .fade_left, .fade_right, .reflow, .@"inline", .visible, .locked },
            .ellipse => &.{ .name, .left, .top, .width, .height, .fill, .gradient, .stroke, .stroke_width, .opacity, .image, .image_fit, .shadow, .shadow_x, .shadow_y, .shadow_blur, .fade_top, .fade_bottom, .fade_left, .fade_right, .@"inline", .visible, .locked },
            .text => &.{ .name, .left, .top, .width, .height, .contents, .font_family, .font_size, .font_weight, .italic, .strong_weight, .strong_family, .strong_size, .underline_thickness, .underline_offset, .underline_color, .letter_spacing, .line_height, .text_indent, .wrap, .text_wrap_style, .@"align", .fill, .stroke, .stroke_width, .opacity, .visible, .locked },
            .vector => &.{ .name, .left, .top, .width, .height, .path, .fill, .stroke, .stroke_width, .stroke_dash, .stroke_gap, .stroke_round, .opacity, .shadow, .shadow_x, .shadow_y, .shadow_blur, .@"inline", .visible, .locked },
        };
    }
};

const Ref = struct {
    /// Empty inside a token group: an alias to a token of the same group.
    /// A group of an imported file is qualified by the import's alias, as
    /// written: "Colors.colors".
    group: []const u8,
    name: []const u8,
    /// The token it names, set when the design is read.
    target: ?*TokenEntry = null,
};

const Value = union(enum) {
    number: f32,
    /// null is `none`.
    color: ?Color,
    string: []const u8,
    text_align: TextAlign,
    image_fit: ImageFit,
    wrap_style: WrapStyle,
    boolean: bool,
    ref: Ref,

    fn valueType(v: Value) ?Key.Type {
        return switch (v) {
            .number => .number,
            .color => .color,
            .string => .string,
            .text_align => .text_align,
            .image_fit => .image_fit,
            .wrap_style => .wrap_style,
            .boolean => .boolean,
            .ref => null,
        };
    }

    fn equals(a: Value, b: Value, key: Key) bool {
        return switch (a) {
            .number => |x| switch (key) {
                // Positions are differences of sums, so allow rounding.
                .left, .top => @abs(x - b.number) < 1e-3,
                else => x == b.number,
            },
            .color => |x| std.meta.eql(x, b.color),
            .string => |x| std.mem.eql(u8, x, b.string),
            .text_align => |x| x == b.text_align,
            .image_fit => |x| x == b.image_fit,
            .wrap_style => |x| x == b.wrap_style,
            .boolean => |x| x == b.boolean,
            .ref => unreachable,
        };
    }
};

const Prop = struct {
    key: Key,
    value: Value,
    /// The token reference a save replaced with a literal, so an undo back
    /// to the token's value before the next save binds it again.
    detached: ?Value = null,
    /// `value` is a token picked in the editor (`Document.picks`), and
    /// `before` what a save put it in place of, null for no property, so an
    /// undo past that save brings it back.
    picked: bool = false,
    before: ?Value = null,
    comments: []const []const u8 = &.{},
    line: usize = 0,
};

/// `thread [property] { … }` in a body: a conversation about the layer,
/// or about one of its properties.
const ThreadNode = struct {
    thread: document.Thread,
    /// The `//` comments above it and inside it, which a save writes above.
    comments: []const []const u8 = &.{},
    line: usize = 0,
};

const Node = struct {
    /// The identifier other layers and overrides use.
    name: []const u8,
    /// null for an override block (`label { ... }`) and the artboard.
    kind: ?Kind = null,
    /// The top-level layer this one is an instance of, as written: "button",
    /// or "Button.button" for one an import exports.
    base: ?[]const u8 = null,
    /// The layer `base` names, set when the design is read.
    base_node: ?*Node = null,
    /// The file it is written in.
    file: *File = undefined,
    exported: bool = false,
    top_level: bool = false,
    /// The page a top-level layer is on, in a file with pages.
    page: ?*Page = null,
    props: std.ArrayList(Prop) = .empty,
    /// Child layers of a frame, or override blocks of an instance.
    children: std.ArrayList(*Node) = .empty,
    comments: []const []const u8 = &.{},
    /// Comment threads written in its body, in order.
    threads: []const ThreadNode = &.{},
    /// Comments before the closing brace.
    trailing: []const []const u8 = &.{},
    line: usize = 0,
    /// `@variants(a, b)` above a top-level layer: the top-level layers of
    /// the same file that are variants of this one, as written.
    variants: []const []const u8 = &.{},
    variants_line: usize = 0,
    /// The layer whose `@variants` lists this one.
    variant_of: ?*Node = null,
    /// `@with-variant(name)` above an override block: the member of the
    /// nested instance's variant family it shows instead of its component,
    /// as written in the override's file.
    with_variant: ?[]const u8 = null,
    with_variant_line: usize = 0,
    /// The layer `with_variant` names, set when the design is read.
    with_variant_node: ?*Node = null,
    /// The layer this node draws; every node in a layer tree has one.
    entry: ?*Entry = null,

    fn prop(n: *Node, key: Key) ?*Prop {
        for (n.props.items) |*p| if (p.key == key) return p;
        return null;
    }

    fn child(n: *Node, name: []const u8) ?*Node {
        for (n.children.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }
};

const TokenEntry = struct {
    name: []const u8,
    value: Value,
    comments: []const []const u8 = &.{},
    line: usize = 0,
    state: enum { unresolved, resolving, resolved } = .unresolved,
    resolved: Value = undefined,
    group: *Group = undefined,
    /// The entry of the active mode that replaces this token's value, and
    /// the file that mode is written in.
    mode: ?*TokenEntry = null,
    mode_file: *File = undefined,
};

const Group = struct {
    name: []const u8,
    exported: bool = false,
    /// A mode (`name = mode { … }`): its entries are named `group.token`
    /// and replace those tokens' values while the design is in it.
    mode: bool = false,
    entries: std.ArrayList(TokenEntry) = .empty,
    comments: []const []const u8 = &.{},
    trailing: []const []const u8 = &.{},
    line: usize = 0,
    file: *File = undefined,

    fn find(g: *Group, name: []const u8) ?*TokenEntry {
        for (g.entries.items) |*e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }
};

const Item = union(enum) {
    artboard: *Node,
    group: *Group,
    /// A top-level layer. In a file with pages it follows the `page` item
    /// of the page it is on, with that page's other layers.
    layer: *Node,
    import: *Import,
    page: *Page,
};

/// `page "Title" { … }`: one canvas of a design, with its own artboard and
/// layers. Its layers are top-level layers of the file: the `layer` items
/// after it, each with `page` set. Tokens, modes and imports stay at the
/// top level, shared by every page.
const Page = struct {
    title: []const u8,
    artboard: ?*Node = null,
    comments: []const []const u8 = &.{},
    /// Comments before the closing brace.
    trailing: []const []const u8 = &.{},
    line: usize = 0,
    /// The document page it was read into (`Document.pageId`).
    doc_id: u32 = 0,
};

/// `import "path" as Alias`, or `import "path"`, which brings the file's
/// exported names in unqualified.
const Import = struct {
    /// As written: relative to the importing file, with `/` between folders.
    path: []const u8,
    /// "" for an unqualified import.
    alias: []const u8,
    file: *File = undefined,
    comments: []const []const u8 = &.{},
    line: usize = 0,
};

/// One `.kw` file of a design: the design itself, or a file it
/// imports, directly or through other files.
const File = struct {
    /// Relative to the design's folder, such as "tokens/colors.kw";
    /// "" for the design itself.
    path: []const u8 = "",
    items: std.ArrayList(Item) = .empty,
    /// Comments at the end of the file.
    trailing: []const []const u8 = &.{},

    /// The top-level layer, token group or mode the file itself declares.
    fn findTop(f: *const File, name: []const u8) ?Item {
        for (f.items.items) |it| switch (it) {
            .artboard, .import, .page => {},
            .group => |g| if (std.mem.eql(u8, g.name, name)) return it,
            .layer => |n| if (std.mem.eql(u8, n.name, name)) return it,
        };
        return null;
    }

    /// Where an artboard the file lacks goes: after its leading imports.
    fn afterImports(f: *const File) usize {
        for (f.items.items, 0..) |it, i| if (it != .import) return i;
        return f.items.items.len;
    }

    fn findImport(f: *const File, alias: []const u8) ?*Import {
        for (f.items.items) |it| if (it == .import and std.mem.eql(u8, it.import.alias, alias)) return it.import;
        return null;
    }

    /// The component `name` names in this file: its own top-level layer,
    /// `Alias.name` exported by an import, or `name` exported by an
    /// unqualified import.
    fn layer(f: *const File, name: []const u8) ?*Node {
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            const imp = f.findImport(name[0..dot]) orelse return null;
            return exportedLayer(imp.file, name[dot + 1 ..]);
        }
        if (f.findTop(name)) |it| return if (it == .layer) it.layer else null;
        for (f.items.items) |it| if (it == .import and it.import.alias.len == 0) {
            if (exportedLayer(it.import.file, name)) |n| return n;
        };
        return null;
    }

    fn exportedLayer(f: *const File, name: []const u8) ?*Node {
        const it = f.findTop(name) orelse return null;
        return if (it == .layer and shared(it.layer)) it.layer else null;
    }

    /// The token group `name` names in this file, as `layer` finds layers.
    fn group(f: *const File, name: []const u8) ?*Group {
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            const imp = f.findImport(name[0..dot]) orelse return null;
            return exportedGroup(imp.file, name[dot + 1 ..]);
        }
        if (f.findTop(name)) |it| return if (it == .group and !it.group.mode) it.group else null;
        for (f.items.items) |it| if (it == .import and it.import.alias.len == 0) {
            if (exportedGroup(it.import.file, name)) |g| return g;
        };
        return null;
    }

    fn exportedGroup(f: *const File, name: []const u8) ?*Group {
        const it = f.findTop(name) orelse return null;
        return if (it == .group and !it.group.mode and it.group.exported) it.group else null;
    }

    /// Whether a new top-level layer called `name` would clash with a name
    /// the file already uses.
    fn taken(f: *const File, name: []const u8) bool {
        if (std.mem.eql(u8, name, "artboard") or f.findTop(name) != null) return true;
        for (f.items.items) |it| if (it == .import) {
            const imp = it.import;
            if (imp.alias.len > 0) {
                if (std.mem.eql(u8, imp.alias, name)) return true;
            } else if (exportedLayer(imp.file, name) != null or exportedGroup(imp.file, name) != null) return true;
        };
        return false;
    }

    /// How this file names token group `g`: "group" for its own,
    /// "Alias.group" or "group" through an import; null when it cannot.
    fn groupName(f: *File, a: Allocator, g: *const Group) Allocator.Error!?[]const u8 {
        if (g.file == f) return g.name;
        if (!g.exported) return null;
        for (f.items.items) |it| if (it == .import and it.import.file == g.file) {
            const imp = it.import;
            if (imp.alias.len == 0) return g.name;
            return try std.mem.concat(a, u8, &.{ imp.alias, ".", g.name });
        };
        return null;
    }
};

/// Whether files that import `n`'s file can use it: it is exported, or a
/// variant of a layer they can use.
fn shared(n: *const Node) bool {
    var cur = n;
    while (!cur.exported) cur = cur.variant_of orelse return false;
    return true;
}

/// The base of `n`'s variant family: the layer that lists it, or the one
/// that lists that, up to a layer no `@variants` lists.
fn familyRoot(n: *Node) *Node {
    var cur = n;
    while (cur.variant_of) |up| cur = up;
    return cur;
}

/// One drawn layer: a document shape and the nodes that describe it.
const Entry = struct {
    /// The node that receives this layer's edits.
    head: *Node,
    /// `head` first, then every node it inherits from, most specific first:
    /// overrides from enclosing instances, the declaration, then its bases.
    chain: []*Node,
    kind: Kind,
    children: []*Entry = &.{},
    top: *Node,
    id: Id = 0,
    /// Field values as of the last load or save, to tell which fields the
    /// user changed since then.
    base: Shape = undefined,
};

/// The authored structure of a design file. It is kept beside the
/// `Document` it was loaded into and passed back to `write`.
pub const Source = struct {
    arena_state: std.heap.ArenaAllocator,
    /// The design's own file, the one `write` writes.
    root: File = .{},
    /// The files the design imports, directly or through other files, each
    /// once, every file after the files it imports. Read only: a save
    /// never writes them.
    imported: std.ArrayList(*File) = .empty,
    entries: std.AutoHashMapUnmanaged(Id, *Entry) = .empty,
    /// The mode the design was read in, from `mode` on the artboard; "" for
    /// none.
    active: []const u8 = "",

    /// An empty source, to save a document for the first time.
    pub fn create(gpa: Allocator) Allocator.Error!*Source {
        const s = try gpa.create(Source);
        s.* = .{ .arena_state = .init(gpa) };
        return s;
    }

    pub fn destroy(s: *Source) void {
        const gpa = s.arena_state.child_allocator;
        s.arena_state.deinit();
        gpa.destroy(s);
    }

    fn arena(s: *Source) Allocator {
        return s.arena_state.allocator();
    }

    /// Whether the design's own file is written in pages.
    pub fn paged(s: *const Source) bool {
        for (s.root.items.items) |it| if (it == .page) return true;
        return false;
    }

    fn artboard(s: *Source) ?*Node {
        for (s.root.items.items) |it| if (it == .artboard) return it.artboard;
        return null;
    }

    /// The names of the design's modes: its own, then those its imported
    /// files export, each name once. Modes of one name from several files
    /// are one mode.
    pub fn modes(s: *Source, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(a);
        var it = s.modeGroups();
        while (it.next()) |g| {
            for (out.items) |name| {
                if (std.mem.eql(u8, name, g.name)) break;
            } else try out.append(a, g.name);
        }
        return out.toOwnedSlice(a);
    }

    /// Every mode that can apply to the design: the design's own, then the
    /// exported modes of each imported file.
    fn modeGroups(s: *Source) ModeIterator {
        return .{ .src = s };
    }

    const ModeIterator = struct {
        src: *Source,
        /// 0 is the design's own file, then each imported file.
        file: usize = 0,
        item: usize = 0,

        fn next(m: *ModeIterator) ?*Group {
            while (true) {
                const f = if (m.file == 0) &m.src.root else if (m.file <= m.src.imported.items.len) m.src.imported.items[m.file - 1] else return null;
                if (m.item >= f.items.items.len) {
                    m.file += 1;
                    m.item = 0;
                    continue;
                }
                const it = f.items.items[m.item];
                m.item += 1;
                if (it == .group and it.group.mode and (m.file == 0 or it.group.exported)) return it.group;
            }
        }
    };

    /// The mode the design is drawn in, "" for none.
    pub fn activeMode(s: *const Source) []const u8 {
        return s.active;
    }

    /// Sets `mode` on the artboard to `name`, or removes it for "", so the
    /// design is drawn in that mode once written and read again.
    pub fn setMode(s: *Source, name: []const u8) Allocator.Error!void {
        const a = s.arena();
        const n = s.artboard() orelse blk: {
            if (name.len == 0) return;
            const n = try a.create(Node);
            n.* = .{ .name = "artboard", .file = &s.root };
            try s.root.items.insert(a, s.root.afterImports(), .{ .artboard = n });
            break :blk n;
        };
        for (n.props.items, 0..) |*p, i| if (p.key == .mode) {
            if (name.len == 0) {
                _ = n.props.orderedRemove(i);
            } else p.value = .{ .string = try a.dupe(u8, name) };
            return;
        };
        if (name.len > 0) try n.props.append(a, .{ .key = .mode, .value = .{ .string = try a.dupe(u8, name) } });
    }
};

// ---- parsing -----------------------------------------------------------

const Tag = enum { ident, number, string, color, enum_literal, l_brace, r_brace, l_bracket, r_paren, colon, comma, equals, at, eof };

const Token = struct {
    tag: Tag,
    text: []const u8,
    line: usize,
};

const Parser = struct {
    a: Allocator,
    file: *File,
    src: []const u8,
    pos: usize = 0,
    line: usize,
    diag: ?*Diagnostics,
    pending: std.ArrayList([]const u8) = .empty,
    peeked: ?Token = null,

    fn fail(p: *Parser, err: Error, line: usize, what: []const u8) Error {
        if (p.diag) |d| d.set(line, what);
        return err;
    }

    /// The comments read since the last call, for the item that follows.
    fn takeComments(p: *Parser) Allocator.Error![]const []const u8 {
        defer p.pending = .empty;
        return p.pending.toOwnedSlice(p.a);
    }

    fn peek(p: *Parser) (Error || Allocator.Error)!Token {
        if (p.peeked == null) p.peeked = try p.lex();
        return p.peeked.?;
    }

    fn next(p: *Parser) (Error || Allocator.Error)!Token {
        const t = try p.peek();
        p.peeked = null;
        return t;
    }

    fn expect(p: *Parser, tag: Tag) (Error || Allocator.Error)!Token {
        const t = try p.next();
        if (t.tag != tag) return p.fail(error.Malformed, t.line, t.text);
        return t;
    }

    fn lex(p: *Parser) (Error || Allocator.Error)!Token {
        const s = p.src;
        while (p.pos < s.len) {
            const c = s[p.pos];
            if (c == '\n') {
                p.line += 1;
                p.pos += 1;
            } else if (c == ' ' or c == '\t' or c == '\r') {
                p.pos += 1;
            } else if (c == '/' and p.pos + 1 < s.len and s[p.pos + 1] == '/') {
                const start = p.pos + 2;
                const end = std.mem.findScalarPos(u8, s, start, '\n') orelse s.len;
                const comment = std.mem.trim(u8, s[start..end], " \t\r");
                if (!std.unicode.utf8ValidateSlice(comment)) return p.fail(error.Malformed, p.line, "");
                try p.pending.append(p.a, comment);
                p.pos = end;
            } else break;
        }
        const start = p.pos;
        const line = p.line;
        if (start >= s.len) return .{ .tag = .eof, .text = "", .line = line };
        const c = s[start];
        p.pos += 1;
        const tag: Tag = switch (c) {
            '{' => .l_brace,
            '}' => .r_brace,
            '[', '(' => .l_bracket,
            ')' => .r_paren,
            ':' => .colon,
            ',' => .comma,
            '=' => .equals,
            '@' => .at,
            '"' => blk: {
                while (true) {
                    if (p.pos >= s.len or s[p.pos] == '\n') return p.fail(error.Malformed, line, "unterminated string");
                    const d = s[p.pos];
                    p.pos += 1;
                    if (d == '"') break;
                    if (d == '\\') p.pos += 1;
                }
                break :blk .string;
            },
            '#' => blk: {
                while (p.pos < s.len and std.ascii.isAlphanumeric(s[p.pos])) p.pos += 1;
                break :blk .color;
            },
            '.' => blk: {
                while (p.pos < s.len and isIdentChar(s[p.pos])) p.pos += 1;
                break :blk .enum_literal;
            },
            else => blk: {
                if (c == '-' or std.ascii.isDigit(c)) {
                    while (p.pos < s.len and (std.ascii.isAlphanumeric(s[p.pos]) or s[p.pos] == '.' or
                        ((s[p.pos] == '-' or s[p.pos] == '+') and (s[p.pos - 1] == 'e' or s[p.pos - 1] == 'E')))) p.pos += 1;
                    break :blk .number;
                }
                if (std.ascii.isAlphabetic(c) or c == '_') {
                    while (p.pos < s.len and (isIdentChar(s[p.pos]) or s[p.pos] == '.')) p.pos += 1;
                    break :blk .ident;
                }
                return p.fail(error.Malformed, line, s[start..@min(start + 1, s.len)]);
            },
        };
        return .{ .tag = tag, .text = s[start..p.pos], .line = line };
    }

    fn parseFile(p: *Parser) (Error || Allocator.Error)!void {
        const f = p.file;
        try p.parseItems(null);
        f.trailing = try p.takeComments();

        // Each layer `@variants` lists is a top-level layer of this file,
        // listed once and by one layer.
        for (f.items.items) |it| if (it == .layer) {
            const n = it.layer;
            for (n.variants, 0..) |name, i| {
                for (n.variants[0..i]) |before| if (std.mem.eql(u8, before, name)) return p.fail(error.Malformed, n.variants_line, name);
                const v = f.findTop(name) orelse return p.fail(error.UnknownReference, n.variants_line, name);
                if (v != .layer) return p.fail(error.UnknownReference, n.variants_line, name);
                if (v.layer.variant_of != null) return p.fail(error.Conflict, n.variants_line, name);
                v.layer.variant_of = n;
            }
        };

        // A file with pages keeps its layers in them; at the top level, an
        // artboard only sets the mode every page is drawn in.
        var first_page: ?*Page = null;
        for (f.items.items) |it| if (it == .page) {
            first_page = it.page;
            break;
        };
        if (first_page == null) return;
        for (f.items.items, 0..) |it, i| switch (it) {
            .layer => |n| if (n.page == null) return p.fail(error.OutsidePage, n.line, n.name),
            .artboard => |n| {
                for (n.props.items) |pr| if (pr.key != .mode) return p.fail(error.OutsidePage, pr.line, pr.key.text());
                if (n.threads.len > 0) return p.fail(error.OutsidePage, n.threads[0].line, thread_word);
            },
            .page => |pg| for (f.items.items[0..i]) |before| {
                if (before == .page and std.mem.eql(u8, before.page.title, pg.title)) return p.fail(error.Conflict, pg.line, pg.title);
            },
            .group, .import => {},
        };
    }

    /// Reads top-level items up to the end of the file, or a page's up to
    /// its closing brace.
    fn parseItems(p: *Parser, page: ?*Page) (Error || Allocator.Error)!void {
        const f = p.file;
        var has_artboard = false;
        while (true) {
            var t = try p.next();
            // `@variants(a, b)` registers variants of the layer that follows.
            var variants: []const []const u8 = &.{};
            var variants_line: usize = 0;
            if (t.tag == .at) {
                const what = try p.next();
                if (what.tag != .ident or !std.mem.eql(u8, what.text, variants_word)) return p.fail(error.Unsupported, what.line, what.text);
                variants_line = t.line;
                variants = try p.annotation(t);
                for (variants) |v| if (std.mem.findScalar(u8, v, '.') != null) return p.fail(error.Unsupported, t.line, "variants in other files");
                t = try p.next();
                if (t.tag != .ident) return p.fail(error.Malformed, variants_line, "@" ++ variants_word);
            }
            if (t.tag == .eof) {
                if (page) |pg| return p.fail(error.Malformed, pg.line, page_word);
                break;
            }
            if (t.tag == .r_brace and page != null) break;
            if (t.tag == .at) return p.fail(error.Unsupported, t.line, (try p.peek()).text);
            if (t.tag != .ident) return p.fail(error.Malformed, t.line, t.text);
            const comments = try p.takeComments();
            const annotated = variants.len > 0;
            if (annotated and (std.mem.eql(u8, t.text, page_word) or std.mem.eql(u8, t.text, "import") or std.mem.eql(u8, t.text, "artboard")) and
                (try p.peek()).tag != .equals) return p.fail(error.Malformed, variants_line, "@" ++ variants_word);
            if (std.mem.eql(u8, t.text, page_word) and (try p.peek()).tag == .string) {
                if (page != null) return p.fail(error.Malformed, t.line, page_word);
                const title = std.mem.trim(u8, try p.unescape(try p.next()), " ");
                if (title.len == 0) return p.fail(error.Malformed, t.line, page_word);
                for (title) |c| if (std.ascii.isControl(c)) return p.fail(error.Malformed, t.line, page_word);
                _ = try p.expect(.l_brace);
                const pg = try p.a.create(Page);
                pg.* = .{ .title = title, .comments = comments, .line = t.line };
                try f.items.append(p.a, .{ .page = pg });
                try p.parseItems(pg);
                pg.trailing = try p.takeComments();
                continue;
            }
            if (std.mem.eql(u8, t.text, "import") and (try p.peek()).tag == .string) {
                if (page != null) return p.fail(error.InsidePage, t.line, "import");
                const path = try p.unescape(try p.next());
                var alias: []const u8 = "";
                if ((try p.peek()).tag == .ident and std.mem.eql(u8, (try p.peek()).text, "as")) {
                    _ = try p.next();
                    alias = try p.identifier(try p.next());
                }
                if (!validImportPath(path)) return p.fail(error.Malformed, t.line, path);
                const imp = try p.a.create(Import);
                imp.* = .{ .path = path, .alias = alias, .comments = comments, .line = t.line };
                try f.items.append(p.a, .{ .import = imp });
                continue;
            }
            if (std.mem.eql(u8, t.text, "artboard") and (try p.peek()).tag == .l_brace) {
                if (has_artboard) return p.fail(error.Malformed, t.line, "artboard");
                has_artboard = true;
                _ = try p.next();
                const n = try p.a.create(Node);
                n.* = .{ .name = "artboard", .comments = comments, .line = t.line, .file = f };
                try p.parseBody(n, .artboard, 0);
                if (page) |pg| {
                    // The mode is the file's, not a page's.
                    if (n.prop(.mode)) |pr| return p.fail(error.InsidePage, pr.line, "mode");
                    pg.artboard = n;
                } else try f.items.append(p.a, .{ .artboard = n });
                continue;
            }
            var exported = false;
            if (std.mem.eql(u8, t.text, "export")) {
                exported = true;
                t = try p.expect(.ident);
            }
            const name = try p.identifier(t);
            if (f.findTop(name) != null) return p.fail(error.Malformed, t.line, name);
            _ = try p.expect(.equals);
            const kind_token = try p.expect(.ident);
            const is_mode = std.mem.eql(u8, kind_token.text, "mode");
            if (std.mem.eql(u8, kind_token.text, "tokens") or is_mode) {
                if (annotated) return p.fail(error.Malformed, variants_line, "@" ++ variants_word);
                // Tokens and modes are the whole file's.
                if (page != null) return p.fail(error.InsidePage, t.line, name);
                _ = try p.expect(.l_brace);
                const g = try p.a.create(Group);
                g.* = .{ .name = name, .exported = exported, .mode = is_mode, .comments = comments, .line = t.line, .file = f };
                try p.parseTokens(g);
                try f.items.append(p.a, .{ .group = g });
            } else {
                const n = try p.parseLayer(name, kind_token, comments, t.line, 0);
                n.exported = exported;
                n.top_level = true;
                n.page = page;
                n.variants = variants;
                n.variants_line = variants_line;
                try f.items.append(p.a, .{ .layer = n });
            }
        }
    }

    /// `group.token` or, for a group an import exports, `Alias.group.token`.
    fn qualified(p: *Parser, t: Token) Error![]const u8 {
        if (!dotted(t.text, 1) and !dotted(t.text, 2)) return p.fail(error.Malformed, t.line, t.text);
        return t.text;
    }

    /// A component: `name`, or `Alias.name` for one an import exports.
    fn base(p: *Parser, t: Token) Error![]const u8 {
        if (t.tag != .ident or !(dotted(t.text, 0) or dotted(t.text, 1))) return p.fail(error.Malformed, t.line, t.text);
        return t.text;
    }

    /// The names in `(a, B.b)` after `@variants` or `@with-variant`, at
    /// least one.
    fn annotation(p: *Parser, at: Token) (Error || Allocator.Error)![]const []const u8 {
        const open = try p.next();
        if (open.tag != .l_bracket or open.text[0] != '(') return p.fail(error.Malformed, open.line, open.text);
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            const t = try p.next();
            switch (t.tag) {
                .r_paren => break,
                .comma => continue,
                else => try names.append(p.a, try p.base(t)),
            }
        }
        if (names.items.len == 0) return p.fail(error.Malformed, at.line, "@");
        return names.items;
    }

    fn identifier(p: *Parser, t: Token) Error![]const u8 {
        if (t.tag != .ident or std.mem.findScalar(u8, t.text, '.') != null) return p.fail(error.Malformed, t.line, t.text);
        return t.text;
    }

    /// Parses `kind [: base] { body }` after `name =`.
    fn parseLayer(p: *Parser, name: []const u8, kind_token: Token, comments: []const []const u8, line: usize, depth: usize) (Error || Allocator.Error)!*Node {
        const kind = parseKind(kind_token.text) orelse return p.fail(error.Unsupported, kind_token.line, kind_token.text);
        const n = try p.a.create(Node);
        n.* = .{ .name = name, .kind = kind, .comments = comments, .line = line, .file = p.file };
        var t = try p.next();
        if (t.tag == .colon) {
            n.base = try p.base(try p.next());
            t = try p.next();
        }
        if (t.tag != .l_brace) return p.fail(error.Malformed, t.line, t.text);
        try p.parseBody(n, if (n.base == null) .layer else .instance, depth);
        return n;
    }

    /// What a body may contain besides properties: child layers in a
    /// plain frame, override blocks in an instance or override.
    const Body = enum { artboard, layer, instance, override };

    fn parseBody(p: *Parser, n: *Node, body: Body, depth: usize) (Error || Allocator.Error)!void {
        if (depth > max_depth) return p.fail(error.Unsupported, n.line, "nesting too deep");
        var threads: std.ArrayList(ThreadNode) = .empty;
        // `@with-variant(name)` before the override block it applies to.
        var with: ?[]const u8 = null;
        var with_line: usize = 0;
        while (true) {
            const t = try p.next();
            if (with != null and t.tag != .ident) return p.fail(error.Malformed, with_line, "@" ++ with_variant_word);
            switch (t.tag) {
                .r_brace => break,
                .comma => continue,
                .at => {
                    const what = try p.next();
                    if (what.tag != .ident or !std.mem.eql(u8, what.text, with_variant_word)) return p.fail(error.Unsupported, what.line, what.text);
                    if (with != null or (body != .instance and body != .override)) return p.fail(error.Malformed, t.line, "@" ++ with_variant_word);
                    const names = try p.annotation(t);
                    if (names.len != 1) return p.fail(error.Malformed, t.line, "@" ++ with_variant_word);
                    with = names[0];
                    with_line = t.line;
                    continue;
                },
                .ident => {},
                else => return p.fail(error.Malformed, t.line, t.text),
            }
            const comments = try p.takeComments();
            const after = try p.next();
            if (with != null and after.tag != .l_brace) return p.fail(error.Malformed, with_line, "@" ++ with_variant_word);
            // `thread { … }` or `thread fill { … }`.
            if (std.mem.eql(u8, t.text, thread_word) and after.tag != .colon and after.tag != .equals) {
                var property: []const u8 = "";
                var open = after;
                if (after.tag == .ident) {
                    property = after.text;
                    if (Key.parse(property) == null) return p.fail(error.Unsupported, after.line, property);
                    open = try p.next();
                }
                if (open.tag != .l_brace) return p.fail(error.Malformed, open.line, open.text);
                try threads.append(p.a, try p.parseThread(property, comments, t.line));
                continue;
            }
            switch (after.tag) {
                .colon => {
                    const key = Key.parse(t.text) orelse return p.fail(error.Unsupported, t.line, t.text);
                    if (n.prop(key) != null) return p.fail(error.Malformed, t.line, t.text);
                    const value = try p.parseValue(t.line, false);
                    if (value.valueType()) |vt| if (vt != key.valueType()) return p.fail(error.TypeMismatch, t.line, t.text);
                    try n.props.append(p.a, .{ .key = key, .value = value, .comments = comments, .line = t.line });
                },
                .equals => {
                    const name = try p.identifier(t);
                    // `thread { … }` would read as a comment thread, so no
                    // override block could name such a child.
                    if (std.mem.eql(u8, name, thread_word)) return p.fail(error.Malformed, t.line, name);
                    // Instances list what differs; they cannot add layers yet.
                    if (body == .instance or body == .override) return p.fail(error.Unsupported, t.line, name);
                    if (body != .layer or n.kind.? != .rect) return p.fail(error.Malformed, t.line, name);
                    if (n.child(name) != null) return p.fail(error.Malformed, t.line, name);
                    try n.children.append(p.a, try p.parseLayer(name, try p.expect(.ident), comments, t.line, depth + 1));
                },
                .l_brace => {
                    const name = try p.identifier(t);
                    // Overrides only make sense inside an instance.
                    if (body == .artboard or body == .layer) return p.fail(error.UnknownReference, t.line, name);
                    if (n.child(name) != null) return p.fail(error.Malformed, t.line, name);
                    const o = try p.a.create(Node);
                    o.* = .{ .name = name, .comments = comments, .line = t.line, .file = p.file, .with_variant = with, .with_variant_line = with_line };
                    with = null;
                    try p.parseBody(o, .override, depth + 1);
                    try n.children.append(p.a, o);
                },
                else => return p.fail(error.Malformed, after.line, after.text),
            }
        }
        n.threads = threads.items;
        n.trailing = try p.takeComments();
    }

    /// Parses a thread's body after its `{`: `resolved-by` and
    /// `resolved-at`, then one `comment {by, at, text}` per remark.
    fn parseThread(p: *Parser, property: []const u8, comments: []const []const u8, line: usize) (Error || Allocator.Error)!ThreadNode {
        var t: document.Thread = .{ .property = property };
        var list: std.ArrayList(document.Comment) = .empty;
        while (true) {
            const k = try p.next();
            switch (k.tag) {
                .r_brace => break,
                .comma => continue,
                .ident => {},
                else => return p.fail(error.Malformed, k.line, k.text),
            }
            if (std.mem.eql(u8, k.text, "comment")) {
                _ = try p.expect(.l_brace);
                var c: [3]?[]const u8 = .{ null, null, null };
                while (true) {
                    const f = try p.next();
                    switch (f.tag) {
                        .r_brace => break,
                        .comma => continue,
                        .ident => {},
                        else => return p.fail(error.Malformed, f.line, f.text),
                    }
                    const slot = for ([_][]const u8{ "by", "at", "text" }, 0..) |name, i| {
                        if (std.mem.eql(u8, f.text, name)) break &c[i];
                    } else return p.fail(error.Unsupported, f.line, f.text);
                    if (slot.* != null) return p.fail(error.Malformed, f.line, f.text);
                    _ = try p.expect(.colon);
                    slot.* = try p.string();
                }
                const by = c[0] orelse return p.fail(error.Malformed, k.line, "comment");
                const at = c[1] orelse return p.fail(error.Malformed, k.line, "comment");
                if (by.len == 0) return p.fail(error.Malformed, k.line, "comment");
                if (!document.validTime(at)) return p.fail(error.Malformed, k.line, at);
                try list.append(p.a, .{ .by = by, .at = at, .text = c[2] orelse return p.fail(error.Malformed, k.line, "comment") });
                continue;
            }
            const slot = if (std.mem.eql(u8, k.text, "resolved-by"))
                &t.resolved_by
            else if (std.mem.eql(u8, k.text, "resolved-at"))
                &t.resolved_at
            else
                return p.fail(error.Unsupported, k.line, k.text);
            if (slot.len > 0) return p.fail(error.Malformed, k.line, k.text);
            _ = try p.expect(.colon);
            slot.* = try p.string();
            if (slot.len == 0) return p.fail(error.Malformed, k.line, k.text);
        }
        // Resolved needs both who and when; a thread holds at least one comment.
        if ((t.resolved_by.len > 0) != (t.resolved_at.len > 0) or list.items.len == 0) return p.fail(error.Malformed, line, thread_word);
        if (t.resolved_at.len > 0 and !document.validTime(t.resolved_at)) return p.fail(error.Malformed, line, t.resolved_at);
        t.comments = list.items;
        const inside = try p.takeComments();
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(p.a, comments);
        try all.appendSlice(p.a, inside);
        return .{ .thread = t, .comments = all.items, .line = line };
    }

    fn string(p: *Parser) (Error || Allocator.Error)![]const u8 {
        return p.unescape(try p.expect(.string));
    }

    fn parseTokens(p: *Parser, g: *Group) (Error || Allocator.Error)!void {
        while (true) {
            const t = try p.next();
            switch (t.tag) {
                .r_brace => break,
                .comma => continue,
                .ident => {},
                else => return p.fail(error.Malformed, t.line, t.text),
            }
            // A mode names the tokens it changes by group: `colors.ink`.
            const name = if (g.mode) try p.qualified(t) else try p.identifier(t);
            if (g.find(name) != null) return p.fail(error.Malformed, t.line, name);
            const comments = try p.takeComments();
            _ = try p.expect(.colon);
            const value = try p.parseValue(t.line, true);
            switch (value) {
                .number, .color, .string, .ref => {},
                else => return p.fail(error.TypeMismatch, t.line, name),
            }
            try g.entries.append(p.a, .{ .name = name, .value = value, .comments = comments, .line = t.line });
        }
        g.trailing = try p.takeComments();
    }

    fn parseValue(p: *Parser, line: usize, in_tokens: bool) (Error || Allocator.Error)!Value {
        const t = try p.next();
        switch (t.tag) {
            .number => {
                const digits = if (std.mem.endsWith(u8, t.text, "px")) t.text[0 .. t.text.len - 2] else t.text;
                const v = std.fmt.parseFloat(f32, digits) catch return p.fail(error.Malformed, t.line, t.text);
                if (!std.math.isFinite(v)) return p.fail(error.Malformed, t.line, t.text);
                return .{ .number = v };
            },
            .string => return .{ .string = try p.unescape(t) },
            .color => return .{ .color = parseColor(t.text) orelse return p.fail(error.Malformed, t.line, t.text) },
            .enum_literal => {
                if (std.meta.stringToEnum(TextAlign, t.text[1..])) |v| return .{ .text_align = v };
                if (std.meta.stringToEnum(ImageFit, t.text[1..])) |v| return .{ .image_fit = v };
                if (std.meta.stringToEnum(WrapStyle, t.text[1..])) |v| return .{ .wrap_style = v };
                return p.fail(error.Unsupported, t.line, t.text);
            },
            .ident => {
                if (std.mem.eql(u8, t.text, "none")) return .{ .color = null };
                if (std.mem.eql(u8, t.text, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, t.text, "false")) return .{ .boolean = false };
                // `token` in a group, `group.token`, or `Alias.group.token`.
                if (std.mem.findScalarLast(u8, t.text, '.')) |dot| {
                    if (!dotted(t.text, 1) and !dotted(t.text, 2)) {
                        return p.fail(if (dotted(t.text, 3)) error.Unsupported else error.Malformed, t.line, t.text);
                    }
                    return .{ .ref = .{ .group = t.text[0..dot], .name = t.text[dot + 1 ..] } };
                }
                if (!in_tokens) return p.fail(error.UnknownReference, t.line, t.text);
                return .{ .ref = .{ .group = "", .name = t.text } };
            },
            // Structured values such as `border: {...}` or `point(0, 4)`.
            .l_brace, .l_bracket => return p.fail(error.Unsupported, t.line, t.text),
            else => return p.fail(error.Malformed, if (t.tag == .eof) line else t.line, t.text),
        }
    }

    fn unescape(p: *Parser, t: Token) (Error || Allocator.Error)![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i < t.text.len - 1) : (i += 1) {
            const c = t.text[i];
            if (c != '\\') {
                try out.append(p.a, c);
                continue;
            }
            i += 1;
            try out.append(p.a, switch (t.text[i]) {
                '\\' => '\\',
                '"' => '"',
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => return p.fail(error.Malformed, t.line, t.text),
            });
        }
        if (!std.unicode.utf8ValidateSlice(out.items)) return p.fail(error.Malformed, t.line, "");
        return out.items;
    }
};

/// Opens a comment thread in a body, so no child layer may have it as name.
const thread_word = "thread";

const variants_word = "variants";

const with_variant_word = "with-variant";
/// Opens a page at the top level when a title follows: `page "Home" {`.
const page_word = "page";

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// Whether `s` is `dots` + 1 nonempty names joined by dots.
fn dotted(s: []const u8, dots: usize) bool {
    var it = std.mem.splitScalar(u8, s, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) if (part.len == 0) return false;
    return n == dots + 1;
}

/// The file name extension of a design.
pub const extension = ".kw";
/// The deprecated extension, which designs and imports may still use.
pub const legacy_extension = ".kannwas";

/// Whether the file name or path `name` ends in a design extension, with
/// something before it.
pub fn isDesignName(name: []const u8) bool {
    inline for (.{ extension, legacy_extension }) |ext|
        if (std.mem.endsWith(u8, name, ext) and name.len > ext.len) return true;
    return false;
}

/// An import path: relative, with `/` between folders, to a `.kw` or
/// `.kw` file.
fn validImportPath(path: []const u8) bool {
    if (!isDesignName(path)) return false;
    if (path[0] == '/' or std.mem.findScalar(u8, path, '\\') != null or std.mem.findScalar(u8, path, 0) != null) return false;
    // No drive letters or URLs.
    return std.mem.findScalar(u8, path, ':') == null;
}

pub fn parseKind(s: []const u8) ?Kind {
    if (std.mem.eql(u8, s, "frame")) return .rect;
    if (std.mem.eql(u8, s, "ellipse")) return .ellipse;
    if (std.mem.eql(u8, s, "text")) return .text;
    if (std.mem.eql(u8, s, "vector")) return .vector;
    return null;
}

fn kindText(k: Kind) []const u8 {
    return switch (k) {
        .rect => "frame",
        .ellipse => "ellipse",
        .text => "text",
        .vector => "vector",
    };
}

/// `#RGB`, `#RRGGBB` or `#RRGGBBAA`.
pub fn parseColor(s: []const u8) ?Color {
    if (s.len < 1 or s[0] != '#') return null;
    const h = s[1..];
    const v = std.fmt.parseInt(u32, h, 16) catch return null;
    return switch (h.len) {
        3 => .{ .r = @as(u8, @truncate(v >> 8 & 0xF)) * 17, .g = @as(u8, @truncate(v >> 4 & 0xF)) * 17, .b = @as(u8, @truncate(v & 0xF)) * 17 },
        6 => Color.hex(@truncate(v)),
        8 => .{ .r = @truncate(v >> 24), .g = @truncate(v >> 16), .b = @truncate(v >> 8), .a = @truncate(v) },
        else => null,
    };
}

// ---- resolving ---------------------------------------------------------

const Resolver = struct {
    src: *Source,
    a: Allocator,
    diag: ?*Diagnostics,
    /// The file being resolved: names in it are looked up in its scope.
    file: *File,
    layers: usize = 0,

    fn fail(r: *Resolver, err: Error, line: usize, what: []const u8) Error {
        return r.failIn(r.file, err, line, what);
    }

    fn failIn(r: *Resolver, f: *File, err: Error, line: usize, what: []const u8) Error {
        if (r.diag) |d| {
            d.set(line, what);
            if (f != &r.src.root) d.setFile(f.path);
        }
        return err;
    }

    /// The token `ref` names in `scope`; a reference without a group, an
    /// alias in a token group, names a token of `home`.
    fn find(r: *Resolver, scope: *File, home: ?*Group, ref: Ref, line: usize) Error!*TokenEntry {
        const g = if (ref.group.len == 0) home else scope.group(ref.group);
        if (g) |gg| if (gg.find(ref.name)) |e| return e;
        var buf: [64]u8 = undefined;
        const group_name = if (ref.group.len == 0) (if (home) |h| h.name else "") else ref.group;
        const full = std.mem.print(&buf, "{s}.{s}", .{ group_name, ref.name }) catch ref.name;
        return r.failIn(scope, error.UnknownReference, line, full);
    }

    /// What `e` gives in the active mode, through any aliases.
    fn resolve(r: *Resolver, e: *TokenEntry) Error!Value {
        switch (e.state) {
            .resolved => return e.resolved,
            .resolving => return r.failIn(e.group.file, error.CircularReference, e.line, e.name),
            .unresolved => {},
        }
        e.state = .resolving;
        if (e.value == .ref) e.value.ref.target = try r.find(e.group.file, e.group, e.value.ref, e.line);
        // In a mode that changes it, the mode's value; aliases there name
        // tokens of the same group, as in the group.
        e.resolved = if (e.mode) |m| switch (m.value) {
            .ref => |*inner| blk: {
                inner.target = try r.find(e.mode_file, e.group, inner.*, m.line);
                break :blk try r.resolve(inner.target.?);
            },
            else => m.value,
        } else switch (e.value) {
            .ref => |inner| try r.resolve(inner.target.?),
            else => e.value,
        };
        e.state = .resolved;
        return e.resolved;
    }

    /// Binds the token `v` refers to, if any, and checks it gives `key`
    /// a value of its type.
    fn bind(r: *Resolver, v: *Value, key: Key, line: usize) Error!void {
        if (v.* != .ref) return;
        const t = try r.find(r.file, null, v.ref, line);
        v.ref.target = t;
        if ((try r.resolve(t)).valueType().? != key.valueType()) return r.fail(error.TypeMismatch, line, key.text());
    }

    /// The token a mode's entry, such as `colors.ink` or
    /// `Colors.colors.ink`, gives a value.
    fn checkArtboard(r: *Resolver, n: *Node) Error!void {
        for (n.props.items) |*pr| {
            if (!pr.key.allowed(null)) return r.fail(error.Unsupported, pr.line, pr.key.text());
            try r.bind(&pr.value, pr.key, pr.line);
        }
        try r.checkThreads(n, null);
    }

    /// Each thread is about the layer or a property `kind` has; null is the
    /// artboard.
    fn checkThreads(r: *Resolver, n: *const Node, kind: ?Kind) Error!void {
        for (n.threads) |t| {
            const p = t.thread.property;
            if (p.len > 0 and !Key.parse(p).?.allowed(kind)) return r.fail(error.Unsupported, t.line, p);
        }
    }

    fn modeTarget(r: *Resolver, mode: *Group, e: *const TokenEntry) Error!*TokenEntry {
        const dot = std.mem.findScalarLast(u8, e.name, '.').?;
        return r.find(mode.file, null, .{ .group = e.name[0..dot], .name = e.name[dot + 1 ..] }, e.line);
    }

    /// Sets `base_node` on `n` and everything inside it.
    fn bindBases(r: *Resolver, n: *Node) Error!void {
        if (n.base) |b| n.base_node = r.file.layer(b) orelse return r.fail(error.UnknownReference, n.line, b);
        if (n.with_variant) |v| n.with_variant_node = r.file.layer(v) orelse return r.fail(error.UnknownReference, n.with_variant_line, v);
        for (n.children.items) |c| try r.bindBases(c);
    }

    /// The node and its bases, most specific first.
    fn chainOf(r: *Resolver, n: *Node, out: *std.ArrayList(*Node)) (Error || Allocator.Error)!void {
        var cur = n;
        while (true) {
            for (out.items) |seen| if (seen == cur) return r.fail(error.CircularReference, n.line, cur.name);
            try out.append(r.a, cur);
            const base = cur.base_node orelse break;
            if (base.kind != cur.kind) return r.failIn(cur.file, error.TypeMismatch, cur.line, cur.base.?);
            cur = base;
        }
    }

    /// Orders the file's top-level layers so every base comes before its
    /// instances. Bases in imported files are ready already.
    fn order(r: *Resolver, out: *std.ArrayList(*Node)) (Error || Allocator.Error)!void {
        var state: std.AutoHashMapUnmanaged(*Node, bool) = .empty;
        for (r.file.items.items) |it| if (it == .layer) try r.visit(it.layer, &state, out);
    }

    fn visit(r: *Resolver, top: *Node, state: *std.AutoHashMapUnmanaged(*Node, bool), out: *std.ArrayList(*Node)) (Error || Allocator.Error)!void {
        if (state.get(top)) |done| {
            if (done) return;
            return r.fail(error.CircularReference, top.line, top.name);
        }
        try state.put(r.a, top, false);
        try r.visitBases(top, state, out);
        try state.put(r.a, top, true);
        try out.append(r.a, top);
    }

    fn visitBases(r: *Resolver, n: *Node, state: *std.AutoHashMapUnmanaged(*Node, bool), out: *std.ArrayList(*Node)) (Error || Allocator.Error)!void {
        if (n.base_node) |b| if (b.file == r.file) try r.visit(b, state, out);
        if (n.with_variant_node) |v| if (v.file == r.file) try r.visit(v, state, out);
        for (n.children.items) |c| try r.visitBases(c, state, out);
    }

    /// Builds the drawn layer for `chain` under `head`, creating empty
    /// override nodes for copied children so each has a node for its edits.
    fn expand(r: *Resolver, chain: []*Node, top: *Node) (Error || Allocator.Error)!*Entry {
        r.layers += 1;
        if (r.layers > max_layers) return r.fail(error.Unsupported, top.line, "too many layers");
        const head = chain[0];
        var kind: ?Kind = null;
        for (chain) |n| if (n.kind) |k| {
            kind = k;
            break;
        };
        for (head.props.items) |*p| {
            if (!p.key.allowed(kind.?)) return r.fail(error.Unsupported, p.line, p.key.text());
            try r.bind(&p.value, p.key, p.line);
        }
        try r.checkThreads(head, kind);

        const kids = try r.kidChains(chain);
        const e = try r.a.create(Entry);
        e.* = .{ .head = head, .chain = chain, .kind = kind.?, .top = top };
        head.entry = e;
        const children = try r.a.alloc(*Entry, kids.len);
        for (kids, children) |*k, *c| c.* = try r.expand(k.chain.items, top);
        e.children = children;
        return e;
    }

    const Child = struct { name: []const u8, chain: std.ArrayList(*Node) };

    /// The chains of the children of the layer `chain` draws: the deepest
    /// base's declarations first, then each more specific node's overrides
    /// in front of the chain they override. Creates an empty override node
    /// in the head for each child that has none, so each has a node for
    /// its edits.
    fn kidChains(r: *Resolver, chain: []*Node) (Error || Allocator.Error)![]Child {
        const head = chain[0];
        var kids: std.ArrayList(Child) = .empty;
        var i = chain.len;
        while (i > 0) {
            i -= 1;
            for (chain[i].children.items) |c| {
                if (c.kind != null) {
                    var sub: std.ArrayList(*Node) = .empty;
                    try r.chainOf(c, &sub);
                    try kids.append(r.a, .{ .name = c.name, .chain = sub });
                    continue;
                }
                for (kids.items) |*k| {
                    if (std.mem.eql(u8, k.name, c.name)) {
                        try k.chain.insert(r.a, 0, c);
                        break;
                    }
                } else return r.fail(error.UnknownReference, c.line, c.name);
            }
        }
        for (kids.items) |*k| if (head.child(k.name) != k.chain.items[0]) {
            const o = try r.a.create(Node);
            o.* = .{ .name = k.name, .file = head.file };
            try head.children.append(r.a, o);
            try k.chain.insert(r.a, 0, o);
        };
        for (kids.items) |*k| try r.withVariant(&k.chain);
        return kids.items;
    }

    /// Rebuilds the chains of `e` and the layers inside it from `chain`,
    /// after a layer changed what it builds on, and remakes the baseline
    /// of each layer whose chain changed. Adds those layers to `changed`
    /// with their baselines from before.
    fn rebuild(r: *Resolver, e: *Entry, chain: []*Node, px: f32, py: f32, changed: *std.ArrayList(Rebased)) (Error || Allocator.Error)!void {
        if (!std.mem.eql(*Node, e.chain, chain)) {
            e.chain = chain;
            const old = e.base;
            var s = shapeOf(e, px, py);
            s.id = old.id;
            s.parent = old.parent;
            s.x = old.x;
            s.y = old.y;
            s.component = try shownComponent(r.a, e);
            e.base = try keepStrings(r.a, old, s);
            try changed.append(r.a, .{ .entry = e, .old = old });
        }
        for (try r.kidChains(chain)) |k| for (e.children) |c| if (c.head == k.chain.items[0]) {
            try r.rebuild(c, k.chain.items, e.base.x, e.base.y, changed);
            break;
        };
    }

    /// Applies the most specific `@with-variant` among the overrides in
    /// front of the declaration in `chain`: the declaration then builds on
    /// that member of its component's variant family instead.
    fn withVariant(r: *Resolver, chain: *std.ArrayList(*Node)) (Error || Allocator.Error)!void {
        var pick: ?*Node = null;
        const at = for (chain.items, 0..) |n, i| {
            if (n.kind != null) break i;
            if (pick == null and n.with_variant_node != null) pick = n;
        } else unreachable;
        const o = pick orelse return;
        const decl = chain.items[at];
        const target = o.with_variant_node.?;
        const component = decl.base_node orelse return r.failIn(o.file, error.NotVariant, o.with_variant_line, o.with_variant.?);
        if (familyRoot(target) != familyRoot(component)) return r.failIn(o.file, error.NotVariant, o.with_variant_line, o.with_variant.?);
        if (target.kind != decl.kind) return r.failIn(o.file, error.TypeMismatch, o.with_variant_line, o.with_variant.?);
        chain.shrinkRetainingCapacity(at + 1);
        var sub: std.ArrayList(*Node) = .empty;
        try r.chainOf(target, &sub);
        try chain.appendSlice(r.a, sub.items);
    }
};

fn evalValue(v: Value) Value {
    return if (v == .ref) v.ref.target.?.resolved else v;
}

/// The value `chain` gives `key`, or null when no node sets it. A layer's
/// name and position belong to it and do not pass from a component to its
/// instances.
fn lookup(chain: []const *Node, key: Key) ?Value {
    for (chain) |n| {
        if (n.prop(key)) |p| return evalValue(p.value);
        if (n.kind != null and isLocal(key)) return if (key == .name) .{ .string = n.name } else null;
    }
    return null;
}

fn isLocal(key: Key) bool {
    return key == .name or key == .left or key == .top;
}

/// Whether the value `chain` gives `key` is written as a reference to
/// `ref`'s token.
fn refersTo(chain: []const *Node, key: Key, ref: Ref) bool {
    for (chain) |n| {
        if (n.prop(key)) |p| return p.value == .ref and p.value.ref.target == ref.target;
        if (n.kind != null and isLocal(key)) return false;
    }
    return false;
}

/// The token the design's own file names `token`, such as "colors.accent"
/// or, through an import, "Colors.colors.accent".
fn tokenNamed(src: *Source, token: []const u8) ?Ref {
    const dot = std.mem.findScalarLast(u8, token, '.') orelse return null;
    const g = src.root.group(token[0..dot]) orelse return null;
    const t = g.find(token[dot + 1 ..]) orelse return null;
    return .{ .group = token[0..dot], .name = t.name, .target = t };
}

/// The token `picks` has for `key` of layer `id`, or of the artboard, while
/// it gives the value `now`.
fn pickedRef(src: *Source, picks: []const document.TokenPick, id: Id, key: Key, now: Value) ?Ref {
    for (picks) |p| if (p.id == id and std.mem.eql(u8, p.property, key.text())) {
        const ref = tokenNamed(src, p.token) orelse return null;
        const v = ref.target.?.resolved;
        return if (v.valueType() == key.valueType() and v.equals(now, key)) ref else null;
    };
    return null;
}

fn defaultValue(key: Key) Value {
    const s: Shape = .{ .id = 0, .kind = .rect, .name = "", .x = 0, .y = 0, .w = 0, .h = 0 };
    return switch (key) {
        .left, .top, .width, .height => .{ .number = 0 },
        .fill => .{ .color = s.fill },
        .stroke => .{ .color = s.stroke },
        .stroke_width => .{ .number = s.stroke_width },
        .opacity => .{ .number = s.opacity },
        .corner_radius => .{ .number = s.corner_radius },
        .contents => .{ .string = s.text },
        .font_size => .{ .number = s.font_size },
        .@"align" => .{ .text_align = s.text_align },
        .visible => .{ .boolean = s.visible },
        .locked => .{ .boolean = s.locked },
        .name, .background, .mode => unreachable,
        inline else => |k| shapeValue(s, k, 0, 0),
    };
}

fn resolved(chain: []const *Node, key: Key) Value {
    return lookup(chain, key) orelse defaultValue(key);
}

/// A shape's value for `key`, with positions relative to `px`, `py`.
fn shapeValue(s: Shape, key: Key, px: f32, py: f32) Value {
    return switch (key) {
        .name => .{ .string = s.name },
        .left => .{ .number = s.x - px },
        .top => .{ .number = s.y - py },
        .width => .{ .number = s.w },
        .height => .{ .number = s.h },
        .fill => .{ .color = s.fill },
        .stroke => .{ .color = s.stroke },
        .stroke_width => .{ .number = s.stroke_width },
        .opacity => .{ .number = s.opacity },
        .corner_radius => .{ .number = s.corner_radius },
        .contents => .{ .string = s.text },
        .font_size => .{ .number = s.font_size },
        .@"align" => .{ .text_align = s.text_align },
        .visible => .{ .boolean = s.visible },
        .locked => .{ .boolean = s.locked },
        .font_family => .{ .string = s.font_family },
        .font_weight => .{ .number = s.font_weight },
        .letter_spacing => .{ .number = s.letter_spacing },
        .line_height => .{ .number = s.line_height },
        .italic => .{ .boolean = s.italic },
        .wrap => .{ .boolean = s.wrap },
        .text_wrap_style => .{ .wrap_style = s.wrap_style },
        .strong_weight => .{ .number = s.strong_weight },
        .strong_family => .{ .string = s.strong_family },
        .strong_size => .{ .number = s.strong_size },
        .text_indent => .{ .number = s.text_indent },
        .path => .{ .string = s.path },
        .gradient => .{ .string = s.gradient },
        .stroke_dash => .{ .number = s.stroke_dash },
        .stroke_gap => .{ .number = s.stroke_gap },
        .stroke_round => .{ .boolean = s.stroke_round },
        .image => .{ .string = s.image },
        .image_fit => .{ .image_fit = s.image_fit },
        .clip => .{ .boolean = s.clip },
        .shadow => .{ .color = s.shadow },
        .shadow_x => .{ .number = s.shadow_x },
        .shadow_y => .{ .number = s.shadow_y },
        .shadow_blur => .{ .number = s.shadow_blur },
        .backdrop_blur => .{ .number = s.backdrop_blur },
        .reflow => .{ .boolean = s.reflow },
        .underline_thickness => .{ .number = s.underline_thickness },
        .underline_offset => .{ .number = s.underline_offset },
        .underline_color => .{ .color = s.underline_color },
        .@"inline" => .{ .boolean = s.@"inline" },
        .fade_top => .{ .number = s.fade_top },
        .fade_bottom => .{ .number = s.fade_bottom },
        .fade_left => .{ .number = s.fade_left },
        .fade_right => .{ .number = s.fade_right },
        .background, .mode => unreachable,
    };
}

fn shapeOf(e: *Entry, px: f32, py: f32) Shape {
    const c = e.chain;
    return .{
        .id = 0,
        .kind = e.kind,
        .name = resolved(c, .name).string,
        .x = px + resolved(c, .left).number,
        .y = py + resolved(c, .top).number,
        .w = resolved(c, .width).number,
        .h = resolved(c, .height).number,
        .fill = resolved(c, .fill).color,
        .stroke = resolved(c, .stroke).color,
        .stroke_width = resolved(c, .stroke_width).number,
        .opacity = resolved(c, .opacity).number,
        .corner_radius = if (e.kind == .rect) resolved(c, .corner_radius).number else 0,
        .text = if (e.kind == .text) resolved(c, .contents).string else "",
        .font_size = if (e.kind == .text) resolved(c, .font_size).number else 16,
        .text_align = if (e.kind == .text) resolved(c, .@"align").text_align else .left,
        .font_family = if (e.kind == .text) resolved(c, .font_family).string else "",
        .font_weight = if (e.kind == .text) resolved(c, .font_weight).number else 400,
        .letter_spacing = if (e.kind == .text) resolved(c, .letter_spacing).number else 0,
        .line_height = if (e.kind == .text) resolved(c, .line_height).number else 1.2,
        .italic = if (e.kind == .text) resolved(c, .italic).boolean else false,
        .wrap = if (e.kind == .text) resolved(c, .wrap).boolean else false,
        .wrap_style = if (e.kind == .text) resolved(c, .text_wrap_style).wrap_style else .auto,
        .strong_weight = if (e.kind == .text) resolved(c, .strong_weight).number else 0,
        .strong_family = if (e.kind == .text) resolved(c, .strong_family).string else "",
        .strong_size = if (e.kind == .text) resolved(c, .strong_size).number else 0,
        .text_indent = if (e.kind == .text) resolved(c, .text_indent).number else 0,
        .path = if (e.kind == .vector) resolved(c, .path).string else "",
        .gradient = if (Key.gradient.allowed(e.kind)) resolved(c, .gradient).string else "",
        .stroke_dash = if (e.kind == .vector) resolved(c, .stroke_dash).number else 0,
        .stroke_gap = if (e.kind == .vector) resolved(c, .stroke_gap).number else 0,
        .stroke_round = if (e.kind == .vector) resolved(c, .stroke_round).boolean else false,
        .image = if (Key.image.allowed(e.kind)) resolved(c, .image).string else "",
        .image_fit = if (Key.image_fit.allowed(e.kind)) resolved(c, .image_fit).image_fit else .cover,
        .clip = if (e.kind == .rect) resolved(c, .clip).boolean else false,
        .shadow = if (Key.shadow.allowed(e.kind)) resolved(c, .shadow).color else null,
        .shadow_x = if (Key.shadow.allowed(e.kind)) resolved(c, .shadow_x).number else 0,
        .shadow_y = if (Key.shadow.allowed(e.kind)) resolved(c, .shadow_y).number else 4,
        .shadow_blur = if (Key.shadow.allowed(e.kind)) resolved(c, .shadow_blur).number else 12,
        .backdrop_blur = if (e.kind == .rect) resolved(c, .backdrop_blur).number else 0,
        .reflow = if (e.kind == .rect) resolved(c, .reflow).boolean else false,
        .underline_thickness = if (e.kind == .text) resolved(c, .underline_thickness).number else 0,
        .underline_offset = if (e.kind == .text) resolved(c, .underline_offset).number else 0,
        .underline_color = if (e.kind == .text) resolved(c, .underline_color).color else null,
        .@"inline" = e.kind != .text and resolved(c, .@"inline").boolean,
        .fade_top = if (Key.fade_top.allowed(e.kind)) resolved(c, .fade_top).number else 0,
        .fade_bottom = if (Key.fade_bottom.allowed(e.kind)) resolved(c, .fade_bottom).number else 0,
        .fade_left = if (Key.fade_left.allowed(e.kind)) resolved(c, .fade_left).number else 0,
        .fade_right = if (Key.fade_right.allowed(e.kind)) resolved(c, .fade_right).number else 0,
        .visible = resolved(c, .visible).boolean,
        .locked = resolved(c, .locked).boolean,
    };
}

fn checkShape(r: *Resolver, e: *Entry, s: Shape) Error!void {
    const line = e.head.line;
    if (s.w < 0 or s.h < 0 or s.stroke_width < 0 or s.corner_radius < 0 or s.opacity < 0 or s.opacity > 1 or s.font_size <= 0 or
        s.font_weight < 1 or s.font_weight > 1000 or s.line_height <= 0 or s.strong_weight < 0 or s.strong_weight > 1000 or s.strong_size < 0 or s.stroke_dash < 0 or s.stroke_gap < 0 or s.shadow_blur < 0 or s.backdrop_blur < 0 or
        !inUnit(s.fade_top) or !inUnit(s.fade_bottom) or !inUnit(s.fade_left) or !inUnit(s.fade_right))
        return r.fail(error.Malformed, line, e.head.name);
    if (!path_data.valid(s.path)) return r.fail(error.Malformed, line, "path");
    if (!gradient.valid(s.gradient)) return r.fail(error.Malformed, line, "gradient");
    if (s.image.len > 0 and !isImageUrl(s.image)) return r.fail(error.Malformed, line, "image");
}

fn inUnit(v: f32) bool {
    return v >= 0 and v <= 1;
}

/// Whether `s` is a `data:` URL of a PNG or JPEG picture, in base64.
pub fn isImageUrl(s: []const u8) bool {
    for ([_][]const u8{ "data:image/png;base64,", "data:image/jpeg;base64," }) |prefix| {
        if (std.mem.startsWith(u8, s, prefix)) return true;
    }
    return false;
}

fn addShapes(r: *Resolver, doc: *Document, e: *Entry, parent: ?Id, px: f32, py: f32) (Error || Allocator.Error)!void {
    var s = shapeOf(e, px, py);
    s.component = try shownComponent(r.a, e);
    // Frames carry their children and instances their parts when moved.
    s.parent = parent;
    try checkShape(r, e, s);
    e.id = try doc.insert(s);
    try loadThreads(r, doc, e.head, e.id);
    e.base = try cloneShape(r.a, s);
    e.base.id = e.id;
    try r.src.entries.put(r.a, e.id, e);
    for (e.children) |c| try addShapes(r, doc, c, e.id, s.x, s.y);
}

/// Gives layer `id`, or the artboard, the threads written in `n`.
fn loadThreads(r: *Resolver, doc: *Document, n: *const Node, id: Id) Allocator.Error!void {
    if (n.threads.len == 0) return;
    const list = try r.a.alloc(document.Thread, n.threads.len);
    for (n.threads, list) |t, *slot| slot.* = t.thread;
    doc.setThreads(id, list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownShape => unreachable, // the artboard, or inserted
    };
}

/// `s`, its strings copied to `a`; its image is the source's own already.
fn cloneShape(a: Allocator, s: Shape) Allocator.Error!Shape {
    var c = try keepStrings(a, .{ .id = 0, .kind = s.kind, .name = "", .x = 0, .y = 0, .w = 0, .h = 0, .image = s.image }, s);
    c.image = s.image;
    return c;
}

/// `s` with its strings in `a`, reusing those of `old` that are the same.
fn keepStrings(a: Allocator, old: ?Shape, s: Shape) Allocator.Error!Shape {
    var c = s;
    inline for (Shape.strings ++ .{"image"}) |f| {
        const same = if (old) |o| std.mem.eql(u8, @field(o, f), @field(s, f)) else false;
        @field(c, f) = if (same) @field(old.?, f) else try a.dupe(u8, @field(s, f));
    }
    return c;
}

/// How the reader gets the files a design imports.
pub const Files = struct {
    ctx: *const anyopaque,
    /// The design's own file name, so a file that
    /// imports it back is a cycle.
    name: []const u8,
    /// Reads the whole file at `path`, relative to the design's folder,
    /// allocating from `a`: FileNotFound when it is missing or unreadable.
    readFn: *const fn (ctx: *const anyopaque, a: Allocator, path: []const u8) (error{FileNotFound} || Allocator.Error)![]const u8,
};

/// Reads the version 2 text after the header line into a new document and
/// the source it came from. `text` may be freed on return. `first_line` is
/// the line number of `text[0]`. A design that imports files needs `files`.
pub fn read(gpa: Allocator, text: []const u8, first_line: usize, diag: ?*Diagnostics) (Error || Allocator.Error)!struct { Document, *Source } {
    return readFiles(gpa, text, first_line, null, diag);
}

/// `read`, for a design whose imports `files` reads.
pub fn readFiles(gpa: Allocator, text: []const u8, first_line: usize, files: ?Files, diag: ?*Diagnostics) (Error || Allocator.Error)!struct { Document, *Source } {
    const src = try Source.create(gpa);
    errdefer src.destroy();
    const a = src.arena();
    if (files) |f| src.root.path = f.name;
    // Names, keys and references point into the text, so the source keeps
    // its own copy and callers may free theirs on return.
    var loader: Loader = .{ .src = src, .files = files, .diag = diag };
    try loader.load(&src.root, try a.dupe(u8, text), first_line);

    // Each imported file is checked as a design of its own, in the mode
    // of the design that imports it, before the files that import it.
    const all = try a.alloc(*File, src.imported.items.len + 1);
    @memcpy(all[0..src.imported.items.len], src.imported.items);
    all[all.len - 1] = &src.root;
    var r: Resolver = .{ .src = src, .a = a, .diag = diag, .file = &src.root };
    for (all) |f| {
        r.file = f;
        try checkScope(&r, f);
        for (f.items.items) |it| switch (it) {
            .group => |g| for (g.entries.items) |*e| {
                e.group = g;
            },
            .layer => |n| try r.bindBases(n),
            .artboard, .import, .page => {},
        };
        // A variant is an instance of the layer that lists it.
        for (f.items.items) |it| if (it == .layer) if (it.layer.variant_of) |base| {
            if (it.layer.base_node != base) return r.fail(error.NotVariant, base.variants_line, it.layer.name);
        };
    }

    r.file = &src.root;
    if (src.artboard()) |n| if (n.prop(.mode)) |pr| if (pr.value == .string and pr.value.string.len > 0) {
        src.active = pr.value.string;
        var found = false;
        var modes = src.modeGroups();
        while (modes.next()) |g| if (std.mem.eql(u8, g.name, src.active)) {
            found = true;
            for (g.entries.items) |*e| {
                const t = try r.modeTarget(g, e);
                if (t.mode != null) return r.failIn(g.file, error.Conflict, e.line, e.name);
                t.mode = e;
                t.mode_file = g.file;
            }
        };
        if (!found) return r.fail(error.UnknownReference, pr.line, src.active);
    };

    for (all) |f| {
        r.file = f;
        r.layers = 0;
        for (f.items.items) |it| switch (it) {
            .group => |g| for (g.entries.items) |*e| {
                if (!g.mode) {
                    _ = try r.resolve(e);
                    continue;
                }
                // Each token a mode changes exists, and so does what it
                // refers to.
                const t = try r.modeTarget(g, e);
                const was = try r.resolve(t);
                if (e.value == .ref) {
                    e.value.ref.target = try r.find(f, t.group, e.value.ref, e.line);
                    const v = try r.resolve(e.value.ref.target.?);
                    if (v.valueType() != was.valueType()) return r.fail(error.TypeMismatch, e.line, e.name);
                } else if (e.value.valueType() != was.valueType()) return r.fail(error.TypeMismatch, e.line, e.name);
            },
            .artboard => |n| try r.checkArtboard(n),
            .page => |pg| if (pg.artboard) |n| try r.checkArtboard(n),
            .layer, .import => {},
        };

        var order: std.ArrayList(*Node) = .empty;
        try r.order(&order);
        for (order.items) |top| {
            var chain: std.ArrayList(*Node) = .empty;
            try r.chainOf(top, &chain);
            _ = try r.expand(chain.items, top);
        }
        // The design's own layers are checked as they are drawn below.
        if (f != &src.root) for (f.items.items) |it| if (it == .layer) try checkTree(&r, it.layer.entry.?, 0, 0);
    }

    var doc: Document = .init(gpa);
    errdefer doc.deinit();
    try doc.beginEdit();
    if (!src.paged()) {
        if (src.artboard()) |n| try loadArtboard(&r, &doc, n);
    }
    var pages: usize = 0;
    for (src.root.items.items) |it| switch (it) {
        .layer => |n| try addShapes(&r, &doc, n.entry.?, null, 0, 0),
        .page => |pg| {
            // Each page fills its own canvas, with history of its own.
            doc.clearHistory();
            if (pages == 0) {
                doc.renamePage(0, pg.title) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable, // checked when parsed
                };
            } else {
                const i = doc.addPage(pg.title) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable,
                };
                doc.showPage(i);
                const defaults: Document = .{ .gpa = gpa };
                doc.width = defaults.width;
                doc.height = defaults.height;
                doc.background = defaults.background;
            }
            pg.doc_id = doc.pageId(pages);
            pages += 1;
            try doc.beginEdit();
            if (pg.artboard) |n| try loadArtboard(&r, &doc, n);
        },
        .artboard, .group, .import => {},
    };
    doc.clearHistory();
    doc.showPage(0);
    doc.revision = 0;
    return .{ doc, src };
}

fn loadArtboard(r: *Resolver, doc: *Document, n: *Node) (Error || Allocator.Error)!void {
    if (n.prop(.width)) |pr| doc.width = evalValue(pr.value).number;
    if (n.prop(.height)) |pr| doc.height = evalValue(pr.value).number;
    if (n.prop(.background)) |pr| doc.background = evalValue(pr.value).color;
    if (doc.width <= 0 or doc.height <= 0) return r.fail(error.Malformed, n.line, "artboard");
    try loadThreads(r, doc, n, Document.artboard);
}

/// Checks the layers an imported file draws on its own canvas.
fn checkTree(r: *Resolver, e: *Entry, px: f32, py: f32) Error!void {
    const s = shapeOf(e, px, py);
    try checkShape(r, e, s);
    for (e.children) |c| try checkTree(r, c, s.x, s.y);
}

/// Refuses two things of one name in `f`'s scope: its own top-level
/// names, its imports' aliases, and the names unqualified imports bring in.
/// Modes are not in it: modes of one name are one mode.
fn checkScope(r: *Resolver, f: *File) (Error || Allocator.Error)!void {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(r.a);
    for (f.items.items) |it| switch (it) {
        .group => |g| try names.put(r.a, g.name, {}),
        .layer => |n| try names.put(r.a, n.name, {}),
        .artboard, .import, .page => {},
    };
    for (f.items.items) |it| if (it == .import) {
        const imp = it.import;
        if (imp.alias.len > 0) {
            if ((try names.getOrPut(r.a, imp.alias)).found_existing) return r.fail(error.Conflict, imp.line, imp.alias);
            continue;
        }
        for (imp.file.items.items) |x| {
            const name = switch (x) {
                .group => |g| if (g.exported and !g.mode) g.name else continue,
                .layer => |n| if (shared(n)) n.name else continue,
                .artboard, .import, .page => continue,
            };
            if ((try names.getOrPut(r.a, name)).found_existing) return r.fail(error.Conflict, imp.line, name);
        }
    };
}

/// Reads a file and, depth first, the files it imports, each once.
const Loader = struct {
    src: *Source,
    files: ?Files,
    diag: ?*Diagnostics,
    /// The files being read, the design first, to find import cycles.
    stack: std.ArrayList(*File) = .empty,

    fn fail(l: *Loader, f: *File, err: Error, line: usize, what: []const u8) Error {
        if (l.diag) |d| {
            d.set(line, what);
            if (f != &l.src.root) d.setFile(f.path);
        }
        return err;
    }

    /// Parses `text`, which the source owns, into `f`, then reads its
    /// imports.
    fn load(l: *Loader, f: *File, text: []const u8, first_line: usize) (Error || Allocator.Error)!void {
        const a = l.src.arena();
        var p: Parser = .{ .a = a, .file = f, .src = text, .line = first_line, .diag = l.diag };
        p.parseFile() catch |err| {
            if (l.diag) |d| if (f != &l.src.root) d.setFile(f.path);
            return err;
        };
        try l.stack.append(a, f);
        defer _ = l.stack.pop();
        for (f.items.items, 0..) |it, i| if (it == .import) {
            const imp = it.import;
            const dir = std.Io.Dir.path.dirnamePosix(f.path) orelse ".";
            const path = try std.Io.Dir.path.resolveAllocPosix(a, &.{ dir, imp.path });
            for (f.items.items[0..i]) |before| if (before == .import and std.mem.eql(u8, before.import.file.path, path)) {
                return l.fail(f, error.Conflict, imp.line, imp.path);
            };
            for (l.stack.items) |open| if (std.mem.eql(u8, open.path, path)) return l.fail(f, error.ImportCycle, imp.line, imp.path);
            imp.file = for (l.src.imported.items) |done| {
                if (std.mem.eql(u8, done.path, path)) break done;
            } else try l.read(f, imp, path);
        };
    }

    fn read(l: *Loader, from: *File, imp: *Import, path: []const u8) (Error || Allocator.Error)!*File {
        const a = l.src.arena();
        const files = l.files orelse return l.fail(from, error.Unsupported, imp.line, "import");
        const bytes = files.readFn(files.ctx, a, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return l.fail(from, error.MissingFile, imp.line, imp.path),
        };
        const f = try a.create(File);
        f.* = .{ .path = path };
        const nl = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
        var header_buf: [16]u8 = undefined;
        const header = std.mem.print(&header_buf, "kannwas {d}", .{version}) catch unreachable;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, bytes[0..nl], "\r"), header)) return l.fail(f, error.Malformed, 1, header);
        try l.load(f, bytes[@min(nl + 1, bytes.len)..], 2);
        try l.src.imported.append(a, f);
        return f;
    }
};

// ---- writing -----------------------------------------------------------

/// A node as it is written this time: a layer's children can move up when
/// their parent was deleted, and copies can turn into plain layers.
const Out = struct {
    node: *Node,
    children: std.ArrayList(*Out) = .empty,
    /// Paint position in the document, to order siblings.
    key: ?usize,
    /// Moved here from elsewhere, so it yields its name on a clash.
    moved: bool = false,
    /// The page a top-level layer is written on, in a file with pages.
    page: ?*Page = null,
    /// The variants a top-level layer's `@variants` lists that are still
    /// written.
    variants: []const []const u8 = &.{},
};

const Merge = struct {
    src: *Source,
    doc: *const Document,
    /// Every page's layers as the design places them, page after page,
    /// each page's in paint order.
    shapes: []const Shape,
    /// The index in `shapes` of each layer, and the page each is on.
    at: std.AutoHashMapUnmanaged(Id, usize) = .empty,
    page_at: []const usize,
    /// Output-only nodes; the source keeps nothing from here.
    tmp: Allocator,
    /// Top-level layers instances still build on.
    needed: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    /// The source page of each document page, in a file with pages.
    pages: []*Page = &.{},

    fn shape(m: *Merge, e: *Entry) ?Shape {
        const i = m.at.get(e.id) orelse return null;
        return m.shapes[i];
    }

    fn index(m: *Merge, e: *Entry) ?usize {
        return m.at.get(e.id);
    }

    fn threadsOf(m: *Merge, id: Id) []const document.Thread {
        const i = m.at.get(id) orelse return &.{};
        return m.doc.pageCanvas(m.page_at[i]).threadsOf(id);
    }

    fn persist(m: *Merge, v: Value) Allocator.Error!Value {
        return switch (v) {
            .string => |s| .{ .string = try m.src.arena().dupe(u8, s) },
            .ref => |r| .{ .ref = .{ .group = try m.src.arena().dupe(u8, r.group), .name = r.target.?.name, .target = r.target } },
            else => v,
        };
    }

    /// The token picked for `key` of layer `id` that gives its value `now`.
    fn pickOf(m: *Merge, id: Id, key: Key, now: Value) ?Ref {
        const i = m.at.get(id) orelse return null;
        return pickedRef(m.src, m.doc.pageCanvas(m.page_at[i]).picks, id, key, now);
    }

    /// Makes `n` refer to the token picked for `key`.
    fn pick(m: *Merge, n: *Node, key: Key, ref: Ref) Allocator.Error!void {
        const value = try m.persist(.{ .ref = ref });
        if (n.prop(key)) |p| {
            if (!p.picked) p.before = p.value;
            p.picked = true;
            p.value = value;
        } else try n.props.append(m.src.arena(), .{ .key = key, .value = value, .picked = true });
    }

    /// Takes back a token an earlier save wrote for `key` that is no longer
    /// picked, and returns whether there was one.
    fn unpick(n: *Node, key: Key) bool {
        for (n.props.items, 0..) |*p, i| if (p.key == key) {
            if (!p.picked) return false;
            if (p.before) |v| {
                p.value = v;
                p.picked = false;
                p.before = null;
            } else _ = n.props.orderedRemove(i);
            return true;
        };
        return false;
    }

    /// The value `e` would have for `key` if its head did not set it.
    fn inherited(e: *Entry, key: Key) Value {
        if (e.head.kind != null and isLocal(key)) return if (key == .name) .{ .string = e.head.name } else defaultValue(key);
        return resolved(e.chain[1..], key);
    }

    /// Makes `e` resolve `key` to `want`, keeping a token reference or an
    /// inherited value that already gives it.
    fn apply(m: *Merge, e: *Entry, key: Key, want: Value) Allocator.Error!void {
        if (e.head.prop(key)) |p| {
            if (evalValue(p.value).equals(want, key)) return;
            if (p.detached) |ref| if (evalValue(ref).equals(want, key)) {
                p.value = ref;
                p.detached = null;
                return;
            };
            if (p.value == .ref) p.detached = p.value;
            p.value = try m.persist(want);
        } else if (!inherited(e, key).equals(want, key)) {
            try e.head.props.append(m.src.arena(), .{ .key = key, .value = try m.persist(want) });
        }
    }

    /// Writes the fields the user changed since the last load or save.
    fn sync(m: *Merge, e: *Entry, s: Shape, px: f32, py: f32, parent_moved: bool) Allocator.Error!void {
        for (Key.fields(e.kind)) |key| {
            if (m.pickOf(e.id, key, shapeValue(s, key, px, py))) |ref| {
                if (!refersTo(e.chain, key, ref)) try m.pick(e.head, key, ref);
                continue;
            }
            const changed = unpick(e.head, key) or switch (key) {
                // Visibility is per layer: a hidden component does not
                // hide the instances the user sees.
                .visible => true,
                .left => parent_moved or s.x != e.base.x,
                .top => parent_moved or s.y != e.base.y,
                else => !shapeValue(s, key, 0, 0).equals(shapeValue(e.base, key, 0, 0), key),
            };
            if (changed) try m.apply(e, key, shapeValue(s, key, px, py));
        }
        e.base = try keepStrings(m.src.arena(), e.base, s);
        e.head.threads = try threadsFor(e.head.threads, m.threadsOf(e.id), m.src.arena());
    }

    /// The threads the document has for layer `id`, as nodes allocated from
    /// `a`: `old`, the threads written before, when they are the same, and
    /// otherwise each keeping the `//` comments of the thread it was.
    fn threadsFor(old: []const ThreadNode, want: []const document.Thread, a: Allocator) Allocator.Error![]const ThreadNode {
        if (want.len == old.len) {
            for (want, old) |t, o| {
                if (!t.equals(o.thread)) break;
            } else return old;
        }
        const copies = try document.Thread.cloneList(a, want);
        const out = try a.alloc(ThreadNode, want.len);
        for (copies, out) |t, *slot| {
            slot.* = .{ .thread = t };
            // A thread is the one that started with the same comment.
            for (old) |o| if (sameStart(o.thread, t)) {
                slot.comments = o.comments;
                break;
            };
        }
        return out;
    }

    fn markNeeded(m: *Merge, e: *Entry, keep: bool) Allocator.Error!bool {
        var changed = false;
        if (keep or m.shape(e) != null) {
            const uses = [_]?*Node{ if (e.head.kind != null) e.head.base_node else null, e.head.with_variant_node };
            for (uses) |use| if (use) |base| if (!m.needed.contains(base)) {
                try m.needed.put(m.tmp, base, {});
                changed = true;
            };
        }
        for (e.children) |c| changed = try m.markNeeded(c, keep) or changed;
        return changed;
    }

    /// Adds `e` to `out`. A deleted layer that something still builds on,
    /// or a deleted part of an instance, stays but hidden; any other deleted
    /// layer goes, and its children move up to `out`.
    fn emit(m: *Merge, e: *Entry, px: f32, py: f32, parent_moved: bool, keep: bool, out: *std.ArrayList(*Out)) Allocator.Error!void {
        const o = try m.tmp.create(Out);
        o.* = .{ .node = e.head, .key = m.index(e) };
        var x: f32 = undefined;
        var y: f32 = undefined;
        if (m.shape(e)) |s| {
            x = s.x;
            y = s.y;
        } else if (keep or e.head.kind == null) {
            x = px + resolved(e.chain, .left).number;
            y = py + resolved(e.chain, .top).number;
        } else {
            // Children are now placed relative to a new parent.
            e.base.x = std.math.nan(f32);
            e.base.y = std.math.nan(f32);
            const start = out.items.len;
            for (e.children) |c| {
                if (e.head.base != null) try m.materialize(c, px, py, out) else try m.emit(c, px, py, true, keep, out);
            }
            for (out.items[start..]) |h| h.moved = true;
            return;
        }
        // Children keep their place on the artboard when this layer moved.
        const moved = parent_moved or x != e.base.x or y != e.base.y;
        if (m.shape(e)) |s| {
            try m.sync(e, s, px, py, parent_moved);
        } else {
            try m.apply(e, .visible, .{ .boolean = false });
            e.base.visible = false;
            e.base.x = x;
            e.base.y = y;
        }
        for (e.children) |c| try m.emit(c, x, y, moved, keep, &o.children);
        try out.append(m.tmp, o);
    }

    /// Adds a plain layer that looks like `e`, for a copied part whose
    /// instance was deleted. Token references stay where they still apply.
    fn materialize(m: *Merge, e: *Entry, px: f32, py: f32, out: *std.ArrayList(*Out)) Allocator.Error!void {
        const s = m.shape(e) orelse {
            for (e.children) |c| try m.materialize(c, px, py, out);
            return;
        };
        const n = try m.tmp.create(Node);
        n.* = .{ .name = e.head.name, .kind = e.kind };
        for (Key.fields(e.kind)) |key| {
            const want = shapeValue(s, key, px, py);
            var value = want;
            for (e.chain) |c| {
                if (c.prop(key)) |p| {
                    if (p.value == .ref and evalValue(p.value).equals(want, key)) value = try m.refHere(p.value.ref) orelse want;
                    break;
                }
                if (c.kind != null and isLocal(key)) break;
            }
            if (m.pickOf(e.id, key, want)) |ref| value = .{ .ref = ref };
            const skip = switch (key) {
                .name => std.mem.eql(u8, want.string, n.name),
                .left, .top, .width, .height => false,
                else => value != .ref and want.equals(defaultValue(key), key),
            };
            if (!skip) try n.props.append(m.tmp, .{ .key = key, .value = value });
        }
        n.threads = try threadsFor(e.head.threads, m.threadsOf(e.id), m.tmp);
        const o = try m.tmp.create(Out);
        o.* = .{ .node = n, .key = m.index(e), .moved = true };
        for (e.children) |c| try m.materialize(c, s.x, s.y, &o.children);
        try out.append(m.tmp, o);
    }

    /// `ref`, written in any file, as the design itself would write it;
    /// null when the design cannot name the token.
    fn refHere(m: *Merge, ref: Ref) Allocator.Error!?Value {
        const t = ref.target.?;
        // An alias inside a token group never reaches a layer.
        const group = try m.src.root.groupName(m.tmp, t.group) orelse return null;
        return .{ .ref = .{ .group = group, .name = t.name, .target = t } };
    }

    /// Adds a layer for a shape the source does not know yet: inside its
    /// parent when that is a plain frame, such as the copy of a duplicated
    /// frame, else at the top level.
    fn addLayer(m: *Merge, s: Shape) Allocator.Error!void {
        if (m.src.entries.contains(s.id)) return;
        const a = m.src.arena();
        var parent: ?*Entry = null;
        var px: f32 = 0;
        var py: f32 = 0;
        if (s.parent) |pid| if (m.at.get(pid)) |i| {
            const ps = m.shapes[i];
            // A copied child can come before its copied parent; add that first.
            try m.addLayer(ps);
            const pe = m.src.entries.get(pid).?;
            if (pe.kind == .rect and pe.head.kind != null and pe.head.base == null) {
                parent = pe;
                px = ps.x;
                py = ps.y;
            }
        };
        const n = try a.create(Node);
        n.* = .{
            .name = try m.newName(s.name, if (parent) |pe| pe.head else null),
            .kind = s.kind,
            .top_level = parent == null,
            .file = &m.src.root,
        };
        const chain = try a.alloc(*Node, 1);
        chain[0] = n;
        const e = try a.create(Entry);
        e.* = .{ .head = n, .chain = chain, .kind = s.kind, .top = if (parent) |pe| pe.top else n, .id = s.id, .base = s };
        n.entry = e;
        for (Key.fields(s.kind)) |key| {
            const v = shapeValue(s, key, px, py);
            const skip = switch (key) {
                .name => std.mem.eql(u8, v.string, n.name),
                .left, .top, .width, .height => false,
                else => v.equals(defaultValue(key), key),
            };
            if (!skip) try n.props.append(a, .{ .key = key, .value = try m.persist(v) });
        }
        e.base = try keepStrings(a, null, s);
        if (parent) |pe| {
            try pe.head.children.append(a, n);
            const kids = try a.alloc(*Entry, pe.children.len + 1);
            @memcpy(kids[0..pe.children.len], pe.children);
            kids[pe.children.len] = e;
            pe.children = kids;
        } else if (m.pages.len > 0) {
            // After the other layers of its page.
            const pg = m.pages[m.page_at[m.at.get(s.id).?]];
            n.page = pg;
            const items = m.src.root.items.items;
            var at = for (items, 0..) |it, i| {
                if (it == .page and it.page == pg) break i + 1;
            } else unreachable;
            while (at < items.len and items[at] == .layer and items[at].layer.page == pg) at += 1;
            try m.src.root.items.insert(a, at, .{ .layer = n });
        } else {
            try m.src.root.items.append(a, .{ .layer = n });
        }
        try m.src.entries.put(a, s.id, e);
    }

    /// An identifier made from a layer name: "Button label" is
    /// "button-label", made unique among the children of `scope`, or among
    /// top-level names when it is null.
    fn newName(m: *Merge, name: []const u8, scope: ?*Node) Allocator.Error![]const u8 {
        var buf: [48]u8 = undefined;
        var len: usize = 0;
        for (name) |c| {
            if (len == buf.len) break;
            if (std.ascii.isAlphanumeric(c)) {
                buf[len] = std.ascii.toLower(c);
                len += 1;
            } else if (len > 0 and buf[len - 1] != '-') {
                buf[len] = '-';
                len += 1;
            }
        }
        while (len > 0 and buf[len - 1] == '-') len -= 1;
        const stem = if (len == 0 or std.ascii.isDigit(buf[0])) "layer" else buf[0..len];
        const parent = scope orelse return m.uniqueName(stem, null);
        var i: usize = 1;
        while (true) : (i += 1) {
            const candidate = if (i == 1) stem else try m.tmp.print("{s}-{d}", .{ stem, i });
            if (parent.child(candidate) == null and !std.mem.eql(u8, candidate, thread_word)) return m.src.arena().dupe(u8, candidate);
        }
    }

    fn taken(m: *Merge, name: []const u8, siblings: ?[]const *Out) bool {
        if (siblings) |list| {
            for (list) |o| if (std.mem.eql(u8, o.node.name, name)) return true;
            return false;
        }
        return m.src.root.taken(name);
    }

    fn uniqueName(m: *Merge, stem: []const u8, siblings: ?[]const *Out) Allocator.Error![]const u8 {
        if (!m.taken(stem, siblings)) return m.src.arena().dupe(u8, stem);
        var i: usize = 2;
        while (true) : (i += 1) {
            const candidate = try m.tmp.print("{s}-{d}", .{ stem, i });
            if (!m.taken(candidate, siblings)) return m.src.arena().dupe(u8, candidate);
        }
    }

    /// Orders siblings by paint order and renames layers that moved into a
    /// level where their name is taken.
    fn arrange(m: *Merge, list: *std.ArrayList(*Out), sort: bool) Allocator.Error!void {
        var prev: usize = 0;
        for (list.items) |o| {
            if (o.key) |k| prev = k else o.key = prev;
        }
        if (sort) std.mem.sort(*Out, list.items, {}, struct {
            fn less(_: void, a: *Out, b: *Out) bool {
                return a.key.? < b.key.?;
            }
        }.less);
        for (list.items, 0..) |o, i| {
            if (!o.moved) continue;
            var clash = false;
            for (list.items, 0..) |other, j| if (j != i and (!other.moved or j < i) and std.mem.eql(u8, other.node.name, o.node.name)) {
                clash = true;
            };
            if (!clash) continue;
            const copy = try m.tmp.create(Node);
            copy.* = o.node.*;
            copy.name = try m.uniqueName(o.node.name, list.items);
            // The layer keeps the name the editor shows.
            if (copy.kind != null and copy.prop(.name) == null) {
                copy.props = .empty;
                try copy.props.append(m.tmp, .{ .key = .name, .value = .{ .string = o.node.name } });
                try copy.props.appendSlice(m.tmp, o.node.props.items);
            }
            o.node = copy;
        }
        for (list.items) |o| try m.arrange(&o.children, o.node.kind != null and o.node.base == null);
    }

    /// Writes a page's artboard into `have`, its artboard node, or a new
    /// node it returns when the page's differs from the defaults.
    fn syncArtboard(m: *Merge, c: document.PageCanvas, have: ?*Node) Allocator.Error!?*Node {
        const defaults: Document = .{ .gpa = undefined };
        const a = m.src.arena();
        const threads = c.threadsOf(Document.artboard);
        const fields = [_]struct { Key, Value, Value }{
            .{ .width, .{ .number = c.width }, .{ .number = defaults.width } },
            .{ .height, .{ .number = c.height }, .{ .number = defaults.height } },
            .{ .background, .{ .color = c.background }, .{ .color = defaults.background } },
        };
        const n = have orelse blk: {
            const plain = for (fields) |f| {
                if (!f[1].equals(f[2], f[0]) or pickedRef(m.src, c.picks, Document.artboard, f[0], f[1]) != null) break false;
            } else threads.len == 0;
            if (plain) return null;
            const n = try a.create(Node);
            n.* = .{ .name = "artboard", .file = &m.src.root };
            break :blk n;
        };
        for (fields) |f| {
            if (pickedRef(m.src, c.picks, Document.artboard, f[0], f[1])) |ref| {
                if (!refersTo(&.{n}, f[0], ref)) try m.pick(n, f[0], ref);
                continue;
            }
            _ = unpick(n, f[0]);
            if (n.prop(f[0])) |p| {
                if (!evalValue(p.value).equals(f[1], f[0])) p.value = f[1];
            } else if (!f[1].equals(f[2], f[0])) {
                try n.props.append(a, .{ .key = f[0], .value = f[1] });
            }
        }
        n.threads = try threadsFor(n.threads, threads, a);
        return n;
    }

    /// Brings the source's pages in line with the document's, and sets
    /// `pages`. A design without pages stays so while it has one page by
    /// the default name; otherwise its artboard and layers move into a
    /// first page, and only the mode stays on an artboard at the top level.
    /// Pages are written in the document's order, in the places pages had
    /// in the file; layers of a removed page move to the first page, where
    /// they stay only when instances still build on them.
    fn syncPages(m: *Merge) Allocator.Error!void {
        const src = m.src;
        const doc = m.doc;
        const a = src.arena();
        const root = &src.root;
        if (!src.paged()) {
            if (doc.pageCount() == 1 and std.mem.eql(u8, doc.pageName(0), Document.default_page_name)) return;
            const pg = try a.create(Page);
            pg.* = .{ .title = "", .doc_id = 0 };
            var layers: std.ArrayList(Item) = .empty;
            var first: ?usize = null;
            var i: usize = 0;
            while (i < root.items.items.len) {
                switch (root.items.items[i]) {
                    .layer => |n| {
                        if (first == null) first = i;
                        n.page = pg;
                        try layers.append(a, root.items.orderedRemove(i));
                        continue;
                    },
                    .artboard => |n| {
                        pg.artboard = n;
                        const mode = for (n.props.items, 0..) |p, k| {
                            if (p.key == .mode) break n.props.orderedRemove(k);
                        } else {
                            _ = root.items.orderedRemove(i);
                            continue;
                        };
                        const top = try a.create(Node);
                        top.* = .{ .name = "artboard", .file = root };
                        try top.props.append(a, mode);
                        root.items.items[i] = .{ .artboard = top };
                    },
                    else => {},
                }
                i += 1;
            }
            const at = first orelse root.items.items.len;
            try root.items.insert(a, at, .{ .page = pg });
            try root.items.insertSlice(a, at + 1, layers.items);
        }

        const pages = try m.tmp.alloc(*Page, doc.pageCount());
        for (pages, 0..) |*slot, i| {
            const id = doc.pageId(i);
            slot.* = for (root.items.items) |it| {
                if (it == .page and it.page.doc_id == id) break it.page;
            } else blk: {
                const pg = try a.create(Page);
                pg.* = .{ .title = "", .doc_id = id };
                break :blk pg;
            };
            if (!std.mem.eql(u8, slot.*.title, doc.pageName(i))) slot.*.title = try a.dupe(u8, doc.pageName(i));
        }
        m.pages = pages;

        // The file's other items stay in place, and each place a page took
        // takes the next page in the document's order.
        var rest: std.ArrayList(Item) = .empty;
        var slots: std.ArrayList(usize) = .empty;
        var layers_of: std.AutoHashMapUnmanaged(*Page, std.ArrayList(Item)) = .empty;
        for (pages) |pg| try layers_of.put(m.tmp, pg, .empty);
        for (root.items.items) |it| switch (it) {
            .page => try slots.append(m.tmp, rest.items.len),
            .layer => |n| {
                if (!layers_of.contains(n.page.?)) n.page = pages[0];
                try layers_of.getPtr(n.page.?).?.append(m.tmp, it);
            },
            else => try rest.append(m.tmp, it),
        };
        if (slots.items.len == 0) try slots.append(m.tmp, rest.items.len);
        var items: std.ArrayList(Item) = .empty;
        var k: usize = 0;
        for (0..rest.items.len + 1) |r| {
            while (k < slots.items.len and slots.items[k] == r) : (k += 1) {
                const end = if (k + 1 == slots.items.len) pages.len else @min(k + 1, pages.len);
                if (k < pages.len) for (pages[k..end]) |pg| {
                    try items.append(a, .{ .page = pg });
                    try items.appendSlice(a, layers_of.get(pg).?.items);
                };
            }
            if (r < rest.items.len) try items.append(a, rest.items[r]);
        }
        root.items = items;
    }
};

/// Merges `doc` into `src` and writes the result as version 2. Fields the
/// user changed since the last load or save replace what the source had;
/// everything else keeps its tokens, nesting and instances. Shapes the
/// source does not know become top-level layers of their page.
pub fn write(src: *Source, doc: *const Document, w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    var tmp_state: std.heap.ArenaAllocator = .init(src.arena_state.child_allocator);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();
    // As the design places its layers, not where auto layout moved them.
    var shapes: std.ArrayList(Shape) = .empty;
    var page_at: std.ArrayList(usize) = .empty;
    for (0..doc.pageCount()) |i| {
        const designed = try reflow.designed(tmp, doc.pageCanvas(i).shapes);
        try shapes.appendSlice(tmp, designed);
        try page_at.appendNTimes(tmp, i, designed.len);
    }
    var m: Merge = .{ .src = src, .doc = doc, .shapes = shapes.items, .page_at = page_at.items, .tmp = tmp };
    try m.at.ensureTotalCapacity(tmp, @intCast(shapes.items.len));
    for (shapes.items, 0..) |s, i| m.at.putAssumeCapacity(s.id, i);

    try m.syncPages();
    // Undo or redo may have taken a variant switch back or brought it again.
    bindShown(src, shapes.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // the layers it binds were read
    };
    for (shapes.items) |s| try m.addLayer(s);
    if (m.pages.len == 0) {
        const have = src.artboard();
        if (try m.syncArtboard(doc.pageCanvas(0), have)) |n| if (have == null) try src.root.items.insert(src.arena(), src.root.afterImports(), .{ .artboard = n });
    } else for (m.pages, 0..) |pg, i| {
        pg.artboard = try m.syncArtboard(doc.pageCanvas(i), pg.artboard);
    }

    while (true) {
        var changed = false;
        for (src.root.items.items) |it| if (it == .layer) {
            const e = it.layer.entry.?;
            changed = try m.markNeeded(e, m.needed.contains(it.layer)) or changed;
        };
        if (!changed) break;
    }

    var order: std.ArrayList(*Node) = .empty;
    var r: Resolver = .{ .src = src, .a = m.tmp, .diag = null, .file = &src.root };
    r.order(&order) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // checked when read
    };
    var outs: std.AutoHashMapUnmanaged(*Node, std.ArrayList(*Out)) = .empty;
    for (order.items) |top| {
        var list: std.ArrayList(*Out) = .empty;
        try m.emit(top.entry.?, 0, 0, false, m.needed.contains(top), &list);
        try outs.put(m.tmp, top, list);
    }

    var layers: std.ArrayList(*Out) = .empty;
    var slots: usize = 0;
    for (src.root.items.items) |it| if (it == .layer) {
        slots += 1;
        for (outs.get(it.layer).?.items) |o| o.page = it.layer.page;
        try layers.appendSlice(m.tmp, outs.get(it.layer).?.items);
    };
    try m.arrange(&layers, true);
    // A deleted variant leaves its base's list.
    for (layers.items) |o| if (o.node.variants.len > 0) {
        var kept: std.ArrayList([]const u8) = .empty;
        for (o.node.variants) |name| for (layers.items) |v| {
            if (v.node.variant_of == o.node and std.mem.eql(u8, v.node.name, name)) {
                try kept.append(m.tmp, name);
                break;
            }
        };
        o.variants = kept.items;
    };

    try w.print("kannwas {d}\n", .{version});
    var next: usize = 0;
    var slot: usize = 0;
    for (src.root.items.items, 0..) |it, i| {
        switch (it) {
            .import => |imp| {
                // Imports in a row stay together.
                if (i == 0 or src.root.items.items[i - 1] != .import or imp.comments.len > 0) try w.writeByte('\n');
                try printComments(w, imp.comments, 0);
                try w.writeAll("import ");
                try printValue(w, .{ .string = imp.path });
                if (imp.alias.len > 0) try w.print(" as {s}", .{imp.alias});
                try w.writeByte('\n');
            },
            .artboard => |n| {
                try w.writeByte('\n');
                try printNode(w, n, null, 0);
            },
            .group => |g| {
                try w.writeByte('\n');
                try printGroup(w, g);
            },
            .page => |pg| {
                try w.writeByte('\n');
                try printComments(w, pg.comments, 0);
                try w.writeAll(page_word ++ " ");
                try printValue(w, .{ .string = pg.title });
                try w.writeAll(" {\n");
                var first = true;
                if (pg.artboard) |n| {
                    try printNode(w, n, null, 2);
                    first = false;
                }
                for (layers.items) |o| if (o.page == pg and !isEmpty(o)) {
                    if (!first) try w.writeByte('\n');
                    first = false;
                    try printNode(w, o.node, o, 2);
                };
                try printComments(w, pg.trailing, 2);
                try w.writeAll("}\n");
            },
            // A page writes its own layers.
            .layer => if (m.pages.len == 0) {
                slot += 1;
                // The last slot takes every layer left, such as moved ones.
                const end = if (slot == slots) layers.items.len else @min(next + 1, layers.items.len);
                for (layers.items[next..end]) |o| if (!isEmpty(o)) {
                    try w.writeByte('\n');
                    try printNode(w, o.node, o, 0);
                };
                next = end;
            },
        }
    }
    if (src.root.trailing.len > 0) try w.writeByte('\n');
    try printComments(w, src.root.trailing, 0);
}

fn sameStart(a: document.Thread, b: document.Thread) bool {
    if (!std.mem.eql(u8, a.property, b.property) or a.comments.len == 0 or b.comments.len == 0) return false;
    const x = a.comments[0];
    const y = b.comments[0];
    return std.mem.eql(u8, x.by, y.by) and std.mem.eql(u8, x.at, y.at);
}

fn isEmpty(o: *Out) bool {
    const n = o.node;
    if (n.kind != null or n.with_variant != null or n.props.items.len > 0 or n.comments.len > 0 or n.threads.len > 0 or n.trailing.len > 0) return false;
    for (o.children.items) |c| if (!isEmpty(c)) return false;
    return true;
}

fn printComments(w: *Io.Writer, comments: []const []const u8, indent: usize) Io.Writer.Error!void {
    for (comments) |c| {
        try w.splatByteAll(' ', indent);
        try w.print("//{s}{s}\n", .{ if (c.len > 0) " " else "", c });
    }
}

fn printValue(w: *Io.Writer, v: Value) Io.Writer.Error!void {
    switch (v) {
        .number => |x| try w.print("{d}", .{x}),
        .color => |c| if (c) |x| {
            try w.print("#{X:0>2}{X:0>2}{X:0>2}", .{ x.r, x.g, x.b });
            if (x.a != 255) try w.print("{X:0>2}", .{x.a});
        } else try w.writeAll("none"),
        .string => |s| {
            try w.writeByte('"');
            for (s) |c| switch (c) {
                '\\' => try w.writeAll("\\\\"),
                '"' => try w.writeAll("\\\""),
                '\n' => try w.writeAll("\\n"),
                '\t' => try w.writeAll("\\t"),
                '\r' => try w.writeAll("\\r"),
                else => try w.writeByte(c),
            };
            try w.writeByte('"');
        },
        .text_align => |a| try w.print(".{t}", .{a}),
        .image_fit => |a| try w.print(".{t}", .{a}),
        .wrap_style => |a| try w.print(".{t}", .{a}),
        .boolean => |b| try w.print("{}", .{b}),
        .ref => |r| if (r.group.len > 0) try w.print("{s}.{s}", .{ r.group, r.name }) else try w.writeAll(r.name),
    }
}

fn printGroup(w: *Io.Writer, g: *Group) Io.Writer.Error!void {
    try printComments(w, g.comments, 0);
    try w.print("{s}{s} = {s} {{\n", .{ if (g.exported) "export " else "", g.name, if (g.mode) "mode" else "tokens" });
    for (g.entries.items, 0..) |e, i| {
        try printComments(w, e.comments, 2);
        try w.print("  {s}: ", .{e.name});
        try printValue(w, e.value);
        try w.writeAll(if (i + 1 < g.entries.items.len) ",\n" else "\n");
    }
    try printComments(w, g.trailing, 2);
    try w.writeAll("}\n");
}

/// Writes `n` with the children in `o`, or none for the artboard.
fn printNode(w: *Io.Writer, n: *Node, o: ?*Out, indent: usize) Io.Writer.Error!void {
    try printComments(w, n.comments, indent);
    if (o) |x| if (x.variants.len > 0) {
        try w.splatByteAll(' ', indent);
        try w.writeAll("@" ++ variants_word ++ "(");
        for (x.variants, 0..) |v, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", v });
        try w.writeAll(")\n");
    };
    if (n.with_variant) |v| {
        try w.splatByteAll(' ', indent);
        try w.print("@" ++ with_variant_word ++ "({s})\n", .{v});
    }
    try w.splatByteAll(' ', indent);
    var header_buf: [max_line]u8 = undefined;
    var hw: Io.Writer = .fixed(&header_buf);
    const header = blk: {
        if (n.kind) |k| {
            hw.print("{s}{s} = {s}", .{ if (n.exported and n.top_level) "export " else "", n.name, kindText(k) }) catch break :blk null;
            if (n.base) |b| hw.print(" : {s}", .{b}) catch break :blk null;
            hw.writeAll(" {") catch break :blk null;
        } else hw.print("{s} {{", .{n.name}) catch break :blk null;
        break :blk hw.buffered();
    } orelse {
        // A name too long for one line: write it out and skip the short form.
        if (n.kind) |k| {
            try w.print("{s}{s} = {s}", .{ if (n.exported and n.top_level) "export " else "", n.name, kindText(k) });
            if (n.base) |b| try w.print(" : {s}", .{b});
            try w.writeAll(" {");
        } else try w.print("{s} {{", .{n.name});
        return printBody(w, n, o, indent, "");
    };

    return printBody(w, n, o, indent, header);
}

const max_line = 90;

fn printThread(w: *Io.Writer, t: ThreadNode, indent: usize) Io.Writer.Error!void {
    const th = t.thread;
    try printComments(w, t.comments, indent);
    try w.splatByteAll(' ', indent);
    try w.print("{s}{s}{s} {{\n", .{ thread_word, if (th.property.len > 0) " " else "", th.property });
    if (th.resolved()) {
        try w.splatByteAll(' ', indent + 2);
        try w.writeAll("resolved-by: ");
        try printValue(w, .{ .string = th.resolved_by });
        try w.writeAll(", resolved-at: ");
        try printValue(w, .{ .string = th.resolved_at });
        try w.writeByte('\n');
    }
    for (th.comments) |c| {
        try w.splatByteAll(' ', indent + 2);
        try w.writeAll("comment {by: ");
        try printValue(w, .{ .string = c.by });
        try w.writeAll(", at: ");
        try printValue(w, .{ .string = c.at });
        try w.writeAll(", text: ");
        try printValue(w, .{ .string = c.text });
        try w.writeAll("}\n");
    }
    try w.splatByteAll(' ', indent);
    try w.writeAll("}\n");
}

fn printBody(w: *Io.Writer, n: *Node, o: ?*Out, indent: usize, header: []const u8) Io.Writer.Error!void {
    const children: []const *Out = if (o) |x| x.children.items else &.{};
    var visible_children: usize = 0;
    for (children) |c| if (!isEmpty(c)) {
        visible_children += 1;
    };
    var props_have_comments = false;
    for (n.props.items) |p| if (p.comments.len > 0) {
        props_have_comments = true;
    };

    // Short bodies stay on one line: `label {contents: "OK"}`.
    if (visible_children == 0 and !props_have_comments and n.threads.len == 0 and n.trailing.len == 0) {
        var buf: [max_line]u8 = undefined;
        var line: Io.Writer = .fixed(&buf);
        const fits = blk: {
            for (n.props.items, 0..) |p, i| {
                line.print("{s}{s}: ", .{ if (i > 0) ", " else "", p.key.text() }) catch break :blk false;
                printValue(&line, p.value) catch break :blk false;
            }
            break :blk indent + header.len + line.end + 1 <= max_line;
        };
        if (fits) {
            try w.print("{s}{s}}}\n", .{ header, line.buffered() });
            return;
        }
    }

    try w.print("{s}\n", .{header});
    for (n.props.items, 0..) |p, i| {
        try printComments(w, p.comments, indent + 2);
        try w.splatByteAll(' ', indent + 2);
        try w.print("{s}: ", .{p.key.text()});
        try printValue(w, p.value);
        try w.writeAll(if (i + 1 < n.props.items.len) ",\n" else "\n");
    }
    for (n.threads, 0..) |t, i| {
        if (i > 0 or n.props.items.len > 0) try w.writeByte('\n');
        try printThread(w, t, indent + 2);
    }
    for (children) |c| if (!isEmpty(c)) {
        // A blank line sets off each child layer; overrides follow directly.
        if (c.node.kind != null) try w.writeByte('\n');
        try printNode(w, c.node, c, indent + 2);
    };
    try printComments(w, n.trailing, indent + 2);
    try w.splatByteAll(' ', indent);
    try w.writeAll("}\n");
}

// ---- switching variants ------------------------------------------------

/// A layer whose chain changed, with its baseline from before.
const Rebased = struct { entry: *Entry, old: Shape };

/// Where the declaration sits in `e`'s chain, after the overrides of the
/// instances it is part of.
fn declAt(e: *const Entry) usize {
    for (e.chain, 0..) |n, i| if (n.kind != null) return i;
    unreachable;
}

/// The component `e` shows, as its head's file names it: the one its
/// declaration builds on, or the variant an override picks instead; ""
/// for none, or one that file cannot name.
fn shownComponent(a: Allocator, e: *const Entry) Allocator.Error![]const u8 {
    const at = declAt(e);
    if (at + 1 >= e.chain.len) return "";
    return try nameIn(a, e.head.file, e.chain[at + 1]) orelse "";
}

/// How file `f` names layer `n`: by its own name in its own file, else as
/// `Alias.name` or `name` through an import of `n`'s file; null when `f`
/// cannot name it.
fn nameIn(a: Allocator, f: *File, n: *Node) Allocator.Error!?[]const u8 {
    if (n.file == f) return n.name;
    if (!shared(n)) return null;
    for (f.items.items) |it| if (it == .import and it.import.file == n.file) {
        if (it.import.alias.len == 0) return n.name;
        return try std.mem.concat(a, u8, &.{ it.import.alias, ".", n.name });
    };
    return null;
}

/// The members of `n`'s variant family: its base first, then each
/// variant after the layer that lists it, in the order listed.
fn family(a: Allocator, n: *Node) Allocator.Error![]*Node {
    var out: std.ArrayList(*Node) = .empty;
    try out.append(a, familyRoot(n));
    var i: usize = 0;
    while (i < out.items.len) : (i += 1) {
        const m = out.items[i];
        var at = i + 1;
        for (m.variants) |name| {
            const v = m.file.findTop(name).?.layer;
            try out.insert(a, at, v);
            at += 1;
        }
    }
    return out.items;
}

/// Makes `e` show `target`, which its head's file names `name`: an
/// instance builds on it, and a part of an instance picks it with
/// `@with-variant`, which goes again when it picks what the part's
/// declaration builds on anyway.
fn rebind(e: *Entry, target: *Node, name: []const u8) void {
    const head = e.head;
    if (head.kind != null) {
        head.base = name;
        head.base_node = target;
        return;
    }
    const at = declAt(e);
    const picked = for (e.chain[1..at]) |n| {
        if (n.with_variant != null) break true;
    } else false;
    if (e.chain[at].base_node == target and !picked) {
        head.with_variant = null;
        head.with_variant_node = null;
    } else {
        head.with_variant = name;
        head.with_variant_node = target;
    }
}

/// Rebuilds every chain of the design's own layers after `rebind`, and
/// returns the layers whose chain changed.
fn rebuildChains(src: *Source) (Error || Allocator.Error)![]Rebased {
    var r: Resolver = .{ .src = src, .a = src.arena(), .diag = null, .file = &src.root };
    var changed: std.ArrayList(Rebased) = .empty;
    for (src.root.items.items) |it| if (it == .layer) if (it.layer.entry) |e| {
        var chain: std.ArrayList(*Node) = .empty;
        try r.chainOf(it.layer, &chain);
        try r.rebuild(e, chain.items, 0, 0, &changed);
    };
    return changed.items;
}

/// Binds each layer to the component its shape in `shapes` shows, where
/// undo or redo took a switch back or brought it again since the source
/// last saw it.
fn bindShown(src: *Source, shapes: []const Shape) (Error || Allocator.Error)!void {
    var any = false;
    for (shapes) |s| {
        const e = src.entries.get(s.id) orelse continue;
        if (s.component.len == 0 or std.mem.eql(u8, s.component, e.base.component)) continue;
        const target = e.head.file.layer(s.component) orelse continue;
        rebind(e, target, try src.arena().dupe(u8, s.component));
        any = true;
    }
    if (any) _ = try rebuildChains(src);
}

/// The variants instance `id` can show, by how the design names them, and
/// the one it shows; null when it is no instance, or a variant's own
/// layer, or its component has no variants.
pub const Variants = struct { names: []const []const u8, current: ?usize };

pub fn variantChoices(src: *Source, a: Allocator, id: Id) Allocator.Error!?Variants {
    const e = src.entries.get(id) orelse return null;
    const head = e.head;
    if (head.file != &src.root or head.variant_of != null) return null;
    const at = declAt(e);
    if (at + 1 >= e.chain.len) return null;
    const shown = e.chain[at + 1];
    const members = try family(a, shown);
    if (members.len < 2) return null;
    var names: std.ArrayList([]const u8) = .empty;
    var current: ?usize = null;
    for (members) |m| {
        const name = try nameIn(a, head.file, m) orelse continue;
        if (m == shown) current = names.items.len;
        try names.append(a, name);
    }
    if (names.items.len < 2) return null;
    return .{ .names = names.items, .current = current };
}

/// Switches instance `id` to `name`, one of its `variantChoices`, as one
/// undo step. The instance and its parts, and the layers on the page shown
/// that build on them, take the variant's values, except those the user
/// changed since the last save. Returns false when `name` is not a choice.
pub fn switchVariant(src: *Source, doc: *Document, id: Id, name: []const u8) (Error || Allocator.Error)!bool {
    var tmp_state: std.heap.ArenaAllocator = .init(src.arena_state.child_allocator);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();
    const choices = try variantChoices(src, tmp, id) orelse return false;
    for (choices.names) |n| {
        if (std.mem.eql(u8, n, name)) break;
    } else return false;

    var all: std.ArrayList(Shape) = .empty;
    for (0..doc.pageCount()) |i| try all.appendSlice(tmp, doc.pageCanvas(i).shapes);
    try bindShown(src, all.items);

    const e = src.entries.get(id).?;
    rebind(e, e.head.file.layer(name).?, try src.arena().dupe(u8, name));
    const changed = try rebuildChains(src);

    var t = try doc.begin();
    errdefer doc.abort(&t);
    for (changed) |c| {
        const s = (doc.find(c.entry.id) orelse continue).*;
        const now = c.entry.base;
        var out = s;
        // The shape as the design places it, to compare with the baseline.
        var placed = s;
        placed.y -= s.flow_y;
        placed.h -= s.flow_h;
        for (Key.fields(c.entry.kind)) |key| {
            if (key == .left or key == .top) continue;
            if (!shapeValue(placed, key, 0, 0).equals(shapeValue(c.old, key, 0, 0), key)) continue;
            copyField(&out, now, key);
        }
        out.h += if (shapeValue(placed, .height, 0, 0).equals(shapeValue(c.old, .height, 0, 0), .height)) s.flow_h else 0;
        out.component = now.component;
        doc.replace(c.entry.id, out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownShape => unreachable, // found above
        };
    }
    _ = doc.commit(&t);
    return true;
}

/// The Shape field that holds `key`'s value.
fn shapeField(comptime key: Key) []const u8 {
    return switch (key) {
        .left => "x",
        .top => "y",
        .width => "w",
        .height => "h",
        .contents => "text",
        .@"align" => "text_align",
        .text_wrap_style => "wrap_style",
        else => @tagName(key),
    };
}

fn copyField(to: *Shape, from: Shape, key: Key) void {
    switch (key) {
        .background, .mode => unreachable,
        inline else => |k| @field(to, shapeField(k)) = @field(from, shapeField(k)),
    }
}

// ---- inspection --------------------------------------------------------
//
// Read-only views of the authored structure, for tools that explain a
// design, such as the MCP server. They change nothing. They describe the
// source as of the last open or save, so a layer added since has no
// `LayerInfo` until the next save.

/// What a document layer is in the source.
pub const LayerInfo = struct {
    /// Its identifier among its siblings, such as "label".
    name: []const u8,
    kind: Kind,
    /// The component this layer is an instance of, for `name = frame : base`,
    /// or the variant an override's `@with-variant` shows instead.
    component: ?[]const u8 = null,
    /// Copied from a component into an instance rather than written here.
    part: bool = false,
    exported: bool = false,
    top_level: bool = false,
    /// The component whose `@variants` lists this top-level layer.
    variant_of: ?[]const u8 = null,
    /// The variants this top-level layer's `@variants` lists.
    variants: []const []const u8 = &.{},
};

/// Where a layer's value for a key comes from.
pub const Origin = enum {
    /// Written on the layer itself.
    own,
    /// Written in an override block of an instance it is part of.
    override,
    /// Inherited from a component.
    component,
    /// Written nowhere; the default applies.
    default,
};

pub const PropInfo = struct {
    origin: Origin,
    /// The component the value comes from, for `.component`.
    component: []const u8 = "",
    /// The token the value refers to, as written, such as "colors.accent".
    token_group: []const u8 = "",
    token_name: []const u8 = "",
};

pub fn layerInfo(src: *Source, id: Id) ?LayerInfo {
    const e = src.entries.get(id) orelse return null;
    // A part's head is an override block; its declaration follows it.
    const decl = for (e.chain) |n| {
        if (n.kind != null) break n;
    } else e.head;
    const head = e.head;
    const with = for (e.chain) |n| {
        if (n == decl) break null;
        if (n.with_variant) |v| break v;
    } else null;
    return .{
        .name = head.name,
        .kind = e.kind,
        .component = with orelse decl.base,
        .part = head.kind == null,
        .exported = decl.exported and decl.top_level,
        .top_level = head.top_level,
        .variant_of = if (head.variant_of) |b| b.name else null,
        .variants = head.variants,
    };
}

/// Where `s`'s value for `key` comes from, or null for a layer the source
/// does not know yet. A token picked since counts as written on the layer.
pub fn propInfo(src: *Source, doc: *const Document, s: Shape, key: Key) ?PropInfo {
    const entry = src.entries.get(s.id);
    if (pickedRef(src, doc.picks.items, s.id, key, designedValue(doc, s, key))) |ref| {
        const part = if (entry) |e| e.head.kind == null else false;
        return .{ .origin = if (part) .override else .own, .token_group = ref.group, .token_name = ref.name };
    }
    const e = entry orelse return null;
    for (e.chain) |n| {
        const v = writtenAt(e, n, key) orelse {
            // Names and positions do not pass from a component to
            // instances; a name defaults to the identifier.
            if (n.kind != null and isLocal(key)) {
                return if (key == .name) originAt(e, n) else .{ .origin = .default };
            }
            continue;
        };
        var info = originAt(e, n);
        if (v == .ref) {
            info.token_group = v.ref.group;
            info.token_name = v.ref.name;
        }
        return info;
    }
    return .{ .origin = .default };
}

/// The value `n`, one of the nodes of `e`, sets for `key`, without the token
/// a save wrote for a pick: `Document.picks` has that while it counts.
fn writtenAt(e: *const Entry, n: *Node, key: Key) ?Value {
    const p = n.prop(key) orelse return null;
    return if (n == e.head and p.picked) p.before else p.value;
}

/// How much more `s`'s value for `key` is in the document than in the
/// design: a position is relative to the parent there, and auto layout
/// moves and grows layers.
pub fn placement(doc: *const Document, s: Shape, key: Key) f32 {
    const parent: ?Shape = if (s.parent) |id| (if (doc.indexOf(id)) |i| doc.shapes.items[i] else null) else null;
    return switch (key) {
        .left => s.flow_x + if (parent) |p| p.x - p.flow_x else 0,
        .top => s.flow_y + if (parent) |p| p.y - p.flow_y else 0,
        .height => s.flow_h,
        else => 0,
    };
}

/// `s`'s value for `key` as the design has it.
fn designedValue(doc: *const Document, s: Shape, key: Key) Value {
    const v = shapeValue(s, key, 0, 0);
    return if (v == .number) .{ .number = v.number - placement(doc, s, key) } else v;
}

/// The token that `key` of the artboard refers to, such as "colors.paper" for
/// its background, as saving now would write it: null for a plain value or
/// nothing, and once `doc` has a value the token does not give.
pub fn artboardToken(src: *Source, doc: *const Document, key: Key) ?PropInfo {
    const now: Value = switch (key) {
        .width => .{ .number = doc.width },
        .height => .{ .number = doc.height },
        .background => .{ .color = doc.background },
        else => return null,
    };
    const ref = pickedRef(src, doc.picks.items, Document.artboard, key, now) orelse blk: {
        const n = src.artboard() orelse return null;
        const p = n.prop(key) orelse return null;
        const v = (if (p.picked) p.before else p.value) orelse return null;
        if (v != .ref or !evalValue(v).equals(now, key)) return null;
        break :blk v.ref;
    };
    return .{ .origin = .own, .token_group = ref.group, .token_name = ref.name };
}

/// A token by its group and name, such as colors.accent.
pub const TokenRef = struct { group: []const u8, name: []const u8 };

/// The tokens behind `s`'s current value for `key`, in order: the one
/// picked for it or the layer refers to (own, override or component, as
/// `propInfo` finds it), then each alias, such as colors.accent then
/// colors.coral. As saving now would write it: empty for a plain value, and
/// once an edit left a value the reference does not give; undo back to its
/// value brings it back, even past a save. Allocates from `a`.
pub fn tokenChain(src: *Source, doc: *const Document, a: Allocator, s: Shape, key: Key) Allocator.Error![]TokenRef {
    var ref = pickedRef(src, doc.picks.items, s.id, key, designedValue(doc, s, key)) orelse
        writtenRef(src, s, key) orelse return &.{};
    var out: std.ArrayList(TokenRef) = .empty;
    while (true) {
        try out.append(a, .{ .group = ref.group, .name = ref.name });
        const t = ref.target.?;
        if (t.value != .ref) break;
        // Cycles fail when the source is read.
        if (t.value.ref.group.len > 0) ref.group = t.value.ref.group;
        ref.name = t.value.ref.name;
        ref.target = t.value.ref.target;
    }
    return out.toOwnedSlice(a);
}

/// The first token of `tokenChain`, as "group.name"; null for a plain value.
pub fn boundToken(src: *Source, doc: *const Document, a: Allocator, s: Shape, key: Key) Allocator.Error!?[]const u8 {
    const chain = try tokenChain(src, doc, a, s, key);
    if (chain.len == 0) return null;
    return try a.print("{s}.{s}", .{ chain[0].group, chain[0].name });
}

/// The reference in the source that gives `s`'s current value for `key`.
fn writtenRef(src: *Source, s: Shape, key: Key) ?Ref {
    const e = src.entries.get(s.id) orelse return null;
    const now = shapeValue(s, key, 0, 0);
    // The reference `propInfo` finds.
    var ref: Ref = .{ .group = "", .name = "" };
    for (e.chain) |n| {
        if (writtenAt(e, n, key)) |v| {
            if (v == .ref) ref = v.ref;
            break;
        }
        if (n.kind != null and isLocal(key)) break;
    }
    // As `Merge.sync` and `apply` decide. A position is relative to a
    // parent that may have moved too, so it keeps its token only while
    // unchanged.
    const kept = switch (key) {
        .left => s.x == e.base.x,
        .top => s.y == e.base.y,
        else => ref.name.len > 0 and evalValue(.{ .ref = ref }).equals(now, key),
    };
    if (ref.name.len == 0 or !kept) {
        if (isLocal(key)) return null;
        const p = e.head.prop(key) orelse return null;
        const d = p.detached orelse return null;
        if (!evalValue(d).equals(now, key)) return null;
        return d.ref;
    }
    return ref;
}

/// The origin of a value written on `n`, one of the nodes of `e`. Anything
/// written past the head, even an override inside a component, comes with
/// that component.
fn originAt(e: *Entry, n: *Node) PropInfo {
    if (n == e.head) return .{ .origin = if (n.kind == null) .override else .own };
    return .{ .origin = .component, .component = if (n.entry) |ne| ne.top.name else "" };
}

/// A token's value: a number, a color (null is `none`) or a string.
pub const TokenValue = union(enum) {
    number: f32,
    color: ?Color,
    string: []const u8,
};

/// What the token `token`, such as "colors.accent", gives in the active
/// mode; null when the design has no such token.
pub fn tokenValue(src: *Source, token: []const u8) ?TokenValue {
    const ref = tokenNamed(src, token) orelse return null;
    return publicValue(ref.target.?.resolved);
}

fn publicValue(v: Value) TokenValue {
    return switch (v) {
        .number => |x| .{ .number = x },
        .color => |c| .{ .color = c },
        .string => |s| .{ .string = s },
        else => unreachable, // checked when read
    };
}

pub const TokenInfo = struct {
    group: []const u8,
    name: []const u8,
    /// What it resolves to, through any aliases.
    value: TokenValue,
    /// The token it aliases, as written: "coral" or "colors.coral".
    alias_group: []const u8 = "",
    alias_name: []const u8 = "",
    comments: []const []const u8,
};

pub const GroupInfo = struct {
    name: []const u8,
    exported: bool,
    comments: []const []const u8,
    tokens: []const TokenInfo,
};

/// Every token group the design can refer to, by the name it gives them:
/// its own in file order, then those its imports export. Allocates from `a`.
pub fn tokenGroups(src: *Source, a: Allocator) Allocator.Error![]GroupInfo {
    var out: std.ArrayList(GroupInfo) = .empty;
    try addGroups(src, &src.root, a, &out);
    for (src.root.items.items) |it| if (it == .import) try addGroups(src, it.import.file, a, &out);
    return out.toOwnedSlice(a);
}

fn addGroups(src: *Source, f: *const File, a: Allocator, out: *std.ArrayList(GroupInfo)) Allocator.Error!void {
    const own = f == &src.root;
    for (f.items.items) |it| if (it == .group) {
        const g = it.group;
        if (!own and g.mode) continue;
        const name = try src.root.groupName(a, g) orelse continue;
        const list = try a.alloc(TokenInfo, g.entries.items.len);
        for (g.entries.items, list) |e, *t| {
            t.* = .{
                .group = name,
                .name = e.name,
                .value = publicValue(if (e.state == .resolved) e.resolved else e.value),
                .comments = e.comments,
            };
            if (e.value == .ref) {
                t.alias_group = e.value.ref.group;
                // An import names its groups differently than the design.
                if (!own and t.alias_group.len > 0) {
                    if (try src.root.groupName(a, e.value.ref.target.?.group)) |n| t.alias_group = n;
                }
                t.alias_name = e.value.ref.name;
            }
        }
        try out.append(a, .{ .name = name, .exported = g.exported, .comments = g.comments, .tokens = list });
    };
}

/// A top-level layer, which instances may build on.
pub const ComponentInfo = struct {
    name: []const u8,
    kind: Kind,
    exported: bool,
    /// The component this one is itself an instance of.
    component: ?[]const u8,
    /// The component whose `@variants` lists this one.
    variant_of: ?[]const u8 = null,
    /// The variants its `@variants` lists.
    variants: []const []const u8 = &.{},
    /// The document layer that draws it, unless it was never drawn.
    id: ?Id,
    comments: []const []const u8,
};

/// Every top-level layer in file order. Allocates the slice from `a`.
pub fn components(src: *Source, a: Allocator) Allocator.Error![]ComponentInfo {
    var out: std.ArrayList(ComponentInfo) = .empty;
    for (src.root.items.items) |it| if (it == .layer) {
        const n = it.layer;
        try out.append(a, .{
            .name = n.name,
            .kind = n.kind.?,
            .exported = n.exported,
            .component = n.base,
            .variant_of = if (n.variant_of) |b| b.name else null,
            .variants = n.variants,
            .id = if (n.entry) |e| (if (e.id != 0) e.id else null) else null,
            .comments = n.comments,
        });
    };
    return out.toOwnedSlice(a);
}

/// Writes what saving `doc` now would, without changing `src`: a save
/// rewrites the source and moves the baseline it compares later saves
/// against, so a preview merges into a copy instead.
pub fn preview(src: *Source, doc: *const Document, w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    const copy = try Source.create(src.arena_state.child_allocator);
    defer copy.destroy();
    // Strings, token groups, imports and imported files stay shared:
    // `write` replaces values and adds nodes but never changes a string, a
    // group or another file in place, and the copy is gone before `src`
    // changes.
    var c: Cloner = .{ .a = copy.arena(), .from = &src.root, .to = &copy.root };
    copy.root.path = src.root.path;
    copy.root.trailing = src.root.trailing;
    copy.active = src.active;
    try copy.imported.appendSlice(c.a, src.imported.items);
    for (src.root.items.items) |it| try copy.root.items.append(c.a, switch (it) {
        .group, .import => it,
        .artboard => |n| .{ .artboard = try c.node(n) },
        .layer => |n| .{ .layer = try c.node(n) },
        .page => |pg| .{ .page = try c.page(pg) },
    });
    var entries = src.entries.iterator();
    while (entries.next()) |kv| try copy.entries.put(c.a, kv.key_ptr.*, try c.entry(kv.value_ptr.*));
    try write(copy, doc, w);
}

/// Deep copies of the nodes and entries `write` changes, each made once.
const Cloner = struct {
    a: Allocator,
    /// The design's file in the source and in the copy; nodes of other
    /// files stay shared.
    from: *File,
    to: *File,
    nodes: std.AutoHashMapUnmanaged(*Node, *Node) = .empty,
    entries: std.AutoHashMapUnmanaged(*Entry, *Entry) = .empty,
    pages: std.AutoHashMapUnmanaged(*Page, *Page) = .empty,

    fn page(c: *Cloner, pg: *Page) Allocator.Error!*Page {
        if (c.pages.get(pg)) |x| return x;
        const x = try c.a.create(Page);
        try c.pages.put(c.a, pg, x);
        x.* = pg.*;
        if (pg.artboard) |n| x.artboard = try c.node(n);
        return x;
    }

    fn node(c: *Cloner, n: *Node) Allocator.Error!*Node {
        if (n.file != c.from) return n;
        if (c.nodes.get(n)) |x| return x;
        const x = try c.a.create(Node);
        try c.nodes.put(c.a, n, x);
        x.* = n.*;
        x.file = c.to;
        if (n.page) |pg| x.page = try c.page(pg);
        if (n.base_node) |b| x.base_node = try c.node(b);
        if (n.variant_of) |v| x.variant_of = try c.node(v);
        if (n.with_variant_node) |v| x.with_variant_node = try c.node(v);
        x.props = .empty;
        try x.props.appendSlice(c.a, n.props.items);
        x.children = .empty;
        for (n.children.items) |child| try x.children.append(c.a, try c.node(child));
        x.entry = if (n.entry) |e| try c.entry(e) else null;
        return x;
    }

    fn entry(c: *Cloner, e: *Entry) Allocator.Error!*Entry {
        if (c.entries.get(e)) |x| return x;
        const x = try c.a.create(Entry);
        try c.entries.put(c.a, e, x);
        x.* = e.*;
        x.head = try c.node(e.head);
        x.top = try c.node(e.top);
        const chain = try c.a.alloc(*Node, e.chain.len);
        for (e.chain, chain) |n, *slot| slot.* = try c.node(n);
        x.chain = chain;
        const children = try c.a.alloc(*Entry, e.children.len);
        for (e.children, children) |child, *slot| slot.* = try c.entry(child);
        x.children = children;
        return x;
    }
};

/// The comments written above a layer, or above its override block.
pub fn layerComments(src: *Source, id: Id) []const []const u8 {
    const e = src.entries.get(id) orelse return &.{};
    return e.head.comments;
}

// ---- tests -------------------------------------------------------------

const testing = std.testing;

/// Written exactly as `write` formats it, so saving it unchanged must give
/// the same bytes.
const sample =
    \\kannwas 2
    \\
    \\colors = tokens {
    \\  ink: #1F1B16,
    \\  coral: #FF6B4A,
    \\  // What layers use.
    \\  accent: coral
    \\}
    \\
    \\copy = tokens {
    \\  ok: "OK"
    \\}
    \\
    \\// The component.
    \\export button = frame {
    \\  left: 0,
    \\  top: 500,
    \\  width: 100,
    \\  height: 40,
    \\  fill: colors.ink
    \\
    \\  label = text {top: 10, width: 100, height: 20, contents: "Button", fill: #FFFFFF}
    \\}
    \\
    \\card = frame {
    \\  left: 100,
    \\  top: 100,
    \\  width: 400,
    \\  height: 300,
    \\  fill: colors.accent
    \\
    \\  ok = frame : button {
    \\    left: 20,
    \\    top: 200
    \\    label {contents: copy.ok}
    \\  }
    \\
    \\  cancel = frame : button {
    \\    left: 140,
    \\    top: 200
    \\    label {contents: "Cancel"}
    \\  }
    \\}
    \\
;

const Loaded = struct {
    doc: Document,
    src: *Source,

    fn open(text: []const u8, diag: ?*Diagnostics) !Loaded {
        const nl = std.mem.findScalar(u8, text, '\n').?;
        const doc, const src = try read(testing.allocator, text[nl + 1 ..], 2, diag);
        return .{ .doc = doc, .src = src };
    }

    fn deinit(l: *Loaded) void {
        l.doc.deinit();
        l.src.destroy();
    }

    /// The caller frees the result.
    fn save(l: *Loaded) ![]u8 {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        try write(l.src, &l.doc, &out.writer);
        return out.toOwnedSlice();
    }

    /// The `nth` shape named `name`, in paint order.
    fn id(l: *Loaded, name: []const u8, nth: usize) Id {
        var n = nth;
        for (l.doc.shapes.items) |s| if (std.mem.eql(u8, s.name, name)) {
            if (n == 0) return s.id;
            n -= 1;
        };
        std.debug.panic("no shape {s} #{d}", .{ name, nth });
    }

    fn shape(l: *Loaded, name: []const u8, nth: usize) *Shape {
        return l.doc.find(l.id(name, nth)).?;
    }
};

/// The shape in `doc` with the name and position of `s`.
fn findLike(doc: *const Document, s: Shape) Shape {
    for (doc.shapes.items) |o| if (std.mem.eql(u8, o.name, s.name) and o.x == s.x and o.y == s.y) return o;
    std.debug.panic("no shape like {s} at {d},{d}", .{ s.name, s.x, s.y });
}

/// Saves `l`, reopens the result into `reopened`, and returns the text.
fn saveAndReopen(l: *Loaded, reopened: *Loaded) ![]u8 {
    const bytes = try l.save();
    errdefer testing.allocator.free(bytes);
    var diag: Diagnostics = .{};
    reopened.* = Loaded.open(bytes, &diag) catch |err| {
        std.debug.print("{s}\nline {d}: {s}\n", .{ bytes, diag.line, diag.subject() });
        return err;
    };
    return bytes;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "tokens, nesting and instances resolve to plain shapes" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    const names = [_][]const u8{ "button", "label", "card", "ok", "label", "cancel", "label" };
    try testing.expectEqual(names.len, l.doc.shapes.items.len);
    for (names, l.doc.shapes.items) |n, s| try testing.expectEqualStrings(n, s.name);

    try testing.expectEqual(Color.hex(0xFF6B4A), l.shape("card", 0).fill.?); // through the alias
    const ok = l.shape("ok", 0);
    try testing.expectEqual(Color.hex(0x1F1B16), ok.fill.?); // from the component
    try testing.expectEqual(@as(f32, 120), ok.x); // card 100 + 20
    try testing.expectEqual(@as(f32, 300), ok.y);
    const ok_label = l.shape("label", 1);
    try testing.expectEqualStrings("OK", ok_label.text);
    try testing.expectEqual(@as(f32, 120), ok_label.x);
    try testing.expectEqual(@as(f32, 310), ok_label.y);
    try testing.expectEqual(Color.hex(0xFFFFFF), ok_label.fill.?);
    try testing.expectEqualStrings("Cancel", l.shape("label", 2).text);
    try testing.expectEqualStrings("Button", l.shape("label", 0).text);
    try testing.expectEqual(@as(f32, 500), l.shape("button", 0).y);
    try testing.expect(!l.doc.canUndo());

    // Each layer's parent is the frame or instance it sits in.
    const parents = [_]?Id{ null, l.id("button", 0), null, l.id("card", 0), l.id("ok", 0), l.id("card", 0), l.id("cancel", 0) };
    for (parents, l.doc.shapes.items) |p, sh| try testing.expectEqual(p, sh.parent);
}

test "an untouched design saves as it was written" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    const bytes = try l.save();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(sample, bytes);
    // A second save, with nothing changed in between, is the same too.
    const again = try l.save();
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(sample, again);
}

test "an edited instance label is overridden on that instance only" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.setText(l.id("label", 2), "Later");
    // Changing a token-styled field writes the new value in its place.
    (try l.doc.edit(l.id("card", 0))).fill = Color.hex(0x000000);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "label {contents: \"Later\"}");
    try expectContains(bytes, "label {contents: copy.ok}");
    try expectContains(bytes, "  fill: #000000\n");
    try expectContains(bytes, "  fill: colors.ink\n");
    try expectContains(bytes, "contents: \"Button\"");
    try testing.expectEqualStrings("Later", r.shape("label", 2).text);
    try testing.expectEqualStrings("OK", r.shape("label", 1).text);
    try testing.expectEqualStrings("Button", r.shape("label", 0).text);
}

test "a token binding survives unrelated edits and undo, and a new color detaches it" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    const card = l.id("card", 0);
    try l.doc.moveBy(card, 5, 0);
    (try l.doc.edit(card)).opacity = 0.5;
    try l.doc.setName(l.id("ok", 0), "Okay");
    _ = try l.doc.undo();
    const edited = try l.save();
    defer testing.allocator.free(edited);
    try expectContains(edited, "  fill: colors.accent,\n  opacity: 0.5\n");
    // Tokens nothing refers to directly stay too.
    try expectContains(edited, "  coral: #FF6B4A,\n");

    // Setting the color the token already gives keeps the binding.
    (try l.doc.edit(card)).fill = Color.hex(0xFF6B4A);
    const same = try l.save();
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(edited, same);

    // A different color replaces the reference with that color.
    (try l.doc.edit(card)).fill = Color.hex(0x000000);
    const detached = try l.save();
    defer testing.allocator.free(detached);
    try expectContains(detached, "  fill: #000000,\n");

    // Undoing that edit after the save binds the token again.
    _ = try l.doc.undo();
    const undone = try l.save();
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(edited, undone);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expectEqual(Color.hex(0xFF6B4A), r.shape("card", 0).fill.?);
}

test "editing the component reaches every instance that did not override it" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    (try l.doc.edit(l.id("button", 0))).fill = Color.hex(0x2D4A3E);
    (try l.doc.edit(l.id("label", 0))).font_size = 18;
    // The instances on the canvas are stale copies, as in the editor.
    try testing.expectEqual(Color.hex(0x1F1B16), l.shape("ok", 0).fill.?);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "#2D4A3E"));
    try testing.expectEqual(Color.hex(0x2D4A3E), r.shape("ok", 0).fill.?);
    try testing.expectEqual(Color.hex(0x2D4A3E), r.shape("cancel", 0).fill.?);
    try testing.expectEqual(@as(f32, 18), r.shape("label", 2).font_size);
    try testing.expectEqualStrings("OK", r.shape("label", 1).text);
}

test "moving a frame alone leaves its children where they were" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    (try l.doc.edit(l.id("card", 0))).x += 50;

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expectEqual(@as(f32, 150), r.shape("card", 0).x);
    try testing.expectEqual(@as(f32, 120), r.shape("ok", 0).x);
    try testing.expectEqual(@as(f32, 120), r.shape("label", 1).x);
    try testing.expectEqual(@as(f32, 240), r.shape("cancel", 0).x);
    // The instance's label still follows its instance.
    try expectContains(bytes, "label {contents: copy.ok}");
}

test "moving a frame with its children keeps their offsets" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.moveBy(l.id("card", 0), 7, -3);
    try testing.expectEqual(@as(f32, 127), l.shape("label", 1).x);

    const bytes = try l.save();
    defer testing.allocator.free(bytes);
    const want = try std.mem.replaceOwned(u8, testing.allocator, sample, "  left: 100,\n  top: 100,", "  left: 107,\n  top: 97,");
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, bytes);
}

test "moving an instance moves its parts with it" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.moveBy(l.id("cancel", 0), 10, 0);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "  cancel = frame : button {\n    left: 150,\n    top: 200\n    label {contents: \"Cancel\"}\n  }\n");
    try testing.expectEqual(@as(f32, 250), r.shape("label", 2).x);
}

test "deleting part of an instance hides it there" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.remove(l.id("label", 1));

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "label {contents: copy.ok, visible: false}");
    try testing.expect(!r.shape("label", 1).visible);
    try testing.expect(r.shape("label", 2).visible);
}

test "a deleted component stays hidden while instances use it" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.remove(l.id("label", 0));
    try l.doc.remove(l.id("button", 0));

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expect(!r.shape("button", 0).visible);
    try testing.expect(!r.shape("label", 0).visible);
    for ([_][]const u8{ "ok", "cancel" }) |n| try testing.expect(r.shape(n, 0).visible);
    try testing.expect(r.shape("label", 1).visible and r.shape("label", 2).visible);
    try testing.expectEqualStrings("OK", r.shape("label", 1).text);

    // Once no instance uses it, it goes.
    try r.doc.remove(r.id("ok", 0));
    try r.doc.remove(r.id("cancel", 0));
    try r.doc.remove(r.id("button", 0));
    try r.doc.remove(r.id("label", 0));
    const after = try r.save();
    defer testing.allocator.free(after);
    try testing.expect(std.mem.find(u8, after, "button") == null);
}

test "deleting a frame keeps its children in place" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.remove(l.id("card", 0));

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "\nok = frame : button {\n  left: 120,\n  top: 300\n  label {contents: copy.ok}\n}\n");
    try testing.expectEqual(@as(usize, 6), r.doc.shapes.items.len);
    try testing.expectEqual(@as(f32, 240), r.shape("cancel", 0).x);
    try testing.expectEqual(@as(f32, 310), r.shape("label", 2).y);

    // Undo after the save puts the frame back around them.
    _ = try l.doc.undo();
    var u: Loaded = undefined;
    const restored = try saveAndReopen(&l, &u);
    defer testing.allocator.free(restored);
    defer u.deinit();
    try testing.expectEqualStrings(sample, restored);
}

test "a deleted instance leaves its surviving parts as plain layers" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    try l.doc.remove(l.id("ok", 0));

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "  label = text {\n    left: 20,\n    top: 210,\n    width: 100,\n    height: 20,\n    contents: copy.ok,");
    const label = r.shape("label", 1);
    try testing.expectEqualStrings("OK", label.text);
    try testing.expectEqual(@as(f32, 120), label.x);
    try testing.expectEqual(@as(f32, 310), label.y);
    try testing.expectEqualStrings("Cancel", r.shape("label", 2).text);
}

test "new layers, paint order, undo and redo survive saves" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    const added = try l.doc.addShape(.ellipse, 10, 20, 30, 40);
    try l.doc.arrange(l.id("card", 0), .back);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "\nellipse-8 = ellipse {\n  name: \"Ellipse 8\",\n  left: 10,\n  top: 20,\n  width: 30,\n  height: 40,\n  fill: #FF6B4A\n}\n");
    try testing.expectEqualStrings("card", r.doc.shapes.items[0].name);
    try testing.expectEqualStrings("Ellipse 8", r.doc.shapes.items[r.doc.shapes.items.len - 1].name);
    try testing.expect(std.mem.find(u8, bytes, "card = frame").? < std.mem.find(u8, bytes, "button = frame").?);

    _ = try l.doc.undo();
    _ = try l.doc.undo();
    const undone = try l.save();
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(sample, undone);

    _ = try l.doc.redo();
    const redone = try l.save();
    defer testing.allocator.free(redone);
    try expectContains(redone, "ellipse-8 = ellipse");
    try testing.expect(l.doc.find(added) != null);
}

test "a duplicated frame keeps its copied children nested" {
    var l = try Loaded.open(sample, null);
    defer l.deinit();
    const new_parent = try l.doc.addShape(.rect, 600, 100, 200, 100);
    _ = try l.doc.addShape(.text, 620, 130, 80, 20);
    l.doc.shapes.items[l.doc.shapes.items.len - 1].parent = new_parent;
    try l.doc.select(l.id("card", 0));
    for (l.doc.shapes.items[3..7]) |sh| try l.doc.addToSelection(sh.id);
    try l.doc.duplicateSelection();

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    // The new text sits in the new frame, relative to it.
    try expectContains(bytes, "rectangle-8 = frame {\n  name: \"Rectangle 8\",\n  left: 600,\n  top: 100,\n  width: 200,\n  height: 100,\n  fill: #D9D4CC,\n  corner-radius: 8\n\n  text-9 = text {\n    name: \"Text 9\",\n    left: 20,\n    top: 30,");
    try testing.expectEqual(r.id("Rectangle 8", 0), r.shape("Text 9", 0).parent.?);
    // Every layer, including the copied card and its children, reopens at
    // the same place under the same parent. Paint order is per tree: the
    // duplicate draws each copy right above its original, which nesting
    // cannot express.
    try testing.expectEqual(l.doc.shapes.items.len, r.doc.shapes.items.len);
    for (l.doc.shapes.items) |a| {
        const b = findLike(&r.doc, a);
        const pa = if (a.parent) |p| l.doc.shapes.items[l.doc.indexOf(p).?] else null;
        const pb = if (b.parent) |p| r.doc.shapes.items[r.doc.indexOf(p).?] else null;
        try testing.expectEqual(pa == null, pb == null);
        if (pa) |x| try testing.expectEqual(findLike(&r.doc, x).id, pb.?.id);
    }
    // The copied card holds its copied buttons, which hold their labels.
    try expectContains(bytes, "\n  ok = frame {\n");
    try expectContains(bytes, "\n    label = text {\n");
}

test "a design saved as version 2 for the first time" {
    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    doc.background = null;
    const src = try Source.create(testing.allocator);
    defer src.destroy();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(src, &doc, &out.writer);

    var r = try Loaded.open(out.written(), null);
    defer r.deinit();
    try testing.expectEqual(doc.shapes.items.len, r.doc.shapes.items.len);
    try testing.expect(r.doc.background == null);
    for (doc.shapes.items, r.doc.shapes.items) |a, b| {
        try testing.expectEqualStrings(a.name, b.name);
        try testing.expectEqualStrings(a.text, b.text);
        var x = a;
        var y = b;
        x.name = "";
        x.text = "";
        x.id = 0;
        y.name = "";
        y.text = "";
        y.id = 0;
        try testing.expectEqual(x, y);
    }
}

test "a fill's fade keeps its token through an edit, a save and a reopen" {
    const text =
        \\kannwas 2
        \\sizes = tokens {fade: 0.4}
        \\
        \\tile = frame {
        \\  width: 100,
        \\  height: 200
        \\
        \\  scrim = frame {top: 50, width: 100, height: 150, fill: #1D2A3CCC, fade-top: sizes.fade}
        \\}
        \\
        \\copy = frame : tile {left: 200}
        \\
    ;
    var l = try Loaded.open(text, null);
    defer l.deinit();
    for (0..2) |i| {
        const sc = l.shape("scrim", i);
        try testing.expectEqual(.{ 0.4, 0, 0, 0 }, .{ sc.fade_top, sc.fade_bottom, sc.fade_left, sc.fade_right });
    }
    try testing.expectEqual(@as(f32, 0), l.shape("tile", 0).fade_top);
    (try l.doc.edit(l.id("scrim", 1))).fade_right = 0.25;

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    // The edit lands on the instance; the component keeps its token.
    try expectContains(bytes, "fade-top: sizes.fade}");
    try expectContains(bytes, "scrim {fade-right: 0.25}");
    try testing.expectEqual(.{ 0.4, 0 }, .{ r.shape("scrim", 0).fade_top, r.shape("scrim", 0).fade_right });
    try testing.expectEqual(.{ 0.4, 0.25 }, .{ r.shape("scrim", 1).fade_top, r.shape("scrim", 1).fade_right });
}

test "a mode gives tokens its values while the artboard names it, and saves back unchanged" {
    const text =
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  paper: #FFFFFF,
        \\  ink: #111111,
        \\  // An alias follows the mode's value of what it names.
        \\  text: ink
        \\}
        \\
        \\// Dark: the page dark, its text light.
        \\dark = mode {
        \\  colors.paper: #0F1A2A,
        \\  colors.ink: paper
        \\}
        \\
        \\artboard {width: 200, height: 100, background: colors.paper, mode: "dark"}
        \\
        \\card = frame {
        \\  width: 100,
        \\  height: 50,
        \\  fill: colors.paper
        \\
        \\  label = text {width: 100, height: 20, contents: "Hi", fill: colors.text}
        \\}
        \\
    ;
    var l = try Loaded.open(text, null);
    defer l.deinit();
    try testing.expectEqualStrings("dark", l.src.activeMode());
    const modes = try l.src.modes(testing.allocator);
    defer testing.allocator.free(modes);
    try testing.expectEqual(@as(usize, 1), modes.len);
    try testing.expectEqual(Color.hex(0x0F1A2A), l.doc.background.?);
    try testing.expectEqual(Color.hex(0x0F1A2A), l.shape("card", 0).fill.?);
    // colors.text aliases ink, which dark sets to paper: dark's paper.
    try testing.expectEqual(Color.hex(0x0F1A2A), l.shape("label", 0).fill.?);
    const same = try l.save();
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(text["kannwas 2\n".len - 1 ..], same[std.mem.findScalar(u8, same, '\n').? ..]);

    // Back to the tokens' own values, an edit kept.
    (try l.doc.edit(l.id("card", 0))).w = 120;
    try l.src.setMode("");
    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expectEqualStrings("", r.src.activeMode());
    try expectContains(bytes, "artboard {width: 200, height: 100, background: colors.paper}");
    try testing.expectEqual(Color.hex(0xFFFFFF), r.shape("card", 0).fill.?);
    try testing.expectEqual(Color.hex(0x111111), r.shape("label", 0).fill.?);
    try testing.expectEqual(@as(f32, 120), r.shape("card", 0).w);
}

test "auto layout saves where the design places layers, and a move by hand from there" {
    const text =
        \\kannwas 2
        \\
        \\card = frame {
        \\  left: 0,
        \\  top: 100,
        \\  width: 200,
        \\  height: 60,
        \\  reflow: true
        \\
        \\  title = text {
        \\    left: 10,
        \\    top: 10,
        \\    width: 180,
        \\    height: 20,
        \\    contents: "A title",
        \\    font-size: 20,
        \\    line-height: 1,
        \\    wrap: true
        \\  }
        \\
        \\  byline = text {
        \\    left: 10,
        \\    top: 40,
        \\    width: 180,
        \\    height: 10,
        \\    contents: "By",
        \\    font-size: 10,
        \\    line-height: 1
        \\  }
        \\}
        \\
    ;
    var l = try Loaded.open(text, null);
    defer l.deinit();
    try testing.expect(l.shape("card", 0).reflow);
    // The title takes a line more than its box holds, as in a wider font.
    const two: reflow.Lines = .{ .ctx = undefined, .layout = struct {
        fn f(_: *const anyopaque, _: Allocator, _: *const Shape) Allocator.Error!reflow.Laid {
            return .{ .lines = 2 };
        }
    }.f };
    try testing.expect(try reflow.apply(&l.doc, testing.allocator, two));
    try testing.expectEqual(@as(f32, 160), l.shape("byline", 0).y);
    try testing.expectEqual(@as(f32, 80), l.shape("card", 0).h);
    const bytes = try l.save();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(text, bytes);

    l.shape("byline", 0).y += 5;
    const moved = try l.save();
    defer testing.allocator.free(moved);
    try expectContains(moved, "    top: 45,");
}

/// Written exactly as `write` formats it, threads included.
const threaded =
    \\kannwas 2
    \\
    \\artboard {
    \\  width: 400,
    \\  height: 600
    \\
    \\  thread {
    \\    comment {by: "mia", at: "2026-12-20T08:00:00Z", text: "Too small?"}
    \\  }
    \\}
    \\
    \\// The component.
    \\export button = frame {
    \\  left: 0,
    \\  top: 500,
    \\  width: 100,
    \\  height: 40,
    \\  fill: #1F1B16
    \\
    \\  thread {
    \\    comment {by: "thekorn", at: "2026-12-21T09:14:00Z", text: "64 tall feels \"heavy\" on mobile."}
    \\  }
    \\
    \\  // Contrast.
    \\  thread fill {
    \\    resolved-by: "thekorn", resolved-at: "2026-12-22T08:30:00Z"
    \\    comment {by: "mia", at: "2026-12-21T10:02:00Z", text: "Ink fails contrast."}
    \\    comment {by: "thekorn", at: "2026-12-21T11:40:00Z", text: "Coral now. OK?"}
    \\  }
    \\
    \\  label = text {top: 10, width: 100, height: 20, contents: "Button", fill: #FFFFFF}
    \\}
    \\
    \\ok = frame : button {
    \\  left: 20,
    \\  top: 200
    \\  label {
    \\    contents: "OK"
    \\
    \\    thread contents {
    \\      comment {by: "mia", at: "2026-12-21T12:00:00Z", text: "Say Continue?"}
    \\    }
    \\  }
    \\}
    \\
;

test "comment threads belong to their layer and survive edits, saves and reopening" {
    var l = try Loaded.open(threaded, null);
    defer l.deinit();
    const untouched = try l.save();
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings(threaded, untouched);

    const button = l.id("button", 0);
    const part = l.id("label", 1);
    try testing.expectEqual(@as(usize, 2), l.doc.threadsOf(button).len);
    const fill = l.doc.threadsOf(button)[1];
    try testing.expectEqualStrings("fill", fill.property);
    try testing.expectEqualStrings("thekorn", fill.resolved_by);
    try testing.expectEqualStrings("Coral now. OK?", fill.comments[1].text);
    // Threads are the layer's own: the instance and the component's label
    // have none, the instance's label has its override's.
    try testing.expectEqual(@as(usize, 0), l.doc.threadsOf(l.id("ok", 0)).len);
    try testing.expectEqual(@as(usize, 0), l.doc.threadsOf(l.id("label", 0)).len);
    try testing.expectEqualStrings("contents", l.doc.threadsOf(part)[0].property);
    try testing.expectEqualStrings("Too small?", l.doc.threadsOf(Document.artboard)[0].comments[0].text);

    // Rename the component as F2 does, reopen its fill thread, and reply
    // on the instance's label.
    try l.doc.setName(button, "Primary");
    var reopened = fill;
    reopened.resolved_by = "";
    reopened.resolved_at = "";
    try l.doc.setThreads(button, &.{ l.doc.threadsOf(button)[0], reopened });
    const question = l.doc.threadsOf(part)[0];
    var answered = question;
    answered.comments = &.{ question.comments[0], .{ .by = "thekorn", .at = "2026-12-22T09:00:00Z", .text = "Yes.\nDone." } };
    try l.doc.setThreads(part, &.{answered});

    var again: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &again);
    defer testing.allocator.free(bytes);
    defer again.deinit();
    var want: []const u8 = threaded;
    var owned: [3][]u8 = undefined;
    const edits = [_][2][]const u8{
        .{ "  fill: #1F1B16\n\n  thread {\n", "  fill: #1F1B16,\n  name: \"Primary\"\n\n  thread {\n" },
        .{ "    resolved-by: \"thekorn\", resolved-at: \"2026-12-22T08:30:00Z\"\n", "" },
        .{ "text: \"Say Continue?\"}\n", "text: \"Say Continue?\"}\n      comment {by: \"thekorn\", at: \"2026-12-22T09:00:00Z\", text: \"Yes.\\nDone.\"}\n" },
    };
    for (edits, &owned) |e, *o| {
        o.* = try std.mem.replaceOwned(u8, testing.allocator, want, e[0], e[1]);
        want = o.*;
    }
    defer for (owned) |o| testing.allocator.free(o);
    try testing.expectEqualStrings(want, bytes);

    const kept = again.doc.threadsOf(again.id("Primary", 0));
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expect(!kept[1].resolved());
    try testing.expectEqualStrings("Yes.\nDone.", again.doc.threadsOf(again.id("label", 1))[0].comments[1].text);
}

test "threads on parts, new layers and deleted layers" {
    const text =
        \\kannwas 2
        \\
        \\b = frame {
        \\  width: 100,
        \\  height: 40
        \\
        \\  label = text {width: 100, height: 20}
        \\}
        \\
        \\x = frame : b {left: 200}
        \\
        \\gone = frame {
        \\  width: 10,
        \\  height: 10
        \\
        \\  thread {
        \\    comment {by: "mia", at: "2026-12-21T10:02:00Z", text: "Remove?"}
        \\  }
        \\}
        \\
    ;
    var l = try Loaded.open(text, null);
    defer l.deinit();
    const note: document.Thread = .{ .comments = &.{.{ .by = "mia", .at = "2026-12-21T10:03:00Z", .text = "Hi" }} };
    try l.doc.setThreads(l.id("label", 1), &.{note});
    try l.doc.remove(l.id("gone", 0));
    // A new layer named like the keyword, inside a frame.
    const frame = l.id("b", 0);
    const fresh = try l.doc.addShape(.rect, 0, 0, 5, 5);
    try l.doc.setName(fresh, "Thread");
    (try l.doc.edit(fresh)).parent = frame;
    try l.doc.setThreads(fresh, &.{note});
    // A design without an artboard line gets one for its threads.
    try l.doc.setThreads(Document.artboard, &.{note});

    var again: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &again);
    defer testing.allocator.free(bytes);
    defer again.deinit();
    try expectContains(bytes,
        \\x = frame : b {
        \\  left: 200
        \\  label {
        \\    thread {
        \\      comment {by: "mia", at: "2026-12-21T10:03:00Z", text: "Hi"}
        \\    }
        \\  }
        \\}
    );
    try expectContains(bytes, "  thread-2 = frame {\n    name: \"Thread\",");
    try expectContains(bytes, "kannwas 2\n\nartboard {\n  thread {\n    comment {by: \"mia\", at: \"2026-12-21T10:03:00Z\", text: \"Hi\"}\n  }\n}\n");
    try testing.expectEqualStrings("Hi", again.doc.threadsOf(Document.artboard)[0].comments[0].text);
    try testing.expect(std.mem.find(u8, bytes, "Remove?") == null);
    try testing.expectEqualStrings("Hi", again.doc.threadsOf(again.id("label", 1))[0].comments[0].text);
    try testing.expectEqualStrings("Hi", again.doc.threadsOf(again.id("Thread", 0))[0].comments[0].text);
    try testing.expectEqual(@as(usize, 0), again.doc.threadsOf(again.id("label", 0)).len);
}

test "malformed threads name their line" {
    const head = "kannwas 2\nb = frame {label = text {}}\n";
    const ok = "comment {by: \"mia\", at: \"2026-12-21T10:02:00Z\", text: \"x\"}";
    const cases = [_]struct { src: []const u8, err: anyerror, line: usize, subject: []const u8 }{
        .{ .src = head ++ "x = frame {thread padding {" ++ ok ++ "}}\n", .err = error.Unsupported, .line = 3, .subject = "padding" },
        .{ .src = head ++ "x = ellipse {\n  thread corner-radius {" ++ ok ++ "}\n}\n", .err = error.Unsupported, .line = 4, .subject = "corner-radius" },
        .{ .src = head ++ "artboard {thread fill {" ++ ok ++ "}}\n", .err = error.Unsupported, .line = 3, .subject = "fill" },
        .{ .src = head ++ "x = frame {thread {}}\n", .err = error.Malformed, .line = 3, .subject = "thread" },
        .{ .src = head ++ "x = frame {thread {resolved-by: \"mia\" " ++ ok ++ "}}\n", .err = error.Malformed, .line = 3, .subject = "thread" },
        .{ .src = head ++ "x = frame {thread {resolved-by: \"mia\", resolved-at: \"yesterday\" " ++ ok ++ "}}\n", .err = error.Malformed, .line = 3, .subject = "yesterday" },
        .{ .src = head ++ "x = frame {thread {\n  comment {by: \"mia\", at: \"2026-12-21\", text: \"x\"}\n}}\n", .err = error.Malformed, .line = 4, .subject = "2026-12-21" },
        .{ .src = head ++ "x = frame {thread {comment {by: \"mia\", text: \"x\"}}}\n", .err = error.Malformed, .line = 3, .subject = "comment" },
        .{ .src = head ++ "x = frame {thread {comment {by: \"mia\", at: \"2026-12-21T10:02:00Z\", text: \"x\", likes: \"3\"}}}\n", .err = error.Unsupported, .line = 3, .subject = "likes" },
        .{ .src = head ++ "x = frame {thread {reaction: \"+1\"}}\n", .err = error.Unsupported, .line = 3, .subject = "reaction" },
        .{ .src = head ++ "x = frame {\n  thread = frame {}\n}\n", .err = error.Malformed, .line = 4, .subject = "thread" },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{};
        testing.expectError(c.err, Loaded.open(c.src, &diag)) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
        testing.expectEqual(c.line, diag.line) catch |e| {
            std.debug.print("source:\n{s}\nline {d}\n", .{ c.src, diag.line });
            return e;
        };
        testing.expectEqualStrings(c.subject, diag.subject()) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
    }
}

test "invalid references and unsupported constructs name their line" {
    const head = "kannwas 2\nsizes = tokens {pill: 32}\nb = frame {label = text {}}\n";
    const cases = [_]struct { src: []const u8, err: anyerror, line: usize, subject: []const u8 }{
        .{ .src = head ++ "x = frame {fill: colors.ink}\n", .err = error.UnknownReference, .line = 4, .subject = "colors.ink" },
        .{ .src = head ++ "x = frame {fill: sizes.huge}\n", .err = error.UnknownReference, .line = 4, .subject = "sizes.huge" },
        .{ .src = head ++ "x = frame {fill: sizes.pill}\n", .err = error.TypeMismatch, .line = 4, .subject = "fill" },
        .{ .src = head ++ "x = frame {fill: pill}\n", .err = error.UnknownReference, .line = 4, .subject = "pill" },
        .{ .src = head ++ "t = tokens {\n  a: b,\n  b: a\n}\n", .err = error.CircularReference, .line = 5, .subject = "a" },
        .{ .src = head ++ "t = tokens {a: nope}\n", .err = error.UnknownReference, .line = 4, .subject = "t.nope" },
        .{ .src = head ++ "m = mode {sizes.wide: 4}\n", .err = error.UnknownReference, .line = 4, .subject = "sizes.wide" },
        .{ .src = head ++ "m = mode {sizes.pill: #FFFFFF}\n", .err = error.TypeMismatch, .line = 4, .subject = "sizes.pill" },
        .{ .src = head ++ "m = mode {pill: 4}\n", .err = error.Malformed, .line = 4, .subject = "pill" },
        .{ .src = head ++ "artboard {width: 10, height: 10, mode: \"dim\"}\n", .err = error.UnknownReference, .line = 4, .subject = "dim" },
        .{ .src = head ++ "m = mode {sizes.pill: 4}\nx = frame {width: m.sizes}\n", .err = error.UnknownReference, .line = 5, .subject = "m.sizes" },
        .{ .src = head ++ "x = frame : nope {}\n", .err = error.UnknownReference, .line = 4, .subject = "nope" },
        .{ .src = head ++ "x = frame : sizes {}\n", .err = error.UnknownReference, .line = 4, .subject = "sizes" },
        .{ .src = head ++ "x = frame : x {}\n", .err = error.CircularReference, .line = 4, .subject = "x" },
        .{ .src = head ++ "x = frame {\n  y = frame : x {}\n}\n", .err = error.CircularReference, .line = 4, .subject = "x" },
        .{ .src = head ++ "x = text : b {}\n", .err = error.TypeMismatch, .line = 4, .subject = "b" },
        .{ .src = head ++ "x = frame : b {\n  caption {contents: \"x\"}\n}\n", .err = error.UnknownReference, .line = 5, .subject = "caption" },
        .{ .src = head ++ "x = frame : b {\n  label {corner-radius: 3}\n}\n", .err = error.Unsupported, .line = 5, .subject = "corner-radius" },
        .{ .src = head ++ "x = frame : b {extra = frame {}}\n", .err = error.Unsupported, .line = 4, .subject = "extra" },
        .{ .src = head ++ "x = frame {label {}}\n", .err = error.UnknownReference, .line = 4, .subject = "label" },
        .{ .src = head ++ "x = text {contents: 5}\n", .err = error.TypeMismatch, .line = 4, .subject = "contents" },
        .{ .src = head ++ "x = text {align: .justify}\n", .err = error.Unsupported, .line = 4, .subject = ".justify" },
        .{ .src = head ++ "x = text {y = frame {}}\n", .err = error.Malformed, .line = 4, .subject = "y" },
        .{ .src = head ++ "x = ellipse {corner-radius: 2}\n", .err = error.Unsupported, .line = 4, .subject = "corner-radius" },
        .{ .src = head ++ "x = frame {padding: 12}\n", .err = error.Unsupported, .line = 4, .subject = "padding" },
        .{ .src = head ++ "x = frame {fill: #FFF, fill: #000}\n", .err = error.Malformed, .line = 4, .subject = "fill" },
        .{ .src = head ++ "x = frame {width: -1}\n", .err = error.Malformed, .line = 4, .subject = "x" },
        .{ .src = head ++ "x = frame {fade-top: 1.5}\n", .err = error.Malformed, .line = 4, .subject = "x" },
        .{ .src = head ++ "x = ellipse {fade-left: -0.1}\n", .err = error.Malformed, .line = 4, .subject = "x" },
        .{ .src = head ++ "x = text {fade-top: 0.5}\n", .err = error.Unsupported, .line = 4, .subject = "fade-top" },
        .{ .src = head ++ "x = frame {fill: #12345}\n", .err = error.Malformed, .line = 4, .subject = "#12345" },
        .{ .src = head ++ "x = frame {name: \"open}\n", .err = error.Malformed, .line = 4, .subject = "unterminated string" },
        .{ .src = head ++ "x = asset {}\n", .err = error.Unsupported, .line = 4, .subject = "asset" },
        .{ .src = head ++ "b = frame {}\n", .err = error.Malformed, .line = 4, .subject = "b" },
        .{ .src = head ++ "import \"tokens/colors.kw\" as Colors\n", .err = error.Unsupported, .line = 4, .subject = "import" },
        .{ .src = head ++ "@variant\nx = frame : b {}\n", .err = error.Unsupported, .line = 4, .subject = "variant" },
        .{ .src = head ++ "@variants(x)\nx = frame {}\n", .err = error.NotVariant, .line = 4, .subject = "x" },
        .{ .src = head ++ "x = frame {}\n@variants(c)\ny = frame {}\nc = frame : x {}\n", .err = error.NotVariant, .line = 5, .subject = "c" },
        .{ .src = head ++ "@variants(nope)\nx = frame {}\n", .err = error.UnknownReference, .line = 4, .subject = "nope" },
        .{ .src = head ++ "@variants(sizes)\nx = frame {}\n", .err = error.UnknownReference, .line = 4, .subject = "sizes" },
        .{ .src = head ++ "@variants(c, c)\nx = frame {}\nc = frame : x {}\n", .err = error.Malformed, .line = 4, .subject = "c" },
        .{ .src = head ++ "@variants(c)\nx = frame {}\n@variants(c)\ny = frame {}\nc = frame : x {}\n", .err = error.Conflict, .line = 6, .subject = "c" },
        .{ .src = head ++ "@variants(B.c)\nx = frame {}\n", .err = error.Unsupported, .line = 4, .subject = "variants in other files" },
        .{ .src = head ++ "@variants()\nx = frame {}\n", .err = error.Malformed, .line = 4, .subject = "@" },
        .{ .src = head ++ "@variants(c)\nt = tokens {a: 1}\n", .err = error.Malformed, .line = 4, .subject = "@variants" },
        .{ .src = head ++ "@variants(c)\nartboard {width: 10}\n", .err = error.Malformed, .line = 4, .subject = "@variants" },
        .{ .src = head ++ "@variants(c)\n", .err = error.Malformed, .line = 4, .subject = "@variants" },
        .{ .src = head ++ "x = frame : b {\n  @with-variant(b)\n  label {}\n}\n", .err = error.NotVariant, .line = 5, .subject = "b" },
        .{ .src = head ++ "c = frame {}\nd = frame {k = frame : b {}}\nx = frame : d {\n  @with-variant(c)\n  k {}\n}\n", .err = error.NotVariant, .line = 7, .subject = "c" },
        .{ .src = head ++ "d = frame {k = frame : b {}}\nx = frame : d {\n  @with-variant(nope)\n  k {}\n}\n", .err = error.UnknownReference, .line = 6, .subject = "nope" },
        .{ .src = head ++ "x = frame {\n  @with-variant(b)\n}\n", .err = error.Malformed, .line = 5, .subject = "@with-variant" },
        .{ .src = head ++ "x = frame : b {\n  @with-variant(b)\n  fill: #FFFFFF\n}\n", .err = error.Malformed, .line = 5, .subject = "@with-variant" },
        .{ .src = head ++ "x = frame : b {\n  @with-variant(b)\n}\n", .err = error.Malformed, .line = 5, .subject = "@with-variant" },
        .{ .src = head ++ "x = frame {\n  border: {color: #FFF}\n}\n", .err = error.Unsupported, .line = 5, .subject = "border" },
        .{ .src = head ++ "x = frame {\n", .err = error.Malformed, .line = 5, .subject = "" },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{};
        testing.expectError(c.err, Loaded.open(c.src, &diag)) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
        testing.expectEqual(c.line, diag.line) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
        testing.expectEqualStrings(c.subject, diag.subject()) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
    }
}

const paged =
    \\kannwas 2
    \\
    \\colors = tokens {
    \\  ink: #1F1B16,
    \\  paper: #F5F1EA
    \\}
    \\
    \\dark = mode {
    \\  colors.paper: #0F1A2A
    \\}
    \\
    \\artboard {mode: "dark"}
    \\
    \\// Where people sign in.
    \\page "Sign in" {
    \\  artboard {width: 390, height: 844, background: colors.paper}
    \\
    \\  export button = frame {
    \\    left: 24,
    \\    top: 700,
    \\    width: 342,
    \\    height: 56,
    \\    fill: colors.ink
    \\
    \\    label = text {top: 16, width: 342, height: 24, contents: "Sign in", fill: #FFFFFF}
    \\  }
    \\}
    \\
    \\page "Settings" {
    \\  artboard {
    \\    width: 390,
    \\    height: 600
    \\
    \\    thread {
    \\      comment {by: "mia", at: "2026-12-20T08:00:00Z", text: "Shorter than sign in?"}
    \\    }
    \\  }
    \\
    \\  save = frame : button {
    \\    top: 500
    \\    label {contents: "Save"}
    \\  }
    \\  // More to come.
    \\}
    \\
;

test "each page draws its own canvas from shared tokens and saves back unchanged" {
    var l = try Loaded.open(paged, null);
    defer l.deinit();
    try testing.expect(l.src.paged());
    try testing.expectEqual(@as(usize, 2), l.doc.pageCount());
    try testing.expectEqualStrings("Sign in", l.doc.pageName(0));
    try testing.expectEqualStrings("Settings", l.doc.pageName(1));
    try testing.expectEqual(@as(usize, 0), l.doc.page);
    // The first page: its artboard, its layers, in the file's mode.
    try testing.expectEqual(@as(f32, 844), l.doc.height);
    try testing.expectEqual(Color.hex(0x0F1A2A), l.doc.background.?);
    try testing.expectEqual(@as(usize, 2), l.doc.shapes.items.len);
    try testing.expectEqual(@as(usize, 0), l.doc.threadsOf(Document.artboard).len);
    try testing.expect(!l.doc.canUndo());

    // The second page draws an instance of the first page's component.
    l.doc.showPage(1);
    try testing.expectEqual(@as(f32, 600), l.doc.height);
    try testing.expectEqual(Color.hex(0xFFFFFF), l.doc.background.?);
    try testing.expectEqual(@as(usize, 2), l.doc.shapes.items.len);
    try testing.expectEqualStrings("save", l.doc.shapes.items[0].name);
    try testing.expectEqual(Color.hex(0x1F1B16), l.doc.shapes.items[0].fill.?);
    try testing.expectEqual(@as(f32, 500), l.doc.shapes.items[0].y);
    try testing.expectEqualStrings("Save", l.doc.shapes.items[1].text);
    try testing.expectEqual(@as(usize, 1), l.doc.threadsOf(Document.artboard).len);
    try testing.expect(!l.doc.canUndo());
    try testing.expectEqual(@as(u64, 0), l.doc.revision);

    // Saved from either page, the file is as written.
    const bytes = try l.save();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(paged, bytes);

    // A preview of an edit writes what saving will, every page included,
    // and leaves the source as it was: previewing again writes the same.
    try l.doc.moveBy(l.doc.shapes.items[0].id, 0, 7);
    var first: Io.Writer.Allocating = .init(testing.allocator);
    defer first.deinit();
    try preview(l.src, &l.doc, &first.writer);
    var again: Io.Writer.Allocating = .init(testing.allocator);
    defer again.deinit();
    try preview(l.src, &l.doc, &again.writer);
    try testing.expectEqualStrings(first.written(), again.written());
    const edited = try l.save();
    defer testing.allocator.free(edited);
    try testing.expectEqualStrings(edited, first.written());
    try testing.expect(!std.mem.eql(u8, paged, edited));
    try testing.expect(std.mem.find(u8, edited, "page \"Sign in\"") != null);
}

test "edits, undo and threads stay on their page through switching, saving and reopening" {
    var l = try Loaded.open(paged, null);
    defer l.deinit();
    const button = l.id("button", 0);
    // Page 1: widen the component, which page 2's instance follows.
    (try l.doc.edit(button)).w = 300;
    try l.doc.select(button);

    l.doc.showPage(1);
    try testing.expect(!l.doc.canUndo());
    try testing.expect(l.doc.find(button) == null);
    try testing.expectEqual(@as(?usize, 0), l.doc.pageOf(button));
    const note = try l.doc.addShape(.text, 24, 40, 200, 30);
    try l.doc.setText(note, "Notifications");
    const keep = [_]document.Thread{.{ .comments = &.{.{ .by = "thekorn", .at = "2026-12-22T10:00:00Z", .text = "Add a toggle."}} }};
    try l.doc.setThreads(note, &keep);
    // Undo here takes back page 2's last step only.
    try testing.expect(try l.doc.undo());
    try testing.expectEqual(@as(usize, 0), l.doc.threadsOf(note).len);
    try testing.expect(try l.doc.redo());

    l.doc.showPage(0);
    // Page 1 kept its edit, selection and history.
    try testing.expectEqual(@as(f32, 300), l.doc.find(button).?.w);
    try testing.expect(l.doc.isSelected(button));
    try testing.expect(l.doc.canUndo());

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes,
        \\page "Settings" {
        \\  artboard {
    );
    try expectContains(bytes, "    contents: \"Notifications\"");
    try testing.expectEqual(@as(usize, 2), r.doc.pageCount());
    try testing.expectEqual(@as(f32, 300), r.shape("button", 0).w);
    try testing.expectEqual(@as(usize, 2), r.doc.shapes.items.len);
    r.doc.showPage(1);
    try testing.expectEqual(@as(usize, 3), r.doc.shapes.items.len);
    // The instance has no width of its own, so it follows the component.
    try testing.expectEqual(@as(f32, 300), r.shape("save", 0).w);
    try testing.expectEqualStrings("Notifications", r.doc.shapes.items[2].text);
    try testing.expectEqual(@as(usize, 1), r.doc.threadsOf(r.doc.shapes.items[2].id).len);
    try testing.expectEqual(@as(usize, 1), r.doc.threadsOf(Document.artboard).len);
    // Undo on page 1 still takes back the widening, not page 2's note.
    l.doc.showPage(0);
    try testing.expect(try l.doc.undo());
    try testing.expectEqual(@as(f32, 342), l.doc.find(button).?.w);
    l.doc.showPage(1);
    try testing.expect(l.doc.find(note) != null);
}

test "a design without pages saves unchanged until it gets a second page or a page name" {
    const flat =
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  paper: #FFFFFF
        \\}
        \\
        \\dark = mode {
        \\  colors.paper: #000000
        \\}
        \\
        \\artboard {width: 200, height: 100, background: colors.paper, mode: "dark"}
        \\
        \\card = frame {width: 100, height: 50, fill: colors.paper}
        \\
        \\// Images go last.
        \\images = tokens {
        \\  logo: "x"
        \\}
        \\
    ;
    var l = try Loaded.open(flat, null);
    defer l.deinit();
    try testing.expect(!l.src.paged());
    try testing.expectEqual(@as(usize, 1), l.doc.pageCount());
    try testing.expectEqualStrings(Document.default_page_name, l.doc.pageName(0));
    const same = try l.save();
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(flat, same);

    const i = try l.doc.addPage("Dark card");
    try testing.expectEqual(@as(u64, 1), l.doc.revision);
    l.doc.showPage(i);
    // A new page starts with the artboard of the page it was added from.
    try testing.expectEqual(@as(f32, 200), l.doc.width);
    try testing.expectEqual(@as(usize, 0), l.doc.shapes.items.len);
    _ = try l.doc.addShape(.ellipse, 10, 10, 20, 20);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expectEqualStrings(
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  paper: #FFFFFF
        \\}
        \\
        \\dark = mode {
        \\  colors.paper: #000000
        \\}
        \\
        \\artboard {mode: "dark"}
        \\
        \\page "Page 1" {
        \\  artboard {width: 200, height: 100, background: colors.paper}
        \\
        \\  card = frame {width: 100, height: 50, fill: colors.paper}
        \\}
        \\
        \\page "Dark card" {
        \\  artboard {width: 200, height: 100, background: #000000}
        \\
        \\  ellipse-2 = ellipse {
        \\    name: "Ellipse 2",
        \\    left: 10,
        \\    top: 10,
        \\    width: 20,
        \\    height: 20,
        \\    fill: #FF6B4A
        \\  }
        \\}
        \\
        \\// Images go last.
        \\images = tokens {
        \\  logo: "x"
        \\}
        \\
    , bytes);
    try testing.expectEqualStrings("dark", r.src.activeMode());
    try testing.expectEqual(@as(usize, 2), r.doc.pageCount());
    try testing.expectEqual(@as(usize, 1), r.doc.shapes.items.len);

    // Renaming the only page of a design without pages writes it in pages too.
    var one = try Loaded.open(flat, null);
    defer one.deinit();
    try one.doc.renamePage(0, "Card");
    const named = try one.save();
    defer testing.allocator.free(named);
    try expectContains(named, "page \"Card\" {\n  artboard {width: 200");
}

test "pages are renamed, moved and removed, and a removed page's components stay for instances" {
    var l = try Loaded.open(paged, null);
    defer l.deinit();
    try testing.expectError(error.PageNameTaken, l.doc.renamePage(1, " Sign in "));
    try testing.expectError(error.InvalidPageName, l.doc.renamePage(1, "  "));
    try testing.expectError(error.InvalidPageName, l.doc.addPage("Two\nlines"));
    try l.doc.renamePage(1, "Preferences");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Page 3", l.doc.newPageName(&buf));
    const empty = try l.doc.addPage(l.doc.newPageName(&buf));
    l.doc.movePage(empty, 0);
    try testing.expectEqualStrings("Page 3", l.doc.pageName(0));
    try testing.expectEqual(@as(usize, 1), l.doc.page);

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes,
        \\artboard {mode: "dark"}
        \\
        \\page "Page 3" {
        \\  artboard {width: 390, height: 844, background: #0F1A2A}
        \\}
        \\
        \\// Where people sign in.
        \\page "Sign in" {
    );
    try expectContains(bytes, "page \"Preferences\" {");
    try testing.expectEqualStrings("Preferences", r.doc.pageName(2));

    // Removing the page with the component keeps it, hidden, for the instance.
    try r.doc.removePage(1);
    try testing.expectError(error.LastPage, blk: {
        try r.doc.removePage(0);
        break :blk r.doc.removePage(0);
    });
    try testing.expectEqualStrings("Preferences", r.doc.pageName(0));
    var again: Loaded = undefined;
    const last = try saveAndReopen(&r, &again);
    defer testing.allocator.free(last);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.doc.pageCount());
    try expectContains(last, "page \"Preferences\" {");
    try expectContains(last, "export button = frame {");
    try testing.expect(!again.shape("button", 0).visible);
    try testing.expect(again.shape("save", 0).visible);
}

test "malformed pages name their line" {
    const cases = [_]struct { []const u8, anyerror, usize, []const u8 }{
        .{ "kannwas 2\npage \"A\" {}\nloose = frame {}\n", error.OutsidePage, 3, "loose" },
        .{ "kannwas 2\nartboard {width: 10}\npage \"A\" {}\n", error.OutsidePage, 2, "width" },
        .{ "kannwas 2\npage \"A\" {}\npage \"A\" {}\n", error.Conflict, 3, "A" },
        .{ "kannwas 2\npage \"A\" {\n  artboard {mode: \"x\"}\n}\n", error.InsidePage, 3, "mode" },
        .{ "kannwas 2\npage \"A\" {\n  page \"B\" {}\n}\n", error.Malformed, 3, "page" },
        .{ "kannwas 2\npage \"A\" {\n  c = tokens {}\n}\n", error.InsidePage, 3, "c" },
        .{ "kannwas 2\npage \"A\" {\n  import \"x.kw\"\n}\n", error.InsidePage, 3, "import" },
        .{ "kannwas 2\npage \" \" {}\n", error.Malformed, 2, "page" },
        .{ "kannwas 2\npage \"A\" {\n  x = frame {}\n", error.Malformed, 2, "page" },
        .{ "kannwas 2\npage \"A\" {\n  artboard {}\n  artboard {}\n}\n", error.Malformed, 4, "artboard" },
        .{ "kannwas 2\npage \"A\" {\n  x = frame {}\n}\npage \"B\" {\n  x = frame {}\n}\n", error.Malformed, 6, "x" },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{};
        try testing.expectError(c[1], Loaded.open(c[0], &diag));
        try testing.expectEqual(c[2], diag.line);
        try testing.expectEqualStrings(c[3], diag.subject());
    }
    // A layer may still be called page.
    var l = try Loaded.open("kannwas 2\npage = frame {}\n", null);
    l.deinit();
}

test "running out of memory while reading imports leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            const text = "import \"components/button.kw\" as B\nok = frame : B.quiet {label {contents: \"OK\"}}\n";
            const files: Files = .{ .ctx = &library, .name = "card.kw", .readFn = TestFiles.get };
            const doc, const src = try readFiles(gpa, text, 2, files, null);
            var d = doc;
            d.deinit();
            src.destroy();
        }
    }.run, .{});
}

test "running out of memory while reading or saving leaks nothing" {
    for ([_][]const u8{ sample, threaded, paged }) |text| try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, design: []const u8) !void {
            const doc, const src = try read(gpa, design["kannwas 2\n".len..], 2, null);
            var d = doc;
            defer d.deinit();
            defer src.destroy();
            try d.remove(d.shapes.items[1].id);
            const t = try d.addShape(.text, 1, 2, 3, 4);
            try d.setThreads(t, &.{.{ .comments = &.{.{ .by = "mia", .at = "2026-12-21T10:02:00Z", .text = "New" }} }});
            // Pages, which a design without them then saves in.
            try d.renamePage(0, "First");
            d.showPage(try d.addPage("Second"));
            _ = try d.addShape(.ellipse, 1, 2, 3, 4);
            var out: Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            write(src, &d, &out.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => |e| return e,
            };
        }
    }.run, .{text});
}

/// Files for `readFiles`, by path relative to the design's folder.
const TestFiles = struct {
    files: []const [2][]const u8,

    fn get(ctx: *const anyopaque, a: Allocator, path: []const u8) (error{FileNotFound} || Allocator.Error)![]const u8 {
        const t: *const TestFiles = @ptrCast(@alignCast(ctx));
        for (t.files) |f| if (std.mem.eql(u8, f[0], path)) return a.dupe(u8, f[1]);
        return error.FileNotFound;
    }

    fn open(t: *const TestFiles, text: []const u8, diag: ?*Diagnostics) !Loaded {
        const nl = std.mem.findScalar(u8, text, '\n').?;
        const files: Files = .{ .ctx = t, .name = "card.kw", .readFn = get };
        const doc, const src = try readFiles(testing.allocator, text[nl + 1 ..], 2, files, diag);
        return .{ .doc = doc, .src = src };
    }
};

const library: TestFiles = .{ .files = &.{
    .{ "tokens/colors.kw",
    \\kannwas 2
    \\
    \\export colors = tokens {
    \\  ink: #111111,
    \\  paper: #FFFFFF
    \\}
    \\
    \\palette = tokens {
    \\  red: #FF0000
    \\}
    \\
    \\export dark = mode {
    \\  colors.ink: #EEEEEE
    \\}
    \\
    },
    .{ "components/button.kw",
    \\kannwas 2
    \\
    \\import "../tokens/colors.kw"
    \\
    \\export button = frame {
    \\  width: 100,
    \\  height: 40,
    \\  fill: colors.ink
    \\
    \\  label = text {top: 10, width: 100, height: 20, contents: "Button", fill: colors.paper}
    \\}
    \\
    \\export quiet = frame : button {fill: none}
    \\
    \\secret = frame {width: 1, height: 1}
    \\
    },
    .{ "other.kw", "kannwas 2\nexport colors = tokens {ink: #000000}\nexport dark = mode {colors.ink: #222222}\n" },
    // A cycle through a file with the older extension.
    .{ "a.kw", "kannwas 2\nimport \"b.kannwas\"\n" },
    .{ "b.kannwas", "kannwas 2\nimport \"a.kw\"\n" },
    .{ "broken.kw", "kannwas 2\nx = frame {fill: colors.nope}\n" },
    .{ "headless.kw", "x = frame {}\n" },
} };

test "a design draws what other files export, and a save writes only the design" {
    const text =
        \\kannwas 2
        \\
        \\// Components and tokens from files beside this one.
        \\import "components/button.kw" as Button
        \\import "tokens/colors.kw" as Colors
        \\
        \\artboard {width: 400, height: 300, background: Colors.colors.paper}
        \\
        \\ok = frame : Button.quiet {
        \\  left: 20,
        \\  top: 200
        \\  label {contents: "OK"}
        \\}
        \\
        \\title = text {left: 20, top: 20, width: 200, height: 30, fill: Colors.colors.ink}
        \\
    ;
    var l = try library.open(text, null);
    defer l.deinit();
    // Imported layers draw only through instances.
    try testing.expectEqual(@as(usize, 3), l.doc.shapes.items.len);
    try testing.expectEqual(Color.hex(0xFFFFFF), l.doc.background.?);
    // An instance of a variant, itself an instance, in another file.
    const ok = l.shape("ok", 0);
    try testing.expectEqual(@as(?Color, null), ok.fill);
    try testing.expectEqual(@as(f32, 100), ok.w);
    try testing.expectEqualStrings("OK", l.shape("label", 0).text);
    try testing.expectEqual(Color.hex(0xFFFFFF), l.shape("label", 0).fill.?);
    try testing.expectEqual(@as(f32, 210), l.shape("label", 0).y);
    try testing.expectEqual(Color.hex(0x111111), l.shape("title", 0).fill.?);
    const info = propInfo(l.src, &l.doc, l.shape("title", 0).*, .fill).?;
    try testing.expectEqualStrings("Colors.colors", info.token_group);
    try testing.expectEqualStrings("Button.quiet", layerInfo(l.src, l.id("ok", 0)).?.component.?);

    const same = try l.save();
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(text, same);

    // Edits to an imported component's parts land in this file.
    try l.doc.setText(l.id("label", 0), "Yes");
    (try l.doc.edit(l.id("title", 0))).fill = Color.hex(0xFF0000);
    var r: Loaded = undefined;
    const bytes = blk: {
        const b = try l.save();
        errdefer testing.allocator.free(b);
        r = try library.open(b, null);
        break :blk b;
    };
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "import \"components/button.kw\" as Button\nimport \"tokens/colors.kw\" as Colors\n");
    try expectContains(bytes, "  label {contents: \"Yes\"}");
    try expectContains(bytes, "fill: #FF0000");
    try testing.expect(std.mem.find(u8, bytes, "export") == null);
    try testing.expectEqualStrings("Yes", r.shape("label", 0).text);

    // A part left behind by a deleted instance keeps its token, named
    // as this file can.
    try r.doc.remove(r.id("ok", 0));
    var r2: Loaded = undefined;
    const kept = blk: {
        const b = try r.save();
        errdefer testing.allocator.free(b);
        r2 = try library.open(b, null);
        break :blk b;
    };
    defer testing.allocator.free(kept);
    defer r2.deinit();
    try expectContains(kept, "fill: Colors.colors.paper");
    try testing.expectEqual(Color.hex(0xFFFFFF), r2.shape("label", 0).fill.?);
}

test "modes of one name from several files are one mode, and a file loads once" {
    const text =
        \\kannwas 2
        \\
        \\import "components/button.kw"
        \\import "tokens/colors.kw"
        \\
        \\dark = mode {
        \\  colors.paper: #000000
        \\}
        \\
        \\artboard {width: 400, height: 300, background: colors.paper, mode: "dark"}
        \\
        \\ok = frame : button {left: 20, top: 200}
        \\
    ;
    var l = try library.open(text, null);
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.src.imported.items.len);
    const modes = try l.src.modes(testing.allocator);
    defer testing.allocator.free(modes);
    try testing.expectEqual(@as(usize, 1), modes.len);
    try testing.expectEqualStrings("dark", modes[0]);
    // This file's dark and the token file's dark both apply, also inside
    // the imported component.
    try testing.expectEqual(Color.hex(0x000000), l.doc.background.?);
    try testing.expectEqual(Color.hex(0xEEEEEE), l.shape("ok", 0).fill.?);
    try testing.expectEqual(Color.hex(0x000000), l.shape("label", 0).fill.?);

    // A new layer doesn't take a name the imports bring in.
    _ = try l.doc.addShape(.rect, 0, 0, 10, 10);
    try l.doc.setName(l.doc.shapes.items[l.doc.shapes.items.len - 1].id, "Button");
    var r: Loaded = undefined;
    const bytes = blk: {
        const b = try l.save();
        errdefer testing.allocator.free(b);
        r = try library.open(b, null);
        break :blk b;
    };
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "button-2 = frame {");
}

test "missing files, cycles and clashes between files name the file and line" {
    const cases = [_]struct { src: []const u8, err: anyerror, file: []const u8 = "", line: usize, subject: []const u8 }{
        .{ .src = "import \"nope.kw\"\n", .err = error.MissingFile, .line = 2, .subject = "nope.kw" },
        .{ .src = "import \"a.kw\"\n", .err = error.ImportCycle, .file = "b.kannwas", .line = 2, .subject = "a.kw" },
        .{ .src = "import \"./card.kw\"\n", .err = error.ImportCycle, .line = 2, .subject = "./card.kw" },
        .{ .src = "import \"broken.kw\"\n", .err = error.UnknownReference, .file = "broken.kw", .line = 2, .subject = "colors.nope" },
        .{ .src = "import \"headless.kw\"\n", .err = error.Malformed, .file = "headless.kw", .line = 1, .subject = "kannwas 2" },
        .{ .src = "import \"/tmp/x.kw\"\n", .err = error.Malformed, .line = 2, .subject = "/tmp/x.kw" },
        .{ .src = "import \"x.elyx\"\n", .err = error.Malformed, .line = 2, .subject = "x.elyx" },
        .{ .src = "import \"x.kw.bak\"\n", .err = error.Malformed, .line = 2, .subject = "x.kw.bak" },
        .{ .src = "import \"nope.kannwas\"\n", .err = error.MissingFile, .line = 2, .subject = "nope.kannwas" },
        .{ .src = "import \"c:/x.kw\"\n", .err = error.Malformed, .line = 2, .subject = "c:/x.kw" },
        // Only what a file exports, and only from the files it imports.
        .{ .src = "import \"components/button.kw\" as B\nx = frame : B.secret {}\n", .err = error.UnknownReference, .line = 3, .subject = "B.secret" },
        .{ .src = "import \"tokens/colors.kw\" as C\nx = frame {fill: C.palette.red}\n", .err = error.UnknownReference, .line = 3, .subject = "C.palette.red" },
        .{ .src = "import \"components/button.kw\" as B\nx = frame {fill: B.colors.ink}\n", .err = error.UnknownReference, .line = 3, .subject = "B.colors.ink" },
        .{ .src = "import \"components/button.kw\"\nx = frame {fill: colors.ink}\n", .err = error.UnknownReference, .line = 3, .subject = "colors.ink" },
        .{ .src = "import \"tokens/colors.kw\" as C\nx = frame : C {}\n", .err = error.UnknownReference, .line = 3, .subject = "C" },
        // One name, two things.
        .{ .src = "import \"tokens/colors.kw\" as card\ncard = frame {}\n", .err = error.Conflict, .line = 2, .subject = "card" },
        .{ .src = "import \"tokens/colors.kw\"\ncolors = tokens {x: 1}\n", .err = error.Conflict, .line = 2, .subject = "colors" },
        .{ .src = "import \"tokens/colors.kw\"\nimport \"other.kw\"\n", .err = error.Conflict, .line = 3, .subject = "colors" },
        .{ .src = "import \"tokens/colors.kw\" as A\nimport \"tokens/colors.kw\" as A\n", .err = error.Conflict, .line = 3, .subject = "tokens/colors.kw" },
        .{ .src = "import \"tokens/colors.kw\" as A\nimport \"x/../tokens/colors.kw\" as B\n", .err = error.Conflict, .line = 3, .subject = "x/../tokens/colors.kw" },
        .{ .src = "import \"tokens/colors.kw\" as A\nimport \"other.kw\" as A\n", .err = error.Conflict, .line = 3, .subject = "A" },
        // Two dark modes that both set the same token.
        .{ .src = "import \"tokens/colors.kw\" as A\nimport \"other.kw\" as B\nartboard {width: 9, height: 9, mode: \"dark\"}\ndark = mode {A.colors.ink: #333333}\n", .err = error.Conflict, .file = "tokens/colors.kw", .line = 13, .subject = "colors.ink" },
    };
    for (cases) |c| {
        const text = try std.mem.concat(testing.allocator, u8, &.{ "kannwas 2\n", c.src });
        defer testing.allocator.free(text);
        var diag: Diagnostics = .{};
        errdefer std.debug.print("source:\n{s}\ngot {s} line {d}: {s}\n", .{ text, diag.file(), diag.line, diag.subject() });
        try testing.expectError(c.err, library.open(text, &diag));
        try testing.expectEqualStrings(c.file, diag.file());
        try testing.expectEqual(c.line, diag.line);
        try testing.expectEqualStrings(c.subject, diag.subject());
    }
}

const variant_family =
    \\kannwas 2
    \\
    \\// Buttons. Each variant lists only what differs.
    \\@variants(danger, loading)
    \\export button = frame {
    \\  width: 100,
    \\  height: 40,
    \\  fill: #0078FF
    \\
    \\  glyph = frame {width: 16, height: 16, fill: #FFFFFF}
    \\
    \\  label = text {left: 20, width: 80, height: 20, contents: "Save"}
    \\}
    \\
    \\@variants(pressed-danger)
    \\danger = frame : button {top: 80, fill: #D92D20}
    \\
    \\pressed-danger = frame : danger {top: 160, fill: #A01010}
    \\
    \\loading = frame : button {
    \\  top: 240
    \\  glyph {visible: false}
    \\  label {contents: "Saving"}
    \\}
    \\
    \\toolbar = frame {
    \\  top: 400,
    \\  width: 300,
    \\  height: 60
    \\
    \\  discard = frame : button {
    \\    left: 10
    \\    label {contents: "Discard"}
    \\  }
    \\}
    \\
    \\dialog = frame : toolbar {
    \\  left: 400
    \\  // Busy while it discards.
    \\  @with-variant(loading)
    \\  discard {fill: #00FF00}
    \\}
    \\
    \\// An instance of the dialog picks another variant again.
    \\alert = frame : dialog {
    \\  top: 500
    \\  @with-variant(danger)
    \\  discard {}
    \\}
    \\
;

test "variants draw as instances of their base, and a nested instance shows the variant it picks" {
    var l = try Loaded.open(variant_family, null);
    defer l.deinit();
    // A variant of a variant inherits along the chain.
    try testing.expectEqual(Color.hex(0xA01010), l.shape("pressed-danger", 0).fill.?);
    try testing.expectEqualStrings("Save", l.shape("label", 2).text);
    try testing.expect(!l.shape("glyph", 3).visible);

    // The toolbar's own button stays the base.
    try testing.expectEqual(Color.hex(0x0078FF), l.shape("discard", 0).fill.?);
    try testing.expect(l.shape("glyph", 4).visible);
    // The button in the dialog shows `loading`: its hidden glyph, under the
    // label the toolbar gives it and the fill the dialog does. Positions
    // stay the toolbar's, not the variant's.
    const discard = l.shape("discard", 1);
    try testing.expectEqual(Color.hex(0x00FF00), discard.fill.?);
    try testing.expectEqual(@as(f32, 410), discard.x);
    try testing.expectEqual(@as(f32, 0), discard.y);
    try testing.expect(!l.shape("glyph", 5).visible);
    try testing.expectEqualStrings("Discard", l.shape("label", 5).text);

    // The most specific pick wins, and the fill the dialog sets still applies.
    try testing.expect(l.shape("glyph", 6).visible);
    try testing.expectEqual(Color.hex(0x00FF00), l.shape("discard", 2).fill.?);
    try testing.expectEqualStrings("danger", layerInfo(l.src, l.id("discard", 2)).?.component.?);

    const info = layerInfo(l.src, l.id("discard", 1)).?;
    try testing.expectEqualStrings("loading", info.component.?);
    try testing.expectEqualStrings("button", layerInfo(l.src, l.id("discard", 0)).?.component.?);
    try testing.expectEqualStrings("danger", layerInfo(l.src, l.id("pressed-danger", 0)).?.variant_of.?);
    try testing.expectEqual(@as(usize, 2), layerInfo(l.src, l.id("button", 0)).?.variants.len);

    // Saving unchanged writes the file as it was.
    const bytes = try l.save();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(variant_family, bytes);
}

test "saving keeps variants, and a deleted variant leaves its base's list" {
    var l = try Loaded.open(variant_family, null);
    defer l.deinit();
    try l.doc.setText(l.id("label", 5), "Discarding");
    for ([_][]const u8{ "pressed-danger", "glyph", "label" }, [_]usize{ 0, 2, 2 }) |name, nth| try l.doc.remove(l.id(name, nth));
    // The dialog still picks `loading`, so it stays, hidden.
    for ([_][]const u8{ "loading", "glyph", "label" }, [_]usize{ 0, 2, 2 }) |name, nth| try l.doc.remove(l.id(name, nth));

    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "danger = frame : button {top: 80, fill: #D92D20}\n");
    try testing.expect(std.mem.find(u8, bytes, "@variants(pressed-danger)") == null);
    try testing.expect(std.mem.find(u8, bytes, "pressed-danger") == null);
    try expectContains(bytes, "@variants(danger, loading)\nexport button");
    // Hiding the variant does not hide what the user sees through it.
    try expectContains(bytes, "  // Busy while it discards.\n  @with-variant(loading)\n  discard {\n    fill: #00FF00,\n    visible: true\n    label {contents: \"Discarding\", visible: true}\n  }\n");
    try testing.expect(!r.shape("loading", 0).visible);
    try testing.expectEqualStrings("Discarding", r.shape("label", 4).text);
    try testing.expect(!r.shape("glyph", 4).visible);
}

const variant_library: TestFiles = .{ .files = &.{
    .{ "lib.kw",
    \\kannwas 2
    \\
    \\@variants(danger)
    \\export button = frame {
    \\  width: 100,
    \\  height: 40,
    \\  fill: #0078FF
    \\
    \\  label = text {width: 100, height: 20, contents: "Save"}
    \\}
    \\
    \\@variants(pressed)
    \\danger = frame : button {fill: #D92D20}
    \\
    \\pressed = frame : danger {fill: #A01010}
    \\
    \\export toolbar = frame {
    \\  width: 300,
    \\  height: 60
    \\
    \\  discard = frame : button {left: 10}
    \\}
    \\
    \\other = frame {width: 1, height: 1}
    \\
    },
} };

test "an imported component's variants are used without being exported" {
    var l = try variant_library.open(
        \\kannwas 2
        \\import "lib.kw" as Lib
        \\
        \\stop = frame : Lib.pressed {}
        \\
        \\dialog = frame : Lib.toolbar {
        \\  @with-variant(Lib.danger)
        \\  discard {}
        \\}
        \\
    , null);
    defer l.deinit();
    try testing.expectEqual(Color.hex(0xA01010), l.shape("stop", 0).fill.?);
    try testing.expectEqual(Color.hex(0xD92D20), l.shape("discard", 0).fill.?);
    try testing.expectEqual(@as(f32, 10), l.shape("discard", 0).x);
    const bytes = try l.save();
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "  @with-variant(Lib.danger)\n  discard {}\n");

    // A private layer that is no variant stays private.
    var diag: Diagnostics = .{};
    try testing.expectError(error.UnknownReference, variant_library.open("kannwas 2\nimport \"lib.kw\" as Lib\nx = frame : Lib.other {}\n", &diag));
    try testing.expectEqualStrings("Lib.other", diag.subject());
    // An unqualified import brings variants in by their own names, too.
    try testing.expectError(error.Conflict, variant_library.open("kannwas 2\nimport \"lib.kw\"\ndanger = frame {}\n", &diag));
}

const switchable =
    \\kannwas 2
    \\
    \\@variants(danger, loading)
    \\button = frame {
    \\  width: 100,
    \\  height: 40,
    \\  fill: #0078FF
    \\
    \\  glyph = frame {width: 16, height: 16, fill: #FFFFFF}
    \\
    \\  label = text {left: 20, width: 80, height: 20, contents: "Save"}
    \\}
    \\
    \\danger = frame : button {fill: #D92D20}
    \\
    \\loading = frame : button {
    \\  glyph {visible: false}
    \\  label {contents: "Saving"}
    \\}
    \\
    \\submit = frame : button {top: 100}
    \\
    \\again = frame : submit {top: 200}
    \\
;

test "an instance switches to another variant as one undo step, keeping what the user changed" {
    var l = try Loaded.open(switchable, null);
    defer l.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const choices = (try variantChoices(l.src, a, l.id("submit", 0))).?;
    try testing.expectEqual(3, choices.names.len);
    for (choices.names, [_][]const u8{ "button", "danger", "loading" }) |got, want| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(0, choices.current.?);
    // Not on the component, a variant's own layer or a plain part.
    try testing.expect(try variantChoices(l.src, a, l.id("button", 0)) == null);
    try testing.expect(try variantChoices(l.src, a, l.id("danger", 0)) == null);
    try testing.expect(try variantChoices(l.src, a, l.id("glyph", 3)) == null);
    try testing.expect(!try switchVariant(l.src, &l.doc, l.id("submit", 0), "again"));

    try l.doc.setText(l.id("label", 3), "Send");
    try testing.expect(try switchVariant(l.src, &l.doc, l.id("submit", 0), "loading"));
    try testing.expect(!l.shape("glyph", 3).visible);
    try testing.expectEqualStrings("Send", l.shape("label", 3).text);
    try testing.expectEqualStrings("loading", l.shape("submit", 0).component);
    // What builds on the instance follows it.
    try testing.expect(!l.shape("glyph", 4).visible);
    try testing.expectEqual(@as(f32, 100), l.shape("submit", 0).y);
    try testing.expectEqual(2, (try variantChoices(l.src, a, l.id("submit", 0))).?.current.?);

    // One undo takes the whole switch back, and a save then writes no trace of it.
    try testing.expect(try l.doc.undo());
    try testing.expect(l.shape("glyph", 3).visible and l.shape("glyph", 4).visible);
    try testing.expectEqualStrings("Send", l.shape("label", 3).text);
    const undone = try l.save();
    defer testing.allocator.free(undone);
    try expectContains(undone, "submit = frame : button {\n  top: 100\n  label {contents: \"Send\"}\n}\n");
    try testing.expectEqual(1, std.mem.count(u8, undone, "visible"));

    // Redo brings it back, also after that save.
    try testing.expect(try l.doc.redo());
    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try expectContains(bytes, "submit = frame : loading {\n  top: 100\n  label {contents: \"Send\"}\n}\n");
    try testing.expectEqual(1, std.mem.count(u8, bytes, "visible"));
    try testing.expect(!r.shape("glyph", 3).visible and !r.shape("glyph", 4).visible);
    // The layer built on it saves as it was shown.
    try testing.expectEqualStrings("Saving", r.shape("label", 4).text);
}

test "a part of an instance switches with @with-variant, which goes when it is not needed" {
    var l = try Loaded.open(variant_family, null);
    defer l.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const choices = (try variantChoices(l.src, arena.allocator(), l.id("discard", 1))).?;
    for (choices.names, [_][]const u8{ "button", "danger", "pressed-danger", "loading" }) |got, want| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(3, choices.current.?);

    // The button in the alert picks the toolbar's own over what the dialog
    // picks, so it says so.
    try testing.expect(try switchVariant(l.src, &l.doc, l.id("discard", 2), "button"));
    try testing.expect(l.shape("glyph", 6).visible);
    // The button in the dialog goes back to what the toolbar declares.
    try testing.expect(try switchVariant(l.src, &l.doc, l.id("discard", 1), "button"));
    try testing.expect(l.shape("glyph", 5).visible);
    var r: Loaded = undefined;
    const bytes = try saveAndReopen(&l, &r);
    defer testing.allocator.free(bytes);
    defer r.deinit();
    try testing.expect(std.mem.find(u8, bytes, "@with-variant(loading)") == null);
    try expectContains(bytes, "  // Busy while it discards.\n  discard {fill: #00FF00}\n");
    try expectContains(bytes, "  @with-variant(button)\n  discard {}\n");
    try testing.expect(r.shape("glyph", 5).visible and r.shape("glyph", 6).visible);
}
