//! kannwas-lsp: a language server for version 2 `.kw` designs.
//!
//! It speaks LSP 3.17 over stdin and stdout, with Content-Length framing and
//! UTF-16 positions, and needs no arguments. It offers:
//!
//! - completion of properties, token references, components, layer kinds,
//!   override blocks and literal values, depending on where the cursor is;
//! - document colors for color literals and for every reference that
//!   resolves to a color, so editors draw a swatch beside them;
//! - hovers with the resolved value, the alias chain and a color swatch;
//! - go to definition and find references for tokens, groups and layers;
//! - diagnostics: every unknown reference and missing value, or else the
//!   first error the editor itself reports when it opens the file;
//! - an outline of groups, tokens, pages and layers.
//!
//! The analysis here is separate from `source.zig` because it must keep going
//! through half-typed text: it never fails, and it records byte ranges.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;
const document = @import("document.zig");
const Color = document.Color;
const Kind = document.Kind;
const source = @import("source.zig");
const Key = source.Key;
const storage = @import("storage.zig");

pub fn main(init: std.process.Init) !void {
    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = Io.File.stdout().writerStreaming(init.io, &out_buf);
    var server: Server = .{ .gpa = init.gpa, .io = init.io };
    defer server.deinit();
    const code = try server.serve(&in.interface, &out.interface);
    std.process.exit(code);
}

// ---- analysis ----------------------------------------------------------

const Span = struct {
    start: u32,
    end: u32,

    fn contains(s: Span, pos: u32) bool {
        return s.start <= pos and pos <= s.end;
    }
};

const Tag = enum { ident, number, string, color, enum_literal, l_brace, r_brace, colon, comma, equals, other };

const Lexeme = struct {
    tag: Tag,
    span: Span,
};

const What = enum { artboard, group, layer, override, page };

/// A block in the file: the artboard, a token group, a layer, an override
/// block or a page. Blocks without a closing brace run to the end of the text.
const Node = struct {
    what: What,
    /// The keyword for the artboard and pages.
    name: Span,
    /// A page's title, with its quotes.
    title: ?Span = null,
    /// The page a top-level artboard or layer sits in.
    page: ?*Node = null,
    /// null for groups, the artboard, overrides and half-typed layers.
    kind: ?Kind = null,
    kind_span: ?Span = null,
    /// The component an instance names after `:`.
    base: ?Span = null,
    /// The names in `@variants(…)` above a top-level layer.
    variants: []const Span = &.{},
    /// The top-level layer whose `@variants` lists this one.
    variant_of: ?*Node = null,
    /// The name in `@with-variant(…)` above an override block.
    with_variant: ?Span = null,
    exported: bool = false,
    /// A group declared with `mode`: its entries name tokens of other groups.
    mode: bool = false,
    parent: ?*Node = null,
    has_body: bool = false,
    /// Just after `{`, and the start of `}`.
    open: u32 = 0,
    close: u32 = 0,
    props: std.ArrayList(*Prop) = .empty,
    /// Child layers and overrides, or a page's artboard and layers, which
    /// are top-level items too.
    children: std.ArrayList(*Node) = .empty,

    /// From the name to the closing brace.
    fn extent(n: *const Node, len: usize) Span {
        const end: u32 = if (n.has_body) @intCast(@min(n.close + 1, len)) else (n.title orelse n.name).end;
        return .{ .start = n.name.start, .end = end };
    }
};

/// `key: value` in a block, or a token in a group.
const Prop = struct {
    owner: *Node,
    key: Span,
    value: ?Lexeme,
};

/// What a name in the text stands for.
const Target = union(enum) {
    group: *Node,
    entry: *Prop,
    layer: *Node,
    key: *Prop,
    color: Color,
    keyword: []const u8,
    /// An imported file, named by the path in its `import`.
    file: *const Analysis,
    /// A reference to something that does not exist, with the reason.
    unknown: []const u8,

    fn same(a: Target, b: Target) bool {
        return switch (a) {
            .file => |x| b == .file and b.file == x,
            .group => |x| b == .group and b.group == x,
            .entry => |x| b == .entry and b.entry == x,
            .layer => |x| b == .layer and b.layer == x,
            else => false,
        };
    }
};

const Occurrence = struct {
    span: Span,
    target: Target,
    /// The name where the target is declared.
    decl: bool = false,
};

/// A resolved value, as `source.zig` would see it.
const Literal = union(enum) {
    color: ?Color,
    number: f32,
    /// The string as written, with its quotes.
    string: []const u8,
    /// As written, with its dot: `.center`, `.cover`.
    enum_literal: []const u8,
    boolean: bool,

    fn valueType(l: Literal) Key.Type {
        return switch (l) {
            .color => .color,
            .number => .number,
            .string => .string,
            .enum_literal => |s| if (std.meta.stringToEnum(document.ImageFit, s[@min(1, s.len)..]) != null)
                .image_fit
            else if (std.meta.stringToEnum(document.WrapStyle, s[@min(1, s.len)..]) != null)
                .wrap_style
            else
                .text_align,
            .boolean => .boolean,
        };
    }
};

/// Links to follow at most, so circular aliases end.
const max_hops = 32;

/// A top-level item a name can refer to, and the alias of the import it
/// comes from.
const Visible = struct { alias: ?[]const u8 = null, n: *Node };

/// An `import "path"` line.
const Import = struct {
    /// The path, with its quotes.
    span: Span,
    alias: ?[]const u8 = null,
    /// The file it names, when a `World` read it.
    file: ?*const Analysis = null,
};

/// The files of one design: the one an analysis starts from and those it
/// imports, directly or not, each analyzed once. A file's spans start
/// after the previous file's text, so every span names its file.
pub const World = struct {
    /// Reads a file by its path relative to the first file's folder.
    read: source.Files,
    /// The URI of that folder, without a trailing slash.
    dir_uri: []const u8,
    files: std.ArrayList(*Analysis) = .empty,
    next: u32 = 0,

    fn of(w: *const World, pos: u32) ?*const Analysis {
        for (w.files.items) |f| if (f.base <= pos and pos <= f.base + f.text.len) return f;
        return null;
    }
};

pub const Analysis = struct {
    a: Allocator,
    text: []const u8,
    /// The number after `kannwas` on the first line, or null without one.
    version: ?u32 = null,
    lexemes: []Lexeme = &.{},
    comments: std.ArrayList(Span) = .empty,
    lines: std.ArrayList(u32) = .empty,
    items: std.ArrayList(*Node) = .empty,
    /// `page "…" { … }` blocks. What they hold is in `items`.
    pages: std.ArrayList(*Node) = .empty,
    props: std.ArrayList(*Prop) = .empty,
    occurrences: std.ArrayList(Occurrence) = .empty,
    /// The aliases of `import "…" as Alias`.
    aliases: std.ArrayList([]const u8) = .empty,
    /// Whether an `import "…"` without an alias brings in names this
    /// analysis cannot see.
    open_import: bool = false,
    imports: std.ArrayList(Import) = .empty,
    /// Where this file's spans start; 0 for the file being edited.
    base: u32 = 0,
    /// The other files, when imports are read.
    world: ?*World = null,
    /// The path relative to the first file's folder, and its URI.
    path: []const u8 = "",
    uri: []const u8 = "",

    /// Analyzes `text`, allocating everything in `a`, which should be an
    /// arena. It never fails on bad input.
    pub fn init(a: Allocator, text: []const u8) Allocator.Error!Analysis {
        var an: Analysis = .{ .a = a, .text = text };
        try an.build();
        return an;
    }

    /// Analyzes `text`, the file `w.read.name`, and the files it imports,
    /// which `w` reads. Names from them then resolve like the file's own.
    pub fn initWith(a: Allocator, text: []const u8, w: *World) Allocator.Error!*Analysis {
        return open(a, text, w, w.read.name);
    }

    fn open(a: Allocator, text: []const u8, w: *World, path: []const u8) Allocator.Error!*Analysis {
        const an = try a.create(Analysis);
        an.* = .{ .a = a, .text = text, .world = w, .path = path, .base = w.next };
        an.uri = try fileUri(a, w.dir_uri, path);
        w.next += @intCast(text.len + 1);
        try w.files.append(a, an);
        try an.build();
        return an;
    }

    fn build(an: *Analysis) Allocator.Error!void {
        const a = an.a;
        const text = an.text;
        try an.lines.append(a, an.base);
        for (text, 0..) |c, i| if (c == '\n') try an.lines.append(a, an.base + @as(u32, @intCast(i + 1)));

        var body: usize = 0;
        if (std.mem.startsWith(u8, text, "kannwas")) {
            const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
            an.version = std.fmt.parseInt(u32, std.mem.trim(u8, text[7..end], " \t\r"), 10) catch null;
            body = end;
        }
        an.lexemes = try an.lex(body);
        var p: Parser = .{ .an = an };
        try p.parseTop();
        for (an.items.items) |n| for (n.variants) |v| if (an.local(an.slice(v))) |target| {
            if (target.variant_of == null and target != n) target.variant_of = n;
        };
        if (an.world) |w| for (an.imports.items) |*imp| {
            imp.file = try an.load(w, imp.*);
            if (imp.file) |f| try an.add(imp.span, .{ .file = f }, false);
        };
        for (an.items.items) |n| try an.link(n);
    }

    /// The file `imp` names, read once per world; null when it can't be read.
    fn load(an: *Analysis, w: *World, imp: Import) Allocator.Error!?*const Analysis {
        const quoted = an.slice(imp.span);
        if (quoted.len < 2 or quoted[quoted.len - 1] != '"') return null;
        const rel = quoted[1 .. quoted.len - 1];
        if (!source.isDesignName(rel) or std.mem.startsWith(u8, rel, "/")) return null;
        const dir = Io.Dir.path.dirnamePosix(an.path) orelse ".";
        const path = try Io.Dir.path.resolveAllocPosix(an.a, &.{ dir, rel });
        for (w.files.items) |f| if (std.mem.eql(u8, f.path, path)) return f;
        const text = w.read.readFn(w.read.ctx, an.a, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return try open(an.a, text, w, path);
    }

    /// The file a span or offset is in: this one, or one it imports.
    fn fileOf(an: *const Analysis, pos: u32) *const Analysis {
        if (pos >= an.base and pos <= an.base + an.text.len) return an;
        if (an.world) |w| if (w.of(pos)) |f| return f;
        return an;
    }

    fn slice(an: *const Analysis, s: Span) []const u8 {
        const f = an.fileOf(s.start);
        return f.text[s.start - f.base .. s.end - f.base];
    }

    fn lex(an: *Analysis, start: usize) Allocator.Error![]Lexeme {
        const s = an.text;
        var out: std.ArrayList(Lexeme) = .empty;
        var i = start;
        while (i < s.len) {
            const c = s[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < s.len and s[i + 1] == '/') {
                const end = std.mem.findScalarPos(u8, s, i, '\n') orelse s.len;
                try an.comments.append(an.a, .{ .start = an.base + @as(u32, @intCast(i)), .end = an.base + @as(u32, @intCast(end)) });
                i = end;
                continue;
            }
            const b = i;
            i += 1;
            const tag: Tag = switch (c) {
                '{' => .l_brace,
                '}' => .r_brace,
                ':' => .colon,
                ',' => .comma,
                '=' => .equals,
                '"' => blk: {
                    while (i < s.len and s[i] != '\n') {
                        i += 1;
                        if (s[i - 1] == '"') break;
                        if (s[i - 1] == '\\' and i < s.len and s[i] != '\n') i += 1;
                    }
                    break :blk .string;
                },
                '#' => blk: {
                    while (i < s.len and std.ascii.isAlphanumeric(s[i])) i += 1;
                    break :blk .color;
                },
                '.' => blk: {
                    while (i < s.len and isIdentChar(s[i])) i += 1;
                    break :blk .enum_literal;
                },
                else => blk: {
                    if (c == '-' or std.ascii.isDigit(c)) {
                        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '.')) i += 1;
                        break :blk .number;
                    }
                    if (std.ascii.isAlphabetic(c) or c == '_') {
                        while (i < s.len and (isIdentChar(s[i]) or s[i] == '.')) i += 1;
                        break :blk .ident;
                    }
                    break :blk .other;
                },
            };
            try out.append(an.a, .{ .tag = tag, .span = .{ .start = an.base + @as(u32, @intCast(b)), .end = an.base + @as(u32, @intCast(i)) } });
        }
        return out.items;
    }

    // ---- lookups

    /// Whether `name`, a component or token group not found here, may
    /// come from an imported file this analysis didn't read: `Alias.name`,
    /// or any name while an import without an alias is unread.
    fn imported(an: *const Analysis, name: []const u8) bool {
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            for (an.imports.items) |imp| if (imp.alias) |al| if (std.mem.eql(u8, al, name[0..dot])) return imp.file == null;
            return false;
        }
        for (an.imports.items) |imp| if (imp.alias == null and imp.file == null) return true;
        return false;
    }

    /// The top-level items names here can refer to: this file's, then what
    /// its imports export, with the alias they are named by.
    fn visible(an: *const Analysis) Allocator.Error![]const Visible {
        var out: std.ArrayList(Visible) = .empty;
        for (an.items.items) |n| try out.append(an.a, .{ .n = n });
        for (an.imports.items) |imp| if (imp.file) |f| for (f.items.items) |n| if (shared(n)) try out.append(an.a, .{ .alias = imp.alias, .n = n });
        return out.items;
    }

    /// The file imported as `alias`, when it was read.
    fn aliased(an: *const Analysis, alias: []const u8) ?*const Analysis {
        for (an.imports.items) |imp| if (imp.alias) |al| if (std.mem.eql(u8, al, alias)) return imp.file;
        return null;
    }

    /// What this file exports as `name`. Files see only what their own
    /// imports export, so this doesn't look further.
    fn exportedTop(an: *const Analysis, name: []const u8, what: What) ?*Node {
        for (an.items.items) |n| if (n.what == what and shared(n) and std.mem.eql(u8, an.slice(n.name), name)) return n;
        return null;
    }

    /// This file's own top-level layer `name`.
    fn local(an: *const Analysis, name: []const u8) ?*Node {
        for (an.items.items) |n| if (n.what == .layer and std.mem.eql(u8, an.slice(n.name), name)) return n;
        return null;
    }

    /// The component an instance builds on, looked up in the instance's file.
    fn baseOf(an: *const Analysis, n: *const Node) ?*Node {
        const b = n.base orelse return null;
        const f = an.fileOf(b.start);
        return f.top(f.slice(b), .layer);
    }

    /// Whether override `o` sits in an instance of an imported component.
    fn inImported(an: *const Analysis, o: *Node) bool {
        var cur: ?*Node = o.parent;
        while (cur) |n| : (cur = n.parent) {
            if (n.base) |b| if (an.baseOf(n) == null and an.imported(an.slice(b))) return true;
        }
        return false;
    }

    /// The top-level item `name` declares: this file's, `Alias.name` of
    /// an import, or an export of an import without an alias.
    fn top(an: *const Analysis, name: []const u8, what: What) ?*Node {
        for (an.items.items) |n| if (n.what == what and std.mem.eql(u8, an.slice(n.name), name)) return n;
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            const f = an.aliased(name[0..dot]) orelse return null;
            return f.exportedTop(name[dot + 1 ..], what);
        }
        for (an.imports.items) |imp| if (imp.alias == null) if (imp.file) |f| if (f.exportedTop(name, what)) |n| return n;
        return null;
    }

    fn entry(an: *const Analysis, g: *Node, name: []const u8) ?*Prop {
        for (g.props.items) |p| if (std.mem.eql(u8, an.slice(p.key), name)) return p;
        return null;
    }

    /// The layer an override block stands for: a child of the enclosing
    /// layer, or of the component it is an instance of.
    fn overridden(an: *const Analysis, o: *Node, depth: usize) ?*Node {
        if (depth > max_hops) return null;
        const parent = o.parent orelse return null;
        const scope = switch (parent.what) {
            .layer => parent,
            .override => an.overridden(parent, depth + 1) orelse return null,
            else => return null,
        };
        return an.childOf(scope, an.slice(o.name), depth + 1);
    }

    /// A child layer named `name` of `scope` or of the components it builds on.
    fn childOf(an: *const Analysis, scope: *Node, name: []const u8, depth: usize) ?*Node {
        if (depth > max_hops) return null;
        for (scope.children.items) |c| {
            if (c.what == .layer and std.mem.eql(u8, an.slice(c.name), name)) return c;
        }
        const base = an.baseOf(scope) orelse return null;
        return an.childOf(base, name, depth + 1);
    }

    /// The layer whose properties a block sets: itself, or the layer an
    /// override stands for.
    fn layerOf(an: *const Analysis, n: *Node) ?*Node {
        return switch (n.what) {
            .layer => n,
            .override => an.overridden(n, 0),
            else => null,
        };
    }

    /// The child layers an instance or override block can override.
    fn overridable(an: *const Analysis, n: *Node, out: *std.ArrayList(*Node)) Allocator.Error!void {
        var scope = an.layerOf(n) orelse return;
        if (n.what == .layer) scope = an.baseOf(n) orelse return;
        var depth: usize = 0;
        while (depth < max_hops) : (depth += 1) {
            for (scope.children.items) |c| if (c.what == .layer) {
                for (out.items) |seen| {
                    if (std.mem.eql(u8, an.slice(seen.name), an.slice(c.name))) break;
                } else try out.append(an.a, c);
            };
            scope = an.baseOf(scope) orelse return;
        }
    }

    /// The property `key` of a layer, from itself or the components it
    /// builds on.
    fn lookup(an: *const Analysis, n: *Node, key: Key) ?*Prop {
        var cur = n;
        var depth: usize = 0;
        while (depth < max_hops) : (depth += 1) {
            for (cur.props.items) |p| if (Key.parse(an.slice(p.key)) == key) return p;
            cur = an.baseOf(cur) orelse return null;
        }
        return null;
    }

    /// The value a token stands for. `group` is the group the token is
    /// written in, for aliases; `chain` collects the tokens passed through.
    fn eval(an: *const Analysis, t: Lexeme, group: ?*Node, chain: ?*std.ArrayList(*Prop)) Allocator.Error!?Literal {
        var cur = t;
        var g = group;
        var hops: usize = 0;
        while (hops < max_hops) : (hops += 1) {
            const s = an.slice(cur.span);
            switch (cur.tag) {
                .color => return .{ .color = source.parseColor(s) orelse return null },
                .number => {
                    const digits = if (std.mem.endsWith(u8, s, "px")) s[0 .. s.len - 2] else s;
                    return .{ .number = std.fmt.parseFloat(f32, digits) catch return null };
                },
                .string => return .{ .string = s },
                .enum_literal => return .{ .enum_literal = s },
                .ident => {
                    if (std.mem.eql(u8, s, "none")) return .{ .color = null };
                    if (std.mem.eql(u8, s, "true")) return .{ .boolean = true };
                    if (std.mem.eql(u8, s, "false")) return .{ .boolean = false };
                    const e = an.fileOf(cur.span.start).reference(s, g) orelse return null;
                    if (chain) |c| try c.append(an.a, e);
                    cur = e.value orelse return null;
                    g = an.aliasScope(e);
                },
                else => return null,
            }
        }
        return null;
    }

    /// The token `group.name` or `Alias.group.name`, or `name` in `group`
    /// for an alias.
    fn reference(an: *const Analysis, s: []const u8, group: ?*Node) ?*Prop {
        if (std.mem.findScalar(u8, s, '.')) |dot| {
            if (an.top(s[0..dot], .group)) |g| return an.entry(g, s[dot + 1 ..]);
            const f = an.aliased(s[0..dot]) orelse return null;
            const rest = s[dot + 1 ..];
            const d = std.mem.findScalar(u8, rest, '.') orelse return null;
            return f.entry(f.exportedTop(rest[0..d], .group) orelse return null, rest[d + 1 ..]);
        }
        return an.entry(group orelse return null, s);
    }

    /// Where a bare name in `e`'s value is looked up: its group, or for a
    /// mode's entry the group of the token it changes, as the reader does.
    fn aliasScope(an: *const Analysis, e: *const Prop) ?*Node {
        if (!e.owner.mode) return e.owner;
        const f = an.fileOf(e.key.start);
        return (f.reference(f.slice(e.key), null) orelse return null).owner;
    }

    // ---- occurrences

    fn add(an: *Analysis, span: Span, target: Target, decl: bool) Allocator.Error!void {
        try an.occurrences.append(an.a, .{ .span = span, .target = target, .decl = decl });
    }

    /// Records what each name in `n` and its children stands for.
    fn link(an: *Analysis, n: *Node) Allocator.Error!void {
        switch (n.what) {
            .artboard => try an.add(n.name, .{ .keyword = "artboard" }, false),
            // Pages are not items; what they hold is.
            .page => {},
            .group => try an.add(n.name, .{ .group = n }, true),
            .layer => {
                try an.add(n.name, .{ .layer = n }, true);
                if (n.kind_span) |k| try an.add(k, .{ .keyword = an.slice(k) }, false);
                if (n.base) |b| {
                    const name = an.slice(b);
                    const dot = std.mem.findScalar(u8, name, '.');
                    const file = if (dot) |d| an.aliased(name[0..d]) else null;
                    if (file) |f| try an.add(.{ .start = b.start, .end = b.start + @as(u32, @intCast(dot.?)) }, .{ .file = f }, false);
                    if (an.top(name, .layer)) |base|
                        try an.add(b, .{ .layer = base }, false)
                    else if (file != null)
                        try an.add(b, .{ .unknown = try an.a.print("`{s}` exports no component named `{s}`", .{ name[0..dot.?], name[dot.? + 1 ..] }) }, false)
                    else if (!an.imported(name))
                        try an.add(b, .{ .unknown = try an.a.print("No component named `{s}`", .{name}) }, false);
                }
                for (n.variants) |v| {
                    const name = an.slice(v);
                    if (an.local(name)) |target|
                        try an.add(v, .{ .layer = target }, false)
                    else if (std.mem.findScalar(u8, name, '.') != null)
                        try an.add(v, .{ .unknown = try an.a.print("Variants live in their base's file: `{s}` is in another", .{name}) }, false)
                    else
                        try an.add(v, .{ .unknown = try an.a.print("No layer named `{s}` in this file", .{name}) }, false);
                }
            },
            .override => {
                if (an.overridden(n, 0)) |l|
                    try an.add(n.name, .{ .layer = l }, false)
                else if (!an.inImported(n))
                    try an.add(n.name, .{ .unknown = try an.a.print("No child layer named `{s}` to override here", .{an.slice(n.name)}) }, false);
                if (n.with_variant) |v| {
                    const name = an.slice(v);
                    if (an.top(name, .layer)) |target|
                        try an.add(v, .{ .layer = target }, false)
                    else if (!an.imported(name))
                        try an.add(v, .{ .unknown = try an.a.print("No component named `{s}`", .{name}) }, false);
                }
            },
        }
        for (n.props.items) |p| {
            if (n.what == .group) try an.add(p.key, .{ .entry = p }, true) else try an.add(p.key, .{ .key = p }, false);
            const v = p.value orelse continue;
            if (n.what != .group) {
                try an.linkValue(v, null);
            } else if (an.aliasScope(p)) |g| {
                try an.linkValue(v, g);
            } else if (std.mem.findScalar(u8, an.slice(v.span), '.') != null or v.tag != .ident) {
                // A mode's entry for a token that isn't there: the key's
                // error says so, and a bare name has nothing to resolve in.
                try an.linkValue(v, null);
            }
        }
        for (n.children.items) |c| try an.link(c);
    }

    fn linkValue(an: *Analysis, v: Lexeme, group: ?*Node) Allocator.Error!void {
        const s = an.slice(v.span);
        switch (v.tag) {
            .color => if (source.parseColor(s)) |c| try an.add(v.span, .{ .color = c }, false),
            .enum_literal => try an.add(v.span, .{ .keyword = s }, false),
            .ident => {
                if (std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false"))
                    return an.add(v.span, .{ .keyword = s }, false);
                const dot = std.mem.findScalar(u8, s, '.') orelse {
                    if (group) |g| if (an.entry(g, s)) |e| return an.add(v.span, .{ .entry = e }, false);
                    const why = if (group) |g|
                        try an.a.print("No token `{s}` in `{s}`", .{ s, an.slice(g.name) })
                    else
                        try an.a.print("`{s}` is not a value; refer to a token as `group.{s}`", .{ s, s });
                    return an.add(v.span, .{ .unknown = why }, false);
                };
                const group_span: Span = .{ .start = v.span.start, .end = v.span.start + @as(u32, @intCast(dot)) };
                const name_span: Span = .{ .start = group_span.end + 1, .end = v.span.end };
                if (dot + 1 == s.len) return an.add(v.span, .{ .unknown = try an.a.print("Name a token of `{s}` after the dot", .{s[0..dot]}) }, false);
                // From an import that wasn't read: the editor's reader checks it.
                if (an.imported(s) or (an.top(s[0..dot], .group) == null and an.imported(s[0..dot]))) return;
                // `Alias.group.token`.
                if (an.top(s[0..dot], .group) == null) if (an.aliased(s[0..dot])) |f| {
                    try an.add(group_span, .{ .file = f }, false);
                    const rest = s[dot + 1 ..];
                    const d = std.mem.findScalar(u8, rest, '.') orelse
                        return an.add(name_span, .{ .unknown = try an.a.print("Name a token after `{s}.{s}`", .{ s[0..dot], rest }) }, false);
                    const g_span: Span = .{ .start = name_span.start, .end = name_span.start + @as(u32, @intCast(d)) };
                    const t_span: Span = .{ .start = g_span.end + 1, .end = v.span.end };
                    const g = f.exportedTop(rest[0..d], .group) orelse
                        return an.add(g_span, .{ .unknown = try an.a.print("`{s}` exports no token group named `{s}`", .{ s[0..dot], rest[0..d] }) }, false);
                    try an.add(g_span, .{ .group = g }, false);
                    return if (f.entry(g, rest[d + 1 ..])) |e|
                        an.add(t_span, .{ .entry = e }, false)
                    else
                        an.add(t_span, .{ .unknown = try an.a.print("No token `{s}` in `{s}`", .{ rest[d + 1 ..], rest[0..d] }) }, false);
                };
                const g = an.top(s[0..dot], .group) orelse
                    return an.add(v.span, .{ .unknown = try an.a.print("No token group named `{s}`", .{s[0..dot]}) }, false);
                try an.add(group_span, .{ .group = g }, false);
                if (an.entry(g, s[dot + 1 ..])) |e|
                    try an.add(name_span, .{ .entry = e }, false)
                else
                    try an.add(name_span, .{ .unknown = try an.a.print("No token `{s}` in `{s}`", .{ s[dot + 1 ..], s[0..dot] }) }, false);
            },
            else => {},
        }
    }

    /// The innermost occurrence at `pos`.
    fn at(an: *const Analysis, pos: u32) ?Occurrence {
        var best: ?Occurrence = null;
        for (an.occurrences.items) |o| if (o.span.contains(pos)) {
            if (best == null or o.span.end - o.span.start < best.?.span.end - best.?.span.start) best = o;
        };
        return best;
    }

    /// The page whose body holds `pos`.
    fn pageAt(an: *const Analysis, pos: u32) ?*Node {
        for (an.pages.items) |pg| if (pg.has_body and pg.open <= pos and pos <= pg.close) return pg;
        return null;
    }

    /// The innermost block whose body holds `pos`; null at the top level
    /// and directly in a page.
    fn blockAt(an: *const Analysis, pos: u32) ?*Node {
        var list = an.items.items;
        var found: ?*Node = null;
        outer: while (true) {
            for (list) |n| if (n.has_body and n.open <= pos and pos <= n.close) {
                found = n;
                list = n.children.items;
                continue :outer;
            };
            return found;
        }
    }

    // ---- positions

    /// The LSP position of a byte offset, counting UTF-16 code units.
    fn position(an: *const Analysis, byte: usize) Position {
        const off = std.math.clamp(byte, an.base, an.base + an.text.len);
        var line: usize = 0;
        var hi = an.lines.items.len;
        while (line + 1 < hi) {
            const mid = (line + hi) / 2;
            if (an.lines.items[mid] <= off) line = mid else hi = mid;
        }
        var units: u32 = 0;
        var i: usize = an.lines.items[line];
        while (i < off) {
            const n = std.unicode.utf8ByteSequenceLength(an.text[i - an.base]) catch 1;
            units += if (n == 4) 2 else 1;
            i += n;
        }
        return .{ .line = @intCast(line), .character = units };
    }

    /// The byte offset of an LSP position, clamped to its line.
    fn offset(an: *const Analysis, p: Position) u32 {
        if (p.line >= an.lines.items.len) return @intCast(an.base + an.text.len);
        var i: usize = an.lines.items[p.line];
        const end = if (p.line + 1 < an.lines.items.len) an.lines.items[p.line + 1] - 1 else an.base + an.text.len;
        var units: u32 = 0;
        while (i < end and units < p.character) {
            const n = std.unicode.utf8ByteSequenceLength(an.text[i - an.base]) catch 1;
            units += if (n == 4) 2 else 1;
            i += n;
        }
        return @intCast(@min(i, end));
    }

    /// The range of `s` in its own file.
    fn range(an: *const Analysis, s: Span) Range {
        const f = an.fileOf(s.start);
        return .{ .start = f.position(s.start), .end = f.position(s.end) };
    }

    /// The 0-based line holding `offset`.
    fn lineOf(an: *const Analysis, off: usize) usize {
        return an.position(off).line;
    }

    /// Line `line` without its line break.
    fn lineSpan(an: *const Analysis, line: usize) Span {
        const start = an.lines.items[line];
        var end: u32 = if (line + 1 < an.lines.items.len) an.lines.items[line + 1] - 1 else an.base + @as(u32, @intCast(an.text.len));
        if (end > start and an.text[end - 1 - an.base] == '\r') end -= 1;
        return .{ .start = start, .end = end };
    }

    /// The `//` comment lines right above the line holding `offset`.
    fn docComments(an: *const Analysis, off: usize) Allocator.Error![]const []const u8 {
        const f = an.fileOf(@intCast(off));
        if (f != an) return f.docComments(off);
        var out: std.ArrayList([]const u8) = .empty;
        var line = an.lineOf(off);
        while (line > 0) {
            line -= 1;
            const t = std.mem.trim(u8, an.slice(an.lineSpan(line)), " \t");
            if (!std.mem.startsWith(u8, t, "//")) break;
            try out.insert(an.a, 0, std.mem.trim(u8, t[2..], " \t"));
        }
        return out.items;
    }
};

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// The annotation whose parentheses `pos` is in, such as "variants" for
/// `@variants(a, |`.
fn annotationAt(an: *const Analysis, pos: u32) ?[]const u8 {
    var i = an.lexemes.len;
    while (i > 0 and an.lexemes[i - 1].span.end > pos) i -= 1;
    // Back over the names typed so far.
    while (i > 0 and (an.lexemes[i - 1].tag == .ident or an.lexemes[i - 1].tag == .comma)) i -= 1;
    if (i < 3) return null;
    const open = an.lexemes[i - 1];
    const word = an.lexemes[i - 2];
    const at = an.lexemes[i - 3];
    if (open.tag != .other or !std.mem.eql(u8, an.slice(open.span), "(")) return null;
    if (word.tag != .ident or at.tag != .other or !std.mem.eql(u8, an.slice(at.span), "@")) return null;
    return an.slice(word.span);
}

