//! The read-only ops a peer that is not the user may ask of a running editor. Each is one MessagePack map in and one out, as the ops of `src/tui/embed_core.zig` are, but they
//! name the buffer they mean (`editor.Runtime`'s accessors by id: `runtime_read.zig`) and move nothing of the user's: no caret, no view, no current buffer, no undo step.
//!
//! | op | payload | answer |
//! | --- | --- | --- |
//! | `session` | `{name, kind?}` | `{session, root, grants, limits}`: the first op; the server, not the peer, says what it may do (`read` only) |
//! | `workspace` | `{}` | `{root, you, sessions: [{id, name, kind}]}` |
//! | `buffers` | `{}` | `{buffers: [{id, name, path, dirty, conflict, current, readable, version, bytes, lines}], truncated}` |
//! | `read` | `{buffer, from_line?, line_count?, from_byte?, byte_count?}` | `{buffer, version, from_byte, to_byte, from_line, to_line, total_bytes, total_lines, text, truncated, lossy}` |
//! | `selections` | `{buffer?}` | `{buffer, version, selections: [[anchor, head]...], primary, selected_text, truncated}`: the buffer the user is in |
//! | `diagnostics` | `{buffer?, min_severity?, limit?}` | `{diagnostics: [{buffer, path, version, start, end, severity, message}], truncated}` |
//! | `events` | `{since?}` | `{events: [...], next, dropped}` |
//!
//! `answer` says what became of the op (`Outcome`); the host maps `no_session`, `denied`, `unknown` and `failed` to protocol errors. Nothing here blocks or writes a file.
const std = @import("std");
const editor = @import("editor");
const payload = @import("payload.zig");
const hub_mod = @import("hub.zig");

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
    /// The op could not be done; a fixed word that says why (`no_such_buffer`, `not_focused`, `already_attached`, `too_many_sessions`).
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

/// What a session gets: reading only. Writing, running commands and anything that moves the user's caret are not granted by any op here.
pub const grants = [_][]const u8{"read"};

/// The ops that would change the text, run a command or move something of the user's (the caret, the view, the current buffer). A session of this module is never granted them.
const denied_ops = [_][]const u8{ "insert", "move", "select", "run", "snapshot" };

/// Files a peer that feeds a model should not carry off unasked: a secret kept in a file by its name. A floor, not a promise: it keeps the obvious ones out, and a project that
/// keeps secrets elsewhere is not helped by it. A buffer on this list is listed (the peer can see it is open) and never read.
const secret_names = [_][]const u8{ ".netrc", ".pgpass", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519" };
const secret_suffixes = [_][]const u8{ ".pem", ".key", ".p12", ".pfx" };

pub fn answer(hub: *Hub, peer: *Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, op: []const u8, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    if (std.mem.eql(u8, op, "session")) return sessionOp(hub, peer, rt, bytes, out);
    if (peer.session == null) return .no_session;
    if (std.mem.eql(u8, op, "workspace")) return workspaceOp(hub, peer, rt, bytes, out);
    if (std.mem.eql(u8, op, "buffers")) return buffersOp(rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "read")) return readOp(rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "selections")) return selectionsOp(rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "diagnostics")) return diagnosticsOp(rt, gpa, bytes, out);
    if (std.mem.eql(u8, op, "events")) return eventsOp(hub, bytes, out);
    for (denied_ops) |d| {
        if (std.mem.eql(u8, op, d)) return .denied;
    }
    return .unknown;
}

// ---- what is readable ----

/// Where a file is, as a peer is told: relative to the root when it is inside it, as it is otherwise.
fn displayPath(rt: *const editor.Runtime, abs: []const u8) struct { path: []const u8, inside: bool } {
    const root = rt.root;
    if (abs.len > root.len and std.mem.startsWith(u8, abs, root) and (abs[root.len] == '/' or abs[root.len] == '\\')) {
        return .{ .path = abs[root.len + 1 ..], .inside = true };
    }
    return .{ .path = abs, .inside = false };
}

fn baseName(path: []const u8) []const u8 {
    const at = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[at + 1 ..];
}

/// Whether a peer may read the buffer: its file is inside the root and is not one that keeps a secret. A buffer with no file (untitled) is the user's typing, and readable.
fn readable(rt: *const editor.Runtime, path: ?[]const u8) bool {
    const abs = path orelse return true;
    const shown = displayPath(rt, abs);
    if (!shown.inside) return false;
    const name = baseName(abs);
    if (std.mem.eql(u8, name, ".env") or std.mem.startsWith(u8, name, ".env.")) return false;
    for (secret_names) |n| {
        if (std.mem.eql(u8, name, n)) return false;
    }
    for (secret_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return false;
    }
    return true;
}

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
    if (n.len == 0 or n.len > hub_mod.max_name_bytes) return error.BadPayload;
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
    try out.str("grants");
    try out.array(grants.len);
    for (grants) |g| try out.str(g);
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

