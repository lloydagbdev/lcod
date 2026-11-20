//! The core level of `fugon --embed`: what a client that draws the editor itself needs, as `ext` ops of the protocol on the same connection and the
//! same editor as the host level (so a client can mix them: a core `insert`, then a `view`, shows the typing). Every op has a MessagePack map as its
//! payload and answers with a map; a payload that is not the map an op reads is `error.BadPayload` (the service answers `bad_request`), a key an op
//! does not know is skipped (a later version may add one), and an op that is not here is not known (`answer` says so with `false`).
//!
//! | op | payload | answer |
//! | --- | --- | --- |
//! | `actions` | `{}` | `{actions: [{id, label, group, available}]}`: the catalog (`editor.actions`), `group` the group's name, `available` for the caret now |
//! | `run` | `{action: id}` | `{ran: bool}`: runs the catalog action with the shared host code (`keymap.Ui.runBinding`), as the palette does; `ran` is false when it was not available. An unknown id is `BadPayload` |
//! | `insert` | `{text}` | `{}`: typed text at every caret (`Command.insert`) |
//! | `move` | `{to: offset}` | `{}`: one caret at the byte offset (clamped to the text) |
//! | `select` | `{anchor, head}` | `{}`: one selection (offsets clamped to the text) |
//! | `text` | `{}` | `{text, path: str or nil, dirty, selections: [[anchor, head]...], primary: index}`: the current buffer; a byte that is not valid UTF-8 is `U+FFFD` in the answer (a msgpack `str` is text), the buffer keeps it |
//! | `snapshot` | `{rows: n (24), top: line (0)}` | `{total_lines, line, col, rows: [{line, text, marks: [[start, end, kind]...]}]}`: what a host paints from: the visible lines from `top`, the decorations of each line (bytes from the line's start, `kind` the name of the decoration's kind) |
//!
//! A text that ends with a newline has one more line than it has lines of text: the empty line after the last newline. That is the editor's own
//! count (`total_lines` counts it, and its row may come among the rows), so a host paints the lines as they come and asks for the lines it has
//! room for. `snapshot`'s `top` is the first line it answers: the op scrolls the view there with the wheel's command (which moves no caret)
//! and leaves it there, so the host that asked for that region is showing it.
//!
//! `text`, `move` and `select` do not move the view: `text` asks the runtime for the document and its selections, and the commands `move` and
//! `select` run clamp their offsets to the text themselves.
//!
//! No op blocks and none writes more than the limits below allow.
const std = @import("std");
const protocol = @import("protocol");
const editor = @import("editor");
const keymap = @import("keymap");

const mp = protocol.msgpack;

pub const Error = error{BadPayload} || std.mem.Allocator.Error || mp.WriteError;

/// The most rows one `snapshot` answers: a host asks again for more, and the answer stays far under the protocol's frame limit.
pub const max_snapshot_rows: usize = 1000;

/// The rows a `snapshot` answers when the payload does not say: a screenful of a terminal, as the host level starts with.
const default_snapshot_rows: usize = 24;

/// The most pairs one payload may hold. Every op here reads at most two keys and a later version may add one or two; each pair costs at
/// least two bytes, so a map of more pairs than the bytes can hold is nonsense and a bound keeps a hostile map from being walked.
const max_payload_fields: usize = 16;

/// The largest line a payload's `top` may name. A protocol frame holds at most 16 MiB, so no text has more one-byte lines than this; a
/// bigger number is clamped to the end of the text, as a scroll is.
const max_snapshot_line: usize = 1 << 24;

