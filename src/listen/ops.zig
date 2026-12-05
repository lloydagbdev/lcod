//! The read-only ops a peer that is not the user may ask of a running editor. Each is one MessagePack map in and one out, as the ops of `src/tui/embed_core.zig` are, but they
//! name the buffer they mean (`editor.Runtime`'s accessors by id: `runtime_read.zig`) and move nothing of the user's: no caret, no view, no current buffer, no undo step.
//!
//! | op | payload | answer |
//! | --- | --- | --- |
//! | `session` | `{name, kind?}` | `{session, root, grants, limits}`: the first op; the server, not the peer, says what it may do (`read`, and `propose` for an agent) |
//! | `workspace` | `{}` | `{root, you, sessions: [{id, name, kind}]}` |
//! | `buffers` | `{}` | `{buffers: [{id, name, path, dirty, conflict, current, version, bytes, lines}], truncated}`: only buffers that are shared (`access.zig`) |
//! | `read` | `{buffer, from_line?, line_count?, from_byte?, byte_count?}` | `{buffer, version, from_byte, to_byte, from_line, to_line, total_bytes, total_lines, text, truncated, lossy}` |
//! | `selections` | `{buffer?}` | `{buffer, version, view, focused, selections: [[anchor, head]...], primary, selected_text, truncated}`: the pane that has the focus, or a pane that shows `buffer` (the focused one if it does) |
//! | `diagnostics` | `{buffer?, min_severity?, limit?}` | `{diagnostics: [{buffer, path, version, start, end, severity, message}], truncated}` |
//! | `changes` | `{}` | `{branch, files: [{path, status}], hunks: [{buffer, path, from_line, to_line, kind}], truncated}`: what differs from the last commit: the changed files (by path, as git says) and, for open buffers, runs of added, modified or removed lines (1-based) |
//! | `marks` | `{}` | `{marks: [{path, line, note, text, author_kind, author, source, kind, status, created}], truncated}`: every mark (`runtime_marks.zig`) of the files that are shared, by path then line; `author_kind` is `user`, `agent` or `tool` |
//! | `mark`, `unmark` | `{path, line, note?, kind?}`, `{path, line}` | a session of kind `agent` only (grant `mark`): put a mark of its own on a line (never on a line that has one; the author is the session, not the payload), take off one of its own |
//! | `mark_status` | `{path, line, status}` | a session of kind `agent` only (grant `mark`): set the status of a mark of its own to `open`, `resolved` or `dismissed` |
//! | `events` | `{since?}` | `{events: [...], next, dropped}`: an event for one session (`proposal_*`) is left out of the others' answers |
//! | `propose`, `proposals`, `withdraw` | see `ops_propose.zig` | a session of kind `agent` only (grant `propose`) |
//!
//! `answer` says what became of the op (`Outcome`); the host maps `no_session`, `denied`, `unknown` and `failed` to protocol errors. Nothing here blocks or writes a file.
const std = @import("std");
const editor = @import("editor");
const payload = @import("payload.zig");
const hub_mod = @import("hub.zig");
const access = @import("access.zig");
const propose = @import("ops_propose.zig");

const mp = payload.mp;

pub const Error = payload.Error;
pub const Hub = hub_mod.Hub;
pub const Peer = hub_mod.Peer;

/// What became of an op.
pub const Outcome = union(enum) {
    /// The answer is in `out`.
    ok,
    /// No such op (the host answers `unsupported`).
    unknown,
    /// The peer has not said who it is: only `session` may come first.
    no_session,
    /// The op exists but a read-only session may not use it (it would change something or move something of the user's), or it names something the peer may not read.
    denied,
    /// The op could not be done; a fixed word that says why (`no_such_buffer`, `not_shown`, `no_shared_buffer`, `already_attached`, `too_many_sessions`).
    failed: []const u8,
};

/// The most text one `read` answers: far under the protocol's frame limit, and one answer stays cheap. A peer asks again from where the last one ended.
pub const max_read_bytes: usize = 1024 * 1024;

/// The most of a selection `selections` copies: a select-all in a large file is not a thing to send.
pub const max_selection_bytes: usize = 64 * 1024;

/// The most buffers `buffers` lists.
pub const max_buffers: usize = 256;

/// The most diagnostics one `diagnostics` answers.
pub const max_diagnostics: usize = 1000;