/// Whether one of `spans` holds `pos`.
fn spanAt(spans: []const Span, pos: u32) bool {
    for (spans) |s| if (s.contains(pos)) return true;
    return false;
}

/// Whether files that import `n`'s file can use it: it is exported, or a
/// variant of a layer they can use.
fn shared(n: *const Node) bool {
    var cur = n;
    var hops: usize = 0;
    while (!cur.exported) : (hops += 1) {
        if (hops > max_hops) return false;
        cur = cur.variant_of orelse return false;
    }
    return true;
}

/// The base of `n`'s variant family.
fn familyRoot(n: *Node) *Node {
    var cur = n;
    var hops: usize = 0;
    while (cur.variant_of) |up| : (hops += 1) {
        if (hops > max_hops) break;
        cur = up;
    }
    return cur;
}

/// Builds the block tree from the tokens. It skips what it does not
/// understand instead of failing.
const Parser = struct {
    an: *Analysis,
    i: usize = 0,

    fn peek(p: *const Parser, k: usize) ?Lexeme {
        return if (p.i + k < p.an.lexemes.len) p.an.lexemes[p.i + k] else null;
    }

    fn isTag(p: *const Parser, k: usize, tag: Tag) bool {
        const t = p.peek(k) orelse return false;
        return t.tag == tag;
    }

    fn text(p: *const Parser, t: Lexeme) []const u8 {
        return p.an.slice(t.span);
    }

    fn lineBreak(p: *const Parser, from: u32, to: u32) bool {
        return std.mem.findScalar(u8, p.an.slice(.{ .start = from, .end = to }), '\n') != null;
    }

    fn node(p: *Parser, n: Node) Allocator.Error!*Node {
        const ptr = try p.an.a.create(Node);
        ptr.* = n;
        return ptr;
    }

    /// `@word(a, B.b)` at `@`: records the word as a keyword and returns
    /// it with the names, or null when `@` starts nothing.
    fn annotation(p: *Parser) Allocator.Error!?struct { word: []const u8, names: []const Span } {
        const at = p.peek(0).?;
        if (at.tag != .other or !std.mem.eql(u8, p.text(at), "@") or !p.isTag(1, .ident)) return null;
        const word = p.peek(1).?;
        try p.an.add(word.span, .{ .keyword = p.text(word) }, false);
        p.i += 2;
        var names: std.ArrayList(Span) = .empty;
        if (p.peek(0)) |open| if (open.tag == .other and std.mem.eql(u8, p.text(open), "(")) {
            p.i += 1;
            while (p.peek(0)) |t| {
                if (t.tag == .ident) {
                    try names.append(p.an.a, t.span);
                } else if (t.tag != .comma) {
                    if (t.tag == .other and std.mem.eql(u8, p.text(t), ")")) p.i += 1;
                    break;
                }
                p.i += 1;
            }
        };
        return .{ .word = p.text(word), .names = names.items };
    }

    fn parseTop(p: *Parser) Allocator.Error!void {
        const a = p.an.a;
        // The page whose body the items are in.
        var page: ?*Node = null;
        // `@variants(…)` waiting for the layer it is above.
        var variants: []const Span = &.{};
        while (p.peek(0)) |t| {
            if (t.tag == .r_brace) if (page) |pg| {
                pg.close = t.span.start;
                page = null;
            };
            if (try p.annotation()) |ann| {
                if (std.mem.eql(u8, ann.word, "variants")) variants = ann.names;
                continue;
            }
            if (t.tag != .ident) {
                p.i += 1;
                continue;
            }
            // `page "Title" { … }`; `page = …` is a layer named page.
            if (std.mem.eql(u8, p.text(t), "page") and p.isTag(1, .string)) {
                try p.an.add(t.span, .{ .keyword = "page" }, false);
                const pg = try p.node(.{ .what = .page, .name = t.span, .title = p.peek(1).?.span });
                try p.an.pages.append(a, pg);
                p.i += 2;
                // Pages don't nest: a page left open ends at the next one.
                if (page) |open| open.close = t.span.start -| 1;
                page = null;
                if (p.isTag(0, .l_brace)) {
                    pg.has_body = true;
                    pg.open = p.peek(0).?.span.end;
                    pg.close = p.an.base + @as(u32, @intCast(p.an.text.len));
                    page = pg;
                    p.i += 1;
                }
                continue;
            }
            if (std.mem.eql(u8, p.text(t), "import") and p.isTag(1, .string)) {
                try p.an.add(t.span, .{ .keyword = "import" }, false);
                var imp: Import = .{ .span = p.peek(1).?.span };
                p.i += 2;
                if (p.isTag(0, .ident) and std.mem.eql(u8, p.text(p.peek(0).?), "as") and p.isTag(1, .ident)) {
                    try p.an.add(p.peek(0).?.span, .{ .keyword = "as" }, false);
                    imp.alias = p.text(p.peek(1).?);
                    try p.an.aliases.append(p.an.a, imp.alias.?);
                    p.i += 2;
                } else p.an.open_import = true;
                try p.an.imports.append(p.an.a, imp);
                continue;
            }
            if (std.mem.eql(u8, p.text(t), "artboard") and p.isTag(1, .l_brace)) {
                const n = try p.node(.{ .what = .artboard, .name = t.span, .page = page });
                p.i += 1;
                try p.body(n);
                try p.item(n);
                continue;
            }
            var name = t;
            var exported = false;
            if (std.mem.eql(u8, p.text(t), "export") and p.isTag(1, .ident)) {
                try p.an.add(t.span, .{ .keyword = "export" }, false);
                exported = true;
                p.i += 1;
                name = p.peek(0).?;
            }
            if (!p.isTag(1, .equals)) {
                p.i += 1;
                continue;
            }
            p.i += 2;
            const kind = p.peek(0);
            const group_word: ?[]const u8 = if (kind != null and kind.?.tag == .ident and !p.lineBreak(name.span.end, kind.?.span.start)) for ([_][]const u8{ "tokens", "mode" }) |w| {
                if (std.mem.eql(u8, p.text(kind.?), w)) break w;
            } else null else null;
            if (group_word) |word| {
                try p.an.add(kind.?.span, .{ .keyword = word }, false);
                const n = try p.node(.{ .what = .group, .name = name.span, .exported = exported, .mode = std.mem.eql(u8, word, "mode"), .page = page });
                p.i += 1;
                if (p.isTag(0, .l_brace)) try p.body(n);
                try p.item(n);
            } else {
                const n = try p.layer(name, null);
                n.exported = exported;
                n.page = page;
                n.variants = variants;
                variants = &.{};
                try p.item(n);
            }
        }
    }

    /// Adds a top-level item, and to its page.
    fn item(p: *Parser, n: *Node) Allocator.Error!void {
        try p.an.items.append(p.an.a, n);
        if (n.page) |pg| try pg.children.append(p.an.a, n);
    }

    /// Parses `kind [: base] { body }` after `name =`.
    fn layer(p: *Parser, name: Lexeme, parent: ?*Node) Allocator.Error!*Node {
        const n = try p.node(.{ .what = .layer, .name = name.span, .parent = parent });
        const kind = p.peek(0) orelse return n;
        // While `name = ` waits for its kind, the next line is a new item.
        if (kind.tag != .ident or p.lineBreak(name.span.end, kind.span.start)) return n;
        n.kind = source.parseKind(p.text(kind));
        n.kind_span = kind.span;
        p.i += 1;
        if (p.isTag(0, .colon)) {
            p.i += 1;
            if (p.isTag(0, .ident) and !p.lineBreak(kind.span.end, p.peek(0).?.span.start)) {
                n.base = p.peek(0).?.span;
                p.i += 1;
            }
        }
        if (p.isTag(0, .l_brace)) try p.body(n);
        return n;
    }

    /// Skips a block from its `{` past its matching `}`, or to the end.
    fn skipBlock(p: *Parser) void {
        var depth: usize = 0;
        while (p.peek(0)) |t| {
            p.i += 1;
            switch (t.tag) {
                .l_brace => depth += 1,
                .r_brace => {
                    depth -= 1;
                    if (depth == 0) return;
                },
                else => {},
            }
        }
    }

    /// Parses a body from its `{` to its `}` or the end of the text.
    fn body(p: *Parser, n: *Node) Allocator.Error!void {
        const a = p.an.a;
        n.has_body = true;
        n.open = p.peek(0).?.span.end;
        p.i += 1;
        // `@with-variant(…)` waiting for the override block it is above.
        var with: ?Span = null;
        while (p.peek(0)) |t| {
            if (t.tag == .r_brace) {
                n.close = t.span.start;
                p.i += 1;
                return;
            }
            if (try p.annotation()) |ann| {
                if (std.mem.eql(u8, ann.word, "with-variant") and ann.names.len > 0) with = ann.names[0];
                continue;
            }
            if (t.tag != .ident) {
                p.i += 1;
                continue;
            }
            const after = p.peek(1) orelse break;
            // A comment thread: `thread { … }` or `thread fill { … }`. Its
            // comments are text, not layers or properties.
            if (std.mem.eql(u8, p.text(t), "thread")) {
                const open: usize = if (after.tag == .l_brace) 1 else if (after.tag == .ident and p.isTag(2, .l_brace)) 2 else 0;
                if (open > 0) {
                    try p.an.add(t.span, .{ .keyword = "thread" }, false);
                    p.i += open;
                    p.skipBlock();
                    continue;
                }
            }
            switch (after.tag) {
                .colon => {
                    p.i += 2;
                    var value: ?Lexeme = null;
                    if (p.peek(0)) |v| switch (v.tag) {
                        .ident, .number, .string, .color, .enum_literal => {
                            // A value sits on its key's line; a name on the next
                            // line starts the next property.
                            if (!p.lineBreak(after.span.end, v.span.start)) {
                                value = v;
                                p.i += 1;
                            }
                        },
                        else => {},
                    };
                    const prop = try a.create(Prop);
                    prop.* = .{ .owner = n, .key = t.span, .value = value };
                    try n.props.append(a, prop);
                    try p.an.props.append(a, prop);
                },
                .equals => {
                    p.i += 2;
                    try n.children.append(a, try p.layer(t, n));
                },
                .l_brace => {
                    const o = try p.node(.{ .what = .override, .name = t.span, .parent = n, .with_variant = with });
                    with = null;
                    p.i += 1;
                    try p.body(o);
                    try n.children.append(a, o);
                },
                else => p.i += 1,
            }
        }
        n.close = p.an.base + @as(u32, @intCast(p.an.text.len));
    }
};