/// Runs the op `op` with `payload` and writes its answer (one MessagePack map) into `out`. False, with nothing written, when there is no such op.
pub fn answer(
    gpa: std.mem.Allocator,
    rt: *editor.Runtime,
    ui: *keymap.Ui,
    op: []const u8,
    payload: []const u8,
    out: *mp.Writer,
) Error!bool {
    if (std.mem.eql(u8, op, "actions")) {
        var p = try Payload.init(payload);
        try skipAll(&p);
        try writeActions(rt, out);
        return true;
    }
    if (std.mem.eql(u8, op, "run")) {
        var p = try Payload.init(payload);
        var id: ?[]const u8 = null;
        while (try p.key()) |k| {
            if (std.mem.eql(u8, k, "action")) id = try p.str() else try p.skipValue();
        }
        try p.finish();
        const name = id orelse return error.BadPayload;
        const action = editor.actions.byId(name) orelse return error.BadPayload;
        // what the palette shows as applying now, and what `runBinding` checks before it runs: the same rule, not a second one
        const ran = rt.available(action.command);
        try ui.runBinding(gpa, rt, .{ .editor = name });
        try out.map(1);
        try out.str("ran");
        try out.boolean(ran);
        return true;
    }
    if (std.mem.eql(u8, op, "insert")) {
        var p = try Payload.init(payload);
        var text: ?[]const u8 = null;
        while (try p.key()) |k| {
            if (std.mem.eql(u8, k, "text")) text = try p.str() else try p.skipValue();
        }
        try p.finish();
        try rt.run(.{ .insert = text orelse return error.BadPayload });
        try out.map(0);
        return true;
    }
    if (std.mem.eql(u8, op, "move")) {
        var p = try Payload.init(payload);
        var to: ?u64 = null;
        while (try p.key()) |k| {
            if (std.mem.eql(u8, k, "to")) to = try p.uint() else try p.skipValue();
        }
        try p.finish();
        try moveTo(rt, to orelse return error.BadPayload);
        try out.map(0);
        return true;
    }
    if (std.mem.eql(u8, op, "select")) {
        var p = try Payload.init(payload);
        var anchor: ?u64 = null;
        var head: ?u64 = null;
        while (try p.key()) |k| {
            if (std.mem.eql(u8, k, "anchor")) {
                anchor = try p.uint();
            } else if (std.mem.eql(u8, k, "head")) {
                head = try p.uint();
            } else try p.skipValue();
        }
        try p.finish();
        try selectTo(rt, anchor orelse return error.BadPayload, head orelse return error.BadPayload);
        try out.map(0);
        return true;
    }
    if (std.mem.eql(u8, op, "text")) {
        var p = try Payload.init(payload);
        try skipAll(&p);
        try writeText(gpa, rt, out);
        return true;
    }
    if (std.mem.eql(u8, op, "snapshot")) {
        var p = try Payload.init(payload);
        var rows_req: usize = default_snapshot_rows;
        var top: usize = 0;
        while (try p.key()) |k| {
            if (std.mem.eql(u8, k, "rows")) {
                rows_req = @min(offsetOf(try p.uint()), max_snapshot_rows);
            } else if (std.mem.eql(u8, k, "top")) {
                top = @min(offsetOf(try p.uint()), max_snapshot_line);
            } else try p.skipValue();
        }
        try p.finish();
        try writeSnapshot(gpa, rt, rows_req, top, out);
        return true;
    }
    return false;
}

// ---- the payload -----------------------------------------------------------------------------------------------------------------------

/// One MessagePack map, read pair by pair: an op asks for each key with `key`, then reads its value with `str`, `uint` or `skipValue`.
/// Bytes that are not the map an op reads are `BadPayload`: not a map, more pairs than the bytes can hold, a key or a value of the wrong
/// type, or bytes after the map.
const Payload = struct {
    cur: mp.Cursor,
    left: usize,
    /// A key was read and its value has not been yet: asking for another key now would read a value as a key.
    pending: bool = false,

    fn init(bytes: []const u8) Error!Payload {
        var cur = mp.Cursor.init(bytes);
        const n = cur.readMapLen() catch |e| return decodeError(e);
        if (n > max_payload_fields) return error.BadPayload;
        // the shortest key and the shortest value are one byte each: a map of n pairs is never shorter than 2n bytes
        if (n > cur.remaining() / 2) return error.BadPayload;
        return .{ .cur = cur, .left = n };
    }

    /// The next key, or null when the map is done (its value follows).
    fn key(p: *Payload) Error!?[]const u8 {
        if (p.pending) return error.BadPayload;
        if (p.left == 0) return null;
        p.left -= 1;
        const k = p.cur.readStr() catch |e| return decodeError(e);
        p.pending = true;
        return k;
    }

    fn str(p: *Payload) Error![]const u8 {
        if (!p.pending) return error.BadPayload;
        const v = p.cur.readStr() catch |e| return decodeError(e);
        p.pending = false;
        return v;
    }

    fn uint(p: *Payload) Error!u64 {
        if (!p.pending) return error.BadPayload;
        const v = p.cur.readUint() catch |e| return decodeError(e);
        p.pending = false;
        return v;
    }

    fn skipValue(p: *Payload) Error!void {
        if (!p.pending) return error.BadPayload;
        p.cur.skip() catch |e| return decodeError(e);
        p.pending = false;
    }

    /// Nothing after the map: no pair left unread and no byte after it.
    fn finish(p: *Payload) Error!void {
        if (p.pending or p.left != 0 or p.cur.remaining() != 0) return error.BadPayload;
    }
};