/// What a session of kind `kind` gets: reading, and for an agent also proposing a change (`ops_propose.zig`). Nothing here applies a change, runs a command or moves anything of
/// the user's (the caret, the view, the current buffer): only the user does, in the editor.
pub fn grantsOf(kind: hub_mod.SessionKind) []const []const u8 {
    return switch (kind) {
        .agent => &.{ "read", "propose", "mark" },
        .script, .ui => &.{"read"},
    };
}

fn mayPropose(hub: *const Hub, peer: *const Peer) bool {
    const s = hub.session(peer.session orelse return false) orelse return false;
    return s.kind == .agent;
}

/// The ops that would change the text, run a command or move something of the user's (the caret, the view, the current buffer). A session of this module is never granted them.
const denied_ops = [_][]const u8{ "insert", "move", "select", "run", "snapshot" };

pub fn answer(hub: *Hub, peer: *Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, op: []const u8, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    if (std.mem.eql(u8, op, "session")) return sessionOp(hub, peer, rt, bytes, out);
    if (peer.session == null) return .no_session;
    if (std.mem.eql(u8, op, "workspace")) return workspaceOp(hub, peer, rt, bytes, out);
    if (std.mem.eql(u8, op, "buffers")) return buffersOp(hub, rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "read")) return readOp(hub, rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "selections")) return selectionsOp(hub, rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "diagnostics")) return diagnosticsOp(hub, rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "changes")) return changesOp(hub, rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "marks")) return marksOp(hub, rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "mark")) return if (mayPropose(hub, peer)) markOp(hub, peer, rt, gpa, bytes, out) else .denied;
    if (std.mem.eql(u8, op, "unmark")) return if (mayPropose(hub, peer)) unmarkOp(hub, peer, rt, gpa, bytes, out) else .denied;
    if (std.mem.eql(u8, op, "mark_status")) return if (mayPropose(hub, peer)) markStatusOp(hub, peer, rt, gpa, bytes, out) else .denied;
    if (std.mem.eql(u8, op, "events")) return eventsOp(hub, peer, bytes, out);
    if (std.mem.eql(u8, op, "propose")) return if (mayPropose(hub, peer)) propose.proposeOp(hub, peer, rt, gpa, bytes, out) else .denied;
    if (std.mem.eql(u8, op, "proposals")) return if (mayPropose(hub, peer)) propose.proposalsOp(hub, peer, rt, gpa, bytes, out) else .denied;
    if (std.mem.eql(u8, op, "withdraw")) return if (mayPropose(hub, peer)) propose.withdrawOp(hub, peer, rt, gpa, bytes, out) else .denied;
    for (denied_ops) |d| {
        if (std.mem.eql(u8, op, d)) return .denied;
    }
    return .unknown;
}

// ---- what is shared ----

/// A buffer id from a payload: one that is not a `u32` is no buffer's.
fn bufferIdOf(v: u64) ?editor.BufferId {
    const n = std.math.cast(u32, v) orelse return null;
    return @fromBackingInt(@intCast(n));
}

/// The listing entry of buffer `id` (its strings borrowed from the runtime until the next command), or null when it is not open.
fn infoOf(rt: *const editor.Runtime, gpa: std.mem.Allocator, id: editor.BufferId) std.mem.Allocator.Error!?editor.BufferInfo {
    const list = try rt.buffers(gpa);
    defer gpa.free(list);
    for (list) |b| {
        if (b.id == id) return b;
    }
    return null;
}

/// How far back from the end of `text` a character that is not all there starts: the text without it. A cut at a limit must not leave half a character.
fn withoutPartialTail(text: []const u8) []const u8 {
    var back: usize = 0;
    while (back < 4 and back < text.len) : (back += 1) {
        const b = text[text.len - 1 - back];
        if (b & 0xC0 == 0x80) continue; // a continuation byte: look further back for its start
        const n = std.unicode.utf8ByteSequenceLength(b) catch return text;
        return if (n > back + 1) text[0 .. text.len - 1 - back] else text;
    }
    return text;
}

// ---- session, workspace ----

