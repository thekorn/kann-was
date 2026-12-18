//! The layers list and the properties inspector, drawn into the editor's
//! two sidebars. Both read the document every frame and change it only
//! through its own methods, so the canvas redraws from the same state and
//! every change can be undone.
//!
//!     state.panels.layers(c, &state.doc);     // left sidebar
//!     state.panels.inspector(c, &state.doc);  // right sidebar
//!
//! A typing burst in one field, a slider drag or a scrub of a field's label
//! is one undo step: the step starts at the first real change (a click into
//! a field records nothing) and ends when the field loses the keyboard or
//! the pointer is let go.
const std = @import("std");
const ui = @import("nanoui").ui;
const document = @import("document.zig");
const theme = @import("theme.zig");

const Document = document.Document;
const Shape = document.Shape;
const Id = document.Id;

/// Every text field the panels own, one buffer each.
const Field = enum { rename, name, x, y, w, h, radius, opacity, fill, text, font_size };

/// What `Panels.apply` writes.
const Value = union(enum) { num: f32, color: ?document.Color, str: []const u8 };

const fill_presets = [_]u24{ 0x1F1B16, 0xFFFFFF, 0xD9D4CC, 0xFF6B4A, 0xF5B83D, 0x3FB27F, 0x3B82F6, 0x8B5CF6 };

