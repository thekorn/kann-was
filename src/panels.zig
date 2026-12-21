//! The floating layers list and the properties inspector.
//! Both read the document every frame and change it only
//! through its own methods, so the canvas redraws from the same state and
//! every change can be undone.
//!
//!     state.panels.layers(c, &state.doc);     // left panel
//!     state.panels.inspector(c, &state.doc, state.source);  // right sidebar
//!
//! A typing burst in one field, a slider drag or a scrub of a field's label
//! is one undo step: the step starts at the first real change (a click into
//! a field records nothing) and ends when the field loses the keyboard or
//! the pointer is let go.
const std = @import("std");
const ui = @import("nanoui").ui;
const document = @import("document.zig");
const theme = @import("theme.zig");
const source = @import("source.zig");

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
    search: ui.TextBuffer = .{},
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
    /// The mode the user picked this frame, "" for none; the app draws
    /// the design in it once the frame is built.
    mode_request: ?[]const u8 = null,

    const Scrub = struct { field: Field, start: f32, from_x: f32 };

    pub fn deinit(p: *Panels) void {
        for (&p.bufs.values) |*b| b.deinit();
        p.search.deinit();
        p.* = .{};
    }

    pub fn closeLayers(p: *Panels, c: *ui.Context) void {
        if (p.focus == .rename or ui.focusedId(c) == p.search.last_id) {
            ui.focusId(c, 0);
            p.focus = null;
        }
        p.renaming = 0;
        p.search.clear();
    }

    pub fn closeInspector(p: *Panels, c: *ui.Context, doc: *Document) void {
        p.endSession(doc);
        p.scrub = null;
        if (p.focus != null and p.focus != .rename) {
            ui.focusId(c, 0);
            p.focus = null;
        }
    }

    // ---- layers ----------------------------------------------------------

    /// The layer list: top of the paint order first. Fills its parent.
    pub fn layers(p: *Panels, c: *ui.Context, doc: *Document) void {
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        header(c, "Layers", c.print("{d}", .{doc.shapes.items.len}));
        const inset = ui.div(c).wFull().px(theme.inset).pb(8);
        const filter = ui.div(c).row().wFull().h(30).px(8).gap(6).itemsCenter().rounded(8).bg(theme.input_bg);
        ui.icon(c, "magnifyingglass", .{ .size = 13, .color = theme.muted });
        const escape = p.search.last_id != 0 and ui.focusedId(c) == p.search.last_id and c.input.key == .escape;
        const result = ui.textField(c, &p.search, .{ .width = .fill, .size = theme.font_size, .bare = true, .placeholder = "Search layers", .select_all_on_focus = true });
        if (result.focused) _ = filter.border(theme.accent);
        if (escape) p.search.clear();
        filter.end();
        inset.end();

        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .xy(theme.inset - 2, 0), .gap = 1, .scrollbar = .{ .overlay = theme.muted } });
        if (doc.shapes.items.len == 0) {
            ui.column(c, .{ .width = .fill, .padding = .xy(6, 16), .gap = 4 });
            ui.text(c, "No layers yet", .{ .size = theme.font_size, .color = theme.text });
            ui.text(c, "Draw a rectangle, ellipse or text on the canvas.", .{ .size = theme.font_size, .color = theme.muted, .wrap = true });
            ui.end(c);
        }
        var renaming_seen = false;
        var first: ?Id = null;
        var i = doc.shapes.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= doc.shapes.items.len) continue; // a row's action removed shapes
            const s = doc.shapes.items[i];
            if (std.ascii.findIgnoreCase(s.name, p.search.text()) == null) continue;
            if (first == null) first = s.id;
            p.layerRow(c, doc, i);
            if (i < doc.shapes.items.len and doc.shapes.items[i].id == p.renaming) renaming_seen = true;
        }
        if (first) |id| {
            if (result.submitted) {
                doc.select(id) catch |e| report(e);
                ui.focusId(c, 0);
            }
        } else if (doc.shapes.items.len > 0) {
            ui.text(c, "No matching layers", .{ .size = theme.font_size, .color = theme.muted });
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
            selectFromList(c, doc, id);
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
    /// Under a value that comes from a design token, `src` names the token
    /// and the aliases it resolves through.
    pub fn inspector(p: *Panels, c: *ui.Context, doc: *Document, src: *source.Source) void {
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
            const modes = src.modes(c.alloc()) catch &.{};
            if (modes.len > 0) {
                section(c, "Mode");
                modeRow(p, c, modes, src.activeMode());
            }
            ui.end(c);
            p.focus = focused;
            p.endUnlessActive(c, doc);
            return;
        };
        const n = doc.selection.items.len;
        const kind = s.kind;

        if (n > 1) header(c, c.print("{d} layers", .{n}), "") else header(c, kindLabel(kind), "");
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .{ .left = 16, .right = 16, .bottom = 16 }, .gap = 7, .scrollbar = .{ .overlay = theme.muted } });
        defer ui.end(c);

        if (n == 1) {
            const name = ui.div(c).row().wFull().itemsCenter();
            ui.text(c, "Name", .{ .size = theme.font_size, .color = theme.muted });
            ui.spacer(c);
            const field = ui.div(c).w(152);
            if (p.textInput(c, doc, .name, s.name, .{ .placeholder = "Name" })) |v| p.apply(doc, .name, .{ .str = v });
            if (p.focus == .name) focused = .name;
            field.end();
            name.end();
        }

        section(c, "Size");
        p.numberField(c, doc, .w, "Width", s.w, &focused);
        tokenRow(c, src, s.*, .width);
        p.numberField(c, doc, .h, "Height", s.h, &focused);
        tokenRow(c, src, s.*, .height);
        section(c, "Position");
        p.numberField(c, doc, .x, "X", s.x, &focused);
        tokenRow(c, src, s.*, .left);
        p.numberField(c, doc, .y, "Y", s.y, &focused);
        tokenRow(c, src, s.*, .top);

        section(c, "Appearance");
        p.opacityRow(c, doc, s.opacity);
        tokenRow(c, src, s.*, .opacity);
        if (kind == .rect) {
            p.numberField(c, doc, .radius, "Radius", s.corner_radius, &focused);
            tokenRow(c, src, s.*, .corner_radius);
        }

        section(c, if (kind == .text) "Color" else "Fill");
        p.fillRows(c, doc, s.fill, tokenChain(c, src, s.*, .fill), &focused);

        if (kind == .text) {
            section(c, "Text");
            if (p.textInput(c, doc, .text, s.text, .{ .placeholder = "Text", .multiline = true, .max_lines = 6 })) |v| p.apply(doc, .text, .{ .str = v });
            if (p.focus == .text) focused = .text;
            tokenRow(c, src, s.*, .contents);
            p.numberField(c, doc, .font_size, "Font size", s.font_size, &focused);
            tokenRow(c, src, s.*, .font_size);
            alignRow(c, doc, s.text_align);
        }

        p.focus = focused;
        p.endUnlessActive(c, doc);
    }

    fn numberField(p: *Panels, c: *ui.Context, doc: *Document, field: Field, label_text: []const u8, value: f32, focused: *?Field) void {
        const row = ui.div(c).row().wFull().h(theme.row_height).gap(6).itemsCenter();
        defer row.end();

        // The label is a handle: dragging it left or right changes the value.
        const handle = c.open(.{ .height = .fill, .padding = .{ .right = 8 }, .justify = .center, .min_width = 24 }, null);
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

        ui.spacer(c);
        const frame = ui.div(c).w(78).hFull().px(10).justifyCenter().rounded(theme.radius).bg(theme.input_bg);
        const buf = p.bufs.getPtr(field);
        if (p.focus != field) syncBuffer(buf, formatNumber(c, value));
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .mono = true, .label = label_text, .filter = numberChar });
        frame.end();
        const unit = ui.div(c).w(34).hFull().center().rounded(theme.radius).bg(theme.input_bg);
        ui.text(c, "pt", .{ .size = theme.font_size, .color = theme.text });
        unit.end();
        if (r.focused) {
            focused.* = field;
            _ = frame.border(theme.accent);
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
        ui.text(c, "Opacity", .{ .size = theme.font_size, .color = theme.muted });
        var v = opacity;
        ui.column(c, .{ .grow = 1, .width = .{ .px = 0 } });
        if (ui.slider(c, &v, .{ .width = .fill, .label = "Opacity" })) p.apply(doc, .opacity, .{ .num = @round(v * 100) / 100 });
        ui.end(c);
        ui.row(c, .{ .width = .{ .px = 58 }, .height = .fill, .align_items = .center, .justify = .center, .radius = theme.radius, .background = theme.input_bg });
        ui.textf(c, .{ .size = theme.font_size, .color = theme.text }, "{d:.0}%", .{opacity * 100});
        ui.end(c);
    }

    fn fillRows(p: *Panels, c: *ui.Context, doc: *Document, fill: ?document.Color, tokens: []const source.TokenRef, focused: *?Field) void {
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
            tokenChips(c, tokens);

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
                .num => |n| switch (field) {
                    // X and Y carry a frame's children along.
                    .x => doc.moveTo(id, n, s.y) catch |e| report(e),
                    .y => doc.moveTo(id, s.x, n) catch |e| report(e),
                    else => {
                        const shape = doc.edit(id) catch |e| return report(e);
                        numberSlot(shape, field).* = clampField(field, n);
                    },
                },
                .color => |col| (doc.edit(id) catch |e| return report(e)).fill = col,
            }
        }
    }

    pub fn endSession(p: *Panels, doc: *Document) void {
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

fn selectFromList(c: *ui.Context, doc: *Document, id: Id) void {
    if (c.input.adding()) {
        doc.toggleSelected(id) catch |e| report(e);
    } else if (c.input.shift) {
        doc.selectRange(id) catch |e| report(e);
    } else {
        doc.select(id) catch |e| report(e);
    }
}

fn dropLayer(doc: *Document, dragged: Id, target: usize, above: bool) void {
    if (doc.indexOf(dragged) == target) return;
    doc.moveLayer(dragged, target, above) catch |e| report(e);
    doc.select(dragged) catch |e| report(e);
}

/// Forward, backward, front, back, duplicate and delete for the selection.
pub fn arrangeBar(c: *ui.Context, doc: *Document) void {
    ui.row(c, .{ .width = .fill, .padding = .xy(theme.inset, 4), .gap = 2, .align_items = .center });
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

fn arrangeSelection(doc: *Document, how: document.Arrange) void {
    doc.arrangeSelection(how) catch |e| report(e);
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
    ui.row(c, .{ .width = .fill, .padding = .{ .top = 12, .bottom = 4 } });
    defer ui.end(c);
    ui.text(c, title, .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
}

fn alignRow(c: *ui.Context, doc: *Document, current: document.TextAlign) void {
    ui.row(c, .{ .width = .fill, .padding = .all(2), .gap = 2, .radius = theme.radius, .background = theme.input_bg });
    defer ui.end(c);
    inline for (.{ .left, .center, .right }, .{ "Left", "Center", "Right" }) |a, name| {
        const on = current == a;
        const seg = c.open(.{ .grow = 1, .width = .{ .px = 0 }, .height = .{ .px = theme.row_height - 4 }, .radius = theme.radius - 2, .align_items = .center, .justify = .center, .background = if (on) theme.text else null }, null);
        const hit = c.interact(seg, .{});
        if (hit.hovered and !on) c.node(seg).style.background = theme.hover_bg.alpha(0.5);
        ui.text(c, name, .{ .size = theme.font_size, .color = if (on) .white else theme.muted, .weight = if (on) .medium else .regular });
        ui.end(c);
        if (hit.clicked and !on) setAlign(doc, a);
    }
}

/// The design's modes, and its tokens' own values as Default: the one it
/// is drawn in marked, the others to pick.
fn modeRow(p: *Panels, c: *ui.Context, modes: []const []const u8, current: []const u8) void {
    ui.row(c, .{ .width = .fill, .padding = .all(2), .gap = 2, .radius = theme.radius, .background = theme.input_bg });
    defer ui.end(c);
    for (0..modes.len + 1) |i| {
        const name = if (i == 0) "" else modes[i - 1];
        const on = std.mem.eql(u8, name, current);
        const seg = c.open(.{ .grow = 1, .width = .{ .px = 0 }, .height = .{ .px = theme.row_height - 4 }, .radius = theme.radius - 2, .align_items = .center, .justify = .center, .background = if (on) theme.text else null }, null);
        const hit = c.interact(seg, .{});
        if (hit.hovered and !on) c.node(seg).style.background = theme.hover_bg.alpha(0.5);
        ui.text(c, if (i == 0) "Default" else name, .{ .size = theme.font_size, .color = if (on) .white else theme.muted, .weight = if (on) .medium else .regular });
        ui.end(c);
        if (hit.clicked and !on) p.mode_request = name;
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

/// The tokens behind `s`'s value for `key`, for this frame.
fn tokenChain(c: *ui.Context, src: *source.Source, s: Shape, key: source.Key) []const source.TokenRef {
    return source.tokenChain(src, c.alloc(), s, key) catch &.{};
}

/// Names the token behind `s`'s value for `key`, if any, under its field.
fn tokenRow(c: *ui.Context, src: *source.Source, s: Shape, key: source.Key) void {
    tokenChips(c, tokenChain(c, src, s, key));
}

/// The token a value refers to, then each alias in the order it resolves,
/// such as colors.accent → colors.coral. Nothing for a plain value.
fn tokenChips(c: *ui.Context, tokens: []const source.TokenRef) void {
    if (tokens.len == 0) return;
    ui.row(c, .{ .width = .fill, .gap = 5, .align_items = .center, .padding = .{ .bottom = 2 } });
    defer ui.end(c);
    for (tokens, 0..) |t, i| {
        if (i > 0) ui.icon(c, "arrow.right", .{ .size = 10, .color = theme.muted });
        ui.row(c, .{ .padding = .xy(7, 3), .radius = 5, .background = theme.accent.alpha(0.1) });
        ui.text(c, c.print("{s}.{s}", .{ t.group, t.name }), .{ .size = theme.font_size - 1, .mono = true, .color = theme.accent });
        ui.end(c);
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
        .vector => "pencil",
    };
}

fn kindLabel(kind: document.Kind) []const u8 {
    return switch (kind) {
        .rect => "Rectangle",
        .ellipse => "Ellipse",
        .text => "Text",
        .vector => "Vector",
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
    source: *source.Source,
    panels: Panels = .{},

    fn view(h: *Host, c: *ui.Context) void {
        ui.row(c, .{ .width = .fill, .height = .fill, .background = theme.canvas_bg });
        defer ui.end(c);
        ui.column(c, .{ .width = .{ .px = theme.layers_width }, .height = .fill, .background = theme.panel_bg });
        h.panels.layers(c, &h.doc);
        ui.end(c);
        ui.column(c, .{ .grow = 1, .height = .fill });
        ui.end(c);
        ui.column(c, .{ .width = .{ .px = theme.inspector_width }, .height = .fill, .background = theme.panel_bg });
        h.panels.inspector(c, &h.doc, h.source);
        ui.end(c);
    }

    fn init(t: *ui.Tester, h: *Host) !void {
        const doc = try Document.example(testing.allocator);
        h.* = .{ .doc = doc, .source = try source.Source.create(testing.allocator) };
        try t.init(testing.allocator, .init(h, view), .{ .width = 900, .height = 640 });
        t.settle(0.2);
    }

    /// Opens a design written after its `kannwas 2` line.
    fn open(t: *ui.Tester, h: *Host, text: []const u8) !void {
        const doc, const src = try source.read(testing.allocator, text, 2, null);
        h.* = .{ .doc = doc, .source = src };
        try t.init(testing.allocator, .init(h, view), .{ .width = 900, .height = 640 });
        t.settle(0.2);
    }

    fn deinit(t: *ui.Tester, h: *Host) void {
        t.deinit();
        h.panels.deinit();
        h.doc.deinit();
        h.source.destroy();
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

fn fillOf(h: *Host, name: []const u8) ?document.Color {
    return h.doc.find(h.id(name)).?.fill;
}

/// Types `text` over all of the focused field's text, which is `now`.
fn retypeFocused(t: *ui.Tester, now: []const u8, text: []const u8) void {
    t.textOps(&.{.{ .select = .{ .anchor = 0, .caret = now.len } }});
    t.typeText(text);
    t.frame();
}

/// Selects all of a field's text and types `text` over it.
fn retype(t: *ui.Tester, shown: []const u8, text: []const u8) !void {
    const r = t.findText(shown) orelse return error.TestNoSuchField;
    t.doubleClick(r.x + r.w / 2, r.y + r.h / 2);
    t.typeText(text);
    t.frame();
}

test "the inspector names the tokens behind a value in the order they resolve, until an edit replaces them" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.open(&t, &h,
        \\colors = tokens {coral: #FF6B4A, accent: coral}
        \\brand = tokens {primary: colors.accent}
        \\sizes = tokens {radius: 12}
        \\copy = tokens {title: "Hi", confirm: "Go"}
        \\button = frame {
        \\  left: 0, top: 600, width: 100, height: 40, fill: brand.primary, corner-radius: sizes.radius
        \\  label = text {width: 100, height: 20, contents: copy.title}
        \\}
        \\sun = ellipse {left: 500, top: 100, width: 320, height: 320, fill: colors.accent}
        \\ok = frame : button {
        \\  label {contents: copy.confirm}
        \\}
        \\
    );
    defer Host.deinit(&t, &h);

    try h.doc.select(h.id("sun"));
    t.settle(0.2);
    const accent = t.findText("colors.accent") orelse return error.TestNoToken;
    const coral = t.findText("colors.coral") orelse return error.TestNoAlias;
    try testing.expect(accent.x < coral.x and accent.y == coral.y);
    try testing.expect(!t.hasText("brand.primary")); // the 320s are plain

    // Another color replaces the reference, also in a save; undoing
    // brings it back, as the next save would.
    try retype(&t, "FF6B4A", "3B82F6");
    t.key(.enter);
    t.settle(0.2);
    try testing.expect(!t.hasText("colors.accent") and !t.hasText("colors.coral"));
    var saved: std.Io.Writer.Allocating = .init(testing.allocator);
    defer saved.deinit();
    try source.write(h.source, &h.doc, &saved.writer);
    t.settle(0.2);
    try testing.expect(!t.hasText("colors.accent"));
    _ = try h.doc.undo();
    t.settle(0.2);
    try testing.expect(t.hasText("colors.accent") and t.hasText("colors.coral"));

    // An instance takes its component's tokens, across groups.
    try h.doc.select(h.id("ok"));
    t.settle(0.2);
    const order = [_][]const u8{ "brand.primary", "colors.accent", "colors.coral" };
    for (order[1..], order[0..2]) |later, earlier| try testing.expect(t.findText(earlier).?.x < t.findText(later).?.x);
    try testing.expect(t.hasText("sizes.radius"));

    // Its part shows its own override, not the component's token.
    var label: Id = 0;
    for (h.doc.shapes.items) |s| if (std.mem.eql(u8, s.name, "label")) {
        label = s.id;
    };
    try h.doc.select(label);
    t.settle(0.2);
    try testing.expectEqualStrings("Go", h.doc.find(label).?.text);
    try testing.expect(t.hasText("copy.confirm") and !t.hasText("copy.title"));
}

test "a typed hex color fills every selected shape; it keeps only hex digits" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try h.doc.select(h.id("Sun"));
    try h.doc.addToSelection(h.id("Moon"));
    t.settle(0.2);
    try testing.expect(t.hasText("2 layers"));
    try testing.expect(t.hasText("F2C14E")); // Moon, the primary

    try retype(&t, "F2C14E", "#3b82fg6"); // '#' and 'g' are dropped, letters capitalized
    try testing.expect(t.hasText("3B82F6"));
    try testing.expectEqual(document.Color.hex(0x3B82F6), fillOf(&h, "Sun").?);
    try testing.expectEqual(document.Color.hex(0x3B82F6), fillOf(&h, "Moon").?);
    try retype(&t, "3B82F6", "11223380");
    try testing.expectEqual(document.Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x80 }, fillOf(&h, "Moon").?);
    try retype(&t, "11223380", "12345"); // not a color: the fill stays
    try testing.expectEqual(document.Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x80 }, fillOf(&h, "Moon").?);
    t.key(.enter);
    t.settle(0.2);
    try testing.expect(t.hasText("11223380")); // the field shows the fill again

    // One typing session, one undo step for both shapes.
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expectEqual(document.Color.hex(0xFF6B4A), fillOf(&h, "Sun").?);
    try testing.expectEqual(document.Color.hex(0xF2C14E), fillOf(&h, "Moon").?);
}

fn findIcon(t: *ui.Tester, name: []const u8) ?ui.Rect {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |i| if (std.mem.eql(u8, i.name, name)) return n.rect,
        else => {},
    };
    return null;
}

fn clickAt(t: *ui.Tester, r: ui.Rect) void {
    t.click(r.x + r.w / 2, r.y + r.h / 2);
}

test "a swatch keeps the fill's alpha, and a fill can be removed and added back" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const sun = h.id("Sun");
    (try h.doc.edit(sun)).fill.?.a = 0x80;
    try h.doc.select(sun);
    t.settle(0.2);

    const green = toUi(document.Color.hex(0x3FB27F));
    var swatch: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.rect.w == 20 and n.style.background != null and std.meta.eql(n.style.background.?, green)) {
        swatch = n.rect;
    };
    clickAt(&t, swatch orelse return error.TestNoSwatch);
    try testing.expectEqual(document.Color{ .r = 0x3F, .g = 0xB2, .b = 0x7F, .a = 0x80 }, fillOf(&h, "Sun").?);

    clickAt(&t, findIcon(&t, "minus") orelse return error.TestNoButton);
    t.settle(0.2);
    try testing.expectEqual(@as(?document.Color, null), fillOf(&h, "Sun"));
    try testing.expect(t.hasText("No fill"));
    clickAt(&t, findIcon(&t, "plus") orelse return error.TestNoButton);
    t.settle(0.2);
    try testing.expectEqual(document.Color.hex(0xD9D4CC), fillOf(&h, "Sun").?);
    _ = try h.doc.undo();
    try testing.expectEqual(@as(?document.Color, null), fillOf(&h, "Sun"));
}

test "alignment buttons align the selected text layers and skip other shapes" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try h.doc.select(h.id("Sun"));
    try h.doc.addToSelection(h.id("Body"));
    try h.doc.addToSelection(h.id("Title")); // the primary is text: the buttons show
    t.settle(0.2);

    try t.clickText("Right");
    try testing.expectEqual(document.TextAlign.right, h.doc.find(h.id("Title")).?.text_align);
    try testing.expectEqual(document.TextAlign.right, h.doc.find(h.id("Body")).?.text_align);
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    t.settle(0.2);
    try t.clickText("Right"); // already right: nothing to record
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expectEqual(document.TextAlign.left, h.doc.find(h.id("Body")).?.text_align);

    try h.doc.select(h.id("Sun"));
    t.settle(0.2);
    try testing.expect(!t.hasText("Center")); // no text, no alignment
}

test "number fields step with arrows, take commas, refuse junk and clamp sizes" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const hill = h.id("Hill");
    try h.doc.select(hill);
    t.settle(0.2);

    const width = t.findText("440").?;
    t.click(width.x + width.w / 2, width.y + width.h / 2);
    t.key(.up);
    try testing.expectEqual(@as(f32, 441), h.doc.find(hill).?.w);
    t.setMods(.{ .shift = true });
    t.key(.up);
    t.setMods(.{});
    try testing.expectEqual(@as(f32, 451), h.doc.find(hill).?.w);
    t.key(.down);
    try testing.expectEqual(@as(f32, 450), h.doc.find(hill).?.w);

    retypeFocused(&t, "450", "12,5x"); // a decimal comma reads as a point
    try testing.expectEqual(@as(f32, 12.5), h.doc.find(hill).?.w);
    retypeFocused(&t, "12.5", "-");
    try testing.expectEqual(@as(f32, 12.5), h.doc.find(hill).?.w);
    retypeFocused(&t, "-", "-30"); // a size never goes below one point
    try testing.expectEqual(@as(f32, 1), h.doc.find(hill).?.w);
    t.key(.enter);
    t.settle(0.2);
    try testing.expect(t.hasText("1"));
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expectEqual(@as(f32, 440), h.doc.find(hill).?.w);
}