fn sessionOp(hub: *Hub, peer: *Peer, rt: *const editor.Runtime, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    var name: ?[]const u8 = null;
    var kind: hub_mod.SessionKind = .script;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "name")) {
            name = try p.str();
        } else if (std.mem.eql(u8, k, "kind")) {
            kind = std.meta.stringToEnum(hub_mod.SessionKind, try p.str()) orelse return error.BadPayload;
        } else try p.skipValue();
    }
    try p.finish();
    const n = name orelse return error.BadPayload;
    if (n.len == 0 or n.len > hub_mod.max_name_bytes or !access.displayable(n)) return error.BadPayload;
    if (peer.session != null) return .{ .failed = "already_attached" };
    const id = hub.join(peer, n, kind) catch |e| switch (e) {
        error.TooManySessions => return .{ .failed = "too_many_sessions" },
        error.OutOfMemory => return error.OutOfMemory,
    };
    try out.map(4);
    try out.str("session");
    try out.uint(id);
    try out.str("root");
    try out.str(rt.root);
    const granted = grantsOf(kind);
    try out.str("grants");
    try out.array(granted.len);
    for (granted) |g| try out.str(g);
    try out.str("limits");
    try out.map(4);
    try out.str("max_read_bytes");
    try out.uint(max_read_bytes);
    try out.str("max_selection_bytes");
    try out.uint(max_selection_bytes);
    try out.str("max_buffers");
    try out.uint(max_buffers);
    try out.str("max_diagnostics");
    try out.uint(max_diagnostics);
    return .ok;
}

fn workspaceOp(hub: *const Hub, peer: *const Peer, rt: *const editor.Runtime, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    try payload.skipAll(&p);
    try out.map(3);
    try out.str("root");
    try out.str(rt.root);
    try out.str("you");
    try out.uint(peer.session orelse 0);
    try out.str("sessions");
    try out.array(hub.sessions.items.len);
    for (hub.sessions.items) |s| {
        try out.map(3);
        try out.str("id");
        try out.uint(s.id);
        try out.str("name");
        try out.str(s.name);
        try out.str("kind");
        try out.str(@tagName(s.kind));
    }
    return .ok;
}

// ---- buffers ----

fn buffersOp(hub: *Hub, rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    try payload.skipAll(&p);
    const all = try rt.buffers(gpa);
    defer gpa.free(all);
    // what is not shared is not there: not listed, and not counted
    var list: std.ArrayList(editor.BufferInfo) = .empty;
    defer list.deinit(gpa);
    for (all) |b| {
        if (hub.shared(rt, b.path)) try list.append(gpa, b);
    }
    const shown = @min(list.items.len, max_buffers);
    try out.map(2);
    try out.str("buffers");
    try out.array(shown);
    for (list.items[0..shown]) |b| {
        try out.map(9);
        try out.str("id");
        try out.uint(@backingInt(b.id));
        try out.str("name");
        _ = try payload.writeLossy(gpa, out, b.name);
        try out.str("path");
        if (b.path) |abs| _ = try payload.writeLossy(gpa, out, access.displayPath(rt, abs).path) else try out.nil();
        try out.str("dirty");
        try out.boolean(b.dirty);
        try out.str("conflict");
        try out.boolean(b.conflict);
        try out.str("current");
        try out.boolean(b.current);
        try out.str("version");
        try out.uint(b.version);
        try out.str("bytes");
        try out.uint(b.bytes);
        try out.str("lines");
        try out.uint(b.lines);
    }
    try out.str("truncated");
    try out.boolean(list.items.len > shown);
    return .ok;
}

// ---- read ----

