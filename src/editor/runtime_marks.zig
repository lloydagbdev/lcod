//! User markers: places in the code the user marks, with an optional note; listed, gone to, removed, kept with the project (docs/ROADMAP.md, "User markers").
//! A mark is a line mark of its buffer that moves with the text (`Row.user_mark`), and is kept in `<root>/.fugon/marks.zon` (relative paths, 1-based lines, notes),
//! so it survives closing the file and the editor. The tests in `runtime_marks_test.zig` are the specification.
const std = @import("std");
const core = @import("root.zig");
const Runtime = core.Runtime;
const atomic_write = @import("atomic_write.zig");
const zon_guard = @import("dap").zon_guard;

/// One mark as the list shows it.
pub const MarkInfo = struct {
    /// The file, relative to the project's root (as `.fugon/marks.zon` has it).
    path: []const u8,
    /// 1-based.
    line: u32,
    /// "" when the mark has no note.
    note: []const u8,
    /// The text of that line (for a file that is not open, as it is on disk), trimmed of blanks at both ends and cut to a short length: what a picker shows beside the note.
    text: []const u8,
};

/// How much of a marked line's text the list keeps: enough to tell two lines apart in a picker.
pub const text_max = 80;

/// The most `.fugon/marks.zon` may be and still be read: a mark is a short path, a number and a note, so a project's marks are
/// far below this; the bound keeps a broken or hostile file from asking for too much (and from reaching the recursive `.zon` parser).
pub const max_file_bytes: usize = 1024 * 1024;

/// A mark as the file keeps it.
const StoredMark = struct {
    path: []u8,
    line: u32,
    note: []u8,
};

/// The marks of the project, and the file they are written to. Kept in `Runtime.marks` (`runtime.zig`).
pub const State = struct {
    /// Every mark written last, including the ones of open buffers (their buffers are the truth while they are open; this is
    /// what a mark of a file that is not open is read from, and what `sync` updates).
    marks: std.ArrayList(StoredMark) = .empty,
    /// `<root>/.fugon/marks.zon`; owned here. Null only before `load` or after it ran out of memory.
    path: ?[]u8 = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        freeList(gpa, &s.marks);
        if (s.path) |p| gpa.free(p);
        s.path = null;
    }
};

/// Whether a marker command would do something now. None of them is ever refused: an empty list is a message ("no marks"), not an
/// unavailable command, and a mark can be put on any line a buffer has.
pub fn marksAvailable(rt: *const Runtime, cmd: core.Command) bool {
    _ = .{ rt, cmd };
    return true;
}

/// The marker commands (see `Command.mark_toggle` and the others).
pub fn runMarks(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    const ed = rt.ws.current();
    switch (cmd) {
        .mark_toggle => _ = try ed.toggleUserMark(),
        .mark_clear_file => try ed.clearUserMarks(),
        .mark_note => |text| _ = try ed.setMarkNote(lineOfCaret(ed), text),
        .mark_next => try step(rt, true),
        .mark_previous => try step(rt, false),
        .mark_goto => |index| try gotoIndex(rt, index),
        .mark_remove => |index| try removeIndex(rt, index),
        else => unreachable,
    }
    try sync(rt);
}

/// Every mark of the project (open buffers as they are now, files not open as `.fugon/marks.zon` has them), sorted by path then line, copied into `arena`.
pub fn markList(rt: *Runtime, arena: std.mem.Allocator) Runtime.Error![]const MarkInfo {
    var out: std.ArrayList(MarkInfo) = .empty;
    // Open buffers first: their marks have moved with the text.
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const path = rt.ws.pathOf(id) orelse continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const name = rt.nameFor(path);
        const entries = try ed.userMarkEntries(arena);
        for (entries) |m| {
            try out.append(arena, .{
                .path = try arena.dupe(u8, name),
                .line = m.line,
                .note = try arena.dupe(u8, m.note),
                .text = try lineTextOfBuffer(ed, m.line, arena),
            });
        }
    }
    // Then the store, for files no buffer has open.
    for (rt.marks.marks.items) |m| {
        if (isOpen(rt, m.path)) continue;
        try out.append(arena, .{
            .path = try arena.dupe(u8, m.path),
            .line = m.line,
            .note = try arena.dupe(u8, m.note),
            .text = try lineTextOfFile(rt, m.path, m.line, arena),
        });
    }
    std.mem.sort(MarkInfo, out.items, {}, struct {
        fn less(_: void, a: MarkInfo, b: MarkInfo) bool {
            return switch (std.mem.order(u8, a.path, b.path)) {
                .lt => true,
                .gt => false,
                .eq => a.line < b.line,
            };
        }
    }.less);
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- the file

