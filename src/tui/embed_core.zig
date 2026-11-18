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
//! | `text` | `{}` | `{text, path: str or nil, dirty, selections: [[anchor, head]...], primary: index}`: the current buffer |
//! | `snapshot` | `{rows: n (24), top: line (0)}` | `{total_lines, line, col, rows: [{line, text, marks: [[start, end, kind]...]}]}`: what a host paints from: the visible lines from `top`, the decorations of each line (bytes from the line's start, `kind` the name of the decoration's kind) |
//!
//! A text that ends with a newline has one more line in the snapshot than it has lines of text: the empty line after the last newline. A host
//! paints lines, and a newline ends a line rather than starting one, so that line is not one of them: `snapshot` leaves it out (and does not count
//! it in `total_lines`), and `move`/`select` clamp their offsets before it. `text` still answers the bytes exactly, the newline included.
//!
//! No op blocks and none writes more than the limits below allow.
const std = @import("std");
const protocol = @import("protocol");
const editor = @import("editor");
const keymap = @import("keymap");

const mp = protocol.msgpack;

pub const Error = error{BadPayload} || std.mem.Allocator.Error || mp.WriteError;

/// Reading the whole text for `text`, `move` or `select` can also fail because there is too much of it to hold in one answer (see
/// `max_text_lines`): that is not a payload the caller can fix, so it is its own error and the op decides what to make of it.
const ReadError = Error || error{TextTooLong};

/// The most rows one `snapshot` answers: a host asks again for more, and the answer stays far under the protocol's frame limit.
pub const max_snapshot_rows: usize = 1000;

/// The rows a `snapshot` answers when the payload does not say: a screenful of a terminal, as the host level starts with.
const default_snapshot_rows: usize = 24;

/// The most pairs one payload may hold. Every op here reads at most two keys and a later version may add one or two; each pair costs at
/// least two bytes, so a map of more pairs than the bytes can hold is nonsense and a bound keeps a hostile map from being walked.
const max_payload_fields: usize = 16;

/// The most lines a `text`, `move` or `select` reads: the whole text travels in one answer and is read through a snapshot that keeps a
/// row (its text, ranges and decorations) per line, so past this the op would spend hundreds of megabytes on one request. A text with more
/// lines is not one an embedded client asks for whole.
const max_text_lines: usize = 100_000;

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
        try moveTo(gpa, rt, to orelse return error.BadPayload);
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
        try selectTo(gpa, rt, anchor orelse return error.BadPayload, head orelse return error.BadPayload);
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

/// Moves to `offset`: one caret, nothing selected. The offset stops before the empty line a final newline leaves (see the module doc).
fn moveTo(gpa: std.mem.Allocator, rt: *editor.Runtime, offset: u64) Error!void {
    const cap = maxOffset(gpa, rt) catch |e| switch (e) {
        // too many lines to read: the editor's own clamp is the only one left, and it is right for every offset it can see
        error.TextTooLong => std.math.maxInt(usize),
        else => |x| return x,
    };
    try rt.run(.{ .move = .{ .to = @min(offsetOf(offset), cap) } });
}

/// One selection from `anchor` to `head`: a move to the anchor, then an extend to the head (`Command.move` then `Command.extend`, whose
/// `to` motion leaves one selection and clamps to the text).
fn selectTo(gpa: std.mem.Allocator, rt: *editor.Runtime, anchor: u64, head: u64) Error!void {
    const cap = maxOffset(gpa, rt) catch |e| switch (e) {
        error.TextTooLong => std.math.maxInt(usize),
        else => |x| return x,
    };
    try rt.run(.{ .move = .{ .to = @min(offsetOf(anchor), cap) } });
    try rt.run(.{ .extend = .{ .to = @min(offsetOf(head), cap) } });
}

/// Where an offset past the end of the text stops: the text's length without the empty line a final newline leaves.
fn maxOffset(gpa: std.mem.Allocator, rt: *editor.Runtime) ReadError!usize {
    var w = Whole.init(gpa);
    defer w.deinit(gpa);
    try readWhole(gpa, rt, &w);
    return w.length();
}

// ---- the whole text ---------------------------------------------------------------------------------------------------------------------