fn readOp(hub: *Hub, rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    var buffer: ?u64 = null;
    var from_line: ?u64 = null;
    var line_count: ?u64 = null;
    var from_byte: ?u64 = null;
    var byte_count: ?u64 = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "buffer")) {
            buffer = try p.uint();
        } else if (std.mem.eql(u8, k, "from_line")) {
            from_line = try p.uint();
        } else if (std.mem.eql(u8, k, "line_count")) {
            line_count = try p.uint();
        } else if (std.mem.eql(u8, k, "from_byte")) {
            from_byte = try p.uint();
        } else if (std.mem.eql(u8, k, "byte_count")) {
            byte_count = try p.uint();
        } else try p.skipValue();
    }
    try p.finish();
    const line_mode = from_line != null or line_count != null;
    const byte_mode = from_byte != null or byte_count != null;
    if (line_mode and byte_mode) return error.BadPayload;
    const want = buffer orelse return error.BadPayload;

    const id = bufferIdOf(want) orelse return .{ .failed = "no_such_buffer" };
    const info = (try infoOf(rt, gpa, id)) orelse return .{ .failed = "no_such_buffer" };
    if (!hub.shared(rt, info.path)) return .{ .failed = "no_such_buffer" }; // not shared: as for a buffer that is not open

    var start: usize = 0;
    var end: usize = info.bytes;
    if (line_mode) {
        const span = rt.lineSpan(id, payload.offsetOf(from_line orelse 0), payload.offsetOf(line_count orelse std.math.maxInt(u64))) orelse return .{ .failed = "no_such_buffer" };
        start = span.start;
        end = span.end;
    } else if (byte_mode) {
        start = @min(payload.offsetOf(from_byte orelse 0), info.bytes);
        end = @min(start +| payload.offsetOf(byte_count orelse std.math.maxInt(u64)), info.bytes);
    }
    var truncated = false;
    if (end - start > max_read_bytes) {
        end = start + max_read_bytes;
        truncated = true;
    }

    const got = (try rt.readBytes(gpa, id, start, end)) orelse return .{ .failed = "no_such_buffer" };
    defer gpa.free(got.text);
    var text: []const u8 = got.text;
    if (truncated) {
        // a cut for the limit ends on a line for a read of lines, and never inside a character
        if (line_mode) {
            if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| text = text[0 .. nl + 1];
        }
        text = withoutPartialTail(text);
    }
    end = got.start + text.len;

    const from = rt.positionOf(id, got.start) orelse return .{ .failed = "no_such_buffer" };
    const to = rt.positionOf(id, end) orelse return .{ .failed = "no_such_buffer" };
    const to_line = if (end == got.start) from.line else to.line + @intFromBool(to.col > 0);
    const total_lines = (rt.lineSpan(id, 0, 0) orelse return .{ .failed = "no_such_buffer" }).total_lines;

    try out.map(11);
    try out.str("buffer");
    try out.uint(@backingInt(id));
    try out.str("version");
    try out.uint(got.version);
    try out.str("from_byte");
    try out.uint(got.start);
    try out.str("to_byte");
    try out.uint(end);
    try out.str("from_line");
    try out.uint(from.line);
    try out.str("to_line");
    try out.uint(to_line);
    try out.str("total_bytes");
    try out.uint(got.total_bytes);
    try out.str("total_lines");
    try out.uint(total_lines);
    try out.str("text");
    const replaced = try payload.writeLossy(gpa, out, text);
    try out.str("truncated");
    try out.boolean(truncated);
    try out.str("lossy");
    try out.boolean(replaced);
    return .ok;
}

// ---- selections ----

fn selectionsOp(hub: *Hub, rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    var buffer: ?u64 = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "buffer")) buffer = try p.uint() else try p.skipValue();
    }
    try p.finish();

    // which pane: with no buffer named, the one that has the focus; else a pane that shows the buffer (the focused one if it does)
    const panes = try rt.views(gpa);
    defer gpa.free(panes);
    var target: ?editor.ViewInfo = null;
    if (buffer) |want| {
        const id = bufferIdOf(want) orelse return .{ .failed = "no_such_buffer" };
        const info = (try infoOf(rt, gpa, id)) orelse return .{ .failed = "no_such_buffer" };
        if (!hub.shared(rt, info.path)) return .{ .failed = "no_such_buffer" };
        for (panes) |v| {
            if (v.buffer == id and (target == null or v.focused)) target = v;
        }
        if (target == null) return .{ .failed = "not_shown" }; // open, but no pane shows it: there are no carets to read
    } else {
        for (panes) |v| {
            if (v.focused) target = v;
        }
        const here = target orelse return .{ .failed = "no_such_buffer" };
        const info = (try infoOf(rt, gpa, here.buffer)) orelse return .{ .failed = "no_such_buffer" };
        // the user is in a buffer that is not shared: there is nothing to read, and the answer does not say what the buffer is
        if (!hub.shared(rt, info.path)) return .{ .failed = "no_shared_buffer" };
    }
    const pane = target.?;
    const info = (try infoOf(rt, gpa, pane.buffer)) orelse return .{ .failed = "no_such_buffer" };
    // the carets of that pane, as a copy: reading a parked pane moves neither the focus nor the text (`Runtime.selectionsOf`)
    const carets = (try rt.selectionsOf(gpa, pane.id)) orelse return .{ .failed = "not_shown" };
    defer carets.deinit(gpa);

    var selected: ?[]u8 = null;
    defer if (selected) |t| gpa.free(t);
    var truncated = false;
    if (carets.primary < carets.carets.len and carets.carets[carets.primary].anchor != carets.carets[carets.primary].head) {
        const c = carets.carets[carets.primary];
        const lo = @min(c.anchor, c.head);
        const hi = @max(c.anchor, c.head);
        var stop = hi;
        if (hi - lo > max_selection_bytes) {
            stop = lo + max_selection_bytes;
            truncated = true;
        }
        const got = (try rt.readBytes(gpa, pane.buffer, lo, stop)) orelse return .{ .failed = "no_such_buffer" };
        selected = got.text;
        if (truncated) selected = @constCast(withoutPartialTail(got.text));
    }

    try out.map(8);
    try out.str("buffer");
    try out.uint(@backingInt(pane.buffer));
    try out.str("version");
    try out.uint(info.version);
    try out.str("view");
    try out.uint(@backingInt(pane.id));
    try out.str("focused");
    try out.boolean(pane.focused);
    try out.str("selections");
    try out.array(carets.carets.len);
    for (carets.carets) |c| {
        try out.array(2);
        try out.uint(c.anchor);
        try out.uint(c.head);
    }
    try out.str("primary");
    try out.uint(carets.primary);
    try out.str("selected_text");
    if (selected) |t| _ = try payload.writeLossy(gpa, out, t) else try out.nil();
    try out.str("truncated");
    try out.boolean(truncated);
    return .ok;
}