/// Reads `<root>/.fugon/marks.zon` into `rt.marks`. A file that is not there, cannot be read, is not UTF-8, nests too deep or is
/// not this shape leaves no marks (not an error: the editor works, and the next change writes the file again).
pub fn load(rt: *Runtime) Runtime.Error!void {
    if (rt.marks.path) |old| rt.gpa.free(old);
    rt.marks.path = try std.fs.path.join(rt.gpa, &.{ rt.root, ".fugon", "marks.zon" });
    freeList(rt.gpa, &rt.marks.marks);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, rt.marks.path.?, rt.gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // not there, or not a file that can be read: no marks
    };
    defer rt.gpa.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return;
    if (zon_guard.nestsTooDeep(bytes)) return;

    const z = try rt.gpa.dupeSentinel(u8, bytes, 0);
    defer rt.gpa.free(z);
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(ZonFile, .{
        .gpa = rt.gpa,
        .arena = arena.allocator(),
        .source = z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return, // a bad file is no marks, never a crash
    };

    var fresh: std.ArrayList(StoredMark) = .empty;
    errdefer freeList(rt.gpa, &fresh);
    for (parsed.marks) |m| {
        if (m.line == 0) continue;
        const path = try rt.gpa.dupe(u8, m.path);
        const note = rt.gpa.dupe(u8, m.note) catch |err| {
            rt.gpa.free(path);
            return err;
        };
        fresh.append(rt.gpa, .{ .path = path, .line = m.line, .note = note }) catch |err| {
            rt.gpa.free(path);
            rt.gpa.free(note);
            return err;
        };
    }
    rt.marks.marks = fresh;
}

/// Writes every mark to `<root>/.fugon/marks.zon`, making `.fugon` when it is not there. A failure is not the user's: the marks in
/// memory are what the editor works with, and the next change writes again.
fn writeState(rt: *Runtime) void {
    const path = rt.marks.path orelse return;
    var out: std.Io.Writer.Allocating = .init(rt.gpa);
    defer out.deinit();
    const w = &out.writer;
    emit(w, ".{\n    .marks = .{\n") catch return;
    for (rt.marks.marks.items) |m| {
        emit(w, "        .{ .path = ") catch return;
        emitString(w, m.path) catch return;
        w.print(", .line = {d}, .note = ", .{m.line}) catch return;
        emitString(w, m.note) catch return;
        emit(w, " },\n") catch return;
    }
    emit(w, "    },\n}\n") catch return;

    if (std.fs.path.dirname(path)) |folder| {
        std.Io.Dir.cwd().createDirPath(rt.io, folder) catch return;
    }
    var source: Source = .{ .bytes = out.written() };
    atomic_write.write(rt.io, rt.gpa, path, &source) catch {};
}

/// The whole file as one piece for `atomic_write`.
const Source = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(s: *@This()) anyerror!?[]const u8 {
        if (s.at >= s.bytes.len) return null;
        s.at = s.bytes.len;
        return s.bytes;
    }
};

fn emit(w: *std.Io.Writer, bytes: []const u8) error{OutOfMemory}!void {
    w.writeAll(bytes) catch return error.OutOfMemory;
}

/// `s` as a `.zon` string literal: quoted, every byte that needs it escaped. A byte (or sequence) that is not UTF-8 is written as
/// `?`, so the file is always valid UTF-8.
fn emitString(w: *std.Io.Writer, s: []const u8) error{OutOfMemory}!void {
    try emit(w, "\"");
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try emit(w, "?");
            i += 1;
            continue;
        };
        if (i + len > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + len])) {
            try emit(w, "?");
            i += 1;
            continue;
        }
        std.zig.stringEscape(s[i .. i + len], w) catch return error.OutOfMemory;
        i += len;
    }
    try emit(w, "\"");
}

/// What `std.zon` reads `.fugon/marks.zon` into.
const ZonMark = struct {
    path: []const u8 = "",
    line: u32 = 0,
    note: []const u8 = "",
};

const ZonFile = struct {
    marks: []const ZonMark = &.{},
};

