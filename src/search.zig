//! Finds layers by name on every page of a design, for the editors' global
//! search (⌘K). A layer matches when its name holds the query, or, for an
//! instance, when the component it places does, so "button" also finds
//! `submit = frame : button`. Each hit carries what tells repeated names
//! apart: its page, the names of the layers it sits in, what it is in the
//! source (a component, a variant of one, an instance of one, a part
//! copied into an instance) and, when all that is alike, its place among its twins.
//! Searching reads the design and changes nothing.
const std = @import("std");
const document = @import("document.zig");
const source = @import("source.zig");

const Allocator = std.mem.Allocator;
const Document = document.Document;
const Id = document.Id;

pub const Role = enum {
    /// A top-level layer that is exported or that instances place.
    component,
    /// A top-level instance its component's `@variants` lists.
    variant,
    /// `name = frame : base`, at any depth.
    instance,
    layer,
    /// Copied from a component into an instance.
    part,
};

pub const Hit = struct {
    page: usize,
    id: Id,
    kind: document.Kind,
    name: []const u8,
    role: Role,
    /// The component an instance or variant places, as written, such as
    /// "button" or "Button.button" for an imported one; "" for other roles.
    component: []const u8 = "",
    /// How many variants a component's `@variants` lists.
    variants: usize = 0,
    /// The layers it sits in, outermost first, joined by " / "; "" at the
    /// top level.
    path: []const u8 = "",
    /// It, or a layer it sits in, is hidden.
    hidden: bool = false,
    /// Its place, from 1, among hits of the same name, page and path, and
    /// how many those are; 0 of 0 when it has no such twin.
    nth: u32 = 0,
    of: u32 = 0,
};

pub const Results = struct {
    /// The best `limit` hits, best first.
    hits: []const Hit,
    /// How many layers matched in all.
    total: usize,
};

/// The layers on every page that match `query`, ignoring case, best first:
/// exact names, then names that start with it, then names that hold it,
/// then instances whose component does; components, instances, other
/// layers, then the parts copied into instances, which come after the
/// layers they copy; then by page and from the top of the paint order.
/// `src` names components and instances; without it every hit is a layer.
/// An empty query finds nothing. Allocates from `a`, which an arena suits.
pub fn find(a: Allocator, doc: *const Document, src: ?*source.Source, query_in: []const u8, limit: usize) Allocator.Error!Results {
    const query = std.mem.trim(u8, query_in, " \t");
    if (query.len == 0) return .{ .hits = &.{}, .total = 0 };

    // The local components instances place, to tell a component from a
    // plain top-level layer.
    var placed: std.StringHashMapUnmanaged(void) = .empty;
    if (src) |s| for (0..doc.pageCount()) |p| for (doc.pageCanvas(p).shapes) |sh| {
        const info = source.layerInfo(s, sh.id) orelse continue;
        if (info.component) |base| try placed.put(a, base, {});
    };

    var hits: std.ArrayList(Scored) = .empty;
    for (0..doc.pageCount()) |p| {
        const shapes = doc.pageCanvas(p).shapes;
        var at: std.AutoHashMapUnmanaged(Id, usize) = .empty;
        for (shapes, 0..) |sh, i| try at.put(a, sh.id, i);
        var i = shapes.len;
        while (i > 0) {
            i -= 1;
            const sh = shapes[i];
            const info = if (src) |s| source.layerInfo(s, sh.id) else null;
            const component = if (info) |n| n.component orelse "" else "";
            const score: u8 = if (std.ascii.eqlIgnoreCase(sh.name, query))
                0
            else if (std.ascii.startsWithIgnoreCase(sh.name, query))
                1
            else if (std.ascii.findIgnoreCase(sh.name, query) != null)
                2
            else if (component.len > 0 and std.ascii.findIgnoreCase(component, query) != null)
                3
            else
                continue;
            const role: Role = if (info) |n|
                (if (n.variant_of != null) .variant else if (n.component != null) .instance else if (n.part) .part else if (n.top_level and (n.exported or placed.contains(n.name))) .component else .layer)
            else
                .layer;
            var hit: Hit = .{ .page = p, .id = sh.id, .kind = sh.kind, .name = sh.name, .role = role, .component = component, .hidden = !sh.visible };
            if (role == .component) hit.variants = info.?.variants.len;
            hit.path = try ancestors(a, shapes, &at, sh, &hit.hidden);
            try hits.append(a, .{ .hit = hit, .score = score, .order = shapes.len - i });
        }
    }

    numberTwins(a, hits.items) catch {};
    std.sort.pdq(Scored, hits.items, {}, Scored.before);
    const n = @min(limit, hits.items.len);
    const out = try a.alloc(Hit, n);
    for (out, hits.items[0..n]) |*o, h| o.* = h.hit;
    return .{ .hits = out, .total = hits.items.len };
}