pub const Panels = struct {
    bufs: std.EnumArray(Field, ui.TextBuffer) = .initFill(.{}),
    /// The field with the keyboard as of the last frame.
    focus: ?Field = null,
    /// The field that opened the undo step under way (`beginEdit`).
    session: ?Field = null,
    /// The shape the inspector showed last frame; 0 for none.
    shown: Id = 0,
    /// The layer whose name is being edited in the list; 0 for none.
    renaming: Id = 0,
    /// A field label being dragged to change its value.
    scrub: ?Scrub = null,
    /// `focusText` asked for the text field to take the keyboard.
    want_text: bool = false,

    const Scrub = struct { field: Field, start: f32, from_x: f32 };

    pub fn deinit(p: *Panels) void {
        for (&p.bufs.values) |*b| b.deinit();
        p.* = .{};
    }

    /// Gives the inspector's text field the keyboard with its text selected,
    /// for a text shape the canvas just placed (and selected).
    pub fn focusText(p: *Panels) void {
        p.want_text = true;
    }

    // ---- layers ----------------------------------------------------------

    /// The layer list: top of the paint order first. Fills its parent.
    pub fn layers(p: *Panels, c: *ui.Context, doc: *Document) void {
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        header(c, "Layers", c.print("{d}", .{doc.shapes.items.len}));

        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .xy(theme.inset - 2, 0), .gap = 1, .scrollbar = .{ .overlay = theme.muted } });
        if (doc.shapes.items.len == 0) {
            ui.column(c, .{ .width = .fill, .padding = .xy(6, 16), .gap = 4 });
            ui.text(c, "No layers yet", .{ .size = theme.font_size, .color = theme.text });
            ui.text(c, "Draw a rectangle, ellipse or text on the canvas.", .{ .size = theme.font_size, .color = theme.muted, .wrap = true });
            ui.end(c);
        }
        var renaming_seen = false;
        var i = doc.shapes.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= doc.shapes.items.len) continue; // a row's action removed shapes
            p.layerRow(c, doc, i);
            if (i < doc.shapes.items.len and doc.shapes.items[i].id == p.renaming) renaming_seen = true;
        }
        ui.end(c);
        if (!renaming_seen) p.renaming = 0;

        ui.divider(c);
        arrangeBar(c, doc);
    }

    fn layerRow(p: *Panels, c: *ui.Context, doc: *Document, i: usize) void {
        const s = doc.shapes.items[i];
        const id = s.id;
        const selected = doc.isSelected(id);
        const dim: f32 = if (s.visible) 1 else 0.45;

        ui.keyInt(c, id);
        const row_i = c.open(.{
            .direction = .row,
            .width = .fill,
            .height = .{ .px = theme.row_height },
            .padding = .xy(8, 0),
            .gap = 8,
            .align_items = .center,
            .radius = 5,
        }, null);
        const src = ui.dragSource(c, row_i, id);
        const it = src.interaction;
        c.node(row_i).style.background = if (selected) theme.accent_soft else if (it.hovered or src.dragging) theme.hover_bg else null;
        if (src.dragging) c.node(row_i).style.opacity = 0.6;

        // Where a dragged layer would land: a line above or below this row.
        if (ui.dragging(c)) |d| if (it.rect) |r| if (d.payload != id and r.contains(d.point)) {
            const above = d.point.y < r.y + r.h / 2;
            _ = c.leaf(.{ .absolute = true, .width = .{ .px = r.w - 8 }, .height = .{ .px = 2 }, .radius = 1, .background = theme.accent, .offset = .{ .x = -4, .y = if (above) -1 else r.h - 1 } }, .none, null);
        };
        if (it.rect) |r| if (ui.dropTarget(c, r)) |payload| {
            const above = c.input.mouse.y < r.y + r.h / 2;
            dropLayer(doc, @intCast(payload), i, above);
        };

        ui.icon(c, kindIcon(s.kind), .{ .size = 13, .frame = 16, .color = (if (selected) theme.text else theme.muted).alpha(dim) });

        if (p.renaming == id) {
            p.renameField(c, doc, s);
        } else {
            ui.column(c, .{ .grow = 1, .clip = true });
            ui.text(c, s.name, .{ .size = theme.font_size, .color = theme.text.alpha(dim), .weight = if (selected) .medium else .regular, .wrap = false });
            ui.end(c);
        }

        const show_toggles = it.hovered or !s.visible or s.locked;
        if (show_toggles) {
            if (toggleIcon(c, if (s.locked) "lock.fill" else "lock.open", s.locked, it.hovered, if (s.locked) "Unlock" else "Lock")) {
                if (doc.edit(id)) |shape| shape.locked = !shape.locked else |e| report(e);
            }
            if (toggleIcon(c, "eye.slash", !s.visible, it.hovered, if (s.visible) "Hide" else "Show")) {
                if (doc.edit(id)) |shape| shape.visible = !shape.visible else |e| report(e);
            }
        }
        c.end();

        if (it.double_clicked and p.renaming != id) {
            p.renaming = id;
            p.bufs.getPtr(.rename).set(s.name);
            p.bufs.getPtr(.rename).focus();
            p.bufs.getPtr(.rename).want_selection = .{ 0, s.name.len };
        } else if (it.clicked) {
            selectFromList(c, doc, id, i);
        }
    }

    fn renameField(p: *Panels, c: *ui.Context, doc: *Document, s: Shape) void {
        const buf = p.bufs.getPtr(.rename);
        // Read before the field, which gives up the keyboard on Escape.
        const cancel = p.focus == .rename and c.input.key == .escape;
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .label = "Layer name" });
        if (cancel) {
            p.renaming = 0;
            ui.focusId(c, 0);
        } else if (r.submitted or (!r.focused and p.focus == .rename)) {
            const name = std.mem.trim(u8, buf.text(), " ");
            if (name.len > 0 and !std.mem.eql(u8, name, s.name)) doc.setName(s.id, name) catch |e| report(e);
            p.renaming = 0;
            if (r.focused) ui.focusId(c, 0);
        }
        if (r.focused) p.focus = .rename else if (p.focus == .rename) p.focus = null;
    }

    // ---- inspector -------------------------------------------------------

    /// The properties of the selection; the primary shape's values are
    /// shown and edits apply to every selected shape. Fills its parent.
    pub fn inspector(p: *Panels, c: *ui.Context, doc: *Document) void {
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        const primary = doc.primarySelected();
        const id: Id = if (primary) |s| s.id else 0;
        if (id != p.shown) {
            // Another shape: its values replace whatever was being typed.
            p.endSession(doc);
            if (p.focus) |f| if (f != .rename) {
                ui.focusId(c, 0);
                p.focus = null;
            };
            p.scrub = null;
            p.shown = id;
        }
        var focused: ?Field = if (p.focus == .rename) .rename else null;

        const s = primary orelse {
            header(c, "Inspector", "");
            ui.column(c, .{ .width = .fill, .padding = .xy(theme.inset + 6, 16), .gap = 4 });
            ui.text(c, "Nothing selected", .{ .size = theme.font_size, .color = theme.text });
            ui.text(c, "Select a layer to edit its position, size, fill and text.", .{ .size = theme.font_size, .color = theme.muted, .wrap = true });
            ui.textf(c, .{ .size = theme.font_size, .color = theme.muted }, "Artboard {d:.0} × {d:.0}", .{ doc.width, doc.height });
            ui.end(c);
            p.focus = focused;
            p.endUnlessActive(c, doc);
            return;
        };
        const n = doc.selection.items.len;
        const kind = s.kind;

        if (n > 1) header(c, c.print("{d} layers", .{n}), "") else header(c, kindLabel(kind), "");
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .{ .left = theme.inset + 4, .right = theme.inset + 4, .bottom = 12 }, .gap = 6, .scrollbar = .{ .overlay = theme.muted } });
        defer ui.end(c);

        if (n == 1) {
            if (p.textInput(c, doc, .name, s.name, .{ .placeholder = "Name" })) |v| p.apply(doc, .name, .{ .str = v });
            if (p.focus == .name) focused = .name;
        }

        section(c, "Layout");
        p.numberRow(c, doc, .x, "X", s.x, .y, "Y", s.y, &focused);
        p.numberRow(c, doc, .w, "W", s.w, .h, "H", s.h, &focused);
        if (kind == .rect) {
            p.numberRow(c, doc, .radius, "R", s.corner_radius, null, "", 0, &focused);
        }

        section(c, "Opacity");
        p.opacityRow(c, doc, s.opacity);

        section(c, if (kind == .text) "Color" else "Fill");
        p.fillRows(c, doc, s.fill, &focused);

        if (kind == .text) {
            section(c, "Text");
            if (p.want_text) {
                p.want_text = false;
                const b = p.bufs.getPtr(.text);
                b.focus();
                b.want_selection = .{ 0, s.text.len };
                p.focus = null; // let it take the document's text first
            }
            if (p.textInput(c, doc, .text, s.text, .{ .placeholder = "Text", .multiline = true, .max_lines = 6 })) |v| p.apply(doc, .text, .{ .str = v });
            if (p.focus == .text) focused = .text;
            p.numberRow(c, doc, .font_size, "Size", s.font_size, null, "", 0, &focused);
            alignRow(c, doc, s.text_align);
        }

        p.focus = focused;
        p.endUnlessActive(c, doc);
    }

    /// One or two numbers side by side, each with a label that scrubs it.
    fn numberRow(p: *Panels, c: *ui.Context, doc: *Document, a: Field, a_label: []const u8, a_value: f32, b: ?Field, b_label: []const u8, b_value: f32, focused: *?Field) void {
        ui.row(c, .{ .width = .fill, .gap = 8 });
        defer ui.end(c);
        p.numberField(c, doc, a, a_label, a_value, focused);
        if (b) |f| p.numberField(c, doc, f, b_label, b_value, focused) else {
            ui.column(c, .{ .grow = 1 });
            ui.end(c);
        }
    }

    fn numberField(p: *Panels, c: *ui.Context, doc: *Document, field: Field, label_text: []const u8, value: f32, focused: *?Field) void {
        const frame = c.open(.{
            .direction = .row,
            .grow = 1,
            .width = .{ .px = 0 },
            .height = .{ .px = theme.row_height },
            .padding = .{ .right = 8 },
            .align_items = .center,
            .radius = theme.radius,
            .background = theme.input_bg,
            .border = theme.input_bg,
        }, null);
        defer ui.end(c);

        // The label is a handle: dragging it left or right changes the value.
        const handle = c.open(.{ .height = .fill, .padding = .{ .left = 8, .right = 6 }, .align_items = .center, .justify = .center, .min_width = 24 }, null);
        const hit = c.interact(handle, .{});
        ui.text(c, label_text, .{ .size = theme.font_size, .color = if (hit.hovered or (p.scrub != null and p.scrub.?.field == field)) theme.text else theme.muted });
        ui.end(c);
        if (hit.hovered or hit.pressed) c.cursor = .resize_left_right;
        if (hit.pressed) {
            if (p.scrub == null or p.scrub.?.field != field) {
                p.scrub = .{ .field = field, .start = value, .from_x = c.input.mouse.x };
                if (p.focus) |f| if (f != .rename) {
                    ui.focusId(c, 0);
                    p.focus = null;
                    focused.* = null;
                };
            }
            const sc = p.scrub.?;
            const step: f32 = if (c.input.shift) 10 else 1;
            const v = sc.start + @round((c.input.mouse.x - sc.from_x) / 2) * step;
            if (v != value) p.apply(doc, field, .{ .num = v });
        } else if (p.scrub != null and p.scrub.?.field == field) {
            p.scrub = null;
        }

        const buf = p.bufs.getPtr(field);
        if (p.focus != field) syncBuffer(buf, formatNumber(c, value));
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .label = label_text, .filter = numberChar });
        if (r.focused) {
            focused.* = field;
            c.node(frame).style.border = theme.accent;
            var bump: f32 = 0;
            if (c.input.key == .up) bump = 1;
            if (c.input.key == .down) bump = -1;
            if (bump != 0) {
                const v = value + bump * (if (c.input.shift) @as(f32, 10) else 1);
                p.apply(doc, field, .{ .num = v });
                buf.set(formatNumber(c, clampField(field, v)));
            } else if (r.changed) {
                if (parseNumber(buf.text())) |v| p.apply(doc, field, .{ .num = v });
            }
            if (r.submitted) ui.focusId(c, 0);
        }
    }

    fn opacityRow(p: *Panels, c: *ui.Context, doc: *Document, opacity: f32) void {
        ui.row(c, .{ .width = .fill, .gap = 10, .align_items = .center, .height = .{ .px = theme.row_height } });
        defer ui.end(c);
        var v = opacity;
        ui.column(c, .{ .grow = 1, .width = .{ .px = 0 } });
        if (ui.slider(c, &v, .{ .width = .fill, .label = "Opacity" })) p.apply(doc, .opacity, .{ .num = @round(v * 100) / 100 });
        ui.end(c);
        ui.row(c, .{ .width = .{ .px = 40 }, .justify = .end });
        ui.textf(c, .{ .size = theme.font_size, .color = theme.text }, "{d:.0}%", .{opacity * 100});
        ui.end(c);
    }

    fn fillRows(p: *Panels, c: *ui.Context, doc: *Document, fill: ?document.Color, focused: *?Field) void {
        if (fill) |col| {
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            const frame = c.open(.{ .direction = .row, .grow = 1, .width = .{ .px = 0 }, .height = .{ .px = theme.row_height }, .padding = .{ .left = 6, .right = 8 }, .gap = 8, .align_items = .center, .radius = theme.radius, .background = theme.input_bg, .border = theme.input_bg }, null);
            _ = c.leaf(.{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .radius = 4, .background = toUi(col), .border = theme.text.alpha(0.18) }, .none, null);
            ui.text(c, "#", .{ .size = theme.font_size, .color = theme.muted });
            const buf = p.bufs.getPtr(.fill);
            if (p.focus != .fill) syncBuffer(buf, formatHex(c, col));
            const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .mono = true, .label = "Fill color", .filter = hexChar });
            if (r.focused) {
                focused.* = .fill;
                c.node(frame).style.border = theme.accent;
                if (r.changed) if (parseHex(buf.text())) |v| p.apply(doc, .fill, .{ .color = v });
                if (r.submitted) ui.focusId(c, 0);
            }
            ui.end(c);
            if (iconButton(c, "minus", "Remove fill", true)) p.apply(doc, .fill, .{ .color = null });
            ui.end(c);

            ui.row(c, .{ .width = .fill, .gap = 6, .padding = .{ .top = 2 } });
            for (fill_presets) |hex| {
                const pc = document.Color.hex(hex);
                const current = pc.r == col.r and pc.g == col.g and pc.b == col.b;
                const sw = c.open(.{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .radius = 10, .background = toUi(pc), .border = if (current) theme.accent else theme.text.alpha(0.15), .border_width = if (current) 2 else 1 }, null);
                const hit = c.interact(sw, .{});
                ui.end(c);
                if (hit.clicked and !current) p.apply(doc, .fill, .{ .color = .{ .r = pc.r, .g = pc.g, .b = pc.b, .a = col.a } });
            }
            ui.end(c);
        } else {
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center, .height = .{ .px = theme.row_height } });
            ui.text(c, "No fill", .{ .size = theme.font_size, .color = theme.muted });
            ui.spacer(c);
            if (iconButton(c, "plus", "Add fill", true)) p.apply(doc, .fill, .{ .color = document.Color.hex(0xD9D4CC) });
            ui.end(c);
        }
    }

    /// A one-field row bound to a string of the shape; returns the new text
    /// when the user changed it this frame.
    fn textInput(p: *Panels, c: *ui.Context, doc: *Document, field: Field, value: []const u8, opts: struct { placeholder: []const u8, multiline: bool = false, max_lines: u16 = 1 }) ?[]const u8 {
        _ = doc;
        const buf = p.bufs.getPtr(field);
        if (p.focus != field) syncBuffer(buf, value);
        const frame = c.open(.{ .direction = .row, .width = .fill, .min_height = theme.row_height, .padding = .xy(8, 6), .align_items = .center, .radius = theme.radius, .background = theme.input_bg, .border = theme.input_bg }, null);
        defer ui.end(c);
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .placeholder = opts.placeholder, .label = opts.placeholder, .multiline = opts.multiline, .max_lines = opts.max_lines });
        if (r.focused) {
            p.focus = field;
            c.node(frame).style.border = theme.accent;
            if (r.submitted and !opts.multiline) ui.focusId(c, 0);
        } else if (p.focus == field) p.focus = null;
        if (r.changed and r.focused) return buf.text();
        return null;
    }

    // ---- changes ---------------------------------------------------------

    /// Writes `v` to `field` of every selected shape that has it, as part
    /// of the undo step `field` holds open.
    fn apply(p: *Panels, doc: *Document, field: Field, v: Value) void {
        var changes = false;
        for (doc.selection.items) |id| {
            const s = doc.find(id) orelse continue;
            if (differs(s, field, v)) changes = true;
        }
        if (!changes) return;
        if (p.session != field or !doc.editing) {
            p.endSession(doc);
            doc.beginEdit() catch |e| return report(e);
            p.session = field;
        }
        for (doc.selection.items) |id| {
            const s = doc.find(id) orelse continue;
            if (!differs(s, field, v)) continue;
            switch (v) {
                .str => |str| (if (field == .name) doc.setName(id, str) else doc.setText(id, str)) catch |e| report(e),
                .num => |n| {
                    const shape = doc.edit(id) catch |e| return report(e);
                    numberSlot(shape, field).* = clampField(field, n);
                },
                .color => |col| (doc.edit(id) catch |e| return report(e)).fill = col,
            }
        }
    }

    fn endSession(p: *Panels, doc: *Document) void {
        if (p.session != null) doc.endEdit();
        p.session = null;
    }

    /// Closes the undo step once its field is let go: the keyboard left it,
    /// or the pointer that drags a slider or label was released.
    fn endUnlessActive(p: *Panels, c: *ui.Context, doc: *Document) void {
        const f = p.session orelse return;
        const held = switch (f) {
            .opacity => c.input.down,
            else => p.focus == f or (p.scrub != null and p.scrub.?.field == f),
        };
        if (!held) p.endSession(doc);
    }
};