fn freeList(gpa: std.mem.Allocator, list: *std.ArrayList(StoredMark)) void {
    for (list.items) |m| {
        gpa.free(m.path);
        gpa.free(m.note);
    }
    list.deinit(gpa);
    list.* = .empty;
}

// ---------------------------------------------------------------- the store

/// Called after every command: puts the open buffers' marks into the store and writes the file when that changes it. A command
/// that moved no mark and changed no note does no allocation and no write.
pub fn afterCommand(rt: *Runtime) Runtime.Error!void {
    return sync(rt);
}

/// Puts the marks a buffer that is being opened (or loaded again) has in the store onto it, with their notes. Marks of lines the
/// text no longer has are dropped.
pub fn applyToBuffer(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    const ed = rt.ws.bufferOf(id) orelse return;
    const path = rt.ws.pathOf(id) orelse {
        try ed.clearUserMarks();
        return;
    };
    const name = rt.nameFor(path);
    var specs: std.ArrayList(core.Buffer.MarkSpec) = .empty;
    defer specs.deinit(rt.gpa);
    for (rt.marks.marks.items) |m| {
        if (!std.mem.eql(u8, m.path, name)) continue;
        try specs.append(rt.gpa, .{ .line = m.line, .note = m.note });
    }
    try ed.applyUserMarks(specs.items);
}

/// Rebuilds the store from the open buffers and the marks of the files that are not open, and writes the file if it differs.
fn sync(rt: *Runtime) Runtime.Error!void {
    if (!needsSync(rt)) return;
    var fresh: std.ArrayList(StoredMark) = .empty;
    errdefer freeList(rt.gpa, &fresh);

    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const path = rt.ws.pathOf(id) orelse continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const name = rt.nameFor(path);
        const entries = try ed.userMarkEntries(rt.gpa);
        defer rt.gpa.free(entries);
        for (entries) |m| try appendStored(rt.gpa, &fresh, name, m.line, m.note);
    }
    // Marks of files that are not open are the ones written last.
    for (rt.marks.marks.items) |m| {
        if (isOpen(rt, m.path)) continue;
        try appendStored(rt.gpa, &fresh, m.path, m.line, m.note);
    }
    std.mem.sort(StoredMark, fresh.items, {}, struct {
        fn less(_: void, a: StoredMark, b: StoredMark) bool {
            return switch (std.mem.order(u8, a.path, b.path)) {
                .lt => true,
                .gt => false,
                .eq => a.line < b.line,
            };
        }
    }.less);

    if (same(rt.marks.marks.items, fresh.items)) {
        freeList(rt.gpa, &fresh);
        return;
    }
    freeList(rt.gpa, &rt.marks.marks);
    rt.marks.marks = fresh;
    writeState(rt);
}

fn appendStored(gpa: std.mem.Allocator, list: *std.ArrayList(StoredMark), path: []const u8, line: u32, note: []const u8) Runtime.Error!void {
    const p = try gpa.dupe(u8, path);
    errdefer gpa.free(p);
    const n = try gpa.dupe(u8, note);
    list.append(gpa, .{ .path = p, .line = line, .note = n }) catch |err| {
        gpa.free(p);
        gpa.free(n);
        return err;
    };
}

fn same(a: []const StoredMark, b: []const StoredMark) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.line != y.line or !std.mem.eql(u8, x.path, y.path) or !std.mem.eql(u8, x.note, y.note)) return false;
    }
    return true;
}

/// Whether the store can differ from what the open buffers and the files that are not open say: a buffer has a mark, or the
/// store has a mark of a file that is open (it must go when the buffer has none). The marks of files that are not open are the
/// store's own and cannot have changed.
fn needsSync(rt: *const Runtime) bool {
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const ed = rt.ws.bufferOf(rt.ws.idAt(i)) orelse continue;
        if (ed.userMarkCount() > 0) return true;
    }
    for (rt.marks.marks.items) |m| {
        if (isOpen(rt, m.path)) return true;
    }
    return false;
}