const Scored = struct {
    hit: Hit,
    score: u8,
    /// From the top of its page's paint order, 1 for the top layer.
    order: usize,

    fn before(_: void, x: Scored, y: Scored) bool {
        if (x.score != y.score) return x.score < y.score;
        if (x.hit.role != y.hit.role) return @intFromEnum(x.hit.role) < @intFromEnum(y.hit.role);
        if (x.hit.page != y.hit.page) return x.hit.page < y.hit.page;
        return x.order < y.order;
    }
};

/// The names of the layers `sh` sits in, outermost first, joined by " / ",
/// and whether any of them is hidden. A cycle of parents, which only a
/// damaged file has, ends the walk.
fn ancestors(a: Allocator, shapes: []const document.Shape, at: *const std.AutoHashMapUnmanaged(Id, usize), sh: document.Shape, hidden: *bool) Allocator.Error![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var parent = sh.parent;
    while (parent) |pid| {
        const i = at.get(pid) orelse break;
        if (names.items.len == shapes.len) break;
        const up = shapes[i];
        if (!up.visible) hidden.* = true;
        try names.append(a, up.name);
        parent = up.parent;
    }
    std.mem.reverse([]const u8, names.items);
    return std.mem.join(a, " / ", names.items);
}

/// Numbers hits that share a page, path and name, in paint order from the
/// top, so the list can tell them apart.
fn numberTwins(a: Allocator, hits: []Scored) Allocator.Error!void {
    const keys = try a.alloc([]const u8, hits.len);
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    for (hits, keys) |*h, *k| {
        k.* = try std.fmt.allocPrint(a, "{d}\x00{s}\x00{s}", .{ h.hit.page, h.hit.path, h.hit.name });
        const gop = try counts.getOrPut(a, k.*);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
        h.hit.nth = gop.value_ptr.*;
    }
    for (hits, keys) |*h, k| {
        const of = counts.get(k).?;
        if (of > 1) h.hit.of = of else h.hit.nth = 0;
    }
}

const testing = std.testing;
const storage = @import("storage.zig");

fn openPages(a: Allocator) !storage.Opened {
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, "examples/pages.kw", a, .unlimited);
    return storage.open(testing.allocator, text, null);
}