// ---- protocol types ----------------------------------------------------

/// Writes a struct with its fields named as LSP names them: `new_text` as
/// `newText`. Null optional fields are left out.
fn camelStringify(v: anytype, jw: *json.Stringify) json.Stringify.Error!void {
    try jw.beginObject();
    const info = @typeInfo(switch (@typeInfo(@TypeOf(v))) {
        .pointer => |ptr| ptr.child,
        else => @TypeOf(v),
    }).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        const x = @field(v, name);
        const skip = if (@typeInfo(FieldType) == .optional) x == null else false;
        if (!skip) {
            try jw.objectField(comptime camelCase(name));
            try jw.write(x);
        }
    }
    try jw.endObject();
}

fn camelCase(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        var upper = false;
        for (name) |c| {
            if (c == '_') {
                upper = true;
            } else {
                out = out ++ .{if (upper) std.ascii.toUpper(c) else c};
                upper = false;
            }
        }
        return out;
    }
}

const Position = struct { line: u32, character: u32 };
const Range = struct { start: Position, end: Position };
const Location = struct { uri: []const u8, range: Range };
const Markup = struct { kind: []const u8 = "markdown", value: []const u8 };
const TextEdit = struct {
    range: Range,
    new_text: []const u8,
    pub const jsonStringify = camelStringify;
};

const CompletionItem = struct {
    label: []const u8,
    kind: u8,
    detail: ?[]const u8 = null,
    documentation: ?Markup = null,
    filter_text: ?[]const u8 = null,
    sort_text: ?[]const u8 = null,
    /// 2 when `textEdit.newText` is a snippet.
    insert_text_format: ?u8 = null,
    text_edit: TextEdit,
    pub const jsonStringify = camelStringify;
};

/// LSP CompletionItemKind values.
const item_kind = struct {
    const property = 10;
    const value = 12;
    const keyword = 14;
    const snippet = 15;
    const color = 16;
    const enum_member = 20;
    const constant = 21;
    const class = 7;
    const field = 5;
};

const Diagnostic = struct {
    range: Range,
    severity: u8,
    source: []const u8 = "kannwas",
    message: []const u8,
};

const DocumentSymbol = struct {
    name: []const u8,
    detail: ?[]const u8 = null,
    kind: u8,
    range: Range,
    selection_range: Range,
    children: []DocumentSymbol,
    pub const jsonStringify = camelStringify;
};

const ColorInformation = struct {
    range: Range,
    color: struct { red: f32, green: f32, blue: f32, alpha: f32 },
};

// ---- features ----------------------------------------------------------

fn kindText(k: Kind) []const u8 {
    return switch (k) {
        .rect => "frame",
        .ellipse => "ellipse",
        .text => "text",
        .vector => "vector",
    };
}

/// `#RRGGBB`, or `#RRGGBBAA` when the color is not opaque.
fn hex(buf: *[9]u8, c: Color) []const u8 {
    return if (c.a == 255)
        std.mem.print(buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ c.r, c.g, c.b }) catch unreachable
    else
        std.mem.print(buf, "#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ c.r, c.g, c.b, c.a }) catch unreachable;
}

/// A value as it would be written, such as `#FF6B4A`, `32` or `"Start"`.
fn printLiteral(w: *Io.Writer, l: Literal) Io.Writer.Error!void {
    switch (l) {
        .color => |c| if (c) |cc| {
            var buf: [9]u8 = undefined;
            try w.writeAll(hex(&buf, cc));
        } else try w.writeAll("none"),
        .number => |n| try w.print("{d}", .{n}),
        .string, .enum_literal => |s| try w.writeAll(s),
        .boolean => |b| try w.print("{}", .{b}),
    }
}

fn typeText(t: Key.Type) []const u8 {
    return switch (t) {
        .number => "number",
        .color => "color",
        .string => "string",
        .text_align => "alignment",
        .image_fit => "image fit",
        .wrap_style => "wrap style",
        .boolean => "true or false",
    };
}

/// What each property does, for hovers and completions.
fn keyDoc(k: Key) []const u8 {
    return switch (k) {
        .name => "The name the layer list shows. Defaults to the layer's identifier.",
        .left => "Distance from the parent's left edge, or of the artboard at the top level.",
        .top => "Distance from the parent's top edge, or of the artboard at the top level.",
        .width => "Width of the layer, or of the artboard.",
        .height => "Height of the layer, or of the artboard.",
        .fill => "Fill color; for text, the text color. `none` for no fill.",
        .stroke => "Outline color, or `none`.",
        .stroke_width => "Outline width.",
        .stroke_dash => "Length of the dashes of a vector's dashed outline; with `stroke-gap`. 0 for a solid line.",
        .underline_thickness => "Above 0, `__…__` in a text layer's contents marks words underlined this thick, the markers left out, as a link's `text-decoration`; 0 leaves `__` as written.",
        .underline_offset => "How far below the baseline a text layer's underlines run, as CSS's `text-underline-offset`.",
        .underline_color => "Color of a text layer's underlines, as CSS's `text-decoration-color`; the text's color unless set.",
        .@"inline" => "Whether the layer is an inline mark, such as a dot before a link: a text in the same frame leaves room for it with `{{name}}` in its contents, and the mark sits there, at the top of that line, however the words wrap.",
        .reflow => "Whether a frame lets its content flow, as in CSS: when a wrapping text in it has more or fewer lines than its box holds, the layers below it move by as much and the frame grows or shrinks with them.",
        .backdrop_blur => "How much what lies under a frame is blurred where it shows through, as CSS's `backdrop-filter: blur()`: the blur's standard deviation; 0 for none.",
        .gradient => "CSS gradients a frame or ellipse draws over its fill, the first listed on top: `linear-gradient(…)` and `radial-gradient(…)`, separated by commas.",
        .stroke_round => "Whether a vector's stroke has round ends and corners, as `stroke-linecap` and `stroke-linejoin` `round` make them in SVG; else its ends are square and its corners pointed.",
        .stroke_gap => "Length of the gaps between the dashes of a vector's outline; with `stroke-dash`.",
        .opacity => "Opacity of the whole layer, from 0 to 1.",
        .corner_radius => "Corner radius of a frame.",
        .clip => "Whether a frame shows its children only inside its bounds and rounded corners.",
        .image => "A PNG or JPEG picture as a `data:` URL, drawn over the fill of a frame or ellipse. Keep it in a token group: `images.photo`.",
        .image_fit => "How the picture fills the layer: `.cover` all of it, cut to fit; `.contain` whole, with room left over; `.stretch` stretched to it.",
        .path => "SVG path data of a vector, such as `\"M0 0L1 0.5L0 1Z\"`, in the layer's unit box: 0 0 is its top left and 1 1 its bottom right, so the path scales with the layer.",
        .contents => "The text a text layer shows.",
        .font_family => "The font of a text layer by family name, such as `\"Inter\"`. The editor's own font when not set or not installed.",
        .font_size => "Font size of a text layer.",
        .font_weight => "Font weight of a text layer, from 1 to 1000: 400 regular, 500 medium, 600 semibold, 700 bold.",
        .letter_spacing => "Space added after each character of a text layer.",
        .wrap => "Whether a text layer's lines break where the next word no longer fits its width, as CSS wraps text; else only at line breaks in its contents.",
        .strong_weight => "Above 0, `**…**` in a text layer's contents marks words drawn at this weight, the markers left out; 0 leaves `**` as written.",
        .strong_family => "The font of a text layer's `**…**` words by family name, when not the text's own, as CSS sets `strong` in a font of its own. They sit on the line's baseline.",
        .strong_size => "The size of a text layer's `**…**` words; 0 for the text's size.",
        .italic => "Whether a text layer is drawn in its font's italic face, as CSS's `font-style: italic`.",
        .line_height => "How far apart the lines of a text layer are, as a multiple of its font size, as CSS's `line-height: 1.4`: 1.2 unless set.",
        .text_indent => "How far the first line of a text layer starts in from its left edge, as CSS's `text-indent`; the other lines keep to the edge. Negative hangs the first line out.",
        .shadow => "Color of a drop shadow under the layer, or `none`.",
        .shadow_x => "How far right the shadow falls.",
        .shadow_y => "How far down the shadow falls.",
        .shadow_blur => "How far the shadow's edge blurs.",
        .fade_top => "How far down from the top the fill fades in from transparent, as a fraction of the height from 0 to 1. `fade-top: 0.4` is CSS's `linear-gradient(to bottom, transparent, color 40%)`.",
        .fade_bottom => "How far up from the bottom the fill fades in from transparent, as a fraction of the height from 0 to 1.",
        .fade_left => "How far in from the left the fill fades in from transparent, as a fraction of the width from 0 to 1.",
        .fade_right => "How far in from the right the fill fades in from transparent, as a fraction of the width from 0 to 1.",
        .text_wrap_style => "How a wrapping text layer chooses its line breaks, as CSS's `text-wrap-style`: `.auto` fills each line in turn; `.balance` evens out the lines of a short text, for headings; `.pretty` avoids a lone word on the last line, for paragraphs.",
        .@"align" => "Horizontal alignment of a text layer: `.left`, `.center` or `.right`.",
        .visible => "Whether the layer is drawn.",
        .locked => "Whether the layer is locked against selection on the canvas.",
        .background => "Background color of the artboard.",
        .mode => "The mode the design is drawn in, by the name of a `mode` item: its tokens take the values that mode gives them.",
    };
}

fn keywordDoc(s: []const u8) ?[]const u8 {
    const docs = [_][2][]const u8{
        .{ "frame", "A rectangle that holds child layers. Children sit relative to it and draw above it." },
        .{ "ellipse", "An ellipse that fills its bounds." },
        .{ "text", "A text layer: `contents`, `font-family`, `font-size`, `font-weight` and `align`." },
        .{ "vector", "A shape drawn by a `path`: an icon, a curve or a line." },
        .{ "tokens", "A token group: named colors, numbers and strings that properties refer to as `group.token`. A token may alias another token of the group by its bare name." },
        .{ "artboard", "The canvas: `width`, `height`, `background` and the `mode` it is drawn in. In a file with pages, each page's artboard sets its canvas, and a top-level artboard sets only the file-wide `mode`." },
        .{ "page", "A page with its own canvas: `page \"Title\" { … }` holds an `artboard` and layers. Imports, token groups and modes stay at the top level, shared by every page, and layer names are unique across pages." },
        .{ "mode", "A mode, such as dark: the tokens it names as `group.token` take the values it gives them while `mode` on the artboard names it." },
        .{ "export", "Marks a component, token group or mode as public: files that import this one can use it." },
        .{ "import", "Brings in another `.kw` file, by its path relative to this one. With `as Alias`, use its exported names as `Alias.name`; without, by their own names." },
        .{ "as", "Names an imported file: its exports are then `Alias.component` and `Alias.group.token`." },
        .{ "variants", "Lists the variants of the layer below: top-level instances of it in this file, which hold only what differs. Files that can use the layer can use its variants too." },
        .{ "with-variant", "Shows another member of a nested instance's variant family, the component or one of its variants, in the override block below. The block's overrides still apply." },
        .{ "thread", "A comment thread on the layer, or with a property name, such as `thread fill`, on that property: `comment {by, at, text}` lines, oldest first, and `resolved-by` and `resolved-at` once someone resolves it." },
        .{ "none", "No color." },
        .{ "true", "Boolean true." },
        .{ "false", "Boolean false." },
        .{ ".left", "Align text to the left edge." },
        .{ ".center", "Center text horizontally." },
        .{ ".right", "Align text to the right edge." },
        .{ ".cover", "Fill the whole layer with the picture, cutting off what doesn't fit." },
        .{ ".contain", "Show the whole picture, leaving room on two sides." },
        .{ ".stretch", "Stretch the picture to the layer." },
        .{ ".auto", "Fill each line in turn, breaking where the next word no longer fits." },
        .{ ".balance", "Even out the lines' widths, as for headings of up to six lines." },
        .{ ".pretty", "Avoid a lone short word on the last line, as for paragraphs." },
    };
    for (docs) |d| if (std.mem.eql(u8, d[0], s)) return d[1];
    return null;
}

/// A small PNG of one color with a gray border, for markdown hovers.
fn swatchPng(a: Allocator, c: Color, size: u32) Allocator.Error![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    var y: u32 = 0;
    while (y < size) : (y += 1) {
        try raw.append(a, 0); // no filter
        var x: u32 = 0;
        while (x < size) : (x += 1) {
            const edge = x == 0 or y == 0 or x == size - 1 or y == size - 1;
            try raw.appendSlice(a, if (edge) &.{ 128, 128, 128, 255 } else &.{ c.r, c.g, c.b, c.a });
        }
    }
    // zlib with one stored deflate block: no compression needed for a few
    // hundred bytes.
    var z: std.ArrayList(u8) = .empty;
    try z.appendSlice(a, &.{ 0x78, 0x01, 0x01 });
    const len: u16 = @intCast(raw.items.len);
    try z.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
    try z.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
    try z.appendSlice(a, raw.items);
    var s1: u32 = 1;
    var s2: u32 = 0;
    for (raw.items) |b| {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    try z.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, s2 << 16 | s1)));

    var png: std.ArrayList(u8) = .empty;
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var head: [13]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], size, .big);
    std.mem.writeInt(u32, head[4..8], size, .big);
    head[8..13].* = .{ 8, 6, 0, 0, 0 }; // 8-bit RGBA
    try chunk(a, &png, "IHDR", &head);
    try chunk(a, &png, "IDAT", z.items);
    try chunk(a, &png, "IEND", "");
    return png.items;
}

fn chunk(a: Allocator, png: *std.ArrayList(u8), tag: *const [4]u8, data: []const u8) Allocator.Error!void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try png.appendSlice(a, &len);
    try png.appendSlice(a, tag);
    try png.appendSlice(a, data);
    var crc: std.hash.Crc32 = .init();
    crc.update(tag);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try png.appendSlice(a, &sum);
}

/// Markdown for a swatch image followed by the hex code, which older
/// editors show alone.
fn printSwatch(a: Allocator, w: *Io.Writer, c: Color, size: u32) (Allocator.Error || Io.Writer.Error)!void {
    const png = try swatchPng(a, c, size);
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(png.len));
    var buf: [9]u8 = undefined;
    const h = hex(&buf, c);
    try w.print("![{s}](data:image/png;base64,{s}) `{s}`", .{ h, enc.encode(b64, png), h });
}