// ---- layer list helpers --------------------------------------------------

fn selectFromList(c: *ui.Context, doc: *Document, id: Id, index: usize) void {
    if (c.input.adding()) {
        doc.toggleSelected(id) catch |e| report(e);
    } else if (c.input.shift and doc.primarySelected() != null) {
        // A range in list order, from the primary to the clicked layer; the
        // clicked one becomes the primary.
        const from = doc.indexOf(doc.primarySelected().?.id).?;
        const lo = @min(from, index);
        const hi = @max(from, index);
        doc.clearSelection();
        for (doc.shapes.items[lo .. hi + 1]) |s| if (s.id != id) doc.addToSelection(s.id) catch |e| report(e);
        doc.addToSelection(id) catch |e| report(e);
    } else {
        doc.select(id) catch |e| report(e);
    }
}

/// Puts the dragged layer directly above or below the layer at paint index
/// `target`, as the list shows it (above in the list is higher in paint).
fn dropLayer(doc: *Document, dragged: Id, target: usize, above: bool) void {
    const from = doc.indexOf(dragged) orelse return;
    if (from == target) return;
    const to: usize = if (above)
        (if (from < target) target else target + 1)
    else
        (if (from < target) target - 1 else target);
    doc.moveToIndex(dragged, to) catch |e| report(e);
    doc.select(dragged) catch |e| report(e);
}