fn buffersOp(rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    try payload.skipAll(&p);
    const list = try rt.buffers(gpa);
    defer gpa.free(list);
    const shown = @min(list.len, max_buffers);
    try out.map(2);
    try out.str("buffers");
    try out.array(shown);
    for (list[0..shown]) |b| {
        try out.map(10);
        try out.str("id");
        try out.uint(@backingInt(b.id));
        try out.str("name");
        _ = try payload.writeLossy(gpa, out, b.name);
        try out.str("path");
        if (b.path) |abs| _ = try payload.writeLossy(gpa, out, displayPath(rt, abs).path) else try out.nil();
        try out.str("dirty");
        try out.boolean(b.dirty);
        try out.str("conflict");
        try out.boolean(b.conflict);
        try out.str("current");
        try out.boolean(b.current);
        try out.str("readable");
        try out.boolean(readable(rt, b.path));
        try out.str("version");
        try out.uint(b.version);
        try out.str("bytes");
        try out.uint(b.bytes);
        try out.str("lines");
        try out.uint(b.lines);
    }
    try out.str("truncated");
    try out.boolean(list.len > shown);
    return .ok;
}

// ---- read ----

fn readOp(rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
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
    if (!readable(rt, info.path)) return .denied;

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

fn selectionsOp(rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    var buffer: ?u64 = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "buffer")) buffer = try p.uint() else try p.skipValue();
    }
    try p.finish();

    const list = try rt.buffers(gpa);
    defer gpa.free(list);
    var current: ?editor.BufferInfo = null;
    for (list) |b| {
        if (b.current) current = b;
    }
    const cur = current orelse return .{ .failed = "no_such_buffer" };
    if (buffer) |want| {
        const id = bufferIdOf(want) orelse return .{ .failed = "no_such_buffer" };
        var exists = false;
        for (list) |b| {
            if (b.id == id) exists = true;
        }
        if (!exists) return .{ .failed = "no_such_buffer" };
        // only the buffer the user is in has selections of the user's to tell; another's are its parked views' (`docs/design-views.md`)
        if (id != cur.id) return .{ .failed = "not_focused" };
    }
    if (!readable(rt, cur.path)) return .denied;

    const sels = rt.selections();
    const primary = rt.primarySelection();
    var selected: ?[]u8 = null;
    defer if (selected) |t| gpa.free(t);
    var truncated = false;
    if (primary < sels.len and sels[primary].anchor != sels[primary].head) {
        const lo = @min(sels[primary].anchor, sels[primary].head);
        const hi = @max(sels[primary].anchor, sels[primary].head);
        var stop = hi;
        if (hi - lo > max_selection_bytes) {
            stop = lo + max_selection_bytes;
            truncated = true;
        }
        const got = (try rt.readBytes(gpa, cur.id, lo, stop)) orelse return .{ .failed = "no_such_buffer" };
        selected = got.text;
        if (truncated) selected = @constCast(withoutPartialTail(got.text));
    }

    try out.map(6);
    try out.str("buffer");
    try out.uint(@backingInt(cur.id));
    try out.str("version");
    try out.uint(cur.version);
    try out.str("selections");
    try out.array(sels.len);
    for (sels) |s| {
        try out.array(2);
        try out.uint(s.anchor);
        try out.uint(s.head);
    }
    try out.str("primary");
    try out.uint(primary);
    try out.str("selected_text");
    if (selected) |t| _ = try payload.writeLossy(gpa, out, t) else try out.nil();
    try out.str("truncated");
    try out.boolean(truncated);
    return .ok;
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

fn diagnosticsOp(rt: *const editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) Error!Outcome {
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
        if (!readable(rt, found_info.path)) return .denied;
        only = id;
    }

    var found: std.ArrayList(Found) = .empty;
    defer found.deinit(gpa);
    var truncated = false;
    gather: for (list) |b| {
        if (only) |id| {
            if (b.id != id) continue;
        }
        if (!readable(rt, b.path)) continue;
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
        if (f.path) |abs| _ = try payload.writeLossy(gpa, out, displayPath(rt, abs).path) else try out.nil();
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

fn eventsOp(hub: *const Hub, bytes: []const u8, out: *mp.Writer) Error!Outcome {
    var p = try payload.Payload.init(bytes);
    var since: u64 = 0;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "since")) since = try p.uint() else try p.skipValue();
    }
    try p.finish();

    var n: usize = 0;
    for (hub.ring.items) |e| {
        if (e.seq > since) n += 1;
    }
    try out.map(3);
    try out.str("events");
    try out.array(n);
    for (hub.ring.items) |e| {
        if (e.seq <= since) continue;
        const fields: usize = 2 + @as(usize, @intFromBool(e.buffer != null)) + @intFromBool(e.version != null) + @intFromBool(e.op != null) + @intFromBool(e.reason != null) + @intFromBool(e.name != null);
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
    }
    try out.str("next");
    try out.uint(hub.last_seq);
    try out.str("dropped");
    try out.boolean(since < hub.evicted_upto);
    return .ok;
}