pub const Features = struct {
    an: *Analysis,
    uri: []const u8,
    /// Reads the files a design imports, for diagnostics; without it a
    /// design that imports files is checked only by the analysis.
    io: ?Io = null,

    fn a(f: Features) Allocator {
        return f.an.a;
    }

    // ---- colors

    pub fn colors(f: Features) Allocator.Error![]ColorInformation {
        var out: std.ArrayList(ColorInformation) = .empty;
        for (f.an.props.items) |p| {
            const v = p.value orelse continue;
            const group = if (p.owner.what == .group) f.an.aliasScope(p) else null;
            const lit = try f.an.eval(v, group, null) orelse continue;
            const c = (if (lit == .color) lit.color else null) orelse continue;
            try out.append(f.a(), .{ .range = f.an.range(v.span), .color = .{
                .red = @as(f32, @floatFromInt(c.r)) / 255,
                .green = @as(f32, @floatFromInt(c.g)) / 255,
                .blue = @as(f32, @floatFromInt(c.b)) / 255,
                .alpha = @as(f32, @floatFromInt(c.a)) / 255,
            } });
        }
        return out.items;
    }

    // ---- hover

    pub fn hover(f: Features, pos: u32) (Allocator.Error || Io.Writer.Error)!?[]const u8 {
        const an = f.an;
        const o = an.at(pos) orelse return null;
        var aw: Io.Writer.Allocating = .init(f.a());
        const w = &aw.writer;
        switch (o.target) {
            .color => |c| {
                try printSwatch(f.a(), w, c, 24);
                try w.print("\n\nrgb({d}, {d}, {d})", .{ c.r, c.g, c.b });
                if (c.a != 255) try w.print(", alpha {d:.2}", .{@as(f32, @floatFromInt(c.a)) / 255});
            },
            .entry => |e| try f.hoverEntry(w, e),
            .group => |g| try f.hoverGroup(w, g),
            .layer => |n| try f.hoverLayer(w, n),
            .key => |p| {
                const name = an.slice(p.key);
                const key = Key.parse(name) orelse {
                    try w.print("Unknown property `{s}`.", .{name});
                    return aw.written();
                };
                try w.print("**{s}**: {s}\n\n{s}", .{ name, typeText(key.valueType()), keyDoc(key) });
                if (p.value) |v| {
                    var chain: std.ArrayList(*Prop) = .empty;
                    if (try an.eval(v, null, &chain)) |lit| if (chain.items.len > 0) {
                        try w.writeAll("\n\nResolves to ");
                        try f.printResolved(w, lit);
                    };
                }
            },
            .keyword => |k| try w.writeAll(keywordDoc(k) orelse return null),
            .file => |file| try f.hoverFile(w, file),
            .unknown => |why| try w.print("{s}.", .{why}),
        }
        return aw.written();
    }

    fn hoverFile(f: Features, w: *Io.Writer, file: *const Analysis) Io.Writer.Error!void {
        try w.print("**{s}**", .{file.path});
        for (f.an.imports.items) |imp| if (imp.file == file) {
            if (imp.alias) |al| try w.print(" · imported as `{s}`", .{al}) else try w.writeAll(" · imported by name");
            break;
        };
        var first = true;
        for (file.items.items) |n| if (n.exported) {
            try w.print("{s}`{s}`", .{ if (first) "\n\nExports " else ", ", file.slice(n.name) });
            first = false;
        };
        if (first) try w.writeAll("\n\nExports nothing.");
    }

    fn printResolved(f: Features, w: *Io.Writer, lit: Literal) (Allocator.Error || Io.Writer.Error)!void {
        if (lit == .color) if (lit.color) |c| return printSwatch(f.a(), w, c, 16);
        try w.writeByte('`');
        try printLiteral(w, lit);
        try w.writeByte('`');
    }

    fn printComments(f: Features, w: *Io.Writer, off: usize) (Allocator.Error || Io.Writer.Error)!void {
        const lines = try f.an.docComments(off);
        if (lines.len == 0) return;
        try w.writeAll("\n\n");
        for (lines, 0..) |l, i| try w.print("{s}{s}", .{ if (i > 0) " " else "", l });
    }

    fn uses(f: Features, t: Target) usize {
        var n: usize = 0;
        for (f.an.occurrences.items) |o| if (!o.decl and o.target.same(t)) {
            n += 1;
        };
        return n;
    }

    fn hoverEntry(f: Features, w: *Io.Writer, e: *Prop) (Allocator.Error || Io.Writer.Error)!void {
        const an = f.an;
        const group = an.slice(e.owner.name);
        var chain: std.ArrayList(*Prop) = .empty;
        const lit = if (e.value) |v| try an.eval(v, an.aliasScope(e), &chain) else null;
        const kind = if (lit) |l| typeText(l.valueType()) else "unresolved";
        try w.print("**{s}.{s}** · {s} token", .{ group, an.slice(e.key), kind });
        try w.print("\n\n`{s}.{s}`", .{ group, an.slice(e.key) });
        for (chain.items) |c| try w.print(" → `{s}.{s}`", .{ an.slice(c.owner.name), an.slice(c.key) });
        if (lit) |l| {
            try w.writeAll(" → ");
            try f.printResolved(w, l);
        } else if (chain.items.len >= max_hops) try w.writeAll(" → … (circular)");
        try f.printComments(w, e.key.start);
        const n = f.uses(.{ .entry = e });
        try w.print("\n\nUsed {d} time{s}.", .{ n, if (n == 1) "" else "s" });
    }

    fn hoverGroup(f: Features, w: *Io.Writer, g: *Node) (Allocator.Error || Io.Writer.Error)!void {
        const an = f.an;
        try w.print("**{s}** · token group of {d}", .{ an.slice(g.name), g.props.items.len });
        try f.printComments(w, g.name.start);
        try w.writeAll("\n");
        for (g.props.items, 0..) |e, i| {
            if (i == 40) {
                try w.print("\n- … {d} more", .{g.props.items.len - i});
                break;
            }
            try w.print("\n- **{s}** ", .{an.slice(e.key)});
            const lit = if (e.value) |v| try an.eval(v, an.aliasScope(e), null) else null;
            if (lit) |l| try f.printResolved(w, l) else try w.writeAll("unresolved");
        }
    }

    fn hoverLayer(f: Features, w: *Io.Writer, n: *Node) (Allocator.Error || Io.Writer.Error)!void {
        const an = f.an;
        const kind = if (n.kind) |k| kindText(k) else "layer";
        if (n.parent == null) {
            try w.print("{s}**{s}** · {s} component", .{ if (n.exported) "`export` " else "", an.slice(n.name), kind });
        } else {
            try w.print("**{s}** · {s} in `{s}`", .{ an.slice(n.name), kind, an.slice(n.parent.?.name) });
        }
        if (n.variant_of) |v| {
            try w.print(", a variant of `{s}`", .{an.slice(v.name)});
        } else if (n.base) |b| try w.print(", an instance of `{s}`", .{an.slice(b)});
        try f.printComments(w, n.name.start);
        if (n.variants.len > 0) {
            try w.writeAll("\n\nVariants:");
            for (n.variants) |v| try w.print(" `{s}`", .{an.slice(v)});
        }

        const width = if (an.lookup(n, .width)) |p| if (p.value) |v| try an.eval(v, null, null) else null else null;
        const height = if (an.lookup(n, .height)) |p| if (p.value) |v| try an.eval(v, null, null) else null else null;
        if (width != null and height != null and width.? == .number and height.? == .number)
            try w.print("\n\n{d} × {d}", .{ width.?.number, height.?.number });
        if (an.lookup(n, .fill)) |p| if (p.value) |v| if (try an.eval(v, null, null)) |l| {
            try w.writeAll("\n\nfill ");
            try f.printResolved(w, l);
        };

        var kids: std.ArrayList(*Node) = .empty;
        for (n.children.items) |c| if (c.what == .layer) try kids.append(f.a(), c);
        if (n.base != null) try an.overridable(n, &kids);
        if (kids.items.len > 0) {
            try w.writeAll("\n\nChildren:");
            for (kids.items) |c| try w.print(" `{s}`", .{an.slice(c.name)});
        }
        if (n.parent == null) {
            const count = f.instances(an.items.items, n);
            try w.print("\n\n{d} instance{s}.", .{ count, if (count == 1) "" else "s" });
        }
    }

    /// Instances of `component` in this file, among `nodes` and their children.
    fn instances(f: Features, nodes: []const *Node, component: *const Node) usize {
        var count: usize = 0;
        for (nodes) |c| {
            if (c.base != null and f.an.baseOf(c) == component) count += 1;
            count += f.instances(c.children.items, component);
        }
        return count;
    }

    // ---- completion

    /// Completions at `pos`. `space` says a typed space asked for them,
    /// which only `=` and `:` before it answer.
    pub fn complete(f: Features, pos: u32, space: bool) (Allocator.Error || Io.Writer.Error)![]CompletionItem {
        const an = f.an;
        var c: Completer = .{ .f = f, .pos = pos, .start = pos };
        if (an.version != 2) return c.out.items;
        for (an.comments.items) |s| if (s.start < pos and pos <= s.end) return c.out.items;
        for (an.lexemes) |t| if (t.tag == .string and t.span.start < pos and (pos < t.span.end or
            (pos == t.span.end and (t.span.end - t.span.start < 2 or an.text[t.span.end - 1] != '"')))) return c.out.items;

        while (c.start > 0 and (isIdentChar(an.text[c.start - 1]) or an.text[c.start - 1] == '.' or an.text[c.start - 1] == '#')) c.start -= 1;
        const prefix = an.text[c.start..pos];
        if (std.mem.startsWith(u8, prefix, "#")) return c.out.items;

        // The tokens before the word being typed.
        var before: [4]?Lexeme = @splat(null);
        var n: usize = 0;
        var i = an.lexemes.len;
        while (i > 0 and n < before.len) {
            i -= 1;
            if (an.lexemes[i].span.end > c.start) continue;
            before[n] = an.lexemes[i];
            n += 1;
        }
        const block = an.blockAt(c.start);
        const prev = before[0];
        if (space and (prefix.len > 0 or prev == null or (prev.?.tag != .colon and prev.?.tag != .equals))) return c.out.items;

        // `@|`: the annotations that may stand here.
        if (prev != null and prev.?.tag == .other and prev.?.span.end == c.start and std.mem.eql(u8, an.slice(prev.?.span), "@")) {
            if (block) |b| {
                if (b.what == .override or (b.what == .layer and b.base != null))
                    try c.snippet("with-variant", "with-variant(${1})", "show another variant of the nested instance below");
            } else try c.snippet("variants", "variants(${1})", "list the variants of the layer below");
            return c.out.items;
        }
        if (annotationAt(an, c.start)) |word| {
            if (std.mem.eql(u8, word, "variants")) try c.variants() else if (std.mem.eql(u8, word, "with-variant")) if (block) |b| try c.family(b);
            return c.out.items;
        }

        if (prev != null and prev.?.tag == .colon) {
            const key = before[1] orelse return c.out.items;
            if (key.tag != .ident) return c.out.items;
            // `name = frame : |` names a component.
            if (source.parseKind(an.slice(key.span))) |kind| if (before[2] != null and before[2].?.tag == .equals) {
                try c.components(kind, if (before[3]) |t| an.slice(t.span) else "");
                return c.out.items;
            };
            const b = block orelse return c.out.items;
            if (b.what == .group) {
                try c.tokens(null, b, an.slice(key.span), prefix);
            } else if (Key.parse(an.slice(key.span))) |k| {
                try c.values(k.valueType(), prefix);
            }
            return c.out.items;
        }
        if (prev != null and prev.?.tag == .equals) {
            const b = block orelse {
                try c.word("tokens", item_kind.keyword, "token group", null);
                try c.kinds();
                return c.out.items;
            };
            if (b.what == .layer and b.kind == .rect and b.base == null) try c.kinds();
            return c.out.items;
        }
        // A value already follows its key on this line: nothing to add.
        if (prev != null and prev.?.tag != .l_brace and prev.?.tag != .comma and prev.?.tag != .r_brace and
            std.mem.findScalar(u8, an.text[prev.?.span.end..c.start], '\n') == null) return c.out.items;

        const b = block orelse {
            const page = an.pageAt(c.start);
            if (page == null and an.pages.items.len > 0)
                try c.snippet("artboard", "artboard {mode: \"${1:dark}\"}", "the file-wide mode")
            else
                try c.snippet("artboard", "artboard {width: ${1:1280}, height: ${2:800}}", "the page size and background");
            try c.word("export", item_kind.keyword, "public component or token group", null);
            if (page == null) try c.snippet("page", "page \"${1:Page}\" {\n  artboard {width: ${2:1280}, height: ${3:800}}\n  $0\n}", "a page with its own canvas");
            return c.out.items;
        };
        switch (b.what) {
            .group, .page => {},
            .artboard => try c.keys(b, null),
            .layer, .override => {
                const layer = an.layerOf(b);
                try c.keys(b, if (layer) |l| l.kind else null);
                if (b.what == .override or b.base != null) {
                    var kids: std.ArrayList(*Node) = .empty;
                    try an.overridable(b, &kids);
                    for (kids.items) |k| {
                        const name = an.slice(k.name);
                        for (b.children.items) |done| {
                            if (done.what == .override and std.mem.eql(u8, an.slice(done.name), name) and !done.name.contains(pos)) break;
                        } else {
                            const detail = try an.a.print("override {s} {s}", .{ if (k.kind) |kk| kindText(kk) else "layer", name });
                            try c.add(.{
                                .label = name,
                                .kind = item_kind.field,
                                .detail = detail,
                                .sort_text = try an.a.print("2{s}", .{name}),
                                .insert_text_format = 2,
                                .text_edit = c.edit(try an.a.print("{s} {{$0}}", .{name})),
                            });
                        }
                    }
                }
            },
        }
        return c.out.items;
    }

    // ---- definition and references

    fn declSpan(t: Target) ?Span {
        return switch (t) {
            .group, .layer => |n| n.name,
            .entry => |e| e.key,
            else => null,
        };
    }

    /// Where `s` is: in this file or one it imports.
    fn location(f: Features, s: Span) Location {
        const file = f.an.fileOf(s.start);
        return .{ .uri = if (file == f.an) f.uri else file.uri, .range = f.an.range(s) };
    }

    pub fn definition(f: Features, pos: u32) ?Location {
        const o = f.an.at(pos) orelse return null;
        if (o.target == .file) return .{ .uri = o.target.file.uri, .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } } };
        return f.location(declSpan(o.target) orelse return null);
    }

    /// The uses in this file, and the declaration wherever it is.
    pub fn references(f: Features, pos: u32, include_decl: bool) Allocator.Error![]Location {
        var out: std.ArrayList(Location) = .empty;
        const o = f.an.at(pos) orelse return out.items;
        const decl = declSpan(o.target) orelse return out.items;
        if (include_decl and f.an.fileOf(decl.start) != f.an) try out.append(f.a(), f.location(decl));
        for (f.an.occurrences.items) |x| if (x.target.same(o.target) and (include_decl or !x.decl)) {
            try out.append(f.a(), .{ .uri = f.uri, .range = f.an.range(x.span) });
        };
        return out.items;
    }

    // ---- outline

    pub fn symbols(f: Features) Allocator.Error![]DocumentSymbol {
        // Pages in place of the items they hold, in file order.
        var top: std.ArrayList(*Node) = .empty;
        var pages = f.an.pages.items;
        for (f.an.items.items) |n| {
            while (pages.len > 0 and pages[0].name.start < n.name.start) : (pages = pages[1..]) try top.append(f.a(), pages[0]);
            if (n.page == null) try top.append(f.a(), n);
        }
        try top.appendSlice(f.a(), pages);
        return f.symbolList(top.items);
    }

    fn symbolList(f: Features, nodes: []const *Node) Allocator.Error![]DocumentSymbol {
        const an = f.an;
        var out: std.ArrayList(DocumentSymbol) = .empty;
        for (nodes) |n| {
            var children: []DocumentSymbol = try f.symbolList(n.children.items);
            var detail: ?[]const u8 = null;
            const kind: u8 = switch (n.what) {
                .artboard => 19, // object
                .page => 2, // module
                .override => 7, // property
                .group => blk: {
                    var list: std.ArrayList(DocumentSymbol) = .empty;
                    for (n.props.items) |e| {
                        const end = if (e.value) |v| v.span.end else e.key.end;
                        try list.append(f.a(), .{
                            .name = an.slice(e.key),
                            .detail = if (e.value) |v| an.slice(v.span) else null,
                            .kind = 14, // constant
                            .range = an.range(.{ .start = e.key.start, .end = end }),
                            .selection_range = an.range(e.key),
                            .children = &.{},
                        });
                    }
                    children = list.items;
                    detail = if (n.mode) "mode" else "tokens";
                    break :blk 3; // namespace
                },
                .layer => blk: {
                    const kind = if (n.kind) |k| kindText(k) else "layer";
                    detail = if (n.base) |b| try f.a().print("{s} : {s}", .{ kind, an.slice(b) }) else kind;
                    break :blk if (n.parent == null) 5 else 19; // class or object
                },
            };
            const title = if (n.title) |t| an.slice(t) else "";
            try out.append(f.a(), .{
                // A page by its title, without quotes.
                .name = if (n.title == null) an.slice(n.name) else std.mem.trim(u8, title, "\""),
                .detail = detail,
                .kind = kind,
                .range = an.range(n.extent(an.text.len)),
                .selection_range = an.range(n.title orelse n.name),
                .children = children,
            });
        }
        return out.items;
    }

    // ---- diagnostics

    /// Layers without a kind, or with one that is not a layer kind.
    fn kindDiagnostics(f: Features, nodes: []const *Node, out: *std.ArrayList(Diagnostic)) Allocator.Error!void {
        const an = f.an;
        for (nodes) |n| {
            if (n.what == .layer and n.kind == null) {
                const span = n.kind_span orelse n.name;
                const msg = if (n.kind_span) |k|
                    try an.a.print("`{s}` is not a layer kind: use frame, ellipse or text", .{an.slice(k)})
                else
                    try an.a.print("`{s} =` needs a kind: frame, ellipse, text or tokens", .{an.slice(n.name)});
                try out.append(f.a(), .{ .range = an.range(span), .severity = 1, .message = msg });
            }
            try f.kindDiagnostics(n.children.items, out);
        }
    }

    pub fn diagnostics(f: Features, gpa: Allocator) (Allocator.Error || Io.Writer.Error)![]Diagnostic {
        const an = f.an;
        var out: std.ArrayList(Diagnostic) = .empty;
        if (an.version != 2) {
            try out.append(f.a(), .{ .range = an.range(an.lineSpan(0)), .severity = 1, .message = "A design starts with the line `kannwas 2`." });
            return out.items;
        }
        for (an.occurrences.items) |o| if (o.target == .unknown) {
            try out.append(f.a(), .{ .range = an.range(o.span), .severity = 1, .message = o.target.unknown });
        };

        for (an.props.items) |p| if (p.value == null) {
            const msg = try an.a.print("`{s}` needs a value", .{an.slice(p.key)});
            try out.append(f.a(), .{ .range = an.range(p.key), .severity = 1, .message = msg });
        };
        try f.kindDiagnostics(an.items.items, &out);
        if (out.items.len > 0) return out.items;

        // The editor's own reader knows every rule; it reports the first
        // problem it finds.
        var diag: storage.Diagnostics = .{};
        const read = if (an.aliases.items.len > 0 or an.open_import) blk: {
            const io = f.io orelse return out.items;
            const path = try filePath(f.a(), f.uri) orelse return out.items;
            break :blk storage.openAt(io, gpa, an.text, path, &diag);
        } else storage.open(gpa, an.text, &diag);
        if (read) |opened| {
            var doc = opened.doc;
            doc.deinit();
            opened.source.destroy();
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const line = if (diag.line > 0) diag.line - 1 else 0;
            const ls = an.lineSpan(@min(line, an.lines.items.len - 1));
            var span = ls;
            const subject = diag.subject();
            if (subject.len > 0) {
                if (std.mem.find(u8, an.slice(ls), subject)) |i| span = .{ .start = ls.start + @as(u32, @intCast(i)), .end = ls.start + @as(u32, @intCast(i + subject.len)) };
            } else {
                const t = std.mem.trim(u8, an.slice(ls), " \t");
                if (t.len > 0) span.start += @intCast(std.mem.findScalar(u8, an.slice(ls), t[0]).?);
            }
            var aw: Io.Writer.Allocating = .init(f.a());
            const w = &aw.writer;
            switch (err) {
                error.Malformed => if (subject.len > 0)
                    try w.print("kann-was can't read `{s}` here", .{subject})
                else
                    try w.writeAll("kann-was can't read this line"),
                error.Unsupported => try w.print("kann-was can't keep `{s}` yet", .{subject}),
                error.UnknownReference => try w.print("Unknown reference `{s}`", .{subject}),
                error.CircularReference => try w.print("`{s}` refers to itself", .{subject}),
                error.TypeMismatch => try w.print("`{s}` has the wrong kind of value", .{subject}),
                error.OutsidePage => try w.print("`{s}` belongs inside a page, since this design has pages", .{subject}),
                error.InsidePage => try w.print("`{s}` belongs to the whole design, outside the pages", .{subject}),
                else => try storage.printReason(w, err, &diag),
            }
            if (diag.file().len > 0) try w.print(" in {s}", .{diag.file()});
            try out.append(f.a(), .{ .range = an.range(if (diag.file().len > 0) an.lineSpan(0) else span), .severity = 1, .message = aw.written() });
        }
        return out.items;
    }
};

/// The URI of `path`, relative to the folder `dir_uri`, percent-encoded.
fn fileUri(a: Allocator, dir_uri: []const u8, path: []const u8) Allocator.Error![]const u8 {
    var dir = dir_uri;
    var rest = path;
    while (std.mem.startsWith(u8, rest, "../")) : (rest = rest[3..]) {
        const slash = std.mem.findScalarLast(u8, dir, '/') orelse break;
        if (slash < "file:///".len - 1) break;
        dir = dir[0..slash];
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, dir);
    try out.append(a, '/');
    for (rest) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "/-._~", c) != null)
            try out.append(a, c)
        else
            try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

/// The path of a `file://` URI, or null for another scheme.
fn filePath(a: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = prefix.len;
    while (i < uri.len) : (i += 1) {
        if (uri[i] == '%' and i + 2 < uri.len) if (std.fmt.parseInt(u8, uri[i + 1 .. i + 3], 16)) |c| {
            try out.append(a, c);
            i += 2;
            continue;
        } else |_| {};
        try out.append(a, uri[i]);
    }
    return out.items;
}

