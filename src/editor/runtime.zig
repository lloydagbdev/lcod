//! The editor core as a host sees it: one handle with a few verbs, and nothing else of the core is for a host to touch.
//!
//!   - `run(command)` changes things, and `available(command)` says whether a command would do anything now;
//!   - `snapshot(&snap, rows, extra)` is how a host reads the editor, to paint it;
//!   - `poll()` and `events()` are how the editor says what happened on its own (a file reloaded, a conflict);
//!   - `buffers()`, `listDir(path)` and `currentPath()` are the lists a picker or a tree shows.
//! Every one is data in and data out, with ids and no pointers, so each is one request and one reply the day the core is
//! its own process. A host never holds a `Buffer` or a `Workspace`: this owns them.
//!
//! Underneath it is the layer that does the I/O: it opens, saves and reloads files, knows the root directory, lists
//! directories, and watches the open files for changes made by someone else. It sits above the pure tier (`Buffer`,
//! `Workspace`), which it drives, and below the hosts, which then only do UI: a file picker or a tree asks for `listDir`,
//! picks a path and runs `.file = .{ .open = path }`; a status line shows what the snapshot says (`conflict`); a toast
//! shows the `events`.
//!
//! It takes the `std.Io` from whoever builds it and owns no thread and no loop. Watching is polling: the host calls
//! `poll` every frame or tick and the runtime does the work at most every `poll_interval_ms`. A change to a file whose
//! buffer has no unsaved changes is loaded silently (an `Event.reloaded`); a change under unsaved edits is never
//! applied: the buffer is marked in conflict (an `Event.conflict`) and `save` refuses until the host runs
//! `save_overwrite`, `reload` or `revert`.
//!
//! I/O that fails does not fail the command: nothing changes and an `Event.failed` says what and why, so a host has one
//! place to show it. Only running out of memory is an error.
const std = @import("std");
const core = @import("root.zig");
const ws_mod = @import("workspace.zig");
const Workspace = ws_mod.Workspace;
const Disk = ws_mod.Disk;

/// What happened that a host may want to show. Ids, not pointers: the buffer may be gone by the time it is read.
pub const Event = union(enum) {
    /// A buffer was written to its file.
    saved: core.BufferId,
    /// A buffer was read again because its file changed on disk (it had no unsaved changes), or on a `reload`/`revert`.
    reloaded: core.BufferId,
    /// The file changed on disk, and the buffer has unsaved changes: it was left alone and marked in conflict.
    conflict: core.BufferId,
    /// The file is gone from disk. The buffer keeps its text and its path; a save writes the file again.
    deleted: core.BufferId,
    /// A file command did not happen. `id` is the buffer it was for, if there was one.
    failed: struct { op: Op, reason: Reason, id: ?core.BufferId },

    pub const Op = enum { open, save, save_as, reload, revert, set_root, list };
    pub const Reason = enum {
        not_found,
        access_denied,
        is_directory,
        not_a_directory,
        /// The file already exists (`save_as` refuses to overwrite).
        exists,
        /// The file changed on disk since it was read: `save` refuses, `save_overwrite` does not.
        changed_on_disk,
        /// The buffer has unsaved changes, and `reload` would throw them away.
        unsaved_changes,
        /// The buffer has no file: `save` has nowhere to write (a host asks for a name and runs `save_as`).
        no_path,
        too_big,
        /// The file is not valid UTF-8 (binary, or another encoding): the editor's text is UTF-8.
        not_utf8,
        io,
    };
};

pub const DirEntry = struct {
    /// Owned by the listing: free it with `Runtime.freeListing`.
    name: []u8,
    kind: Kind,

    pub const Kind = enum { directory, file, other };
};