/// The current buffer as the core level presents it: the bytes exactly (the newline at the end included), the offset each line starts at,
/// and the snapshot the text is copied out of (whose rows the selections are read from, and whose `path` and `dirty` the answer carries).
/// The seam has no accessor for the whole text or for the selections, so both are read from the snapshot the runtime hands out.
const Whole = struct {
    snap: editor.Snapshot,
    body: std.ArrayList(u8) = .empty,
    starts: std.ArrayList(usize) = .empty,

    fn init(gpa: std.mem.Allocator) Whole {
        return .{ .snap = editor.Snapshot.init(gpa) };
    }

    fn deinit(w: *Whole, gpa: std.mem.Allocator) void {
        w.body.deinit(gpa);
        w.starts.deinit(gpa);
        w.snap.deinit();
    }

    /// The length the core level's offsets stop at: the text without the empty line a final newline leaves (see the module doc).
    fn length(w: *const Whole) usize {
        const n = w.body.items.len;
        return if (n > 0 and w.body.items[n - 1] == '\n') n - 1 else n;
    }
};

/// Copies every line of the current buffer into `w`. The view is scrolled to the first line while the snapshot is read (a snapshot only
/// holds the lines the view shows) and back afterwards; the visible size ends as the text's length in lines, which the next draw or
/// snapshot resets. `TextTooLong` past `max_text_lines`.
fn readWhole(gpa: std.mem.Allocator, rt: *editor.Runtime, w: *Whole) ReadError!void {
    _ = try rt.snapshot(&w.snap, 1, 0); // the line count and the view's place, cheaply
    const lines = w.snap.total_lines;
    if (lines > max_text_lines) return error.TextTooLong;
    const top = w.snap.top;

    try scrollTo(rt, &w.snap, 0);
    _ = try rt.snapshot(&w.snap, lines, 0);
    const rows = w.snap.rows();
    try w.body.ensureTotalCapacity(gpa, @max(lines, 1));
    try w.starts.ensureTotalCapacity(gpa, rows.len);
    for (rows, 0..) |row, i| {
        w.starts.appendAssumeCapacity(w.body.items.len);
        try w.body.appendSlice(gpa, row.text);
        if (i + 1 < rows.len) try w.body.append(gpa, '\n');
    }
    // the rows stay in the snapshot after the editor's view moves: nothing below points into the editor
    if (top != 0) try scrollTo(rt, &w.snap, top);
}

fn writeText(gpa: std.mem.Allocator, rt: *editor.Runtime, out: *mp.Writer) Error!void {
    var w = Whole.init(gpa);
    defer w.deinit(gpa);
    readWhole(gpa, rt, &w) catch |e| switch (e) {
        // one answer cannot hold it: `text` has no shorter form to give
        error.TextTooLong => return error.BadPayload,
        else => |x| return x,
    };
    const rows = w.snap.rows();

    // The heads of the selections, from the rows: the primary one where the snapshot says it is, the others from the extra carets. The
    // selections are sorted by position, so sorting the heads by offset gives their order, and the primary head's index is `primary`.
    var heads: std.ArrayList(Head) = .empty;
    defer heads.deinit(gpa);
    for (rows, 0..) |row, i| {
        const start = w.starts.items[i];
        if (row.primary) |off| try heads.append(gpa, .{ .at = start + off, .primary = true });
        for (row.carets) |off| try heads.append(gpa, .{ .at = start + off, .primary = false });
    }
    std.mem.sort(Head, heads.items, {}, headLessThan);
    var primary: usize = 0;
    for (heads.items, 0..) |h, i| {
        if (h.primary) primary = i;
    }

    try out.map(5);
    try out.str("text");
    try out.str(w.body.items);
    try out.str("path");
    if (w.snap.path) |path| try out.str(path) else try out.nil();
    try out.str("dirty");
    try out.boolean(w.snap.dirty);
    try out.str("selections");
    try out.array(heads.items.len);
    for (heads.items) |h| {
        const sel = selectionOf(rows, w.starts.items, h.at);
        try out.array(2);
        try out.uint(sel[0]);
        try out.uint(sel[1]);
    }
    try out.str("primary");
    try out.uint(primary);
}

/// One caret: where its head is, and whether it is the primary one.
const Head = struct { at: usize, primary: bool };

fn headLessThan(_: void, a: Head, b: Head) bool {
    return a.at < b.at;
}