/// Forward, backward, front, back, duplicate and delete for the selection.
fn arrangeBar(c: *ui.Context, doc: *Document) void {
    ui.row(c, .{ .width = .fill, .padding = .xy(theme.inset, 6), .gap = 2, .align_items = .center });
    defer ui.end(c);
    const any = doc.selection.items.len > 0;
    if (iconButtonRotated(c, "arrow.up", "Bring to front", any, 0)) arrangeSelection(doc, .front);
    if (iconButton(c, "chevron.up", "Bring forward", any)) arrangeSelection(doc, .forward);
    if (iconButton(c, "chevron.down", "Send backward", any)) arrangeSelection(doc, .backward);
    if (iconButtonRotated(c, "arrow.up", "Send to back", any, std.math.pi)) arrangeSelection(doc, .back);
    ui.spacer(c);
    if (iconButton(c, "square.on.square", "Duplicate", any)) doc.duplicateSelection() catch |e| report(e);
    if (iconButton(c, "trash", "Delete", any)) doc.deleteSelection() catch |e| report(e);
}

/// Moves every selected layer one step (or all the way) up or down as one
/// undo step, keeping their order among themselves: a selected layer stops
/// below another selected one instead of jumping over it.
fn arrangeSelection(doc: *Document, how: document.Arrange) void {
    const items = doc.shapes.items;
    const len = items.len;
    if (len == 0 or doc.selection.items.len == 0) return;
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(doc.gpa);
    for (items) |s| if (doc.isSelected(s.id)) ids.append(doc.gpa, s.id) catch |e| return report(e);
    const owns = !doc.editing;
    if (owns) doc.beginEdit() catch |e| return report(e);
    defer if (owns) doc.endEdit();
    const up = how == .forward or how == .front;
    var bound: usize = if (up) len else 0; // the first index the next layer may not pass
    var k: usize = 0;
    while (k < ids.items.len) : (k += 1) {
        const id = ids.items[if (up) ids.items.len - 1 - k else k];
        const i = doc.indexOf(id).?;
        const to: usize = switch (how) {
            .forward => @min(i + 1, bound - 1),
            .front => bound - 1,
            .backward => @max(i -| 1, bound),
            .back => bound,
        };
        const dest = if (up) @max(to, i) else @min(to, i);
        if (dest != i) doc.moveToIndex(id, dest) catch |e| return report(e);
        bound = if (up) dest else dest + 1;
    }
}

