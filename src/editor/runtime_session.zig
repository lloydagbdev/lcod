//! Restoring a session: the files that were open, where each one's caret was, and which was current, kept in `<root>/.fugon/session.zon`. Only paths and places are kept,
//! never text (an unsaved change is not a session). The hosts call `sessionSave` when the user quits and `sessionRestore` at the start when no file was named on the
//! command line. The tests in `runtime_session_test.zig` are the specification.
const std = @import("std");
const core = @import("root.zig");
const Runtime = core.Runtime;
const atomic_write = @import("atomic_write.zig");
const zon_guard = @import("dap").zon_guard;

/// The most files a session keeps, in the order they were opened: a session is a handful of files, and a bound keeps a hostile file small.
pub const max_files = 64;

/// The most the session file can be and still be read: `max_files` paths of at most 4096 bytes (the usual filesystem limit) each, with their line and column and the
/// syntax around them, come to far less than this; a larger file is not one of ours.
pub const max_file_bytes: usize = 512 * 1024;

/// Where the session file lives, under the root.
const file_path = ".fugon/session.zon";

/// One file of the session as the file has it: its path relative to the root (absolute when outside it), and its primary caret's line and column (0-based; the column
/// in bytes of the line, as `Position.byte_in_line` gives it).
const Entry = struct {
    path: []const u8 = "",
    line: usize = 0,
    col: usize = 0,
};

/// The shape `std.zon` reads: `.{ .current = "a.zig", .files = .{ .{ .path = "a.zig", .line = 3, .col = 1 }, ... } }`.
const Zon = struct {
    current: []const u8 = "",
    files: []const Entry = &.{},
};

/// A session file that parsed. Its strings live in `arena`, which the caller frees with `deinit`.
const Session = struct {
    arena: std.heap.ArenaAllocator,
    current: []const u8,
    files: []const Entry,

    fn deinit(s: *Session) void {
        s.arena.deinit();
    }
};

/// What reading the file gave: not there, not ours, or a session.
const Read = union(enum) { absent, bad, ok: Session };

/// Writes the session: the file-backed buffers in the order they were opened, each with its primary caret's line and column (0-based, the column in bytes), and the
/// current one. No file-backed buffer: any session file there was is removed. A failure to write is not an error the user sees (rule 4): it returns without a word.
pub fn sessionSave(rt: *Runtime) Runtime.Error!void {
    const path = try rt.resolve(file_path);
    defer rt.gpa.free(path);

    // No file-backed buffer: the old session is not one any more, and a half-written one must not stay.
    var any = false;
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        if (rt.ws.pathAtIndex(i) != null) {
            any = true;
            break;
        }
    }
    if (!any) {
        std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
        return;
    }

    write(rt, path);
}

/// Builds the text and replaces the file with it atomically, making `.fugon` when it is not there. Everything that can fail is silent: the editor keeps working, and
/// the session file is either the old one or the whole new one, never half of it.
fn write(rt: *Runtime, path: []const u8) void {
    var out: std.Io.Writer.Allocating = .init(rt.gpa);
    defer out.deinit();
    const w = &out.writer;

    emit(w, ".{\n    .current = ") catch return;
    const current = rt.ws.pathOf(rt.ws.currentId()) orelse "";
    emitPath(w, rt.nameFor(current)) catch return;
    emit(w, ",\n    .files = .{\n") catch return;

    var i: usize = 0;
    var kept: usize = 0;
    while (i < rt.ws.count() and kept < max_files) : (i += 1) {
        const id = rt.ws.idAt(i);
        const abs = rt.ws.pathOf(id) orelse continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const at = ed.position();
        emit(w, "        .{ .path = ") catch return;
        emitPath(w, rt.nameFor(abs)) catch return;
        var place: [96]u8 = undefined;
        const rest = std.fmt.bufPrint(&place, ", .line = {d}, .col = {d} }},\n", .{ at.line, at.byte_in_line }) catch return;
        emit(w, rest) catch return;
        kept += 1;
    }
    emit(w, "    },\n}\n") catch return;

    // The first save of a session may be into a `.fugon` that no launch file ever made.
    if (std.fs.path.dirname(path)) |folder| {
        std.Io.Dir.cwd().createDirPath(rt.io, folder) catch return;
    }
    var source: Source = .{ .bytes = out.written() };
    atomic_write.write(rt.io, rt.gpa, path, &source) catch {};
}