/// The most a file can be and still be opened.
pub const max_file_size: usize = 256 * 1024 * 1024;

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Owned here. Not for hosts: they go through the methods below.
    ws: Workspace,
    /// Absolute, normalized, no trailing separator. Relative paths in commands are relative to it.
    root: []u8,
    pending: std.ArrayList(Event) = .empty,
    /// How often `poll` looks at the disk.
    poll_interval_ms: u32 = 500,
    last_poll: ?std.Io.Timestamp = null,

    pub const Error = error{OutOfMemory};

    /// `root` is a directory path, absolute or relative to the process's working directory. It is not touched until
    /// something is opened, so a root that does not exist is only noticed then. The workspace starts with one buffer, named
    /// `name` and holding `contents`; the first file opened replaces it if nothing was typed into it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, contents: []const u8) !Runtime {
        var ws = try Workspace.init(gpa, name, contents);
        errdefer ws.deinit();
        const abs = try absolute(gpa, io, root);
        return .{ .gpa = gpa, .io = io, .ws = ws, .root = abs };
    }

    pub fn deinit(rt: *Runtime) void {
        rt.ws.deinit();
        rt.gpa.free(rt.root);
        rt.pending.deinit(rt.gpa);
    }

    // ---- reading ----

    /// Brings `snap` up to date for a view of `visible` rows (and `extra` partly visible ones): the current buffer's rows,
    /// carets and modes, and its name, file and state. True if anything changed since the last call.
    pub fn snapshot(rt: *Runtime, snap: *core.Snapshot, visible: usize, extra: usize) !bool {
        const ed = rt.ws.current();
        const rows_changed = try snap.update(ed, visible, extra);
        const id = rt.ws.currentId();
        const meta_changed = try snap.setMeta(.{
            .name = rt.ws.currentName(),
            .path = rt.ws.pathOf(id),
            .dirty = ed.isDirty(),
            .conflict = rt.ws.conflictOf(id),
            .index = rt.ws.currentIndex(),
            .count = rt.ws.count(),
        });
        return rows_changed or meta_changed;
    }

    /// The open buffers in the order they were opened, for a picker or a tab bar. The caller frees the slice; the names and
    /// paths in it are borrowed and valid until the next command.
    pub fn buffers(rt: *const Runtime, gpa: std.mem.Allocator) ![]core.BufferInfo {
        return rt.ws.buffers(gpa);
    }

    /// The current buffer's file (absolute), if it has one. Valid until the next command.
    pub fn currentPath(rt: *const Runtime) ?[]const u8 {
        return rt.ws.pathOf(rt.ws.currentId());
    }

    /// What a copy puts on the clipboard: the selected text (several selections one per line), or null when nothing is
    /// selected. The caller frees it. The clipboard itself is the host's: this only says what goes on it.
    pub fn copyText(rt: *const Runtime, gpa: std.mem.Allocator) !?[]u8 {
        return rt.ws.current().selectedText(gpa);
    }

    /// A cut: the same text as `copyText`, and the selections deleted (one undo step). Null, and nothing deleted, when
    /// nothing is selected. The host puts the text on the clipboard.
    pub fn cut(rt: *Runtime, gpa: std.mem.Allocator) !?[]u8 {
        const text = (try rt.copyText(gpa)) orelse return null;
        errdefer gpa.free(text);
        try rt.ws.run(.delete_selection);
        return text;
    }

    /// Where the search of the current buffer stands: whether there is one, how many matches, which is current.
    pub fn searchStatus(rt: *const Runtime) core.SearchStatus {
        return rt.ws.current().searchStatus();
    }

    /// What a service (tree-sitter, the language server, search) says about a buffer's text: see `decoration.zig`. A
    /// buffer that is gone ignores it.
    pub fn setDecorations(rt: *Runtime, id: core.BufferId, owner: core.DecorationOwner, items: []const core.Decoration) !void {
        if (rt.ws.bufferOf(id)) |ed| try ed.setDecorations(owner, items);
    }

    // ---- doing ----

    /// Runs a command: the file commands here, everything else on the workspace.
    pub fn run(rt: *Runtime, cmd: core.Command) Error!void {
        switch (cmd) {
            .file => |f| switch (f) {
                .open => |p| _ = try rt.open(p),
                .save => try rt.save(false),
                .save_overwrite => try rt.save(true),
                .save_as => |p| try rt.saveAs(p),
                .reload => try rt.reload(false),
                .revert => try rt.reload(true),
                .set_root => |p| try rt.setRoot(p),
            },
            else => try rt.ws.run(cmd),
        }
    }

    /// Whether `cmd` would do something right now.
    pub fn available(rt: *const Runtime, cmd: core.Command) bool {
        switch (cmd) {
            .file => |f| {
                const id = rt.ws.currentId();
                const has_path = rt.ws.pathOf(id) != null;
                const dirty = rt.ws.current().isDirty();
                const conflict = rt.ws.conflictOf(id);
                return switch (f) {
                    .open, .save_as, .set_root => true,
                    .save => has_path,
                    .save_overwrite => has_path and conflict,
                    .reload => has_path and !dirty,
                    .revert => has_path and (dirty or conflict),
                };
            },
            else => return rt.ws.available(cmd),
        }
    }

    /// Opens a file in a buffer, or switches to the buffer that already has it, and returns its id. A path that does not
    /// exist gives an empty buffer that creates the file when saved. Null if it failed (an `Event.failed` says why).
    pub fn open(rt: *Runtime, path: []const u8) Error!?core.BufferId {
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);

        if (rt.ws.findByPath(abs)) |id| {
            try rt.ws.run(.{ .buffer = .{ .switch_to = id } });
            return id;
        }

        var disk: ?Disk = null;
        var bytes: []u8 = &.{};
        defer if (disk != null) rt.gpa.free(bytes);
        if (rt.read(abs)) |r| {
            bytes = r.bytes;
            disk = r.disk;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {}, // a new file
            else => |e| {
                try rt.fail(.open, e, null);
                return null;
            },
        }

        const name = rt.nameFor(abs);
        if (rt.ws.isPristineScratch()) {
            // the untouched first buffer is replaced by the first real file, rather than left behind
            const id = rt.ws.currentId();
            try rt.ws.setFile(id, abs, name, disk);
            try rt.ws.current().load(bytes);
            return id;
        }
        const id = try rt.ws.open(name, bytes);
        errdefer rt.ws.run(.{ .buffer = .close }) catch {};
        try rt.ws.setFile(id, abs, name, disk);
        return id;
    }

    fn save(rt: *Runtime, overwrite: bool) Error!void {
        const id = rt.ws.currentId();
        const path = rt.ws.pathOf(id) orelse return rt.failReason(.save, .no_path, id);
        if (!overwrite and (rt.ws.conflictOf(id) or rt.changedOnDisk(path, rt.ws.diskOf(id)))) {
            rt.ws.setConflict(id, true);
            return rt.failReason(.save, .changed_on_disk, id);
        }
        try rt.write(.save, id, path, null);
    }

    fn saveAs(rt: *Runtime, path: []const u8) Error!void {
        const id = rt.ws.currentId();
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);
        if (rt.statOf(abs)) |_| {
            return rt.failReason(.save_as, .exists, id);
        } else |err| switch (err) {
            error.NotFound => {},
            else => |e| return rt.fail(.save_as, e, id),
        }
        try rt.write(.save_as, id, abs, abs);
    }

    /// Writes the buffer to `path`; if `new_path` is given it becomes the buffer's file.
    fn write(rt: *Runtime, op: Event.Op, id: core.BufferId, path: []const u8, new_path: ?[]const u8) Error!void {
        const ed = rt.ws.bufferOf(id) orelse return;
        // the text is written piece by piece: it is not necessarily one slice
        var file = std.Io.Dir.cwd().createFile(rt.io, path, .{}) catch |err| return rt.fail(op, mapWriteError(err), id);
        defer file.close(rt.io);
        var parts = ed.text().chunks(0, ed.text().len());
        while (parts.next()) |part| {
            file.writeStreamingAll(rt.io, part) catch |err| return rt.fail(op, mapWriteError(err), id);
        }
        const disk = rt.statOf(path) catch null; // written, so a failed stat only means the next poll sees a change
        if (new_path) |p| {
            try rt.ws.setFile(id, p, rt.nameFor(p), disk);
        } else {
            rt.ws.setDisk(id, disk);
            rt.ws.setConflict(id, false);
        }
        ed.markSaved();
        try rt.push(.{ .saved = id });
    }

    fn reload(rt: *Runtime, discard: bool) Error!void {
        const id = rt.ws.currentId();
        const op: Event.Op = if (discard) .revert else .reload;
        const path = rt.ws.pathOf(id) orelse return rt.failReason(op, .no_path, id);
        const ed = rt.ws.bufferOf(id) orelse return;
        if (!discard and ed.isDirty()) return rt.failReason(op, .unsaved_changes, id);
        try rt.reloadInto(op, id, path);
    }

    /// Reads the buffer's file again. A file that is gone is the `deleted` case, not a failure.
    fn reloadInto(rt: *Runtime, op: Event.Op, id: core.BufferId, path: []const u8) Error!void {
        const ed = rt.ws.bufferOf(id) orelse return;
        const r = rt.read(path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {
                rt.ws.setDisk(id, null);
                return rt.push(.{ .deleted = id });
            },
            else => |e| return rt.fail(op, e, id),
        };
        defer rt.gpa.free(r.bytes);
        try ed.load(r.bytes);
        rt.ws.setDisk(id, r.disk);
        rt.ws.setConflict(id, false);
        try rt.push(.{ .reloaded = id });
    }

    fn setRoot(rt: *Runtime, path: []const u8) Error!void {
        const abs = try rt.resolve(path);
        errdefer rt.gpa.free(abs);
        var dir = std.Io.Dir.cwd().openDir(rt.io, abs, .{}) catch |err| {
            rt.gpa.free(abs);
            return rt.fail(.set_root, mapOpenError(err), null);
        };
        dir.close(rt.io);
        // names first: they are the only thing here that can run out of memory after the root has changed
        const old = rt.root;
        rt.root = abs;
        errdefer rt.root = old;
        const infos = try rt.ws.buffers(rt.gpa);
        defer rt.gpa.free(infos);
        for (infos) |info| {
            if (info.path) |p| try rt.ws.setName(info.id, rt.nameFor(p));
        }
        rt.gpa.free(old);
    }

    // ---- watching ----

    /// Looks at the open files, at most every `poll_interval_ms`. Cheap to call every frame.
    pub fn poll(rt: *Runtime) Error!void {
        const now = std.Io.Timestamp.now(rt.io, .awake);
        if (rt.last_poll) |last| {
            const elapsed_ms = @divTrunc(last.durationTo(now).nanoseconds, std.time.ns_per_ms);
            if (elapsed_ms < rt.poll_interval_ms) return;
        }
        rt.last_poll = now;
        try rt.check();
    }

    /// Looks at the open files now.
    pub fn check(rt: *Runtime) Error!void {
        const infos = try rt.ws.buffers(rt.gpa);
        defer rt.gpa.free(infos);
        for (infos) |info| {
            const path = info.path orelse continue;
            if (info.conflict) continue; // already told; a host resolves it with save_overwrite, reload or revert
            const known = rt.ws.diskOf(info.id);
            if (!rt.changedOnDisk(path, known)) continue;
            const dirty = (rt.ws.bufferOf(info.id) orelse continue).isDirty();
            const gone = if (rt.statOf(path)) |_| false else |_| true;
            if (gone) {
                // nothing on disk to overwrite, so not a conflict: a save writes the file again
                rt.ws.setDisk(info.id, null);
                try rt.push(.{ .deleted = info.id });
            } else if (dirty) {
                rt.ws.setConflict(info.id, true);
                try rt.push(.{ .conflict = info.id });
            } else {
                try rt.reloadInto(.reload, info.id, path);
            }
        }
    }

    /// Whether the file is not as it was when `known` was taken. A file that did not exist (null) and still does not is
    /// unchanged; so is a file that is gone when it was already known to be gone.
    fn changedOnDisk(rt: *const Runtime, path: []const u8, known: ?Disk) bool {
        const now = rt.statOf(path) catch return known != null;
        const k = known orelse return true;
        return k.mtime_ns != now.mtime_ns or k.size != now.size;
    }

    // ---- directories ----

    /// The entries of a directory (relative to the root, or absolute; "" is the root), directories first, then by name.
    /// For a file picker or a tree. Hidden files are included: hiding them is the host's choice. Free it with
    /// `freeListing`. Null if the directory could not be read (an `Event.failed` says why).
    pub fn listDir(rt: *Runtime, path: []const u8) Error!?[]DirEntry {
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);
        var dir = std.Io.Dir.cwd().openDir(rt.io, abs, .{ .iterate = true }) catch |err| {
            try rt.fail(.list, mapOpenError(err), null);
            return null;
        };
        defer dir.close(rt.io);

        var out: std.ArrayList(DirEntry) = .empty;
        errdefer {
            for (out.items) |e| rt.gpa.free(e.name);
            out.deinit(rt.gpa);
        }
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(rt.io) catch |err| {
                for (out.items) |e| rt.gpa.free(e.name);
                out.deinit(rt.gpa);
                try rt.fail(.list, mapOpenError(err), null);
                return null;
            }) orelse break;
            const name = try rt.gpa.dupe(u8, entry.name);
            errdefer rt.gpa.free(name);
            try out.append(rt.gpa, .{ .name = name, .kind = switch (entry.kind) {
                .directory => .directory,
                .file => .file,
                else => .other,
            } });
        }
        std.mem.sort(DirEntry, out.items, {}, lessThan);
        return try out.toOwnedSlice(rt.gpa);
    }

    pub fn freeListing(gpa: std.mem.Allocator, entries: []DirEntry) void {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }

    fn lessThan(_: void, a: DirEntry, b: DirEntry) bool {
        const a_dir = a.kind == .directory;
        const b_dir = b.kind == .directory;
        if (a_dir != b_dir) return a_dir;
        return std.mem.lessThan(u8, a.name, b.name);
    }

    // ---- events ----

    /// What happened since the last `clearEvents`. Valid until the next command or poll.
    pub fn events(rt: *const Runtime) []const Event {
        return rt.pending.items;
    }

    pub fn clearEvents(rt: *Runtime) void {
        rt.pending.clearRetainingCapacity();
    }

    fn push(rt: *Runtime, e: Event) Error!void {
        try rt.pending.append(rt.gpa, e);
    }

    fn failReason(rt: *Runtime, op: Event.Op, reason: Event.Reason, id: ?core.BufferId) Error!void {
        try rt.push(.{ .failed = .{ .op = op, .reason = reason, .id = id } });
    }

    fn fail(rt: *Runtime, op: Event.Op, err: IoError, id: ?core.BufferId) Error!void {
        const reason: Event.Reason = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => .not_found,
            error.AccessDenied => .access_denied,
            error.IsDirectory => .is_directory,
            error.NotDirectory => .not_a_directory,
            error.TooBig => .too_big,
            error.NotUtf8 => .not_utf8,
            error.Io => .io,
        };
        try rt.failReason(op, reason, id);
    }

    // ---- paths and files ----

    /// An absolute, normalized path for `path` (absolute, or relative to the root). The caller frees it.
    pub fn resolve(rt: *const Runtime, path: []const u8) ![]u8 {
        return std.fs.path.resolveAlloc(rt.gpa, &.{ rt.root, path });
    }

    /// The name a buffer shows: the path relative to the root when it is inside it, else the whole path.
    pub fn nameFor(rt: *const Runtime, abs: []const u8) []const u8 {
        if (abs.len > rt.root.len and std.mem.startsWith(u8, abs, rt.root) and std.fs.path.isSep(abs[rt.root.len])) {
            return abs[rt.root.len + 1 ..];
        }
        return abs;
    }

    const IoError = error{ OutOfMemory, NotFound, AccessDenied, IsDirectory, NotDirectory, TooBig, NotUtf8, Io };

    fn statOf(rt: *const Runtime, abs: []const u8) IoError!Disk {
        const st = std.Io.Dir.cwd().statFile(rt.io, abs, .{}) catch |err| return mapOpenError(err);
        if (st.kind == .directory) return error.IsDirectory;
        return .{ .mtime_ns = st.mtime.nanoseconds, .size = st.size };
    }

    /// The file's bytes (the caller frees them), checked to be text, and what it looked like. The stat is taken before
    /// the read, so a write in between shows up as a change on the next poll instead of being missed.
    fn read(rt: *const Runtime, abs: []const u8) IoError!struct { bytes: []u8, disk: Disk } {
        const disk = try rt.statOf(abs);
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, abs, rt.gpa, .limited(max_file_size)) catch |err| {
            return mapOpenError(err);
        };
        errdefer rt.gpa.free(bytes);
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.NotUtf8;
        return .{ .bytes = bytes, .disk = disk };
    }
};