test "dragging a field's label scrubs its value, ten times faster with Shift" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const hill = h.id("Hill");
    try h.doc.select(hill);
    t.settle(0.2);

    const label = t.findText("X").?;
    const y = label.y + label.h / 2;
    t.drag(label.x + 2, y, label.x + 42, y); // 2 points per step
    t.settle(0.2);
    try testing.expectEqual(@as(f32, 720), h.doc.find(hill).?.x);
    try testing.expect(t.hasText("720"));
    t.setMods(.{ .shift = true });
    t.drag(label.x + 2, y, label.x - 2, y);
    t.setMods(.{});
    t.settle(0.2);
    try testing.expectEqual(@as(f32, 700), h.doc.find(hill).?.x);
    try testing.expectEqual(@as(usize, 2), h.doc.undo_stack.items.len);
}

test "the text box edits a text layer's lines; Shift-Return adds a line" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const title = h.id("Title");
    try h.doc.select(title);
    t.settle(0.2);

    const r = t.findText("Design anything.").?;
    t.click(r.x + r.w - 1, r.y + r.h / 2); // at the end
    t.typeText(" Now");
    t.setMods(.{ .shift = true });
    t.key(.enter);
    t.setMods(.{});
    t.typeText("go");
    t.key(.enter); // Return alone submits and adds nothing
    t.frame();
    try testing.expectEqualStrings("Design anything. Now\ngo", h.doc.find(title).?.text);
    t.click(450, 300); // the keyboard leaves: one step
    t.settle(0.2);
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
}