// ---- changes ----

/// The most files and the most hunks one `changes` answers.
pub const max_changed: usize = 500;

fn changesOp(hub: *Hub, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    while (try p.key()) |_| try p.skipValue();
    try p.finish();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = rt.changedFiles(a) catch return error.OutOfMemory;
    var files: std.ArrayList(editor.ChangedFile) = .empty;
    var truncated = false;
    for (all) |f| {
        const abs = std.fs.path.join(a, &.{ rt.root, f.path }) catch return error.OutOfMemory;
        if (!hub.shared(rt, abs)) continue;
        if (files.items.len >= max_changed) {
            truncated = true;
            break;
        }
        files.append(a, f) catch return error.OutOfMemory;
    }

    const Hunk = struct { buffer: editor.BufferId, path: []const u8, run: editor.ChangeRun };
    var hunks: std.ArrayList(Hunk) = .empty;
    const list = try rt.buffers(gpa);
    defer gpa.free(list);
    gather: for (list) |b| {
        const abs = b.path orelse continue;
        if (!hub.shared(rt, abs)) continue;
        const runs = (try rt.changeRuns(gpa, b.id)) orelse continue;
        defer gpa.free(runs);
        for (runs) |r| {
            if (hunks.items.len >= max_changed) {
                truncated = true;
                break :gather;
            }
            hunks.append(a, .{ .buffer = b.id, .path = access.displayPath(rt, abs).path, .run = r }) catch return error.OutOfMemory;
        }
    }

    try out.map(4);
    try out.str("branch");
    _ = try payload.writeLossy(gpa, out, rt.vcsBranch());
    try out.str("files");
    try out.array(files.items.len);
    for (files.items) |f| {
        try out.map(2);
        try out.str("path");
        _ = try payload.writeLossy(gpa, out, f.path);
        try out.str("status");
        try out.str(@tagName(f.status));
    }
    try out.str("hunks");
    try out.array(hunks.items.len);
    for (hunks.items) |h| {
        try out.map(5);
        try out.str("buffer");
        try out.uint(@backingInt(h.buffer));
        try out.str("path");
        _ = try payload.writeLossy(gpa, out, h.path);
        try out.str("from_line");
        try out.uint(h.run.from_line);
        try out.str("to_line");
        try out.uint(h.run.to_line);
        try out.str("kind");
        try out.str(@tagName(h.run.kind));
    }
    try out.str("truncated");
    try out.boolean(truncated);
    return .ok;
}

// ---- marks ----

/// The most marks one `marks` answers.
pub const max_marks: usize = 1000;