fn mapOpenError(err: anyerror) Runtime.IoError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.NotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.IsDir => error.IsDirectory,
        error.NotDir => error.NotDirectory,
        error.StreamTooLong, error.FileTooBig => error.TooBig,
        else => error.Io,
    };
}

fn mapWriteError(err: anyerror) Runtime.IoError {
    return mapOpenError(err);
}

/// An absolute, normalized form of `path`, resolved against the process's working directory when it is relative.
fn absolute(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(gpa, &.{path});
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return std.fs.path.resolveAlloc(gpa, &.{ cwd, path });
}

// ---- tests ----

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    rt: Runtime,
    root: [:0]u8,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fixture) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fixture, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn get(fx: *Fixture, name: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
    }

    fn expectText(fx: *Fixture, want: []const u8) !void {
        try core.expectText(fx.rt.ws.current().text(), want);
    }

    fn type_(fx: *Fixture, s: []const u8) !void {
        try fx.rt.run(.{ .insert = s });
    }

    /// The last event, and clears them all.
    fn last(fx: *Fixture) ?Event {
        defer fx.rt.clearEvents();
        const ev = fx.rt.events();
        return if (ev.len == 0) null else ev[ev.len - 1];
    }

    fn lastFailure(fx: *Fixture) ?Event.Reason {
        const e = fx.last() orelse return null;
        return switch (e) {
            .failed => |f| f.reason,
            else => null,
        };
    }
};