/// Collects completion items for one request.
const Completer = struct {
    f: Features,
    pos: u32,
    /// Start of the word being typed, which the items replace.
    start: u32,
    out: std.ArrayList(CompletionItem) = .empty,

    fn edit(c: *const Completer, text: []const u8) TextEdit {
        return .{ .range = c.f.an.range(.{ .start = c.start, .end = c.pos }), .new_text = text };
    }

    fn add(c: *Completer, item: CompletionItem) Allocator.Error!void {
        try c.out.append(c.f.a(), item);
    }

    fn word(c: *Completer, text: []const u8, kind: u8, detail: ?[]const u8, doc: ?[]const u8) Allocator.Error!void {
        try c.add(.{
            .label = text,
            .kind = kind,
            .detail = detail,
            .documentation = if (doc) |d| .{ .value = d } else null,
            .text_edit = c.edit(text),
        });
    }

    fn snippet(c: *Completer, label: []const u8, body: []const u8, detail: []const u8) Allocator.Error!void {
        try c.add(.{ .label = label, .kind = item_kind.snippet, .detail = detail, .insert_text_format = 2, .text_edit = c.edit(body) });
    }

    fn kinds(c: *Completer) Allocator.Error!void {
        for ([_][]const u8{ "frame", "ellipse", "text" }) |k| try c.word(k, item_kind.keyword, "layer", keywordDoc(k));
    }

    /// The properties a block can still set, written as `key: `.
    fn keys(c: *Completer, b: *Node, kind: ?Kind) Allocator.Error!void {
        const an = c.f.an;
        for (std.enums.values(Key)) |k| {
            if ((k == .background or k == .mode) and b.what != .artboard) continue;
            // The mode is file-wide: a page's artboard can't set it, and in
            // a file with pages the top-level artboard sets only the mode.
            if (b.what == .artboard and k == .mode and b.page != null) continue;
            if (b.what == .artboard and k != .mode and b.page == null and an.pages.items.len > 0) continue;
            if (b.what == .artboard and !k.allowed(null)) continue;
            if (b.what != .artboard) if (kind) |kk| if (!k.allowed(kk)) continue;
            for (b.props.items) |p| {
                if (std.mem.eql(u8, an.slice(p.key), k.text()) and !(p.key.start < c.pos and c.pos <= p.key.end)) break;
            } else {
                try c.add(.{
                    .label = k.text(),
                    .kind = item_kind.property,
                    .detail = typeText(k.valueType()),
                    .documentation = .{ .value = keyDoc(k) },
                    .sort_text = try an.a.print("1{d:0>2}", .{@backingInt(k)}),
                    .text_edit = c.edit(try an.a.print("{s}: ", .{k.text()})),
                });
            }
        }
    }

    /// Values for a property of type `t`: literals and every token that
    /// resolves to that type.
    fn values(c: *Completer, t: Key.Type, prefix: []const u8) (Allocator.Error || Io.Writer.Error)!void {
        const literals = c.out.items.len;
        // `colors.` asks for a token: no literals then.
        const dot = std.mem.findScalar(u8, prefix, '.');
        if (dot == null or dot == 0) switch (t) {
            .color => try c.word("none", item_kind.keyword, "no color", null),
            .boolean => for ([_][]const u8{ "true", "false" }) |w| try c.word(w, item_kind.keyword, null, null),
            .text_align => for ([_][]const u8{ ".left", ".center", ".right" }) |w|
                try c.word(w, item_kind.enum_member, "alignment", keywordDoc(w)),
            .image_fit => for ([_][]const u8{ ".cover", ".contain", ".stretch" }) |w|
                try c.word(w, item_kind.enum_member, "image fit", keywordDoc(w)),
            .wrap_style => for ([_][]const u8{ ".auto", ".balance", ".pretty" }) |w|
                try c.word(w, item_kind.enum_member, "wrap style", keywordDoc(w)),
            .number, .string => {},
        };
        // Literals sort after the tokens.
        for (c.out.items[literals..]) |*it| it.sort_text = try c.f.a().print("9{s}", .{it.label});
        try c.tokens(t, null, "", prefix);
    }

    /// Tokens as `group.name`, or by bare name inside `own`, for aliases.
    /// Only tokens of type `t` when it is given; never `skip` itself.
    fn tokens(c: *Completer, t: ?Key.Type, own: ?*Node, skip: []const u8, prefix: []const u8) (Allocator.Error || Io.Writer.Error)!void {
        const an = c.f.an;
        const dot = std.mem.findScalarLast(u8, prefix, '.');
        for (try an.visible()) |vis| if (vis.n.what == .group and (vis.alias == null or !vis.n.mode)) {
            const g = vis.n;
            const group_name = if (vis.alias) |al| try an.a.print("{s}.{s}", .{ al, an.slice(g.name) }) else an.slice(g.name);
            if (dot) |d| if (!std.mem.startsWith(u8, group_name, prefix[0..d]) or (group_name.len > d and group_name[d] != '.')) continue;
            const local = own == g and dot == null;
            for (g.props.items) |e| {
                const name = an.slice(e.key);
                if (own == g and std.mem.eql(u8, name, skip)) continue;
                var chain: std.ArrayList(*Prop) = .empty;
                const lit = if (e.value) |v| try an.eval(v, an.aliasScope(e), &chain) else null;
                if (t) |want| if (lit == null or lit.?.valueType() != want) continue;
                const label = if (local) name else try an.a.print("{s}.{s}", .{ group_name, name });

                var aw: Io.Writer.Allocating = .init(an.a);
                const w = &aw.writer;
                for (chain.items) |x| try w.print("{s}.{s} → ", .{ an.slice(x.owner.name), an.slice(x.key) });
                if (lit) |l| try printLiteral(w, l) else try w.writeAll("unresolved");
                const value = aw.written();
                const is_color = lit != null and lit.? == .color and lit.?.color != null;
                var buf: [9]u8 = undefined;
                try c.add(.{
                    .label = label,
                    .kind = if (is_color) item_kind.color else if (lit != null and lit.? == .number) item_kind.constant else item_kind.value,
                    // Zed draws a swatch for a color item whose detail is a color.
                    .detail = if (is_color) try an.a.dupe(u8, hex(&buf, lit.?.color.?)) else value,
                    .documentation = .{ .value = value },
                    .filter_text = label,
                    .sort_text = try an.a.print("{s}{s}", .{ if (local) "0" else "1", label }),
                    .text_edit = c.edit(label),
                });
            }
        };
    }

    /// Top-level layers of `kind` that an instance can build on.
    /// For `@variants(|`: this file's instances of the layer below that no
    /// `@variants` lists yet.
    fn variants(c: *Completer) (Allocator.Error || Io.Writer.Error)!void {
        const an = c.f.an;
        const base = for (an.items.items) |n| {
            if (n.what == .layer and n.name.start > c.pos) break n;
        } else return;
        for (an.items.items) |n| if (n.what == .layer and an.baseOf(n) == base) {
            if (n.variant_of != null and !(n.variant_of == base and spanAt(base.variants, c.start))) continue;
            try c.component(null, n);
        };
    }

    /// For `@with-variant(|` in block `b`: the members of the variant family
    /// of the nested instance the next override block in `b` stands for.
    fn family(c: *Completer, b: *Node) (Allocator.Error || Io.Writer.Error)!void {
        const an = c.f.an;
        const o = for (b.children.items) |o| {
            if (o.what == .override and o.name.start > c.pos) break o;
        } else return;
        const decl = an.overridden(o, 0) orelse return;
        const root = familyRoot(an.baseOf(decl) orelse return);
        for (try an.visible()) |vis| if (vis.n.what == .layer and familyRoot(vis.n) == root) try c.component(vis.alias, vis.n);
    }

    fn component(c: *Completer, alias: ?[]const u8, n: *Node) (Allocator.Error || Io.Writer.Error)!void {
        const an = c.f.an;
        const name = if (alias) |al| try an.a.print("{s}.{s}", .{ al, an.slice(n.name) }) else an.slice(n.name);
        var aw: Io.Writer.Allocating = .init(an.a);
        try c.f.hoverLayer(&aw.writer, n);
        try c.add(.{
            .label = name,
            .kind = item_kind.class,
            .detail = if (n.variant_of != null) "variant" else "component",
            .documentation = .{ .value = aw.written() },
            .text_edit = c.edit(name),
        });
    }

    fn components(c: *Completer, kind: Kind, self_name: []const u8) (Allocator.Error || Io.Writer.Error)!void {
        const an = c.f.an;
        for (try an.visible()) |vis| if (vis.n.what == .layer and vis.n.kind == kind) {
            const n = vis.n;
            const name = if (vis.alias) |al| try an.a.print("{s}.{s}", .{ al, an.slice(n.name) }) else an.slice(n.name);
            if (vis.alias == null and std.mem.eql(u8, name, self_name) and an.fileOf(n.name.start) == an) continue;
            var aw: Io.Writer.Allocating = .init(an.a);
            try c.f.hoverLayer(&aw.writer, n);
            try c.add(.{
                .label = name,
                .kind = item_kind.class,
                .detail = if (n.exported) "exported component" else "component",
                .documentation = .{ .value = aw.written() },
                .sort_text = try an.a.print("{s}{s}", .{ if (n.exported) "0" else "1", name }),
                .text_edit = c.edit(name),
            });
        };
    }
};

// ---- server ------------------------------------------------------------

pub const Server = struct {
    gpa: Allocator,
    /// Reads the files open designs import; see `Features.io`.
    io: ?Io = null,
    /// Open documents by URI, both owned.
    docs: std.StringHashMapUnmanaged([]u8) = .empty,
    shut_down: bool = false,

    pub fn deinit(s: *Server) void {
        var it = s.docs.iterator();
        while (it.next()) |e| {
            s.gpa.free(e.key_ptr.*);
            s.gpa.free(e.value_ptr.*);
        }
        s.docs.deinit(s.gpa);
    }

    /// Answers messages from `r` on `w` until `exit` or the end of input.
    /// Returns the exit code: 0 after a `shutdown` request, else 1.
    pub fn serve(s: *Server, r: *Io.Reader, w: *Io.Writer) !u8 {
        while (true) {
            var len: ?usize = null;
            while (true) {
                const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
                    error.EndOfStream => return if (s.shut_down) 0 else 1,
                    else => return err,
                };
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len == 0) break;
                const field = "content-length:";
                if (trimmed.len > field.len and std.ascii.eqlIgnoreCase(trimmed[0..field.len], field))
                    len = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed[field.len..], " \t"), 10) catch null;
            }
            const body = try r.readAllocAll(s.gpa, len orelse continue);
            defer s.gpa.free(body);
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            if (try s.handle(arena.allocator(), body, w)) return if (s.shut_down) 0 else 1;
        }
    }

    fn send(s: *Server, w: *Io.Writer, msg: anytype) !void {
        var aw: Io.Writer.Allocating = .init(s.gpa);
        defer aw.deinit();
        try json.Stringify.value(msg, .{ .emit_null_optional_fields = false }, &aw.writer);
        try w.print("Content-Length: {d}\r\n\r\n", .{aw.written().len});
        try w.writeAll(aw.written());
        try w.flush();
    }

    fn reply(s: *Server, w: *Io.Writer, id: json.Value, result: anytype) !void {
        try s.send(w, .{ .jsonrpc = "2.0", .id = id, .result = result });
    }

    /// Handles one message; true on `exit`.
    fn handle(s: *Server, a: Allocator, body: []const u8, w: *Io.Writer) !bool {
        const msg = json.parseFromSliceLeaky(json.Value, a, body, .{}) catch {
            try s.send(w, .{ .jsonrpc = "2.0", .id = json_null, .@"error" = .{ .code = -32700, .message = "Parse error" } });
            return false;
        };
        const method = str(get(msg, "method")) orelse return false; // a response to us
        const id = get(msg, "id");
        const params = get(msg, "params") orelse json_null;

        if (matches(method, "exit")) return true;
        if (matches(method, "initialize")) {
            try s.reply(w, id.?, .{
                .capabilities = .{
                    .positionEncoding = "utf-16",
                    .textDocumentSync = .{ .openClose = true, .change = 1 },
                    .completionProvider = .{ .triggerCharacters = &[_][]const u8{ ".", ":", " " } },
                    .hoverProvider = true,
                    .definitionProvider = true,
                    .referencesProvider = true,
                    .documentSymbolProvider = true,
                    .colorProvider = true,
                },
                .serverInfo = .{ .name = "kannwas-lsp", .version = "0.1.0" },
            });
            return false;
        }
        if (matches(method, "shutdown")) {
            s.shut_down = true;
            try s.reply(w, id.?, json_null);
            return false;
        }

        const doc = get(params, "textDocument");
        const uri = str(get(doc orelse json_null, "uri")) orelse "";
        if (matches(method, "textDocument/didOpen") or matches(method, "textDocument/didChange")) {
            const text = if (matches(method, "textDocument/didOpen"))
                str(get(doc.?, "text"))
            else blk: {
                const changes = get(params, "contentChanges") orelse break :blk null;
                if (changes != .array or changes.array.items.len == 0) break :blk null;
                break :blk str(get(changes.array.items[changes.array.items.len - 1], "text"));
            };
            try s.store(uri, text orelse return false);
            try s.publish(a, w, uri);
            return false;
        }
        if (matches(method, "textDocument/didClose")) {
            if (s.docs.fetchRemove(uri)) |kv| {
                s.gpa.free(kv.key);
                s.gpa.free(kv.value);
            }
            try s.send(w, .{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{ .uri = uri, .diagnostics = &[_]Diagnostic{} } });
            return false;
        }
        const req_id = id orelse return false; // other notifications

        const text = s.docs.get(uri) orelse {
            try s.reply(w, req_id, json_null);
            return false;
        };
        const an = try s.analyze(a, uri, text);
        const f: Features = .{ .an = an, .uri = uri };
        const pos: u32 = if (get(params, "position")) |p| an.offset(.{
            .line = @intCast(@max(0, int(get(p, "line")) orelse 0)),
            .character = @intCast(@max(0, int(get(p, "character")) orelse 0)),
        }) else 0;

        if (matches(method, "textDocument/completion")) {
            const ctx = get(params, "context") orelse json_null;
            const triggered_by_space = if (str(get(ctx, "triggerCharacter"))) |ch| matches(ch, " ") else false;
            try s.reply(w, req_id, .{ .isIncomplete = false, .items = try f.complete(pos, triggered_by_space) });
        } else if (matches(method, "textDocument/hover")) {
            if (try f.hover(pos)) |md| {
                try s.reply(w, req_id, .{ .contents = Markup{ .value = md } });
            } else try s.reply(w, req_id, json_null);
        } else if (matches(method, "textDocument/definition")) {
            if (f.definition(pos)) |loc| try s.reply(w, req_id, loc) else try s.reply(w, req_id, json_null);
        } else if (matches(method, "textDocument/references")) {
            const ctx = get(params, "context") orelse json_null;
            const include = if (get(ctx, "includeDeclaration")) |v| v == .bool and v.bool else false;
            try s.reply(w, req_id, try f.references(pos, include));
        } else if (matches(method, "textDocument/documentSymbol")) {
            try s.reply(w, req_id, try f.symbols());
        } else if (matches(method, "textDocument/documentColor")) {
            try s.reply(w, req_id, try f.colors());
        } else if (matches(method, "textDocument/colorPresentation")) {
            const c = get(params, "color") orelse json_null;
            const color: Color = .{
                .r = channel(get(c, "red")),
                .g = channel(get(c, "green")),
                .b = channel(get(c, "blue")),
                .a = channel(get(c, "alpha")),
            };
            var buf: [9]u8 = undefined;
            try s.reply(w, req_id, &[_]struct { label: []const u8 }{.{ .label = hex(&buf, color) }});
        } else {
            try s.send(w, .{ .jsonrpc = "2.0", .id = req_id, .@"error" = .{ .code = -32601, .message = "Method not found" } });
        }
        return false;
    }

    /// Analyzes the document at `uri` with the files it imports: open
    /// documents as they are in the editor, others from disk.
    fn analyze(s: *Server, a: Allocator, uri: []const u8, text: []const u8) Allocator.Error!*Analysis {
        const plain = struct {
            fn get(al: Allocator, t: []const u8) Allocator.Error!*Analysis {
                const an = try al.create(Analysis);
                an.* = try .init(al, t);
                return an;
            }
        };
        const io = s.io orelse return plain.get(a, text);
        const path = try filePath(a, uri) orelse return plain.get(a, text);
        const reader = try a.create(Reader);
        reader.* = .{ .server = s, .io = io, .dir = Io.Dir.path.dirname(path) orelse ".", .dir_uri = uri[0..(std.mem.findScalarLast(u8, uri, '/') orelse 0)] };
        const w = try a.create(World);
        w.* = .{ .dir_uri = reader.dir_uri, .read = .{ .ctx = reader, .name = Io.Dir.path.basename(path), .readFn = Reader.read } };
        return Analysis.initWith(a, text, w);
    }

    const Reader = struct {
        server: *Server,
        io: Io,
        dir: []const u8,
        dir_uri: []const u8,

        fn read(ctx: *const anyopaque, a: Allocator, rel: []const u8) (error{FileNotFound} || Allocator.Error)![]const u8 {
            const r: *const Reader = @ptrCast(@alignCast(ctx));
            if (r.server.docs.get(try fileUri(a, r.dir_uri, rel))) |open| return open;
            const full = try Io.Dir.path.join(a, &.{ r.dir, rel });
            return Io.Dir.cwd().readFileAlloc(r.io, full, a, .limited(storage.max_file_bytes)) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.FileNotFound,
            };
        }
    };

    fn store(s: *Server, uri: []const u8, text: []const u8) Allocator.Error!void {
        const copy = try s.gpa.dupe(u8, text);
        errdefer s.gpa.free(copy);
        const gop = try s.docs.getOrPut(s.gpa, uri);
        if (gop.found_existing) {
            s.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = s.gpa.dupe(u8, uri) catch |err| {
                s.docs.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = copy;
    }

    fn publish(s: *Server, a: Allocator, w: *Io.Writer, uri: []const u8) !void {
        const an = try s.analyze(a, uri, s.docs.get(uri).?);
        const f: Features = .{ .an = an, .uri = uri, .io = s.io };
        try s.send(w, .{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{ .uri = uri, .diagnostics = try f.diagnostics(s.gpa) } });
    }
};

/// JSON `null`. `json.Value.null` alone is the tag, which stringifies as "null".
const json_null: json.Value = .null;

fn matches(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn get(v: json.Value, name: []const u8) ?json.Value {
    return if (v == .object) v.object.get(name) else null;
}

fn str(v: ?json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: ?json.Value) ?i64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

/// A 0–1 color channel from JSON as a byte.
fn channel(v: ?json.Value) u8 {
    const x = v orelse return 255;
    const f: f64 = switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => 1,
    };
    return @intFromFloat(@round(std.math.clamp(f, 0, 1) * 255));
}

// ---- tests -------------------------------------------------------------

const testing = std.testing;

const sample =
    \\kannwas 2
    \\colors = tokens {ink: #1F1B16, coral: #FF6B4A80, accent: coral}
    \\sizes = tokens {pill: 32}
    \\
    \\// A pill button.
    \\export button = frame {
    \\  width: 220, height: 64, fill: colors.accent
    \\  label = text {contents: "→ 🎨", fill: colors.ink}
    \\}
    \\
    \\dot = ellipse {width: 10, height: 10}
    \\
    \\ok = frame : button {
    \\  label {fill: colors.coral}
    \\}
    \\
;

/// Completion labels at the `|` in `text`.
fn labelsAt(a: Allocator, text: []const u8) ![]const []const u8 {
    return labelsAfter(a, text, false);
}

/// Like `labelsAt`, with `space` set as when a typed space triggers it;
/// sorted the way editors sort them.
fn labelsAfter(a: Allocator, text: []const u8, space: bool) ![]const []const u8 {
    const items = try itemsAt(a, text, space);
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |it, *o| o.* = it.label;
    return out;
}

/// The completion items at the `|` in `text`, sorted the way editors sort them.
fn itemsAt(a: Allocator, text: []const u8, space: bool) ![]CompletionItem {
    const at = try featuresAt(a, text);
    const items = try at.f.complete(at.pos, space);
    std.mem.sort(CompletionItem, items, {}, struct {
        fn less(_: void, x: CompletionItem, y: CompletionItem) bool {
            return std.mem.order(u8, x.sort_text orelse x.label, y.sort_text orelse y.label) == .lt;
        }
    }.less);
    return items;
}

fn itemNamed(items: []const CompletionItem, label: []const u8) ?CompletionItem {
    for (items) |it| if (std.mem.eql(u8, it.label, label)) return it;
    return null;
}

/// Features over `text` without its `|`, and the byte offset of the `|`.
fn featuresAt(a: Allocator, text: []const u8) !struct { f: Features, pos: u32 } {
    const i = std.mem.findScalar(u8, text, '|').?;
    return .{ .f = try features(a, try std.mem.concat(a, u8, &.{ text[0..i], text[i + 1 ..] })), .pos = @intCast(i) };
}

fn features(a: Allocator, text: []const u8) !Features {
    const an = try a.create(Analysis);
    an.* = try .init(a, text);
    return .{ .an = an, .uri = "file:///t.kw" };
}

/// The hover at the start of the first `needle` in `text`, plus `skip` bytes.
fn hoverOn(a: Allocator, text: []const u8, needle: []const u8, skip: u32) !?[]const u8 {
    const f = try features(a, text);
    return f.hover(@as(u32, @intCast(std.mem.find(u8, text, needle).?)) + skip);
}

fn expectStart(prefix: []const u8, s: []const u8) !void {
    if (!std.mem.startsWith(u8, s, prefix)) {
        std.debug.print("expected to start with:\n{s}\ngot:\n{s}\n", .{ prefix, s });
        return error.TestExpectedStart;
    }
}

fn expectEnd(suffix: []const u8, s: []const u8) !void {
    if (!std.mem.endsWith(u8, s, suffix)) {
        std.debug.print("expected to end with:\n{s}\ngot:\n{s}\n", .{ suffix, s });
        return error.TestExpectedEnd;
    }
}

fn expectHas(part: []const u8, s: []const u8) !void {
    if (std.mem.find(u8, s, part) == null) {
        std.debug.print("expected to contain:\n{s}\ngot:\n{s}\n", .{ part, s });
        return error.TestExpectedPart;
    }
}

/// The lines of `locs`, in order, each checked to cover `name`.
fn expectLocations(f: Features, name: []const u8, lines: []const u32, locs: []const Location) !void {
    try testing.expectEqual(lines.len, locs.len);
    for (lines, locs) |l, loc| {
        try testing.expectEqualStrings(f.uri, loc.uri);
        try testing.expectEqual(l, loc.range.start.line);
        try testing.expectEqualStrings(name, f.an.slice(.{ .start = f.an.offset(loc.range.start), .end = f.an.offset(loc.range.end) }));
    }
}

fn expectLabels(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn has(labels: []const []const u8, want: []const u8) bool {
    for (labels) |l| if (std.mem.eql(u8, l, want)) return true;
    return false;
}

fn insertAt(a: Allocator, after: []const u8, insert: []const u8) ![]const u8 {
    return insertIn(a, sample, after, insert);
}

/// `text` with `insert` after the first `after`.
fn insertIn(a: Allocator, text: []const u8, after: []const u8, insert: []const u8) ![]const u8 {
    const i = std.mem.find(u8, text, after).? + after.len;
    return std.mem.concat(a, u8, &.{ text[0..i], insert, text[i..] });
}

test "completion offers what fits where the cursor is in half-typed text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A color property takes color tokens, aliases included, but no numbers.
    var l = try labelsAt(a, try insertAt(a, "dot = ellipse {", "\n  stroke: |\n"));
    try testing.expect(has(l, "colors.accent") and has(l, "colors.ink") and has(l, "none"));
    try testing.expect(!has(l, "sizes.pill"));
    // A number property takes number tokens only.
    l = try labelsAt(a, try insertAt(a, "dot = ellipse {", "\n  stroke-width: s|\n"));
    try expectLabels(&.{"sizes.pill"}, l);
    // A new key in an ellipse: ellipse keys it does not set yet.
    l = try labelsAt(a, try insertAt(a, "dot = ellipse {", "\n  |\n"));
    try testing.expect(has(l, "fill") and !has(l, "width") and !has(l, "contents") and !has(l, "corner-radius"));
    // An instance body offers the component's children to override, and an
    // override block offers the keys of that child's kind.
    l = try labelsAt(a, try insertAt(a, "ok = frame : button {", "\n  |"));
    try testing.expect(!has(l, "label")); // already overridden
    l = try labelsAt(a, try insertAt(a, "label {fill: colors.coral", ", |"));
    try testing.expect(has(l, "contents") and has(l, "font-size") and !has(l, "fill"));
    // After `frame :` only frame components, without the one being declared.
    l = try labelsAt(a, sample ++ "pill = frame : |");
    try expectLabels(&.{ "button", "ok" }, l);
    // A typed space asks again right after `:` or `=`, and nowhere else.
    l = try labelsAfter(a, sample ++ "pill = frame : |", true);
    try expectLabels(&.{ "button", "ok" }, l);
    l = try labelsAfter(a, try insertAt(a, "dot = ellipse {width: 10,", " |"), true);
    try testing.expectEqual(0, l.len);
    // After `colors.` only its tokens; before a group, `none` comes last.
    l = try labelsAt(a, try insertAt(a, "dot = ellipse {", "\n  fill: colors.|\n"));
    try expectLabels(&.{ "colors.accent", "colors.coral", "colors.ink" }, l);
    l = try labelsAt(a, try insertAt(a, "dot = ellipse {", "\n  fill: |\n"));
    try testing.expectEqualStrings("none", l[l.len - 1]);
    // Nothing inside strings and comments.
    l = try labelsAt(a, try insertAt(a, "// A pill", " |"));
    try testing.expectEqual(0, l.len);
}

test "document colors resolve aliases through their token group" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var an: Analysis = try .init(arena.allocator(), sample);
    const colors = try (Features{ .an = &an, .uri = "" }).colors();
    // ink, coral, the alias accent, then fill: colors.accent, colors.ink, colors.coral.
    try testing.expectEqual(6, colors.len);
    const accent = colors[2];
    try testing.expectEqual(1, accent.range.start.line);
    try testing.expectEqualStrings("coral", an.slice(.{ .start = an.offset(accent.range.start), .end = an.offset(accent.range.end) }));
    try testing.expectApproxEqAbs(@as(f32, 0x80) / 255, accent.color.alpha, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0x6B) / 255, colors[3].color.green, 1e-6);
}

