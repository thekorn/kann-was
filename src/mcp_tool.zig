//! What an MCP tool module (`mcp_read.zig`, `mcp_edit.zig`) gives the
//! server and what it gets from it, without any UI dependency so the tools
//! test without a window.
//!
//! The server builds a `Live` from the running editor on the UI thread for
//! each call, calls the tool there, and sends `Result.ok` as both
//! `structuredContent` and one text block, or `Result.fail` as an error
//! result (`isError: true`).
//!
//! Identifiers shared by every tool:
//! - a layer is its document `Id`, the JSON number `id`; tools that take a
//!   layer also accept its v2 `path`, such as "ok/label" (see
//!   `mcp_read.resolveLayer`);
//! - a token is "group.name", as v2 references write it;
//! - a component is the v2 name of its top-level layer.
//! Ids are stable while a design is open and start afresh when another
//! design is opened.

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const storage = @import("storage.zig");

/// The design the editor shows right now, including unsaved work.
pub const Live = struct {
    gpa: Allocator,
    doc: *document.Document,
    /// The authored v2 structure `doc` was opened from; saving merges into it.
    source: *storage.Source,
    /// The file the design was opened from or last saved to.
    path: ?[]const u8 = null,
    /// `doc.revision` at the last open or save; any other revision is unsaved.
    saved_revision: u64 = 0,
    /// The text layer being typed into on the canvas, whose new text is
    /// `editing_text` and not yet in `doc`.
    editing: ?document.Id = null,
    editing_text: []const u8 = "",

    pub fn unsaved(l: *const Live) bool {
        return l.doc.revision != l.saved_revision;
    }
};

/// A tool's answer: a JSON object as text, or a message saying what went
/// wrong in the caller's terms, such as "no layer with id 42".
pub const Result = union(enum) {
    ok: []const u8,
    fail: []const u8,
};

/// `call` allocates its result and anything else from `arena`, which the
/// server frees after sending the response. `args` is the call's
/// `arguments` object, or `.null` when there is none.
pub const Call = *const fn (live: *Live, arena: Allocator, args: std.json.Value) Allocator.Error!Result;

pub const Tool = struct {
    name: []const u8,
    title: []const u8,
    description: []const u8,
    /// JSON Schema of `arguments`, as JSON text.
    input_schema: []const u8,
    /// JSON Schema of `Result.ok`, as JSON text, when the tool declares one.
    output_schema: ?[]const u8 = null,
    /// Sent as `annotations.readOnlyHint`.
    read_only: bool,
    /// Sent as `annotations.destructiveHint`: the call may delete or
    /// overwrite work.
    destructive: bool = false,
    /// Sent as `annotations.idempotentHint`: repeating the call with the
    /// same arguments changes nothing more.
    idempotent: bool = false,
    call: Call,
};