/// A map whose keys an op does not know (they are skipped), such as the empty map of `actions` and `text`.
fn skipAll(p: *Payload) Error!void {
    while (try p.key()) |_| try p.skipValue();
    try p.finish();
}

/// Every read that fails is a payload the op cannot read, except running out of memory.
fn decodeError(e: mp.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadPayload,
    };
}

/// A payload offset as an index into the text: one too large for this machine is past any text, which the editor clamps.
fn offsetOf(v: u64) usize {
    return std.math.cast(usize, v) orelse std.math.maxInt(usize);
}

// ---- the catalog and the palette's rule -------------------------------------------------------------------------------------------------

fn writeActions(rt: *editor.Runtime, out: *mp.Writer) !void {
    try out.map(1);
    try out.str("actions");
    try out.array(editor.actions.catalog.len);
    for (&editor.actions.catalog) |*action| {
        try out.map(4);
        try out.str("id");
        try out.str(action.id);
        try out.str("label");
        try out.str(action.label);
        try out.str("group");
        try out.str(@tagName(action.group));
        try out.str("available");
        try out.boolean(rt.available(action.command));
    }
}

// ---- the carets --------------------------------------------------------------------------------------------------------------------------

/// Moves to `offset`: one caret, nothing selected. `Command.move`'s `to` motion clamps to the text.
fn moveTo(rt: *editor.Runtime, offset: u64) Error!void {
    try rt.run(.{ .move = .{ .to = offsetOf(offset) } });
}

/// One selection from `anchor` to `head`: a move to the anchor, then an extend to the head (`Command.move` then `Command.extend`, whose
/// `to` motion leaves one selection and clamps to the text).
fn selectTo(rt: *editor.Runtime, anchor: u64, head: u64) Error!void {
    try rt.run(.{ .move = .{ .to = offsetOf(anchor) } });
    try rt.run(.{ .extend = .{ .to = offsetOf(head) } });
}

// ---- the whole text ---------------------------------------------------------------------------------------------------------------------

/// Writes `s` as a MessagePack `str`, which must be UTF-8: each byte that is not part of a valid sequence becomes U+FFFD, one per
/// byte (the editor's text may be any bytes; the wire format's text cannot say so). An invalid byte is one cell on the screen too.
fn writeTextStr(gpa: std.mem.Allocator, out: *mp.Writer, s: []const u8) Error!void {
    if (std.unicode.utf8ValidateSlice(s)) return out.str(s);
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try clean.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            try clean.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        _ = std.unicode.utf8Decode(s[i..][0..n]) catch {
            try clean.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        try clean.appendSlice(gpa, s[i .. i + n]);
        i += n;
    }
    try out.str(clean.items);
}