test "a search finds layers on every page, names their context and changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var opened = try openPages(a);
    defer opened.deinit();
    const doc = &opened.doc;
    const revision = doc.revision;

    // "label" is the button's own and a part of each instance, on three
    // pages: the component's first, then by page.
    var r = try find(a, doc, opened.source, "LABEL", 50);
    try testing.expectEqual(3, r.total);
    try testing.expectEqual(2, r.hits[0].page);
    try testing.expectEqualStrings("button", r.hits[0].path);
    try testing.expectEqual(Role.layer, r.hits[0].role);
    try testing.expectEqual(Role.part, r.hits[1].role);
    try testing.expectEqual(0, r.hits[1].page);
    try testing.expectEqualStrings("submit", r.hits[1].path);
    try testing.expectEqual(1, r.hits[2].page);
    try testing.expectEqualStrings("start", r.hits[2].path);

    // The component by name first, then the instances that place it,
    // which match through it.
    r = try find(a, doc, opened.source, "button", 50);
    try testing.expectEqual(3, r.total);
    try testing.expectEqualStrings("button", r.hits[0].name);
    try testing.expectEqual(Role.component, r.hits[0].role);
    try testing.expectEqualStrings("submit", r.hits[1].name);
    try testing.expectEqual(Role.instance, r.hits[1].role);
    try testing.expectEqualStrings("button", r.hits[1].component);
    try testing.expectEqualStrings("start", r.hits[2].name);

    // Two "hint"s on one page differ by the frame they are in, so they
    // need no number.
    r = try find(a, doc, opened.source, " hint", 50);
    try testing.expectEqual(2, r.total);
    try testing.expectEqualStrings("password", r.hits[0].path);
    try testing.expectEqualStrings("email", r.hits[1].path);
    try testing.expectEqual(0, r.hits[0].of);

    // Names that start with the query come before names that only hold it.
    r = try find(a, doc, opened.source, "s", 1);
    try testing.expectEqual(1, r.hits.len);
    try testing.expect(r.total > 1);
    try testing.expectEqualStrings("submit", r.hits[0].name);

    try testing.expectEqual(0, (try find(a, doc, opened.source, "  ", 50)).total);
    try testing.expectEqual(0, (try find(a, doc, opened.source, "nothing like it", 50)).total);
    try testing.expectEqual(revision, doc.revision);
    try testing.expectEqual(0, doc.page);
}

test "twins in one frame are numbered, hidden frames mark their layers, and a design without a source has layers only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const card = try doc.insert(.{ .id = 0, .kind = .rect, .name = "Card", .x = 0, .y = 0, .w = 200, .h = 100, .visible = false });
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "Title", .x = 0, .y = 0, .w = 100, .h = 20, .parent = card });
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "Title", .x = 0, .y = 0, .w = 100, .h = 20, .parent = card });
    _ = try doc.addPage("Other");
    doc.showPage(1);
    const other = try doc.insert(.{ .id = 0, .kind = .text, .name = "title", .x = 0, .y = 0, .w = 100, .h = 20 });

    const r = try find(a, &doc, null, "title", 50);
    try testing.expectEqual(3, r.total);
    // The exact name on the shown page first, then the two twins, top first.
    try testing.expectEqualStrings("Title", r.hits[0].name);
    try testing.expectEqual(0, r.hits[0].page);
    try testing.expectEqual(1, r.hits[0].nth);
    try testing.expectEqual(2, r.hits[0].of);
    try testing.expectEqual(2, r.hits[1].nth);
    try testing.expect(r.hits[0].hidden and r.hits[1].hidden);
    try testing.expectEqualStrings("Card", r.hits[0].path);
    try testing.expectEqual(other, r.hits[2].id);
    try testing.expectEqual(Role.layer, r.hits[2].role);
    try testing.expect(!r.hits[2].hidden);
    try testing.expectEqual(0, r.hits[2].of);
}

test "a component counts its variants, and a variant is found as one through its base" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var opened = try storage.open(testing.allocator,
        \\kannwas 2
        \\submit = frame : button {}
        \\@variants(danger, quiet)
        \\button = frame {width: 10, height: 10}
        \\danger = frame : button {}
        \\quiet = frame : button {}
        \\
    , null);
    defer opened.deinit();
    const r = try find(a, &opened.doc, opened.source, "button", 50);
    try testing.expectEqual(4, r.total);
    try testing.expectEqual(Role.component, r.hits[0].role);
    try testing.expectEqual(2, r.hits[0].variants);
    // Variants before plain instances, though `submit` is painted first.
    for (r.hits[1..3], [_][]const u8{ "quiet", "danger" }) |h, name| {
        try testing.expectEqual(Role.variant, h.role);
        try testing.expectEqualStrings(name, h.name);
        try testing.expectEqualStrings("button", h.component);
        try testing.expectEqual(0, h.variants);
    }
    try testing.expectEqual(Role.instance, r.hits[3].role);
}