/// The selection whose head is `head`, as `[anchor, head]`. The rows give the selected ranges, per line and in selection order; a range
/// that starts at its line's first byte and whose line above ends in a range that reaches the line's end is one selection across the
/// newline, so the anchor is found by walking up (and down, for a head that is an anchor on the far side). A caret that selects nothing
/// is `[head, head]`.
fn selectionOf(rows: []const editor.Row, starts: []const usize, head: usize) [2]usize {
    const r = rowOf(starts, head);
    const row = rows[r];
    const h = head - starts[r];

    // the range the head is at an end of: its end for a forward selection, its start for a backward one
    var choice: ?usize = null;
    var score: u8 = 0;
    for (row.ranges, 0..) |range, i| {
        const s: u8 = if (range.end == h) 3 else if (range.start == h) 2 else 0;
        if (s > score) {
            score = s;
            choice = i;
        }
    }
    const c = choice orelse return .{ head, head };

    var first = r;
    var last = r;
    var from = starts[r] + row.ranges[c].start;
    var to = starts[r] + row.ranges[c].end;

    while (first > 0 and from == starts[first]) {
        const above = rows[first - 1];
        const up = lastRangeEndingAt(above) orelse break;
        first -= 1;
        from = starts[first] + above.ranges[up].start;
    }
    while (last + 1 < rows.len and to == starts[last] + rows[last].text.len) {
        const below = rows[last + 1];
        const down = firstRangeStartingAtZero(below) orelse break;
        last += 1;
        to = starts[last] + below.ranges[down].end;
    }

    if (head <= from) return .{ to, head };
    if (head >= to) return .{ from, head };
    return if (head - from < to - head) .{ to, head } else .{ from, head };
}

/// The line `at` is on: the last line whose first byte is at or before it.
fn rowOf(starts: []const usize, at: usize) usize {
    var r: usize = 0;
    while (r + 1 < starts.len and starts[r + 1] <= at) r += 1;
    return r;
}

/// The range of `row` that reaches the end of its line (the one a selection continues from), if any.
fn lastRangeEndingAt(row: editor.Row) ?usize {
    var found: ?usize = null;
    for (row.ranges, 0..) |range, i| {
        if (range.end == row.text.len) found = i;
    }
    return found;
}

/// The range of `row` that starts at its first byte (the one a selection continues into), if any.
fn firstRangeStartingAtZero(row: editor.Row) ?usize {
    for (row.ranges, 0..) |range, i| {
        if (range.start == 0) return i;
    }
    return null;
}

// ---- the snapshot -----------------------------------------------------------------------------------------------------------------------

fn writeSnapshot(gpa: std.mem.Allocator, rt: *editor.Runtime, rows_req: usize, top: usize, out: *mp.Writer) Error!void {
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    _ = try rt.snapshot(&snap, @max(rows_req, 1), 0);
    const raw_total = snap.total_lines;

    // Whether the text's last line is the empty one a final newline leaves: the window may already show it, and when it does not the
    // view goes to the last line once to look (and comes back below). `total_lines` must not depend on which window is asked for.
    // The same visible size is kept throughout, so that laying the view out again does not bring the caret into view and undo `top`.
    var hangs = false;
    if (raw_total > 1) {
        if (snap.top + snap.rows().len == raw_total and snap.rows().len > 0) {
            hangs = isLastLineEmpty(&snap);
        } else {
            try scrollTo(rt, &snap, raw_total - 1);
            _ = try rt.snapshot(&snap, @max(rows_req, 1), 0);
            hangs = isLastLineEmpty(&snap);
        }
    }

    try scrollTo(rt, &snap, top);
    _ = try rt.snapshot(&snap, @max(rows_req, 1), 0);

    const rows = snap.rows();
    var shown = @min(rows.len, rows_req);
    if (hangs and shown > 0 and rows[shown - 1].line + 1 == raw_total) shown -= 1;
    const total = raw_total - @as(usize, @intFromBool(hangs));

    try out.map(4);
    try out.str("total_lines");
    try out.uint(total);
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
        try out.str(row.text);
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

/// Whether the snapshot's last row is the text's last line and is empty (a final newline left it). Needs the rows to reach the last line.
fn isLastLineEmpty(snap: *const editor.Snapshot) bool {
    const rows = snap.rows();
    if (rows.len == 0) return false;
    const last = rows[rows.len - 1];
    return last.line + 1 == snap.total_lines and last.text.len == 0;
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