// ---- small widgets -------------------------------------------------------

fn header(c: *ui.Context, title: []const u8, detail: []const u8) void {
    ui.row(c, .{ .width = .fill, .height = .{ .px = 36 }, .padding = .xy(theme.inset + 6, 0), .align_items = .center });
    defer ui.end(c);
    ui.text(c, title, .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
    ui.spacer(c);
    ui.text(c, detail, .{ .size = theme.title_size, .color = theme.muted });
}

fn section(c: *ui.Context, title: []const u8) void {
    ui.row(c, .{ .width = .fill, .padding = .{ .top = 10, .bottom = 1 } });
    defer ui.end(c);
    ui.text(c, title, .{ .size = theme.title_size, .weight = .semibold, .color = theme.muted });
}

fn alignRow(c: *ui.Context, doc: *Document, current: document.TextAlign) void {
    ui.row(c, .{ .width = .fill, .padding = .all(2), .gap = 2, .radius = theme.radius, .background = theme.input_bg });
    defer ui.end(c);
    inline for (.{ .left, .center, .right }, .{ "Left", "Center", "Right" }) |a, name| {
        const on = current == a;
        const seg = c.open(.{ .grow = 1, .width = .{ .px = 0 }, .height = .{ .px = theme.row_height - 4 }, .radius = theme.radius - 2, .align_items = .center, .justify = .center, .background = if (on) theme.hover_bg else null }, null);
        const hit = c.interact(seg, .{});
        if (hit.hovered and !on) c.node(seg).style.background = theme.hover_bg.alpha(0.5);
        ui.text(c, name, .{ .size = theme.font_size, .color = if (on) theme.text else theme.muted, .weight = if (on) .medium else .regular });
        ui.end(c);
        if (hit.clicked and !on) setAlign(doc, a);
    }
}

fn setAlign(doc: *Document, a: document.TextAlign) void {
    const owns = !doc.editing;
    if (owns) doc.beginEdit() catch |e| return report(e);
    defer if (owns) doc.endEdit();
    for (doc.selection.items) |id| {
        const s = doc.find(id) orelse continue;
        if (s.kind == .text) (doc.edit(id) catch |e| return report(e)).text_align = a;
    }
}

fn iconButton(c: *ui.Context, name: []const u8, tip: []const u8, enabled: bool) bool {
    return iconButtonRotated(c, name, tip, enabled, 0);
}

fn iconButtonRotated(c: *ui.Context, name: []const u8, tip: []const u8, enabled: bool, rotation: f32) bool {
    const b = c.open(.{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .radius = theme.radius, .align_items = .center, .justify = .center }, null);
    const hit = c.interact(b, .{});
    if (enabled and hit.hovered) c.node(b).style.background = theme.hover_bg;
    ui.icon(c, name, .{ .size = 14, .color = if (!enabled) theme.muted.alpha(0.4) else if (hit.hovered) theme.text else theme.muted, .rotation = rotation });
    ui.end(c);
    ui.tooltip(c, b, tip, .{});
    return enabled and hit.clicked;
}

/// A small toggle on a layer row: bright when on, faint on the row's hover.
fn toggleIcon(c: *ui.Context, name: []const u8, on: bool, row_hovered: bool, tip: []const u8) bool {
    const b = c.open(.{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .radius = 4, .align_items = .center, .justify = .center }, null);
    const hit = c.interact(b, .{});
    if (hit.hovered) c.node(b).style.background = theme.text.alpha(0.08);
    const color = if (hit.hovered) theme.text else if (on) theme.muted else theme.muted.alpha(if (row_hovered) 0.6 else 0);
    ui.icon(c, name, .{ .size = 12, .color = color });
    ui.end(c);
    ui.tooltip(c, b, tip, .{});
    return hit.clicked;
}

fn kindIcon(kind: document.Kind) []const u8 {
    return switch (kind) {
        .rect => "square",
        .ellipse => "circle",
        .text => "textformat",
    };
}

fn kindLabel(kind: document.Kind) []const u8 {
    return switch (kind) {
        .rect => "Rectangle",
        .ellipse => "Ellipse",
        .text => "Text",
    };
}

// ---- values --------------------------------------------------------------

fn numberSlot(s: *Shape, field: Field) *f32 {
    return switch (field) {
        .x => &s.x,
        .y => &s.y,
        .w => &s.w,
        .h => &s.h,
        .radius => &s.corner_radius,
        .opacity => &s.opacity,
        .font_size => &s.font_size,
        else => unreachable,
    };
}

fn clampField(field: Field, v: f32) f32 {
    return switch (field) {
        .w, .h => @max(1, v),
        .radius => @max(0, v),
        .opacity => std.math.clamp(v, 0, 1),
        .font_size => std.math.clamp(v, 1, 999),
        else => v,
    };
}

fn differs(s: *Shape, field: Field, v: Value) bool {
    return switch (v) {
        .str => |str| !std.mem.eql(u8, str, if (field == .name) s.name else s.text),
        .num => |n| switch (field) {
            .radius => s.kind == .rect and s.corner_radius != clampField(field, n),
            .font_size => s.kind == .text and s.font_size != clampField(field, n),
            else => numberSlot(s, field).* != clampField(field, n),
        },
        .color => |col| if (col) |a| (if (s.fill) |b| !std.meta.eql(a, b) else true) else s.fill != null,
    } and (field != .text or s.kind == .text);
}

fn syncBuffer(buf: *ui.TextBuffer, value: []const u8) void {
    if (!std.mem.eql(u8, buf.text(), value)) buf.set(value);
}

/// Up to two decimals, without trailing zeros: 120, 12.5, -3.25.
fn formatNumber(c: *ui.Context, v: f32) []const u8 {
    const r = @round(v * 100) / 100;
    if (r == @trunc(r)) return c.print("{d:.0}", .{r});
    if (r * 10 == @trunc(r * 10)) return c.print("{d:.1}", .{r});
    return c.print("{d:.2}", .{r});
}

fn parseNumber(s: []const u8) ?f32 {
    const t = std.mem.trim(u8, s, " ");
    const v = std.fmt.parseFloat(f32, t) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn numberChar(cp: u21) ?u21 {
    return switch (cp) {
        '0'...'9', '.', '-' => cp,
        ',' => '.',
        else => null,
    };
}

fn hexChar(cp: u21) ?u21 {
    return switch (cp) {
        '0'...'9', 'A'...'F' => cp,
        'a'...'f' => cp - 32,
        else => null,
    };
}

/// RRGGBB, plus AA when not opaque.
fn formatHex(c: *ui.Context, col: document.Color) []const u8 {
    if (col.a == 255) return c.print("{X:0>2}{X:0>2}{X:0>2}", .{ col.r, col.g, col.b });
    return c.print("{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ col.r, col.g, col.b, col.a });
}

/// RGB, RRGGBB or RRGGBBAA, with or without '#'.
fn parseHex(s: []const u8) ?document.Color {
    const t = std.mem.trimStart(u8, std.mem.trim(u8, s, " "), "#");
    const v = std.fmt.parseInt(u32, t, 16) catch return null;
    return switch (t.len) {
        3 => .{ .r = @intCast((v >> 8 & 0xF) * 17), .g = @intCast((v >> 4 & 0xF) * 17), .b = @intCast((v & 0xF) * 17) },
        6 => document.Color.hex(@intCast(v)),
        8 => .{ .r = @intCast(v >> 24), .g = @intCast(v >> 16 & 0xFF), .b = @intCast(v >> 8 & 0xFF), .a = @intCast(v & 0xFF) },
        else => null,
    };
}

fn toUi(col: document.Color) ui.Color {
    return .{ .r = @as(f32, @floatFromInt(col.r)) / 255, .g = @as(f32, @floatFromInt(col.g)) / 255, .b = @as(f32, @floatFromInt(col.b)) / 255, .a = @as(f32, @floatFromInt(col.a)) / 255 };
}

fn report(e: anyerror) void {
    std.log.err("panels: {s}", .{@errorName(e)});
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// The two sidebars around an empty canvas, as the app lays them out.
const Host = struct {
    doc: Document,
    panels: Panels = .{},

    fn view(h: *Host, c: *ui.Context) void {
        ui.row(c, .{ .width = .fill, .height = .fill, .background = theme.canvas_bg });
        defer ui.end(c);
        ui.column(c, .{ .width = .{ .px = theme.sidebar_width }, .height = .fill, .background = theme.panel_bg });
        h.panels.layers(c, &h.doc);
        ui.end(c);
        ui.column(c, .{ .grow = 1, .height = .fill });
        ui.end(c);
        ui.column(c, .{ .width = .{ .px = theme.sidebar_width }, .height = .fill, .background = theme.panel_bg });
        h.panels.inspector(c, &h.doc);
        ui.end(c);
    }

    fn init(t: *ui.Tester, h: *Host) !void {
        h.* = .{ .doc = try Document.example(testing.allocator) };
        try t.init(testing.allocator, .init(h, view), .{ .width = 900, .height = 640, .dark = true });
        t.settle(0.2);
    }

    fn deinit(t: *ui.Tester, h: *Host) void {
        t.deinit();
        h.panels.deinit();
        h.doc.deinit();
    }

    fn id(h: *Host, name: []const u8) Id {
        for (h.doc.shapes.items) |s| if (std.mem.eql(u8, s.name, name)) return s.id;
        unreachable;
    }

    fn index(h: *Host, name: []const u8) usize {
        return h.doc.indexOf(h.id(name)).?;
    }
};

test "a layer clicked in the list is edited in the inspector, one undo step per field" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);

    try t.clickText("Sun");
    try testing.expectEqual(h.id("Sun"), h.doc.primarySelected().?.id);
    t.settle(0.2);
    try testing.expect(t.hasText("Ellipse"));

    // Replace X (760) by typing; each keystroke applies live.
    const x = t.findText("760").?;
    t.doubleClick(x.x + x.w / 2, x.y + x.h / 2);
    t.typeText("512");
    t.frame();
    try testing.expectEqual(@as(f32, 512), h.doc.find(h.id("Sun")).?.x);
    t.click(450, 300); // the canvas takes the keyboard away
    t.settle(0.2);
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);

    _ = try h.doc.undo();
    t.settle(0.2);
    try testing.expectEqual(@as(f32, 760), h.doc.find(h.id("Sun")).?.x);
    try testing.expect(t.hasText("760")); // the field follows the document
}

test "dragging a layer in the list moves it in paint order" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);

    // Moon is listed near the top; drop it on the upper half of Card,
    // the bottom layer, so it lands just above Card.
    try testing.expectEqual(@as(usize, 0), h.index("Card"));
    const moon = t.findText("Moon").?;
    const card = t.findText("Card").?;
    t.drag(moon.x + 2, moon.y + moon.h / 2, card.x + 2, card.y + 1);
    t.settle(0.2);
    try testing.expectEqual(@as(usize, 1), h.index("Moon"));
    try testing.expectEqual(@as(usize, 0), h.index("Card"));
    try testing.expectEqual(h.id("Moon"), h.doc.primarySelected().?.id);
}