fn isOpen(rt: *const Runtime, name: []const u8) bool {
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const path = rt.ws.pathOf(rt.ws.idAt(i)) orelse continue;
        if (std.mem.eql(u8, rt.nameFor(path), name)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- the commands

fn lineOfCaret(ed: *const core.Buffer) u32 {
    return @intCast(ed.position().line + 1);
}

fn step(rt: *Runtime, forward: bool) Runtime.Error!void {
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const list = try markList(rt, arena.allocator());
    if (list.len == 0) return setMessage(rt, "no marks", .{});

    const current = rt.currentPath();
    const current_path = if (current) |p| rt.nameFor(p) else "";
    const current_line = lineOfCaret(rt.ws.current());

    var target: ?MarkInfo = null;
    if (forward) {
        for (list) |m| {
            if (after(m, current_path, current_line)) {
                target = m;
                break;
            }
        }
        target = target orelse list[0];
    } else {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const m = list[i];
            if (before(m, current_path, current_line)) {
                target = m;
                break;
            }
        }
        target = target orelse list[list.len - 1];
    }
    try goto(rt, target.?);
}

fn after(m: MarkInfo, path: []const u8, line: u32) bool {
    return switch (std.mem.order(u8, m.path, path)) {
        .gt => true,
        .lt => false,
        .eq => m.line > line,
    };
}

fn before(m: MarkInfo, path: []const u8, line: u32) bool {
    return switch (std.mem.order(u8, m.path, path)) {
        .lt => true,
        .gt => false,
        .eq => m.line < line,
    };
}

fn gotoIndex(rt: *Runtime, index: usize) Runtime.Error!void {
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const list = try markList(rt, arena.allocator());
    if (index >= list.len) return setMessage(rt, "no such mark", .{});
    try goto(rt, list[index]);
}

fn goto(rt: *Runtime, m: MarkInfo) Runtime.Error!void {
    const id = (try rt.open(m.path)) orelse return;
    _ = id;
    try rt.ws.run(.{ .move = .{ .to_line_cell = .{ .line = m.line - 1, .cell = 0 } } });
}

fn removeIndex(rt: *Runtime, index: usize) Runtime.Error!void {
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const list = try markList(rt, arena.allocator());
    if (index >= list.len) return setMessage(rt, "no such mark", .{});
    const m = list[index];
    const abs = try rt.resolve(m.path);
    defer rt.gpa.free(abs);
    if (rt.ws.findByPath(abs)) |id| {
        const ed = rt.ws.bufferOf(id) orelse return;
        _ = try ed.removeUserMarkLine(m.line);
    } else {
        removeStored(rt, m.path, m.line);
    }
    try sync(rt);
}

fn removeStored(rt: *Runtime, path: []const u8, line: u32) void {
    var i: usize = 0;
    while (i < rt.marks.marks.items.len) {
        const m = rt.marks.marks.items[i];
        if (m.line == line and std.mem.eql(u8, m.path, path)) {
            const gone = rt.marks.marks.orderedRemove(i);
            rt.gpa.free(gone.path);
            rt.gpa.free(gone.note);
            continue;
        }
        i += 1;
    }
}

fn setMessage(rt: *Runtime, comptime fmt: []const u8, args: anytype) Runtime.Error!void {
    const message = try std.fmt.allocPrint(rt.gpa, fmt, args);
    rt.gpa.free(rt.dap.message);
    rt.dap.message = message;
    rt.redraw = true;
}

// ---------------------------------------------------------------- the text of a mark's line

fn lineTextOfBuffer(ed: *const core.Buffer, line: u32, arena: std.mem.Allocator) Runtime.Error![]const u8 {
    if (line == 0) return "";
    const index: usize = line - 1;
    const text = ed.text();
    if (index >= text.lineCount()) return "";
    return trimCut(arena, text.line(index));
}

fn lineTextOfFile(rt: *Runtime, path: []const u8, line: u32, arena: std.mem.Allocator) Runtime.Error![]const u8 {
    if (line == 0) return "";
    const abs = try rt.resolve(path);
    defer rt.gpa.free(abs);
    const r = rt.read(abs) catch return "";
    defer rt.gpa.free(r.bytes);
    var start: usize = 0;
    var l: u32 = 1;
    while (l < line) : (l += 1) {
        const nl = std.mem.indexOfScalar(u8, r.bytes[start..], '\n') orelse return "";
        start += nl + 1;
    }
    const end = std.mem.indexOfScalar(u8, r.bytes[start..], '\n') orelse r.bytes.len - start;
    return trimCut(arena, r.bytes[start .. start + end]);
}

fn trimCut(arena: std.mem.Allocator, raw: []const u8) Runtime.Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    return arena.dupe(u8, trimmed[0..@min(trimmed.len, text_max)]);
}