fn marksOp(hub: *Hub, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    while (try p.key()) |_| try p.skipValue();
    try p.finish();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = rt.markList(a) catch return error.OutOfMemory;
    var shown: std.ArrayList(editor.MarkInfo) = .empty;
    var truncated = false;
    for (all) |m| {
        // a mark names its file relative to the root; what the peer may read is decided on the whole path
        const abs = std.fs.path.join(a, &.{ rt.root, m.path }) catch return error.OutOfMemory;
        if (!hub.shared(rt, abs)) continue;
        if (shown.items.len >= max_marks) {
            truncated = true;
            break;
        }
        shown.append(a, m) catch return error.OutOfMemory;
    }
    try out.map(2);
    try out.str("marks");
    try out.array(shown.items.len);
    for (shown.items) |m| {
        try out.map(10);
        try out.str("path");
        _ = try payload.writeLossy(gpa, out, m.path);
        try out.str("line");
        try out.uint(m.line);
        try out.str("note");
        _ = try payload.writeLossy(gpa, out, m.note);
        try out.str("text");
        _ = try payload.writeLossy(gpa, out, m.text);
        try out.str("author_kind");
        try out.str(@tagName(m.meta.author_kind));
        try out.str("author");
        _ = try payload.writeLossy(gpa, out, m.meta.author);
        try out.str("source");
        _ = try payload.writeLossy(gpa, out, m.meta.source);
        try out.str("kind");
        try out.str(@tagName(m.meta.kind));
        try out.str("status");
        try out.str(@tagName(m.meta.status));
        try out.str("created");
        try out.int(m.meta.created);
    }
    try out.str("truncated");
    try out.boolean(truncated);
    return .ok;
}

/// The longest note an agent's mark has: a mark is a short note at a place, anything longer belongs in the agent's thread.
pub const max_mark_note_bytes: usize = 500;

/// Whose a mark is when a session made it, decided here from the session and never from the payload.
fn authorOf(hub: *const Hub, peer: *const Peer) ?editor.MarkOwner {
    const s = hub.session(peer.session orelse return null) orelse return null;
    return .{ .kind = .agent, .name = s.name };
}

fn markOp(hub: *Hub, peer: *Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    const me = authorOf(hub, peer) orelse return .no_session;
    var p = try payload.Payload.init(bytes);
    var path: ?[]const u8 = null;
    var line: ?u64 = null;
    var note: []const u8 = "";
    var kind: editor.MarkKind = .finding;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "path")) {
            path = try p.str();
        } else if (std.mem.eql(u8, k, "line")) {
            line = try p.uint();
        } else if (std.mem.eql(u8, k, "note")) {
            note = try p.str();
        } else if (std.mem.eql(u8, k, "kind")) {
            kind = std.meta.stringToEnum(editor.MarkKind, try p.str()) orelse return error.BadPayload;
        } else try p.skipValue();
    }
    try p.finish();
    const rel = path orelse return error.BadPayload;
    const n = std.math.cast(u32, line orelse return error.BadPayload) orelse return .{ .failed = "no_such_line" };
    if (note.len > max_mark_note_bytes) return .{ .failed = "too_big" };
    // only what the peer may read may be marked
    const abs = std.fs.path.join(gpa, &.{ rt.root, rel }) catch return error.OutOfMemory;
    defer gpa.free(abs);
    if (!hub.shared(rt, abs)) return .{ .failed = "no_such_file" };
    var source_buf: [32]u8 = undefined;
    const source = std.fmt.bufPrint(&source_buf, "session-{d}", .{peer.session.?}) catch "";
    const created: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(rt.io, .real).nanoseconds, std.time.ns_per_s));
    const result = rt.addMark(rel, n, note, .{ .author_kind = me.kind, .author = me.name, .source = source, .kind = kind, .created = created }) catch return error.OutOfMemory;
    return switch (result) {
        .added => blk: {
            try out.map(1);
            try out.str("added");
            try out.boolean(true);
            break :blk .ok;
        },
        .exists => .{ .failed = "mark_exists" },
        .no_line => .{ .failed = "no_such_line" },
        .no_file => .{ .failed = "no_such_file" },
    };
}