/// The current buffer as the core level presents it: the bytes exactly (the newline at the end included), the path, whether it is changed,
/// and the selections in order with the primary one's index. Nothing here moves the view. Text that is not valid UTF-8 is written with
/// U+FFFD for each invalid byte (`writeTextStr`): a MessagePack `str` cannot carry it otherwise.
fn writeText(gpa: std.mem.Allocator, rt: *editor.Runtime, out: *mp.Writer) Error!void {
    const text = try rt.documentText(gpa);
    defer gpa.free(text);
    const sels = rt.selections();
    const primary = rt.primarySelection();

    try out.map(5);
    try out.str("text");
    try writeTextStr(gpa, out, text);
    try out.str("path");
    if (rt.currentPath()) |path| try out.str(path) else try out.nil();
    try out.str("dirty");
    try out.boolean(try currentDirty(gpa, rt));
    try out.str("selections");
    try out.array(sels.len);
    for (sels) |s| {
        try out.array(2);
        try out.uint(s.anchor);
        try out.uint(s.head);
    }
    try out.str("primary");
    try out.uint(primary);
}

/// Whether the current buffer has changes: from the buffer list, not a snapshot, because building a snapshot lays the view out and `text`
/// must not move the view.
fn currentDirty(gpa: std.mem.Allocator, rt: *const editor.Runtime) Error!bool {
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    for (infos) |info| {
        if (info.current) return info.dirty;
    }
    return false;
}

// ---- the snapshot -----------------------------------------------------------------------------------------------------------------------

fn writeSnapshot(gpa: std.mem.Allocator, rt: *editor.Runtime, rows_req: usize, top: usize, out: *mp.Writer) Error!void {
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    _ = try rt.snapshot(&snap, @max(rows_req, 1), 0);
    try scrollTo(rt, &snap, top);
    _ = try rt.snapshot(&snap, @max(rows_req, 1), 0);

    const rows = snap.rows();
    const shown = @min(rows.len, rows_req);

    try out.map(4);
    try out.str("total_lines");
    try out.uint(snap.total_lines);
    try out.str("line");
    try out.uint(snap.position.line);
    try out.str("col");
    try out.uint(snap.position.col);
    try out.str("rows");
    try out.array(shown);
    for (rows[0..shown]) |row| {
        try out.map(3);
        try out.str("line");
        try out.uint(row.line);
        try out.str("text");
        try writeTextStr(gpa, out, row.text);
        try out.str("marks");
        try out.array(row.decorations.len);
        for (row.decorations) |d| {
            try out.array(3);
            try out.uint(d.start);
            try out.uint(d.end);
            try out.str(@tagName(d.kind));
        }
    }
}

/// Moves the view so its first row is line `line`, clamped by the editor to the text: the wheel's command, which moves no caret.
fn scrollTo(rt: *editor.Runtime, snap: *const editor.Snapshot, line: usize) Error!void {
    const from = snap.top;
    if (from == line) return;
    // a distance no isize holds is past any text: the editor clamps the scroll at the last line either way
    const by: isize = if (line > from)
        std.math.cast(isize, line - from) orelse std.math.maxInt(isize)
    else
        -(std.math.cast(isize, from - line) orelse std.math.maxInt(isize));
    try rt.run(.{ .scroll_lines = by });
}

// ---- tests -----------------------------------------------------------------------------------------------------------------------------

test "a payload is one whole map, and lengths or bytes it cannot hold are refused" {
    const t = std.testing;
    // no map at all
    try t.expectError(error.BadPayload, Payload.init(""));
    try t.expectError(error.BadPayload, Payload.init("\x01"));
    // a map of three pairs with no room for any of them
    try t.expectError(error.BadPayload, Payload.init("\x83"));
    // a string longer than what is left of the payload
    var long = try Payload.init("\x81\xd9\x05ab");
    try t.expectError(error.BadPayload, long.key());
    // bytes after the map
    var trailing = try Payload.init("\x80\x00");
    try t.expectError(error.BadPayload, skipAll(&trailing));
    // a key the op does not know is skipped, its value too
    var p = try Payload.init("\x82\xa1k\x01\xa1v\xa1x");
    var seen: usize = 0;
    while (try p.key()) |k| {
        try t.expect(k.len == 1);
        try p.skipValue();
        seen += 1;
    }
    try p.finish();
    try t.expectEqual(@as(usize, 2), seen);
}