test "opening a file replaces the untouched scratch buffer, and names the buffer relative to the root" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "hello");

    const id = (try fx.rt.open("a.txt")).?;
    try testing.expectEqual(@as(usize, 1), fx.rt.ws.count());
    try testing.expectEqual(id, fx.rt.ws.currentId());
    try testing.expectEqualStrings("a.txt", fx.rt.ws.currentName());
    try fx.expectText("hello");
    try testing.expect(!fx.rt.ws.current().isDirty());

    // opening it again switches to it instead of opening a second buffer
    _ = try fx.rt.open("./a.txt");
    try testing.expectEqual(@as(usize, 1), fx.rt.ws.count());
}

test "a second file gets its own buffer; the same path in another spelling finds the first" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "A");
    try fx.put("b.txt", "B");
    const a = (try fx.rt.open("a.txt")).?;
    const b = (try fx.rt.open("b.txt")).?;
    try testing.expect(a != b);
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.count());
    try testing.expectEqual(a, (try fx.rt.open("x/../a.txt")).?);
    try testing.expectEqual(a, fx.rt.ws.currentId());
}

test "a path that does not exist opens an empty buffer that creates the file on save" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("new.txt");
    try fx.expectText("");
    try fx.type_("fresh");
    try fx.rt.run(.{ .file = .save });
    const got = try fx.get("new.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("fresh", got);
    try testing.expect(!fx.rt.ws.current().isDirty());
    try testing.expect(fx.last().? == .saved);
}