test "positions count UTF-16 code units" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var an: Analysis = try .init(arena.allocator(), sample);
    // `fill` after "→ 🎨": → is one unit, the emoji two.
    const fill = std.mem.find(u8, sample, "\", fill").? + 3;
    const p = an.position(fill);
    try testing.expectEqual(7, p.line);
    try testing.expectEqual(34, p.character);
    try testing.expectEqual(fill, an.offset(p));
}

test "a session over stdio: diagnostics, hover with a swatch, definition, exit" {
    const gpa = testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    const broken = try std.mem.replaceOwned(u8, gpa, sample, "colors.ink}", "colors.inc}");
    defer gpa.free(broken);
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try json.Stringify.value(broken, .{}, &text.writer);
    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}
        ,
        try gpa.print(
            \\{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"file:///a.kw","languageId":"kannwas","version":1,"text":{s}}}}}}}
        , .{text.written()}),
        // On `accent` in `fill: colors.accent`.
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///a.kw"},"position":{"line":6,"character":42}}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/definition","params":{"textDocument":{"uri":"file:///a.kw"},"position":{"line":6,"character":42}}}
        ,
        \\{"jsonrpc":"2.0","id":4,"method":"shutdown"}
        ,
        \\{"jsonrpc":"2.0","method":"exit"}
        ,
    };
    defer gpa.free(messages[1]);
    for (messages) |m| try input.print(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ m.len, m });

    var r: Io.Reader = .fixed(input.items);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var server: Server = .{ .gpa = gpa };
    defer server.deinit();
    try testing.expectEqual(0, try server.serve(&r, &out.writer));

    var replies: Io.Reader = .fixed(out.written());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var got: [5]json.Value = undefined;
    for (&got) |*g| {
        const header = try replies.takeDelimiterInclusive('\n');
        const len = try std.fmt.parseInt(usize, std.mem.trim(u8, header["Content-Length:".len..], " \r\n"), 10);
        _ = try replies.takeDelimiterInclusive('\n');
        g.* = try json.parseFromSliceLeaky(json.Value, arena.allocator(), try replies.take(len), .{});
    }
    try testing.expectEqual(0, replies.bufferedLen());

    try testing.expect(get(get(get(got[0], "result").?, "capabilities").?, "colorProvider").?.bool);
    const diags = get(get(got[1], "params").?, "diagnostics").?.array.items;
    try testing.expectEqual(1, diags.len);
    try testing.expectEqualStrings("No token `inc` in `colors`", get(diags[0], "message").?.string);
    const start = get(get(diags[0], "range").?, "start").?;
    try testing.expectEqual(7, get(start, "line").?.integer);
    try testing.expectEqual(47, get(start, "character").?.integer);

    const md = get(get(get(got[2], "result").?, "contents").?, "value").?.string;
    try testing.expect(std.mem.find(u8, md, "`colors.accent` → `colors.coral` → ![#FF6B4A80](data:image/png;base64,iVBORw0KGgo") != null);
    const def = get(get(get(got[3], "result").?, "range").?, "start").?;
    try testing.expectEqual(1, get(def, "line").?.integer);
    try testing.expectEqual(49, get(def, "character").?.integer);
    try testing.expect(get(got[4], "result").? == .null);
}

test "find references and definition follow tokens, groups, components and overrides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try features(arena.allocator(), sample);
    const on = struct {
        fn on(needle: []const u8) u32 {
            return @intCast(std.mem.find(u8, sample, needle).?);
        }
    }.on;

    // `coral` is declared, aliased by `accent`, and used by the override.
    try expectLocations(f, "coral", &.{ 1, 1, 13 }, try f.references(on("coral:"), true));
    try expectLocations(f, "coral", &.{ 1, 13 }, try f.references(on("coral:"), false));
    // From a use, the same set: on `coral` in `colors.coral`.
    try expectLocations(f, "coral", &.{ 1, 1, 13 }, try f.references(on("colors.coral") + 8, true));
    // The group from the group half of a dotted reference.
    try expectLocations(f, "colors", &.{ 1, 6, 7, 13 }, try f.references(on("colors.coral"), true));
    // A component from the instance that builds on it.
    try expectLocations(f, "button", &.{ 5, 12 }, try f.references(on(": button") + 2, true));
    // A child layer from the override block that stands for it.
    try expectLocations(f, "label", &.{ 7, 13 }, try f.references(on("label {fill"), true));
    try expectLocations(f, "label", &.{13}, try f.references(on("label = text"), false));

    // Keywords, colors, properties and blank space have no references.
    try testing.expectEqual(0, (try f.references(on("frame {"), true)).len);
    try testing.expectEqual(0, (try f.references(on("#1F1B16"), true)).len);
    try testing.expectEqual(0, (try f.references(on("width: 220"), true)).len);
    try testing.expectEqual(0, (try f.references(on("\n\ndot"), true)).len);

    // Definitions jump from an override to the child it overrides, and from
    // an alias to the token in its own group.
    const label = f.definition(on("label {fill")).?;
    try testing.expectEqual(7, label.range.start.line);
    try testing.expectEqual(2, label.range.start.character);
    const coral = f.definition(on("accent: coral") + 8).?;
    try testing.expectEqual(1, coral.range.start.line);
    try testing.expectEqual(on("coral:") - on("colors ="), coral.range.start.character);
    try testing.expect(f.definition(on("frame {")) == null);
    try testing.expect(f.definition(on("\n\ndot")) == null);

    // A reference to a token that does not exist has no definition either.
    const g = try features(arena.allocator(), "kannwas 2\nc = tokens {a: #000000}\nx = frame {fill: c.b}\n");
    try testing.expect(g.definition(@intCast(std.mem.find(u8, g.an.text, "c.b").? + 2)) == null);
    try testing.expectEqual(0, (try g.references(@intCast(std.mem.find(u8, g.an.text, "c.b").? + 2), true)).len);
}

test "the outline nests tokens under groups and children under layers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\kannwas 2
        \\artboard {width: 100, height: 80}
        \\colors = tokens {ink: #111111, empty:}
        \\card = frame {
        \\  title = text {contents: "Hi"}
        \\}
        \\pill = frame : card {
        \\  title {contents: "Yo"}
        \\}
        \\open = frame {
        \\  width: 1
    ;
    const f = try features(arena.allocator(), text);
    const s = try f.symbols();
    try testing.expectEqual(5, s.len);

    try testing.expectEqualStrings("artboard", s[0].name);
    try testing.expectEqual(19, s[0].kind);
    try testing.expect(s[0].detail == null);

    try testing.expectEqualStrings("colors", s[1].name);
    try testing.expectEqual(3, s[1].kind);
    try testing.expectEqualStrings("tokens", s[1].detail.?);
    try testing.expectEqual(2, s[1].children.len);
    const ink = s[1].children[0];
    try testing.expectEqualStrings("ink", ink.name);
    try testing.expectEqual(14, ink.kind);
    try testing.expectEqualStrings("#111111", ink.detail.?);
    // The range runs over the value; the selection is the name.
    try testing.expectEqual(Range{ .start = .{ .line = 2, .character = 17 }, .end = .{ .line = 2, .character = 29 } }, ink.range);
    try testing.expectEqual(Range{ .start = .{ .line = 2, .character = 17 }, .end = .{ .line = 2, .character = 20 } }, ink.selection_range);
    // A token without a value covers its name alone.
    const empty = s[1].children[1];
    try testing.expect(empty.detail == null);
    try testing.expectEqual(Range{ .start = .{ .line = 2, .character = 31 }, .end = .{ .line = 2, .character = 36 } }, empty.range);

    // A component spans its braces, and its children are objects.
    try testing.expectEqualStrings("card", s[2].name);
    try testing.expectEqual(5, s[2].kind);
    try testing.expectEqualStrings("frame", s[2].detail.?);
    try testing.expectEqual(Range{ .start = .{ .line = 3, .character = 0 }, .end = .{ .line = 5, .character = 1 } }, s[2].range);
    try testing.expectEqual(1, s[2].children.len);
    try testing.expectEqualStrings("title", s[2].children[0].name);
    try testing.expectEqual(19, s[2].children[0].kind);
    try testing.expectEqualStrings("text", s[2].children[0].detail.?);

    // An instance names its component, and its overrides are properties.
    try testing.expectEqualStrings("frame : card", s[3].detail.?);
    try testing.expectEqual(1, s[3].children.len);
    try testing.expectEqual(7, s[3].children[0].kind);
    try testing.expect(s[3].children[0].detail == null);

    // A block that is still open runs to the end of the text.
    try testing.expectEqualStrings("open", s[4].name);
    try testing.expectEqual(Position{ .line = 10, .character = 10 }, s[4].range.end);
}

test "pages hold their artboard and layers, which share one namespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\kannwas 2
        \\colors = tokens {ink: #111111}
        \\dark = mode {colors.ink: #EEEEEE}
        \\artboard {mode: "dark"}
        \\page "Sign in" {
        \\  artboard {width: 100, height: 80}
        \\  export button = frame {fill: colors.ink}
        \\}
        \\page "Dialog" {
        \\  ok = frame : button {}
        \\}
        \\page "Empty" {}
        \\
    ;
    const f = try features(a, text);
    const s = try f.symbols();
    // Pages stand in place of what they hold, in file order.
    try testing.expectEqual(6, s.len);
    try testing.expectEqualStrings("colors", s[0].name);
    try testing.expectEqualStrings("tokens", s[0].detail.?);
    try testing.expectEqualStrings("dark", s[1].name);
    try testing.expectEqualStrings("mode", s[1].detail.?);
    try testing.expectEqualStrings("artboard", s[2].name);
    try testing.expectEqualStrings("Sign in", s[3].name);
    try testing.expectEqual(2, s[3].kind);
    try testing.expectEqual(Range{ .start = .{ .line = 4, .character = 0 }, .end = .{ .line = 7, .character = 1 } }, s[3].range);
    try testing.expectEqual(Range{ .start = .{ .line = 4, .character = 5 }, .end = .{ .line = 4, .character = 14 } }, s[3].selection_range);
    try testing.expectEqual(2, s[3].children.len);
    try testing.expectEqualStrings("artboard", s[3].children[0].name);
    try testing.expectEqualStrings("button", s[3].children[1].name);
    // A page's layers are top-level layers: components, not children.
    try testing.expectEqual(5, s[3].children[1].kind);
    try testing.expectEqualStrings("Dialog", s[4].name);
    try testing.expectEqualStrings("frame : button", s[4].children[0].detail.?);
    try testing.expectEqualStrings("Empty", s[5].name);
    try testing.expectEqual(0, s[5].children.len);

    // An instance names a component on another page, and the token it
    // uses is the file's.
    try expectLocations(f, "button", &.{6}, &.{f.definition(@intCast(std.mem.find(u8, text, ": button").? + 2)).?});
    try expectLocations(f, "ink", &.{1}, &.{f.definition(@intCast(std.mem.find(u8, text, "fill: colors.ink").? + 13)).?});
    // The editor's reader takes the file as it is.
    try testing.expectEqual(0, (try f.diagnostics(testing.allocator)).len);
    try testing.expectEqualStrings(keywordDoc("page").?, (try hoverOn(a, text, "page \"Dialog", 0)).?);

    // In a page: its artboard and layers, but no page inside it.
    try expectLabels(&.{ "artboard", "export" }, try labelsAt(a, try insertIn(a, text, "page \"Dialog\" {", "\n  |")));
    try testing.expectEqualStrings(
        "artboard {width: ${1:1280}, height: ${2:800}}",
        itemNamed(try itemsAt(a, try insertIn(a, text, "page \"Dialog\" {", "\n  |"), false), "artboard").?.text_edit.new_text,
    );
    // Between pages: another page, or the artboard with the file-wide mode.
    const top = try itemsAt(a, text ++ "|", false);
    try testing.expectEqual(3, top.len);
    try testing.expectEqualStrings("artboard {mode: \"${1:dark}\"}", itemNamed(top, "artboard").?.text_edit.new_text);
    try testing.expectEqualStrings("page \"${1:Page}\" {\n  artboard {width: ${2:1280}, height: ${3:800}}\n  $0\n}", itemNamed(top, "page").?.text_edit.new_text);
    // A page's artboard sets its canvas, not the mode; the top-level one
    // sets only the mode.
    const canvas = try labelsAt(a, try insertIn(a, text, "artboard {width: 100, height: 80", ", |"));
    try testing.expect(has(canvas, "background") and !has(canvas, "mode"));
    try expectLabels(&.{"mode"}, try labelsAt(a, "kannwas 2\nartboard {|}\npage \"A\" {}\n"));
    // Without pages, the artboard sets both, as before.
    const single = try labelsAt(a, "kannwas 2\nartboard {|}");
    try testing.expect(has(single, "background") and has(single, "mode"));
}

test "completion offers snippets for the artboard, new layers and overrides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // At the top level: the artboard and a page as snippets, and `export`.
    var items = try itemsAt(a, sample ++ "|", false);
    try testing.expectEqual(3, items.len);
    try testing.expectEqual(item_kind.snippet, itemNamed(items, "page").?.kind);
    const artboard = itemNamed(items, "artboard").?;
    try testing.expectEqual(item_kind.snippet, artboard.kind);
    try testing.expectEqual(2, artboard.insert_text_format.?);
    try testing.expectEqualStrings("artboard {width: ${1:1280}, height: ${2:800}}", artboard.text_edit.new_text);
    try testing.expectEqual(itemNamed(items, "export").?.kind, item_kind.keyword);
    // The edit replaces the word being typed.
    items = try itemsAt(a, sample ++ "art|", false);
    const edit = itemNamed(items, "artboard").?.text_edit;
    try testing.expectEqual(Range{ .start = .{ .line = 15, .character = 0 }, .end = .{ .line = 15, .character = 3 } }, edit.range);

    // After a top-level `=`: a token group or any layer kind, with docs.
    try expectLabels(&.{ "ellipse", "frame", "text", "tokens" }, try labelsAt(a, sample ++ "x = |"));
    items = try itemsAt(a, sample ++ "x = |", false);
    try testing.expectEqualStrings(keywordDoc("ellipse").?, itemNamed(items, "ellipse").?.documentation.?.value);
    // Inside a frame a child takes a layer kind, but not inside an ellipse
    // or an instance, which cannot hold new children.
    try expectLabels(&.{ "ellipse", "frame", "text" }, try labelsAt(a, try insertAt(a, "export button = frame {", "\n  icon = |\n")));
    try testing.expectEqual(0, (try labelsAt(a, try insertAt(a, "dot = ellipse {", "\n  child = |\n"))).len);
    try testing.expectEqual(0, (try labelsAt(a, try insertAt(a, "ok = frame : button {", "\n  extra = |\n"))).len);

    // A new instance offers its component's children as override snippets,
    // after the keys it can set.
    items = try itemsAt(a, sample ++ "no = frame : button {\n  |\n}\n", false);
    const label = itemNamed(items, "label").?;
    try testing.expectEqual(item_kind.field, label.kind);
    try testing.expectEqualStrings("override text label", label.detail.?);
    try testing.expectEqualStrings("label {$0}", label.text_edit.new_text);
    try testing.expectEqual(2, label.insert_text_format.?);
    try testing.expectEqualStrings("label", items[items.len - 1].label);
    try testing.expect(itemNamed(items, "corner-radius") != null);
    // An override still offers its own name while it is being typed.
    try testing.expect(has(try labelsAt(a, try insertAt(a, "ok = frame : button {\n  label", "|")), "label"));

    // An override block offers the children of the child it overrides,
    // found through the component.
    const nested =
        \\kannwas 2
        \\card = frame {
        \\  inner = frame {
        \\    deep = text {}
        \\  }
        \\}
        \\x = frame : card {
        \\  inner {
        \\    |
        \\  }
        \\}
    ;
    items = try itemsAt(a, nested, false);
    try testing.expectEqualStrings("override text deep", itemNamed(items, "deep").?.detail.?);
    try testing.expect(itemNamed(items, "corner-radius") != null and itemNamed(items, "contents") == null);
}

test "completion offers values, aliases and components with what they resolve to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Color tokens show their color as detail, aliases their chain as docs.
    var items = try itemsAt(a, try insertAt(a, "dot = ellipse {", "\n  stroke: |\n"), false);
    const accent = itemNamed(items, "colors.accent").?;
    try testing.expectEqual(item_kind.color, accent.kind);
    try testing.expectEqualStrings("#FF6B4A80", accent.detail.?);
    try testing.expectEqualStrings("colors.coral → #FF6B4A80", accent.documentation.?.value);
    try testing.expectEqualStrings("#1F1B16", itemNamed(items, "colors.ink").?.detail.?);
    // Number tokens are constants.
    items = try itemsAt(a, try insertAt(a, "dot = ellipse {", "\n  stroke-width: |\n"), false);
    try testing.expectEqual(item_kind.constant, itemNamed(items, "sizes.pill").?.kind);
    try testing.expectEqualStrings("32", itemNamed(items, "sizes.pill").?.detail.?);

    // Alignment and booleans offer their literals.
    items = try itemsAt(a, sample ++ "t = text {align: |}", false);
    try expectLabels(&.{ ".center", ".left", ".right" }, try labelsAt(a, sample ++ "t = text {align: |}"));
    try testing.expectEqual(item_kind.enum_member, items[0].kind);
    try testing.expectEqualStrings("Center text horizontally.", items[0].documentation.?.value);
    try expectLabels(&.{ "false", "true" }, try labelsAt(a, sample ++ "t = text {visible: |}"));
    // So do picture fits and wrap styles, with tokens of their kind.
    try expectLabels(&.{ ".contain", ".cover", ".stretch" }, try labelsAt(a, sample ++ "r = frame {image-fit: |}"));
    try expectLabels(&.{ "looks.wrap", ".auto", ".balance", ".pretty" }, try labelsAt(a, sample ++ "looks = tokens {fit: .cover, wrap: .pretty}\nt = text {text-wrap-style: |}"));
    try testing.expect(has(try labelsAt(a, sample ++ "looks = tokens {fit: .cover, wrap: .pretty}\nr = frame {image-fit: |}"), "looks.fit"));
    // A string property takes string tokens only, and there are none.
    try testing.expectEqual(0, (try labelsAt(a, sample ++ "t = text {contents: |}")).len);

    // In a group, its own tokens by bare name come first, never the one
    // being written, then every other group's tokens.
    try expectLabels(&.{ "accent", "coral", "ink", "sizes.pill" }, try labelsAt(a, try insertAt(a, "accent: coral", ", hover: |")));

    // Components document themselves with their hover.
    items = try itemsAt(a, sample ++ "pill = frame : |", false);
    const button = itemNamed(items, "button").?;
    try testing.expectEqualStrings("exported component", button.detail.?);
    try expectStart("`export` **button** · frame component", button.documentation.?.value);
    try testing.expectEqualStrings("component", itemNamed(items, "ok").?.detail.?);
    // Only components of the kind being declared.
    try expectLabels(&.{"dot"}, try labelsAt(a, sample ++ "pill = ellipse : |"));

    // Nothing for other versions, inside a color literal or an unclosed
    // string, or where a value already follows its key.
    try testing.expectEqual(0, (try labelsAt(a, "kannwas 1\nx = |")).len);
    try testing.expectEqual(0, (try labelsAt(a, try insertAt(a, "dot = ellipse {", "fill: #F|, "))).len);
    try testing.expectEqual(0, (try labelsAt(a, sample ++ "t = text {contents: \"ab|")).len);
    try testing.expectEqual(0, (try labelsAt(a, try insertAt(a, "dot = ellipse {width: 10", " |"))).len);
    // `name: |` for a property that does not exist offers nothing.
    try testing.expectEqual(0, (try labelsAt(a, sample ++ "t = text {bogus: |}")).len);
}