test "a double-clicked layer is renamed in place; Escape cancels" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);

    const hill = t.findText("Hill").?;
    t.doubleClick(hill.x + 4, hill.y + hill.h / 2);
    t.frame();
    t.typeText("Meadow");
    t.key(.enter);
    t.settle(0.2);
    try testing.expectEqualStrings("Meadow", h.doc.find(h.id("Meadow")).?.name);
    try testing.expect(t.hasText("Meadow"));

    const moon = t.findText("Moon").?;
    t.doubleClick(moon.x + 4, moon.y + moon.h / 2);
    t.frame();
    t.typeText("Nope");
    t.key(.escape);
    t.settle(0.2);
    try testing.expect(t.hasText("Moon"));
}

test "arranging a selection keeps its members in order" {
    var d = try Document.example(testing.allocator);
    defer d.deinit();
    const a = d.shapes.items[1].id;
    const b = d.shapes.items[3].id;
    try d.select(a);
    try d.addToSelection(b);
    arrangeSelection(&d, .front);
    const n = d.shapes.items.len;
    try testing.expectEqual(n - 2, d.indexOf(a).?);
    try testing.expectEqual(n - 1, d.indexOf(b).?);
    try testing.expectEqual(@as(usize, 1), d.undo_stack.items.len);
    // Forward again at the top changes nothing and records nothing.
    arrangeSelection(&d, .forward);
    try testing.expectEqual(n - 1, d.indexOf(b).?);
    arrangeSelection(&d, .back);
    try testing.expectEqual(@as(usize, 0), d.indexOf(a).?);
    try testing.expectEqual(@as(usize, 1), d.indexOf(b).?);
}

test "hex colors parse in short, long and alpha forms" {
    try testing.expectEqual(document.Color{ .r = 0xFF, .g = 0x66, .b = 0x00 }, parseHex("#F60").?);
    try testing.expectEqual(document.Color.hex(0x3B82F6), parseHex("3b82f6").?);
    try testing.expectEqual(document.Color{ .r = 1, .g = 2, .b = 3, .a = 0x80 }, parseHex("01020380").?);
    try testing.expectEqual(@as(?document.Color, null), parseHex("12345"));
}