fn unmarkOp(hub: *Hub, peer: *Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    const me = authorOf(hub, peer) orelse return .no_session;
    var p = try payload.Payload.init(bytes);
    var path: ?[]const u8 = null;
    var line: ?u64 = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "path")) {
            path = try p.str();
        } else if (std.mem.eql(u8, k, "line")) {
            line = try p.uint();
        } else try p.skipValue();
    }
    try p.finish();
    const rel = path orelse return error.BadPayload;
    const n = std.math.cast(u32, line orelse return error.BadPayload) orelse return .{ .failed = "no_such_mark" };
    const abs = std.fs.path.join(gpa, &.{ rt.root, rel }) catch return error.OutOfMemory;
    defer gpa.free(abs);
    if (!hub.shared(rt, abs)) return .{ .failed = "no_such_mark" };
    const result = rt.removeMark(rel, n, .{ .kind = me.kind, .name = me.name }) catch return error.OutOfMemory;
    return switch (result) {
        .removed => blk: {
            try out.map(1);
            try out.str("removed");
            try out.boolean(true);
            break :blk .ok;
        },
        .none => .{ .failed = "no_such_mark" },
        .not_yours => .{ .failed = "not_yours" },
    };
}

fn markStatusOp(hub: *Hub, peer: *Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    const me = authorOf(hub, peer) orelse return .no_session;
    var p = try payload.Payload.init(bytes);
    var path: ?[]const u8 = null;
    var line: ?u64 = null;
    var status: ?editor.MarkStatus = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "path")) {
            path = try p.str();
        } else if (std.mem.eql(u8, k, "line")) {
            line = try p.uint();
        } else if (std.mem.eql(u8, k, "status")) {
            status = std.meta.stringToEnum(editor.MarkStatus, try p.str()) orelse return error.BadPayload;
        } else try p.skipValue();
    }
    try p.finish();
    const rel = path orelse return error.BadPayload;
    const n = std.math.cast(u32, line orelse return error.BadPayload) orelse return .{ .failed = "no_such_mark" };
    const st = status orelse return error.BadPayload;
    const abs = std.fs.path.join(gpa, &.{ rt.root, rel }) catch return error.OutOfMemory;
    defer gpa.free(abs);
    if (!hub.shared(rt, abs)) return .{ .failed = "no_such_mark" };
    const result = rt.setMarkStatus(rel, n, st, .{ .kind = me.kind, .name = me.name }) catch return error.OutOfMemory;
    return switch (result) {
        .changed => blk: {
            try out.map(1);
            try out.str("changed");
            try out.boolean(true);
            break :blk .ok;
        },
        .none, .no_file => .{ .failed = "no_such_mark" },
        .not_yours => .{ .failed = "not_yours" },
    };
}

// ---- diagnostics ----

fn severityRank(s: editor.DiagnosticSeverity) u8 {
    return switch (s) {
        .err => 0,
        .warning => 1,
        .info => 2,
        .hint => 3,
    };
}

fn severityName(s: editor.DiagnosticSeverity) []const u8 {
    return switch (s) {
        .err => "error",
        .warning => "warning",
        .info => "info",
        .hint => "hint",
    };
}

const Found = struct {
    buffer: editor.BufferId,
    path: ?[]const u8,
    version: u64,
    item: editor.DiagnosticItem,
};