test "hovers explain token groups and keywords" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A group lists its tokens with what they resolve to.
    var md = (try hoverOn(a, sample, "colors =", 0)).?;
    try expectStart("**colors** · token group of 3\n\n- **ink** ![#1F1B16](data:image/png;base64,", md);
    try expectHas("`#1F1B16`\n- **coral** ![#FF6B4A80](", md);
    try expectEnd("`#FF6B4A80`", md);
    try testing.expectEqualStrings("**sizes** · token group of 1\n\n- **pill** `32`", (try hoverOn(a, sample, "sizes", 0)).?);
    // The same hover from a reference to the group.
    try testing.expectEqualStrings(md, (try hoverOn(a, sample, "colors.ink", 0)).?);

    // Comments above a group describe it; long groups are cut short.
    var many: Io.Writer.Allocating = .init(a);
    try many.writer.writeAll("kannwas 2\n// Many\n//   shades.\nmany = tokens {");
    for (0..45) |i| try many.writer.print("n{d}: {d}, ", .{ i, i });
    try many.writer.writeAll("bad: nowhere}\n");
    md = (try hoverOn(a, many.written(), "many", 0)).?;
    try expectStart("**many** · token group of 46\n\nMany shades.\n\n- **n0** `0`\n- **n1** `1`", md);
    try expectEnd("- **n39** `39`\n- … 6 more", md);
    try testing.expectEqualStrings(
        "**g** · token group of 2\n\n- **bad** unresolved\n- **empty** unresolved",
        (try hoverOn(a, "kannwas 2\ng = tokens {bad: nowhere, empty:}", "g =", 0)).?,
    );

    // Keywords explain themselves.
    try testing.expectEqualStrings(keywordDoc("frame").?, (try hoverOn(a, sample, "frame {", 0)).?);
    try testing.expectEqualStrings(keywordDoc("tokens").?, (try hoverOn(a, sample, "tokens", 2)).?);
    try testing.expectEqualStrings(keywordDoc("export").?, (try hoverOn(a, sample, "export", 0)).?);
    try testing.expectEqualStrings(keywordDoc("ellipse").?, (try hoverOn(a, sample, "ellipse", 0)).?);
    const words = "kannwas 2\nartboard {background: none}\nt = text {align: .center, visible: false}\nr = rectangle {}\n";
    try testing.expectEqualStrings(keywordDoc("artboard").?, (try hoverOn(a, words, "artboard", 0)).?);
    try expectStart("The canvas: `width`, `height`, `background` and the `mode`", keywordDoc("artboard").?);
    try testing.expectEqualStrings("No color.", (try hoverOn(a, words, "none", 0)).?);
    try testing.expectEqualStrings("Center text horizontally.", (try hoverOn(a, words, ".center", 3)).?);
    try testing.expectEqualStrings("Boolean false.", (try hoverOn(a, words, "false", 0)).?);
    try testing.expectEqualStrings("A text layer: `contents`, `font-family`, `font-size`, `font-weight` and `align`.", (try hoverOn(a, words, "text {", 0)).?);
    // A kind that is not a layer kind, and blank space, have no hover.
    try testing.expect(try hoverOn(a, words, "rectangle", 0) == null);
    try testing.expect(try hoverOn(a, words, "\nt =", 0) == null);
}

test "hovers explain properties, tokens, layers and colors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A property shows its type and doc, and what a reference resolves to.
    var md = (try hoverOn(a, sample, "fill: colors.accent", 0)).?;
    try expectStart("**fill**: color\n\nFill color; for text, the text color. `none` for no fill.\n\nResolves to ![#FF6B4A80](data:image/png;base64,", md);
    try testing.expectEqualStrings("**width**: number\n\nWidth of the layer, or of the artboard.", (try hoverOn(a, sample, "width: 220", 0)).?);
    try testing.expectEqualStrings(
        "**contents**: string\n\nThe text a text layer shows.\n\nResolves to `\"Hi\"`",
        (try hoverOn(a, "kannwas 2\ns = tokens {hi: \"Hi\"}\nt = text {contents: s.hi}", "contents", 0)).?,
    );
    try testing.expectEqualStrings("Unknown property `bogus`.", (try hoverOn(a, "kannwas 2\nx = frame {bogus: 1}", "bogus", 0)).?);

    // A token shows its alias chain, its comment and how often it is used.
    md = (try hoverOn(a, sample, "accent:", 0)).?;
    try expectStart("**colors.accent** · color token\n\n`colors.accent` → `colors.coral` → ![#FF6B4A80](", md);
    try expectEnd("`#FF6B4A80`\n\nUsed 1 time.", md);
    try expectEnd("Used 2 times.", (try hoverOn(a, sample, "coral:", 0)).?);
    try testing.expectEqualStrings(
        "**s.size** · number token\n\n`s.size` → `32`\n\nThe base size.\n\nUsed 0 times.",
        (try hoverOn(a, "kannwas 2\ns = tokens {\n  // The base size.\n  size: 32\n}\n", "size:", 0)).?,
    );
    // A circular alias stops and says so.
    md = (try hoverOn(a, "kannwas 2\nloop = tokens {a: b, b: a}", "a:", 0)).?;
    try expectStart("**loop.a** · unresolved token\n\n`loop.a` → `loop.b` → `loop.a` → `loop.b`", md);
    try expectEnd("`loop.a` → … (circular)\n\nUsed 1 time.", md);

    // Components show their comment, size, fill, children and instances;
    // instances get size and fill from their component.
    md = (try hoverOn(a, sample, "button =", 0)).?;
    try expectStart("`export` **button** · frame component\n\nA pill button.\n\n220 × 64\n\nfill ![#FF6B4A80](", md);
    try expectEnd("`#FF6B4A80`\n\nChildren: `label`\n\n1 instance.", md);
    try testing.expectEqualStrings("**dot** · ellipse component\n\n10 × 10\n\n0 instances.", (try hoverOn(a, sample, "dot =", 0)).?);
    md = (try hoverOn(a, sample, "ok =", 0)).?;
    try expectStart("**ok** · frame component, an instance of `button`\n\n220 × 64\n\nfill ![#FF6B4A80](", md);
    try expectEnd("\n\nChildren: `label`\n\n0 instances.", md);
    // A child names its parent, here from the override that stands for it.
    md = (try hoverOn(a, sample, "label {fill", 0)).?;
    try expectStart("**label** · text in `button`\n\nfill ![#1F1B16](", md);

    // Color literals show their channels, and alpha when not opaque.
    md = (try hoverOn(a, sample, "#FF6B4A80", 0)).?;
    try expectStart("![#FF6B4A80](data:image/png;base64,iVBORw0KGgo", md);
    try expectEnd("`#FF6B4A80`\n\nrgb(255, 107, 74), alpha 0.50", md);
    try expectEnd("`#1F1B16`\n\nrgb(31, 27, 22)", (try hoverOn(a, sample, "#1F1B16", 0)).?);

    // A reference to nothing says why.
    try testing.expectEqualStrings("No component named `nobody`.", (try hoverOn(a, "kannwas 2\nx = frame : nobody {}", "nobody", 0)).?);
}

test "diagnostics take names from imported files, which the editor's reader then checks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    // Relative to the current directory, which a client never sends.
    const uri = "file://examples/dialog.kw";

    // The example: names from both imports, overrides into imported children.
    const dialog = try Io.Dir.cwd().readFileAlloc(io, "examples/dialog.kw", a, .unlimited);
    var an: Analysis = try .init(a, dialog);
    try testing.expectEqual(0, (try (Features{ .an = &an, .uri = uri, .io = io }).diagnostics(testing.allocator)).len);

    // The analysis can't see into imports, so the editor's reader names
    // what isn't there.
    const text =
        \\kannwas 2
        \\import "library/button.kw" as Button
        \\x = frame : Button.big {}
        \\y = frame {fill: shades.ink}
    ;
    an = try .init(a, text);
    var d = try (Features{ .an = &an, .uri = uri, .io = io }).diagnostics(testing.allocator);
    try testing.expectEqual(1, d.len);
    try testing.expectEqualStrings("No token group named `shades`", d[0].message);
    an = try .init(a, text[0 .. std.mem.find(u8, text, "\ny = ").? + 1]);
    d = try (Features{ .an = &an, .uri = uri, .io = io }).diagnostics(testing.allocator);
    try testing.expectEqual(1, d.len);
    try testing.expectEqualStrings("Unknown reference `Button.big`", d[0].message);
    try testing.expectEqual(2, d[0].range.start.line);
}

/// Files in memory by path, for a `World`.
const MemFiles = struct {
    files: []const [2][]const u8,

    fn read(ctx: *const anyopaque, a: Allocator, path: []const u8) (error{FileNotFound} || Allocator.Error)![]const u8 {
        const m: *const MemFiles = @ptrCast(@alignCast(ctx));
        for (m.files) |f| if (std.mem.eql(u8, f[0], path)) return a.dupe(u8, f[1]);
        return error.FileNotFound;
    }
};

test "names from imported files resolve: hovers, colors, definitions, completion and errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tokens =
        \\kannwas 2
        \\export colors = tokens {paper: #F5F1EA, ink: #1F1B16, accent: ink}
        \\// A bare name in a mode names a token of the group it changes.
        \\export dark = mode {colors.paper: ink}
        \\private = tokens {x: 1}
    ;
    const button =
        \\kannwas 2
        \\import "../tokens.kannwas"
        \\export button = frame {
        \\  fill: colors.accent
        \\  label = text {contents: "OK"}
        \\}
        \\export quiet = frame : button {fill: none}
        \\helper = frame {}
    ;
    // New files are .kw; tokens.kannwas is an older one, and a design may mix them.
    const mem: MemFiles = .{ .files = &.{ .{ "tokens.kannwas", tokens }, .{ "library/button.kw", button } } };
    const page =
        \\kannwas 2
        \\import "tokens.kannwas"
        \\import "library/button.kw" as Button
        \\ok = frame : Button.quiet {
        \\  label {contents: "Fine"}
        \\}
        \\x = frame {fill: colors.accent, stroke: colors.|}
    ;
    const i = std.mem.findScalar(u8, page, '|').?;
    const text = try std.mem.concat(a, u8, &.{ page[0..i], page[i + 1 ..] });
    var w: World = .{ .read = .{ .ctx = &mem, .name = "page.kw", .readFn = MemFiles.read }, .dir_uri = "file:///d" };
    const f: Features = .{ .an = try Analysis.initWith(a, text, &w), .uri = "file:///d/page.kw" };
    const at = struct {
        fn pos(t: []const u8, needle: []const u8) u32 {
            return @intCast(std.mem.find(u8, t, needle).?);
        }
    };

    // An alias of an imported group resolves in that group, through files.
    const accent = (try f.hover(at.pos(text, "colors.accent") + 8)).?;
    try expectHas("`colors.accent` → `colors.ink` → ![#1F1B16]", accent);
    const colors = try f.colors();
    try testing.expectEqual(1, colors.len);
    try testing.expectApproxEqAbs(@as(f32, 0x1F) / 255, colors[0].color.red, 1e-6);

    // Definitions open the file that declares the name; a path from
    // library/ up to tokens.kannwas is the folder's own file.
    var loc = f.definition(at.pos(text, "Button.quiet") + 8).?;
    try testing.expectEqualStrings("file:///d/library/button.kw", loc.uri);
    try testing.expectEqual(6, loc.range.start.line);
    loc = f.definition(at.pos(text, "label")).?;
    try testing.expectEqualStrings("file:///d/library/button.kw", loc.uri);
    try testing.expectEqual(4, loc.range.start.line);
    loc = f.definition(at.pos(text, "Button.quiet") + 2).?;
    try testing.expectEqualStrings("file:///d/library/button.kw", loc.uri);
    try expectHas("Exports `button`, `quiet`", (try f.hover(at.pos(text, "\"library") + 1)).?);
    const lib = w.files.items[2];
    try testing.expectEqualStrings("library/button.kw", lib.path);
    loc = (Features{ .an = lib, .uri = lib.uri }).definition(@intCast(lib.base + std.mem.find(u8, button, "colors.accent").? + 8)).?;
    try testing.expectEqualStrings("file:///d/tokens.kannwas", loc.uri);

    // Completion offers what the imports export, and nothing private.
    var labels: std.ArrayList([]const u8) = .empty;
    for (try f.complete(@intCast(i), false)) |item| try labels.append(a, item.label);
    try testing.expect(has(labels.items, "colors.paper"));
    try testing.expect(!has(labels.items, "private.x"));

    // Finished, the file is clean; names an import doesn't export are errors.
    var w2: World = .{ .read = w.read, .dir_uri = w.dir_uri };
    const done = try std.mem.concat(a, u8, &.{ page[0..i], "paper", page[i + 1 ..] });
    try testing.expectEqual(0, (try (Features{ .an = try Analysis.initWith(a, done, &w2), .uri = "file:///d/page.kw" }).diagnostics(testing.allocator)).len);
    const bad =
        \\kannwas 2
        \\import "tokens.kannwas"
        \\import "library/button.kw" as Button
        \\a = frame : Button.helper {}
        \\b = frame {fill: private.x}
        \\c = frame : button {}
    ;
    w = .{ .read = w.read, .dir_uri = w.dir_uri };
    const d = try (Features{ .an = try Analysis.initWith(a, bad, &w), .uri = "file:///d/page.kw" }).diagnostics(testing.allocator);
    try testing.expectEqual(3, d.len);
    try testing.expectEqualStrings("`Button` exports no component named `helper`", d[0].message);
    try testing.expectEqualStrings("No token group named `private`", d[1].message);
    try testing.expectEqualStrings("No component named `button`", d[2].message);

    // A token through an import's alias names its group and token.
    const aliased =
        \\kannwas 2
        \\import "tokens.kannwas" as T
        \\a = frame {fill: T.colors.ink}
        \\b = frame {fill: T.colors}
        \\c = frame {fill: T.sizes.x}
        \\d = frame {fill: T.colors.nope}
    ;
    w = .{ .read = w.read, .dir_uri = w.dir_uri };
    const af: Features = .{ .an = try Analysis.initWith(a, aliased, &w), .uri = "file:///d/page.kw" };
    const ad = try af.diagnostics(testing.allocator);
    try testing.expectEqual(3, ad.len);
    try testing.expectEqualStrings("Name a token after `T.colors`", ad[0].message);
    try testing.expectEqualStrings("`T` exports no token group named `sizes`", ad[1].message);
    try testing.expectEqualStrings("No token `nope` in `colors`", ad[2].message);
    try expectHas("![#1F1B16]", (try af.hover(at.pos(aliased, "T.colors.ink") + 10)).?);

    // The mode's bare `ink` is colors.ink, so the tokens file is clean too.
    const lib_tokens = w.files.items[1];
    const tf: Features = .{ .an = lib_tokens, .uri = lib_tokens.uri };
    try testing.expectEqual(0, (try tf.diagnostics(testing.allocator)).len);
    try expectHas("→ ![#1F1B16]", (try tf.hover(@intCast(lib_tokens.base + std.mem.find(u8, tokens, "paper: ink").?))).?);
}