test "binary files, directories and too-big files are refused with a reason, and change nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("bin", "ok\xff\xfe");
    try testing.expectEqual(@as(?core.BufferId, null), try fx.rt.open("bin"));
    try testing.expectEqual(Event.Reason.not_utf8, fx.lastFailure().?);
    try fx.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try testing.expectEqual(@as(?core.BufferId, null), try fx.rt.open("sub"));
    try testing.expectEqual(Event.Reason.is_directory, fx.lastFailure().?);
    try testing.expectEqual(@as(usize, 1), fx.rt.ws.count());
    try testing.expect(fx.rt.ws.isPristineScratch());
}

test "save refuses when the file changed on disk, save_overwrite does not" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    _ = try fx.rt.open("a.txt");
    try fx.type_("mine ");
    try fx.put("a.txt", "someone else's longer text");

    try fx.rt.run(.{ .file = .save });
    try testing.expectEqual(Event.Reason.changed_on_disk, fx.lastFailure().?);
    try testing.expect(fx.rt.ws.conflictOf(fx.rt.ws.currentId()));
    try testing.expect(fx.rt.ws.current().isDirty());
    {
        const got = try fx.get("a.txt");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("someone else's longer text", got);
    }

    try testing.expect(fx.rt.available(.{ .file = .save_overwrite }));
    try fx.rt.run(.{ .file = .save_overwrite });
    {
        const got = try fx.get("a.txt");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("mine one", got);
    }
    try testing.expect(!fx.rt.ws.conflictOf(fx.rt.ws.currentId()));
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "polling reloads a clean buffer whose file changed, and marks a dirty one in conflict" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    try fx.put("b.txt", "two");
    const a = (try fx.rt.open("a.txt")).?;
    const b = (try fx.rt.open("b.txt")).?;
    try fx.type_("edit "); // b is dirty
    fx.rt.clearEvents();

    try fx.put("a.txt", "one, changed");
    try fx.put("b.txt", "two, changed");
    try fx.rt.check();

    const ev = fx.rt.events();
    try testing.expectEqual(@as(usize, 2), ev.len);
    try testing.expectEqual(a, ev[0].reloaded);
    try testing.expectEqual(b, ev[1].conflict);
    try fx.expectText("edit two"); // b untouched
    try core.expectText(fx.rt.ws.bufferOf(a).?.text(), "one, changed");
    try testing.expect(fx.rt.ws.conflictOf(b));

    // told once, not on every poll
    fx.rt.clearEvents();
    try fx.rt.check();
    try testing.expectEqual(@as(usize, 0), fx.rt.events().len);
}