fn diagnosticsOp(hub: *Hub, rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    var buffer: ?u64 = null;
    var min_rank: u8 = 3;
    var limit: usize = max_diagnostics;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "buffer")) {
            buffer = try p.uint();
        } else if (std.mem.eql(u8, k, "min_severity")) {
            const name = try p.str();
            min_rank = if (std.mem.eql(u8, name, "error")) 0 else if (std.mem.eql(u8, name, "warning")) 1 else if (std.mem.eql(u8, name, "info")) 2 else if (std.mem.eql(u8, name, "hint")) 3 else return error.BadPayload;
        } else if (std.mem.eql(u8, k, "limit")) {
            limit = @min(payload.offsetOf(try p.uint()), max_diagnostics);
        } else try p.skipValue();
    }
    try p.finish();

    const list = try rt.buffers(gpa);
    defer gpa.free(list);
    var only: ?editor.BufferId = null;
    if (buffer) |want| {
        const id = bufferIdOf(want) orelse return .{ .failed = "no_such_buffer" };
        var info: ?editor.BufferInfo = null;
        for (list) |b| {
            if (b.id == id) info = b;
        }
        const found_info = info orelse return .{ .failed = "no_such_buffer" };
        if (!hub.shared(rt, found_info.path)) return .{ .failed = "no_such_buffer" };
        only = id;
    }

    var found: std.ArrayList(Found) = .empty;
    defer found.deinit(gpa);
    var truncated = false;
    gather: for (list) |b| {
        if (only) |id| {
            if (b.id != id) continue;
        }
        if (!hub.shared(rt, b.path)) continue;
        const items = (try rt.diagnosticsOf(gpa, b.id)) orelse continue;
        defer gpa.free(items);
        for (items) |d| {
            if (severityRank(d.severity) > min_rank) continue;
            if (found.items.len >= limit) {
                truncated = true;
                break :gather;
            }
            try found.append(gpa, .{ .buffer = b.id, .path = b.path, .version = b.version, .item = d });
        }
    }

    try out.map(2);
    try out.str("diagnostics");
    try out.array(found.items.len);
    for (found.items) |f| {
        try out.map(7);
        try out.str("buffer");
        try out.uint(@backingInt(f.buffer));
        try out.str("path");
        if (f.path) |abs| _ = try payload.writeLossy(gpa, out, access.displayPath(rt, abs).path) else try out.nil();
        try out.str("version");
        try out.uint(f.version);
        try out.str("start");
        try writePosition(rt, f.buffer, f.item.start, out);
        try out.str("end");
        try writePosition(rt, f.buffer, f.item.end, out);
        try out.str("severity");
        try out.str(severityName(f.item.severity));
        try out.str("message");
        _ = try payload.writeLossy(gpa, out, f.item.message);
    }
    try out.str("truncated");
    try out.boolean(truncated);
    return .ok;
}

fn writePosition(rt: *const editor.Runtime, id: editor.BufferId, offset: usize, out: *mp.Writer) Error!void {
    const at = rt.positionOf(id, offset) orelse editor.TextPosition{ .line = 0, .col = 0 };
    try out.map(3);
    try out.str("line");
    try out.uint(at.line);
    try out.str("col");
    try out.uint(at.col);
    try out.str("byte");
    try out.uint(offset);
}

// ---- events ----

/// Whether `e` is in the answer to session `me`, from `since` on: an event for one session is left out of the others' answers.
fn toldTo(e: hub_mod.Event, me: u32, since: u64) bool {
    if (e.seq <= since) return false;
    if (e.session) |s| {
        if (s != me) return false;
    }
    return true;
}

/// `peer` is the asker: an event with a `session` of another is not told to it (the `proposal_*` events), and the `proposal` number of a `proposal_*` event is an event field
/// like `buffer`. The sequence itself is not hidden: `next` is the same for every peer, so an event left out cannot be told from the numbers.
fn eventsOp(hub: *const Hub, peer: *const Peer, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    const me = peer.session orelse return .no_session;
    var p = try payload.Payload.init(bytes);
    var since: u64 = 0;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "since")) since = try p.uint() else try p.skipValue();
    }
    try p.finish();

    var n: usize = 0;
    for (hub.ring.items) |e| {
        if (!toldTo(e, me, since)) continue;
        n += 1;
    }
    try out.map(3);
    try out.str("events");
    try out.array(n);
    for (hub.ring.items) |e| {
        if (!toldTo(e, me, since)) continue;
        const fields: usize = 2 + @as(usize, @intFromBool(e.buffer != null)) + @intFromBool(e.version != null) + @intFromBool(e.op != null) + @intFromBool(e.reason != null) + @intFromBool(e.name != null) + @intFromBool(e.proposal != null);
        try out.map(fields);
        try out.str("seq");
        try out.uint(e.seq);
        try out.str("kind");
        try out.str(@tagName(e.kind));
        if (e.buffer) |b| {
            try out.str("buffer");
            try out.uint(b);
        }
        if (e.version) |v| {
            try out.str("version");
            try out.uint(v);
        }
        if (e.op) |o| {
            try out.str("op");
            try out.str(o);
        }
        if (e.reason) |r| {
            try out.str("reason");
            try out.str(r);
        }
        if (e.name) |name| {
            try out.str("name");
            try out.str(name);
        }
        if (e.proposal) |proposal| {
            try out.str("proposal");
            try out.uint(proposal);
        }
    }
    try out.str("next");
    try out.uint(hub.last_seq);
    try out.str("dropped");
    try out.boolean(since < hub.evicted_upto);
    return .ok;
}