test "diagnostics name unknown references, missing values and kinds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Without the header, that alone.
    var d = try (try features(a, "hello\nx = frame {}")).diagnostics(testing.allocator);
    try testing.expectEqual(1, d.len);
    try testing.expectEqualStrings("A design starts with the line `kannwas 2`.", d[0].message);
    try testing.expectEqual(Range{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 5 } }, d[0].range);

    // The sample is clean, down to what the editor's own reader checks.
    try testing.expectEqual(0, (try (try features(a, sample)).diagnostics(testing.allocator)).len);

    // Comment threads are neither layers nor properties, and the reader
    // checks what is in them.
    const threads =
        \\kannwas 2
        \\b = frame {
        \\  thread fill {
        \\    resolved-by: "mia", resolved-at: "2026-12-22T08:30:00Z"
        \\    comment {by: "mia", at: "2026-12-21T10:02:00Z", text: "Darker?"}
        \\  }
        \\  label = text {}
        \\}
        \\x = frame : b {
        \\  label {thread {comment {by: "mia", at: "2026-12-21T10:03:00Z", text: "Hi"}}}
        \\}
    ;
    try testing.expectEqual(0, (try (try features(a, threads)).diagnostics(testing.allocator)).len);
    try testing.expectEqualStrings(keywordDoc("thread").?, (try hoverOn(a, threads, "thread fill", 0)).?);
    const late = try std.mem.replaceOwned(u8, a, threads, "10:03:00Z", "10:03");
    d = try (try features(a, late)).diagnostics(testing.allocator);
    try testing.expectEqual(1, d.len);
    try testing.expectEqual(9, d[0].range.start.line);

    // Every problem the analysis sees, not just the first.
    const text =
        \\kannwas 2
        \\colors = tokens {ink: #000000}
        \\a = frame : nobody {}
        \\b = frame {fill: colors.}
        \\c = frame {fill: shades.ink}
        \\d = frame {fill: ink}
        \\e = frame {width:}
        \\f = rectangle {}
        \\g = ellipse : a {nope {}}
        \\h =
    ;
    d = try (try features(a, text)).diagnostics(testing.allocator);
    const want = [_]struct { line: u32, msg: []const u8 }{
        .{ .line = 2, .msg = "No component named `nobody`" },
        .{ .line = 3, .msg = "Name a token of `colors` after the dot" },
        .{ .line = 4, .msg = "No token group named `shades`" },
        .{ .line = 5, .msg = "`ink` is not a value; refer to a token as `group.ink`" },
        .{ .line = 8, .msg = "No child layer named `nope` to override here" },
        .{ .line = 6, .msg = "`width` needs a value" },
        .{ .line = 7, .msg = "`rectangle` is not a layer kind: use frame, ellipse or text" },
        .{ .line = 9, .msg = "`h =` needs a kind: frame, ellipse, text or tokens" },
    };
    try testing.expectEqual(want.len, d.len);
    for (want, d) |w, got| {
        try testing.expectEqualStrings(w.msg, got.message);
        try testing.expectEqual(w.line, got.range.start.line);
        try testing.expectEqual(1, got.severity);
    }
    // Ranges cover what is wrong.
    try testing.expectEqual(Range{ .start = .{ .line = 2, .character = 12 }, .end = .{ .line = 2, .character = 18 } }, d[0].range);
    try testing.expectEqual(Range{ .start = .{ .line = 7, .character = 4 }, .end = .{ .line = 7, .character = 13 } }, d[6].range);
    try testing.expectEqual(Range{ .start = .{ .line = 9, .character = 0 }, .end = .{ .line = 9, .character = 1 } }, d[7].range);
}

test "diagnostics fall back to the first error the editor's reader reports" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { src: []const u8, msg: []const u8, line: u32, start: u32, end: u32 }{
        .{ .src = "kannwas 2\nx = frame {5}\n", .msg = "kann-was can't read `5` here", .line = 1, .start = 11, .end = 12 },
        .{ .src = "kannwas 2\nx = frame {\n  @if(a)\n}\n", .msg = "kann-was can't keep `if` yet", .line = 2, .start = 3, .end = 5 },
        .{ .src = "kannwas 2\nt = tokens {\n  a: b,\n  b: c,\n  c: a\n}\n", .msg = "`a` refers to itself", .line = 2, .start = 2, .end = 3 },
        .{ .src = "kannwas 2\nc = tokens {ink: #111111}\nartboard {width: c.ink}\n", .msg = "`width` has the wrong kind of value", .line = 2, .start = 10, .end = 15 },
        .{ .src = "kannwas 2\nartboard {width: 10}\nartboard {width: 20}\n", .msg = "kann-was can't read `artboard` here", .line = 2, .start = 0, .end = 8 },
        // Pages: a layer outside them, a title or layer name used twice, a
        // page's own mode or tokens, and a second artboard in one page.
        .{ .src = "kannwas 2\nx = frame {}\npage \"A\" {}\n", .msg = "`x` belongs inside a page, since this design has pages", .line = 1, .start = 0, .end = 1 },
        .{ .src = "kannwas 2\npage \"A\" {}\npage \"A\" {}\n", .msg = "uses A for two things", .line = 2, .start = 6, .end = 7 },
        .{ .src = "kannwas 2\npage \"A\" {\n  x = frame {}\n}\npage \"B\" {\n  x = frame {}\n}\n", .msg = "kann-was can't read `x` here", .line = 5, .start = 2, .end = 3 },
        .{ .src = "kannwas 2\npage \"A\" {\n  artboard {mode: \"dark\"}\n}\n", .msg = "`mode` belongs to the whole design, outside the pages", .line = 2, .start = 12, .end = 16 },
        .{ .src = "kannwas 2\npage \"A\" {\n  t = tokens {a: 1}\n}\n", .msg = "`t` belongs to the whole design, outside the pages", .line = 2, .start = 2, .end = 3 },
        .{ .src = "kannwas 2\npage \"A\" {\n  artboard {width: 1}\n  artboard {width: 2}\n}\n", .msg = "kann-was can't read `artboard` here", .line = 3, .start = 2, .end = 10 },
        // Without a subject, the line from its first character.
        .{ .src = "kannwas 2\nx = text {\n  contents: \"\xff\"\n}\n", .msg = "kann-was can't read this line", .line = 2, .start = 2, .end = 15 },
    };
    for (cases) |c| {
        const d = try (try features(a, c.src)).diagnostics(testing.allocator);
        try testing.expectEqual(1, d.len);
        try testing.expectEqualStrings(c.msg, d[0].message);
        try testing.expectEqual(Range{ .start = .{ .line = c.line, .character = c.start }, .end = .{ .line = c.line, .character = c.end } }, d[0].range);
    }
}

/// Runs `messages` through a server, which reads imported files with `io`
/// when it has one, and returns its exit code and every message it sent,
/// parsed into `a`.
fn session(a: Allocator, io: ?Io, messages: []const []const u8) !struct { code: u8, out: []json.Value } {
    const gpa = testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    for (messages) |m| try input.print(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ m.len, m });
    var r: Io.Reader = .fixed(input.items);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var server: Server = .{ .gpa = gpa, .io = io };
    defer server.deinit();
    const code = try server.serve(&r, &out.writer);

    var replies: Io.Reader = .fixed(out.written());
    var got: std.ArrayList(json.Value) = .empty;
    while (replies.bufferedLen() > 0) {
        const header = try replies.takeDelimiterInclusive('\n');
        const len = try std.fmt.parseInt(usize, std.mem.trim(u8, header["Content-Length:".len..], " \r\n"), 10);
        _ = try replies.takeDelimiterInclusive('\n');
        try got.append(a, try json.parseFromSliceLeaky(json.Value, a, try a.dupe(u8, try replies.take(len)), .{}));
    }
    return .{ .code = code, .out = got.items };
}

test "a session over stdio: edits, completion, references, outline, colors and errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: Io.Writer.Allocating = .init(a);
    try json.Stringify.value(sample ++ "x = ellipse {stroke: }", .{}, &text.writer);
    const doc = "\"textDocument\":{\"uri\":\"file:///a.kw\"}";
    const res = try session(a, null, &.{
        // Opened broken, then fixed by a full-text change.
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///a.kw","text":"kannwas 2\nx = frame {fill: c.d}"}}}
        ,
        try a.print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{{{s},\"contentChanges\":[{{\"text\":\"x\"}},{{\"text\":{s}}}]}}}}", .{ doc, text.written() }),
        // After `stroke: ` on the last line, typed with a space.
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/completion\",\"params\":{{{s},\"position\":{{\"line\":15,\"character\":21}},\"context\":{{\"triggerKind\":2,\"triggerCharacter\":\" \"}}}}}}", .{doc}),
        // On `coral` in its declaration, with and without it.
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/references\",\"params\":{{{s},\"position\":{{\"line\":1,\"character\":35}},\"context\":{{\"includeDeclaration\":true}}}}}}", .{doc}),
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/references\",\"params\":{{{s},\"position\":{{\"line\":1,\"character\":35}}}}}}", .{doc}),
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/documentSymbol\",\"params\":{{{s}}}}}", .{doc}),
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/documentColor\",\"params\":{{{s}}}}}", .{doc}),
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"textDocument/colorPresentation\",\"params\":{{{s},\"color\":{{\"red\":1,\"green\":0.42,\"blue\":0,\"alpha\":0.5}}}}}}", .{doc}),
        // Hover and definition on blank space find nothing.
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"textDocument/hover\",\"params\":{{{s},\"position\":{{\"line\":3,\"character\":0}}}}}}", .{doc}),
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"textDocument/definition\",\"params\":{{{s},\"position\":{{\"line\":3,\"character\":0}}}}}}", .{doc}),
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"textDocument/rename\",\"params\":{{{s}}}}}", .{doc}),
        "{not json",
        // A notification it does not know, and a response to it, are ignored.
        \\{"jsonrpc":"2.0","method":"$/setTrace","params":{"value":"off"}}
        ,
        \\{"jsonrpc":"2.0","id":99,"result":null}
        ,
        \\{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///a.kw"}}}
        ,
        // A closed document answers null.
        try a.print("{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"textDocument/documentSymbol\",\"params\":{{{s}}}}}", .{doc}),
    });
    // The input ends without `shutdown`.
    try testing.expectEqual(1, res.code);
    const o = res.out;
    try testing.expectEqual(14, o.len);

    try testing.expectEqualStrings("No token group named `c`", get(get(get(o[0], "params").?, "diagnostics").?.array.items[0], "message").?.string);
    // The change keeps only its last full text, where `stroke` waits for a value.
    const changed = get(get(o[1], "params").?, "diagnostics").?.array.items;
    try testing.expectEqual(1, changed.len);
    try testing.expectEqualStrings("`stroke` needs a value", get(changed[0], "message").?.string);

    const items = get(get(o[2], "result").?, "items").?.array.items;
    try testing.expectEqual(4, items.len);
    // `none` comes first, sorted after the tokens.
    try testing.expectEqualStrings("none", get(items[0], "label").?.string);
    try testing.expectEqualStrings("9none", get(items[0], "sortText").?.string);
    const first = for (items) |it| {
        if (std.mem.eql(u8, get(it, "label").?.string, "colors.accent")) break it;
    } else return error.TestExpectedAccent;
    try testing.expectEqualStrings("colors.accent", get(first, "filterText").?.string);
    try testing.expectEqualStrings("colors.accent", get(get(first, "textEdit").?, "newText").?.string);
    try testing.expect(get(first, "insertTextFormat") == null);

    try testing.expectEqual(3, get(o[3], "result").?.array.items.len);
    const refs = get(o[4], "result").?.array.items;
    try testing.expectEqual(2, refs.len);
    try testing.expectEqualStrings("file:///a.kw", get(refs[0], "uri").?.string);
    try testing.expectEqual(57, get(get(get(refs[0], "range").?, "start").?, "character").?.integer);

    const symbols = get(o[5], "result").?.array.items;
    try testing.expectEqual(6, symbols.len);
    try testing.expectEqualStrings("button", get(symbols[2], "name").?.string);
    try testing.expectEqual(5, get(get(get(symbols[2], "selectionRange").?, "start").?, "line").?.integer);

    try testing.expectEqual(6, get(o[6], "result").?.array.items.len);
    try testing.expectEqualStrings("#FF6B0080", get(get(o[7], "result").?.array.items[0], "label").?.string);
    try testing.expect(get(o[8], "result").? == .null);
    try testing.expect(get(o[9], "result").? == .null);
    try testing.expectEqual(-32601, get(get(o[10], "error").?, "code").?.integer);
    try testing.expectEqual(9, get(o[10], "id").?.integer);
    try testing.expectEqual(-32700, get(get(o[11], "error").?, "code").?.integer);
    try testing.expect(get(o[11], "id").? == .null);
    // Closing clears the document's diagnostics.
    try testing.expectEqual(0, get(get(o[12], "params").?, "diagnostics").?.array.items.len);
    try testing.expectEqualStrings("file:///a.kw", get(get(o[12], "params").?, "uri").?.string);
    try testing.expect(get(o[13], "result").? == .null);
}

test "a session reads imports from disk, or from the editor while they're open, in folders with spaces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "my designs/sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "my designs/tokens.kw", .data = "kannwas 2\nexport colors = tokens {ink: #1F1B16}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "my designs/sub/my button.kw", .data = "kannwas 2\nexport chip = frame {}\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    // Clients send paths percent-encoded; the space is the only character
    // here that needs it.
    const dir = try a.print("file://{s}/my%20designs", .{root});

    // "my button.kw" is open in the editor with an unsaved edit that moves chip
    // down two lines.
    const button = "kannwas 2\n\n\nexport chip = frame {}\n";
    const page =
        \\kannwas 2
        \\import "../tokens.kw"
        \\import "my button.kw" as B
        \\x = frame {fill: colors.ink}
        \\y = frame : B.chip {}
    ;
    const open = struct {
        fn msg(al: Allocator, uri: []const u8, text: []const u8) ![]const u8 {
            var t: Io.Writer.Allocating = .init(al);
            try json.Stringify.value(text, .{}, &t.writer);
            return al.print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"text\":{s}}}}}}}", .{ uri, t.written() });
        }
    }.msg;
    const definition = struct {
        fn msg(al: Allocator, id: u32, uri: []const u8, line: u32, character: u32) ![]const u8 {
            return al.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":{d},\"character\":{d}}}}}}}", .{ id, uri, line, character });
        }
    }.msg;
    const page_uri = try a.print("{s}/sub/page.kw", .{dir});
    const res = try session(a, testing.io, &.{
        try open(a, try a.print("{s}/sub/my%20button.kw", .{dir}), button),
        try open(a, page_uri, page),
        // On `colors.ink` in x's fill, and on `chip` in y's component.
        try definition(a, 1, page_uri, 3, 25),
        try definition(a, 2, page_uri, 4, 15),
    });
    const o = res.out;
    try testing.expectEqual(4, o.len);
    // Both imports resolve, so the page is clean.
    try testing.expectEqualStrings(page_uri, get(get(o[1], "params").?, "uri").?.string);
    try testing.expectEqual(0, get(get(o[1], "params").?, "diagnostics").?.array.items.len);
    // The tokens are in the folder above, encoded as the client sent it.
    try testing.expectEqualStrings(try a.print("{s}/tokens.kw", .{dir}), get(get(o[2], "result").?, "uri").?.string);
    // chip is where the editor has it, not where the saved file does.
    const chip = get(o[3], "result").?;
    try testing.expectEqualStrings(try a.print("{s}/sub/my%20button.kw", .{dir}), get(chip, "uri").?.string);
    try testing.expectEqual(3, get(get(get(chip, "range").?, "start").?, "line").?.integer);
}

test "variants resolve in @variants and @with-variant, with completion, hovers and errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib =
        \\kannwas 2
        \\@variants(danger)
        \\export button = frame {
        \\  label = text {contents: "OK"}
        \\}
        \\@variants(pressed)
        \\danger = frame : button {fill: #FF0000}
        \\pressed = frame : danger {fill: #AA0000}
        \\other = frame : button {}
        \\export toolbar = frame {
        \\  discard = frame : button {}
        \\}
        \\
    ;
    const f = try features(a, lib);
    try testing.expectEqual(0, (try f.diagnostics(testing.allocator)).len);
    // A listed name goes to its layer.
    const def = f.definition(@intCast(std.mem.find(u8, lib, "(pressed)").? + 1)).?;
    try testing.expectEqual(7, def.range.start.line);
    try expectHas("a variant of `danger`", (try hoverOn(a, lib, "pressed =", 0)).?);
    try expectHas("Variants: `danger`", (try hoverOn(a, lib, "button =", 0)).?);
    try testing.expectEqualStrings(keywordDoc("variants").?, (try hoverOn(a, lib, "variants(danger)", 0)).?);
    // `@variants(` offers this file's instances of the layer below, but not
    // a variant of another layer.
    try expectLabels(&.{ "danger", "other" }, try labelsAt(a, try insertIn(a, lib, "@variants(", "|")));
    try expectLabels(&.{"variants"}, try labelsAt(a, "kannwas 2\n@|\n"));
    // A name that is no layer of this file.
    const d = try (try features(a, try std.mem.replaceOwned(u8, a, lib, "(pressed)", "(nope)"))).diagnostics(testing.allocator);
    try testing.expectEqualStrings("No layer named `nope` in this file", d[0].message);

    // Another file uses the variants without their being exported, and
    // `@with-variant(` offers the nested instance's whole family.
    const mem: MemFiles = .{ .files = &.{.{ "lib.kw", lib }} };
    const page =
        \\kannwas 2
        \\import "lib.kw" as Lib
        \\stop = frame : Lib.pressed {}
        \\dialog = frame : Lib.toolbar {
        \\  @with-variant(Lib.|)
        \\  discard {}
        \\}
        \\
    ;
    const i = std.mem.findScalar(u8, page, '|').?;
    const text = try std.mem.concat(a, u8, &.{ page[0..i], page[i + 1 ..] });
    var w: World = .{ .read = .{ .ctx = &mem, .name = "page.kw", .readFn = MemFiles.read }, .dir_uri = "file:///d" };
    const g: Features = .{ .an = try Analysis.initWith(a, text, &w), .uri = "file:///d/page.kw" };
    var labels: std.ArrayList([]const u8) = .empty;
    for (try g.complete(@intCast(i), false)) |it| try labels.append(a, it.label);
    std.mem.sort([]const u8, labels.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    try expectLabels(&.{ "Lib.button", "Lib.danger", "Lib.pressed" }, labels.items);
    const done = try std.mem.replaceOwned(u8, a, text, "(Lib.)", "(Lib.danger)");
    var w2: World = .{ .read = w.read, .dir_uri = w.dir_uri };
    const h: Features = .{ .an = try Analysis.initWith(a, done, &w2), .uri = "file:///d/page.kw" };
    try testing.expectEqual(0, (try h.diagnostics(testing.allocator)).len);
    const to = h.definition(@intCast(std.mem.find(u8, done, "Lib.danger").? + 5)).?;
    try testing.expectEqualStrings("file:///d/lib.kw", to.uri);
    try testing.expectEqual(6, to.range.start.line);
}