test "a layer row's eye and lock hide and lock it, each one undo step" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const moon = h.id("Moon");
    try testing.expect(findIcon(&t, "eye.slash") == null); // only on hover

    try t.hoverText("Moon");
    clickAt(&t, findIcon(&t, "eye.slash") orelse return error.TestNoToggle);
    try testing.expect(!h.doc.find(moon).?.visible);
    clickAt(&t, findIcon(&t, "lock.open") orelse return error.TestNoToggle);
    try testing.expect(h.doc.find(moon).?.locked);
    t.moveTo(450, 300);
    t.settle(0.2);
    // Hidden and locked rows keep showing both, so they can be undone.
    try testing.expect(findIcon(&t, "lock.fill") != null and findIcon(&t, "eye.slash") != null);
    try testing.expectEqual(@as(usize, 2), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expect(!h.doc.find(moon).?.locked and !h.doc.find(moon).?.visible);
}

test "a search that matches nothing says so, and Escape clears it" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try t.clickText("Search layers");
    t.typeText("zzz");
    t.settle(0.2);
    try testing.expect(t.hasText("No matching layers"));
    try testing.expect(!t.hasText("Moon"));
    t.key(.escape);
    t.settle(0.2);
    try testing.expect(t.hasText("Moon"));
    try testing.expect(!t.hasText("No matching layers"));
}