/// Opens the files of the saved session (those that still exist, at most `max_files`), puts each one's caret where it was (clamped to the text as it is now), and makes the
/// one that was current current again. Returns how many files were opened; 0 with no session file, a bad one (never a crash) or no file left. Buffers already open stay.
pub fn sessionRestore(rt: *Runtime) Runtime.Error!usize {
    var session = switch (try readSession(rt, rt.gpa)) {
        .absent, .bad => return 0,
        .ok => |s| s,
    };
    defer session.deinit();

    var opened: usize = 0;
    for (session.files[0..@min(session.files.len, max_files)]) |entry| {
        if (entry.path.len == 0) continue;
        const abs = try rt.resolve(entry.path);
        defer rt.gpa.free(abs);
        // Only a file that is there: one that is gone (or is a folder, or cannot be read) is skipped.
        _ = rt.statOf(abs) catch continue;
        // A buffer that is already open stays as it is, caret included, and is not counted.
        if (rt.ws.findByPath(abs) != null) continue;
        const id = (try rt.open(entry.path)) orelse continue;
        opened += 1;
        const ed = rt.ws.bufferOf(id) orelse continue;
        // The normal move command, so the caret is one caret with no selection, as a click leaves it.
        try rt.run(.{ .move = .{ .to = offsetOf(ed, entry.line, entry.col) } });
    }

    // The file that was current is current again, when it is open (a missing or skipped one is not made into an empty buffer here).
    if (session.current.len > 0) {
        const abs = try rt.resolve(session.current);
        defer rt.gpa.free(abs);
        if (rt.ws.findByPath(abs)) |id| try rt.run(.{ .buffer = .{ .switch_to = id } });
    }
    return opened;
}

/// The byte offset of `col` bytes into `line` (0-based), clamped to the text as it is now and kept on a codepoint boundary: a column past the end goes to the end of
/// the line, and one in the middle of a character (the line changed since it was saved) moves back to the character's start.
fn offsetOf(ed: *const core.Buffer, line: usize, col: usize) usize {
    const text = ed.text();
    const n = @min(line, text.lineCount() - 1);
    const start = text.lineStart(n);
    const row = text.line(n);
    var at = @min(col, row.len);
    while (at > 0 and at < row.len and row[at] & 0xC0 == 0x80) at -= 1;
    return start + at;
}

/// Reads `<root>/.fugon/session.zon`. A file that is not there is `absent`; one that is too big, not UTF-8, nested too deep or not this shape is `bad`, never an
/// error (rule 5). Only running out of memory is an error.
fn readSession(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!Read {
    const path = try rt.resolve(file_path);
    defer rt.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Not there, or a place no file can be read from: no session, and nothing to say.
        else => return .absent,
    };
    defer gpa.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return .bad;
    if (zon_guard.nestsTooDeep(bytes)) return .bad;

    // The ZON parser wants a sentinel after the source; the arena holds the values it builds (and the strings in them).
    const source = try gpa.dupeSentinel(u8, bytes, 0);
    defer gpa.free(source);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(Zon, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            arena.deinit();
            return .bad;
        },
    };
    // A path is bytes, not text: an escape may give back a name that is not UTF-8 (`sessionSave` escapes those bytes), and it is still a
    // path this session may open. Nothing else is checked here: an odd one is simply not a file that exists, and is skipped.
    return .{ .ok = .{ .arena = arena, .current = parsed.current, .files = parsed.files } };
}

/// `bytes` into `w`, with the writer's one failure mapped back to `OutOfMemory`.
fn emit(w: *std.Io.Writer, bytes: []const u8) error{OutOfMemory}!void {
    w.writeAll(bytes) catch return error.OutOfMemory;
}

/// `s` as a `.zon` string literal: quoted, every byte that needs it escaped.
fn emitPath(w: *std.Io.Writer, s: []const u8) error{OutOfMemory}!void {
    try emit(w, "\"");
    std.zig.stringEscape(s, w) catch return error.OutOfMemory;
    try emit(w, "\"");
}

/// The whole session as one piece for `atomic_write`.
const Source = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(s: *@This()) anyerror!?[]const u8 {
        if (s.at >= s.bytes.len) return null;
        s.at = s.bytes.len;
        return s.bytes;
    }
};