test "a file that disappears is reported; a dirty buffer keeps its text and can save it back" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    const a = (try fx.rt.open("a.txt")).?;
    try fx.type_("x");
    fx.rt.clearEvents();

    try fx.tmp.dir.deleteFile(testing.io, "a.txt");
    try fx.rt.check();
    try testing.expectEqual(a, fx.last().?.deleted);
    try fx.rt.check();
    try testing.expectEqual(@as(?Event, null), fx.last()); // not again

    try fx.rt.run(.{ .file = .save });
    const got = try fx.get("a.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("xone", got);
}

test "reload keeps unsaved changes; revert throws them away" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    _ = try fx.rt.open("a.txt");
    try fx.type_("x");
    try testing.expect(!fx.rt.available(.{ .file = .reload }));
    try fx.rt.run(.{ .file = .reload });
    try testing.expectEqual(Event.Reason.unsaved_changes, fx.lastFailure().?);
    try fx.expectText("xone");
    try fx.rt.run(.{ .file = .revert });
    try fx.expectText("one");
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "save_as names the buffer and refuses an existing file; a buffer with no file cannot save" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("taken.txt", "x");
    try fx.type_("text");
    try testing.expect(!fx.rt.available(.{ .file = .save }));
    try fx.rt.run(.{ .file = .save });
    try testing.expectEqual(Event.Reason.no_path, fx.lastFailure().?);

    try fx.rt.run(.{ .file = .{ .save_as = "taken.txt" } });
    try testing.expectEqual(Event.Reason.exists, fx.lastFailure().?);
    try fx.rt.run(.{ .file = .{ .save_as = "sub.txt" } });
    try testing.expectEqualStrings("sub.txt", fx.rt.ws.currentName());
    try testing.expect(fx.rt.ws.pathOf(fx.rt.ws.currentId()) != null);
    const got = try fx.get("sub.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("text", got);
}

test "listDir puts directories first, then sorts by name" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.txt", "");
    try fx.put("a.txt", "");
    try fx.tmp.dir.createDir(testing.io, "zdir", .default_dir);
    const list = (try fx.rt.listDir("")).?;
    defer Runtime.freeListing(testing.allocator, list);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("zdir", list[0].name);
    try testing.expectEqual(DirEntry.Kind.directory, list[0].kind);
    try testing.expectEqualStrings("a.txt", list[1].name);
    try testing.expectEqualStrings("b.txt", list[2].name);

    try testing.expectEqual(@as(?[]DirEntry, null), try fx.rt.listDir("nope"));
    try testing.expectEqual(Event.Reason.not_found, fx.lastFailure().?);
}

test "set_root renames the open buffers and resolves later paths against the new root" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try fx.put("sub/c.txt", "C");
    _ = try fx.rt.open("sub/c.txt");
    try testing.expectEqualStrings("sub/c.txt", fx.rt.ws.currentName());
    try fx.rt.run(.{ .file = .{ .set_root = "sub" } });
    try testing.expectEqualStrings("c.txt", fx.rt.ws.currentName());
    try fx.rt.run(.{ .file = .{ .set_root = "missing" } });
    try testing.expectEqual(Event.Reason.not_found, fx.lastFailure().?);
    try testing.expectEqualStrings("c.txt", fx.rt.ws.currentName());
}

test "commands that are not file commands go to the workspace" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .buffer = .new });
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.count());
    try testing.expect(fx.rt.available(.{ .buffer = .next }));
}
