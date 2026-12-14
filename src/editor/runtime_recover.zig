//! Recovery of unsaved text. While a buffer has unsaved changes, a copy of its text is kept outside the project, so that a crash, a kill or a power cut does not
//! lose it. This is not the session (`runtime_session.zig` keeps paths and carets, never text). The design is `docs/design-recovery.md`; the tests in
//! `runtime_recover_test.zig` are the specification.
//!
//! Layout, under the folder of the settings file:
//!
//!     recovery/<instance>/lock      held exclusively (`std.Io.File.tryLock`) for the life of the process; the system releases it on a crash
//!     recovery/<instance>/<n>.txt   the buffer's text, byte for byte (LF line ends, as the buffer holds it)
//!     recovery/<instance>/<n>.zon   the root, the path ("" for a scratch buffer), the line ends, the disk stamp and the caret
const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");
const Runtime = core.Runtime;
const atomic_write = @import("atomic_write.zig");
const zon_guard = @import("dap").zon_guard;

/// The name of the folder, next to the settings file.
pub const dir_name = "recovery";
/// A buffer is written once its text has been left alone this long: long enough not to write on every key, short enough to lose little.
pub const quiet_ms_default: u32 = 1000;
/// And at the latest this long after its first unwritten change, so that typing without a pause is still kept.
pub const max_wait_ms_default: u32 = 10_000;
/// A buffer larger than this is not kept: it is written whole on every pause, and 16 MiB is far past any source file.
pub const max_buffer_bytes: usize = 16 * 1024 * 1024;
/// The most buffers kept, and the most entries read from one folder: a bound for a hostile or runaway folder.
pub const max_entries = 64;
/// The most instance folders looked at by one restore. A killed editor with nothing unsaved leaves an empty folder, and those
/// must not hide a real copy behind them; a few thousand are far past any real count and still a bound for a hostile folder.
pub const max_folders = 4096;
/// The most one `.zon` may be and still be read: two paths of at most 4096 bytes, escaped, and a few numbers.
pub const max_meta_bytes: usize = 64 * 1024;
/// The most buffers written by one `poll`, so that a poll never stalls on many files.
pub const writes_per_poll = 2;

/// One buffer whose text is being kept: which buffer, the text version the service last saw and wrote, and when.
const Track = struct {
    id: core.BufferId,
    /// The `Buffer.textVersion` last seen by `service`; a different one is a change.
    seen: u64,
    /// Whether the entry on disk is current.
    written: bool,
    /// The text version the entry on disk holds.
    written_version: u64,
    /// The last time a change was seen (milliseconds on the runtime's clock).
    last_ms: i64,
    /// The first change since the entry on disk was last written, or null when it is current.
    first_ms: ?i64,
    /// This text was tried and cannot be kept (a failed write): nothing is retried and nothing is waited for until the
    /// text changes (`seen`). A text that is too large or that found no room is in `skipped` instead.
    blocked: bool = false,
};

/// The entry on disk now holds `version`.
fn markWritten(track: *Track, version: u64) void {
    track.written = true;
    track.written_version = version;
    track.first_ms = null;
    track.blocked = false;
}

/// A failed write is not retried on every poll: the text must change first, and the next change starts a new wait (an old
/// `first_ms` would make it due at once, so a lasting failure would be retried on every keystroke).
fn block(track: *Track) void {
    track.blocked = true;
    track.first_ms = null;
}

/// A dirty buffer whose text was tried and is not kept because it is too large or because `tracks` is full: nothing is
/// retried and nothing is waited for until the text changes. One per such open buffer (the workspace already holds one
/// buffer per entry, so this adds no new kind of growth).
const Skip = struct { id: core.BufferId, version: u64 };

pub const State = struct {
    /// `<settings folder>/recovery`, owned. Null until `enable`: then nothing here does anything.
    dir: ?[]u8 = null,
    quiet_ms: u32 = quiet_ms_default,
    max_wait_ms: u32 = max_wait_ms_default,
    /// A buffer longer than this is not kept (`max_buffer_bytes`; a field so that a test can lower it).
    max_bytes: usize = max_buffer_bytes,
    /// This process's folder under `dir` (`<instance>/`), owned; null until it could be made.
    instance: ?[]u8 = null,
    /// The lock in `instance`, held for as long as the process runs. Null when there is no instance (or the lock failed).
    lock: ?std.Io.File = null,
    /// Set when the instance folder could not be made: a failing file operation is not retried on every poll (rule 4).
    unavailable: bool = false,
    /// The buffers being kept, at most `max_entries`.
    tracks: std.ArrayList(Track) = .empty,
    /// The dirty buffers whose text was tried and is not kept (`Skip`).
    skipped: std.ArrayList(Skip) = .empty,

    /// Where `id` is in `tracks`, if its text is being kept.
    pub fn trackIndex(s: *const State, id: core.BufferId) ?usize {
        for (s.tracks.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    /// Where `id` is in `skipped`, if its text was tried and not kept.
    pub fn skipIndex(s: *const State, id: core.BufferId) ?usize {
        for (s.skipped.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    /// Forgets a skip record (the text changed, or the buffer is clean or gone).
    pub fn forgetSkip(s: *State, id: core.BufferId) void {
        if (s.skipIndex(id)) |i| _ = s.skipped.swapRemove(i);
    }

    /// Releases the lock and frees. The entries stay on disk (that is what a crash looks like); a folder with no entry is removed.
    pub fn deinit(s: *State, gpa: std.mem.Allocator, io: std.Io) void {
        if (s.lock) |f| {
            f.close(io);
            s.lock = null;
        }
        if (s.instance) |inst| {
            removeIfEmpty(io, inst);
            gpa.free(inst);
            s.instance = null;
        }
        s.tracks.deinit(gpa);
        s.skipped.deinit(gpa);
        if (s.dir) |d| gpa.free(d);
        s.* = .{};
    }
};

/// Turns recovery on, in the folder of the settings file (`loadSettings` first; with no place for the settings nothing happens). The host calls it once.
pub fn enable(rt: *Runtime) Runtime.Error!void {
    const settings = rt.settings_path orelse return;
    const folder = std.fs.path.dirname(settings) orelse ".";
    const dir = try std.fs.path.join(rt.gpa, &.{ folder, dir_name });
    forgetInstance(rt);
    if (rt.recovery.dir) |old| rt.gpa.free(old);
    rt.recovery.dir = dir;
    rt.recovery.unavailable = false;
    _ = try ensureInstance(rt);
}

/// From `poll`: writes what is due, and removes the entry of a buffer that is clean again or gone. A failing write is silent (rule 4).
pub fn service(rt: *Runtime) Runtime.Error!void {
    if (rt.recovery.dir == null) return;
    if (!(try ensureInstance(rt))) return;
    const now = std.Io.Timestamp.now(rt.io, .awake).toMilliseconds();
    var writes: usize = 0;

    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const ed = rt.ws.bufferOf(id) orelse continue;
        const version = ed.textVersion();
        const dirty = ed.isDirty();

        if (!dirty) {
            // Saved, undone back to the saved text, or reloaded: the copy is not needed any more.
            if (rt.recovery.trackIndex(id)) |k| {
                deleteEntry(rt, id);
                _ = rt.recovery.tracks.orderedRemove(k);
            }
            rt.recovery.forgetSkip(id);
            continue;
        }

        // A skip is about one text: a changed text is tried again (and if it is small enough and there is room, kept).
        if (rt.recovery.skipIndex(id)) |si| {
            if (rt.recovery.skipped.items[si].version != version) _ = rt.recovery.skipped.swapRemove(si);
        }
        if (rt.recovery.skipIndex(id) != null) continue;

        var k = rt.recovery.trackIndex(id);
        if (k == null) {
            // Too large, or no room for another entry: remember that this text was tried, so that nothing is retried and
            // `idleWake` does not wait for it until the text changes.
            if (ed.text().len() > rt.recovery.max_bytes or rt.recovery.tracks.items.len >= max_entries) {
                try rememberSkip(rt, id, version);
                continue;
            }
            try rt.recovery.tracks.append(rt.gpa, .{
                .id = id,
                .seen = version,
                .written = false,
                .written_version = 0,
                .last_ms = now,
                .first_ms = now,
            });
            k = rt.recovery.tracks.items.len - 1;
        }
        const track = &rt.recovery.tracks.items[k.?];
        if (track.seen != version) {
            track.seen = version;
            track.last_ms = now;
            // The first change since the last write, not the latest: typing without a pause must still reach `max_wait_ms`.
            if (track.first_ms == null) track.first_ms = now;
            track.blocked = false;
        }
        if (track.blocked) continue;

        if (ed.text().len() > rt.recovery.max_bytes) {
            // Too large to keep: an older copy of a smaller text is not the text any more. The slot goes to a buffer that can
            // be kept, and this text is remembered as tried.
            if (track.written) deleteEntry(rt, id);
            _ = rt.recovery.tracks.orderedRemove(k.?);
            try rememberSkip(rt, id, version);
            continue;
        }
        if (track.written and track.written_version == version) continue;
        if (writes >= writes_per_poll) continue;

        const quiet_left = now - track.last_ms;
        const wait_left = now - (track.first_ms orelse now);
        const due = quiet_left >= @as(i64, rt.recovery.quiet_ms) or wait_left >= @as(i64, rt.recovery.max_wait_ms);
        if (!due) continue;

        if (try writeEntry(rt, id)) {
            markWritten(track, version);
            writes += 1;
        } else if (try renewInstanceAfterLoss(rt)) {
            // The folder was removed by another editor's restore while we were writing: a new one is made, and this text is
            // written there once (task 3). A second failure waits for a change.
            if (try writeEntry(rt, id)) {
                markWritten(track, version);
                writes += 1;
            } else block(track);
        } else {
            block(track);
        }
    }

    // A buffer that was closed while it had unsaved changes: its entry goes with it.
    var n: usize = 0;
    while (n < rt.recovery.tracks.items.len) {
        const track = rt.recovery.tracks.items[n];
        if (rt.ws.bufferOf(track.id) == null) {
            deleteEntry(rt, track.id);
            _ = rt.recovery.tracks.orderedRemove(n);
        } else n += 1;
    }
    var s: usize = 0;
    while (s < rt.recovery.skipped.items.len) {
        if (rt.ws.bufferOf(rt.recovery.skipped.items[s].id) == null) {
            _ = rt.recovery.skipped.swapRemove(s);
        } else s += 1;
    }
}

/// Remembers that the text `version` of `id` was tried and is not kept (too large, or no room).
fn rememberSkip(rt: *Runtime, id: core.BufferId, version: u64) Runtime.Error!void {
    if (rt.recovery.skipIndex(id)) |i| {
        rt.recovery.skipped.items[i].version = version;
        return;
    }
    try rt.recovery.skipped.append(rt.gpa, .{ .id = id, .version = version });
}

/// Brings back the text left by instances that are gone (their lock is free), for the current root, as unsaved changes: one undo gives the disk's text back.
/// Never writes the user's file. Returns how many buffers came back, and sets a note when there were any. A live instance's folder is not touched.
pub fn restore(rt: *Runtime) Runtime.Error!usize {
    const dir = rt.recovery.dir orelse return 0;
    // The text is written to this instance's folder first; without one there is nowhere to adopt it.
    if (!(try ensureInstance(rt))) return 0;

    var top = std.Io.Dir.cwd().openDir(rt.io, dir, .{ .iterate = true }) catch return 0;
    defer top.close(rt.io);

    // The folders are collected first: restoring removes an entry's folder when it runs empty, and a directory is not
    // changed underneath an iteration that is looking at it.
    var folders: std.ArrayList([]u8) = .empty;
    defer {
        for (folders.items) |f| rt.gpa.free(f);
        folders.deinit(rt.gpa);
    }
    var it = top.iterate();
    while (true) {
        const entry = (it.next(rt.io) catch break) orelse break;
        if (entry.kind != .directory) continue;
        if (folders.items.len >= max_folders) break;
        try folders.append(rt.gpa, try rt.gpa.dupe(u8, entry.name));
    }

    var restored: usize = 0;
    for (folders.items) |name| {
        if (restored >= max_entries) break;
        const folder = try std.fs.path.join(rt.gpa, &.{ dir, name });
        defer rt.gpa.free(folder);
        restored += try restoreFolder(rt, folder, max_entries - restored);
    }
    if (restored > 0) try rt.setNote("{d} buffer(s) recovered from a previous run", .{restored});
    return restored;
}

/// The user quit and meant it: this instance's entries are removed.
pub fn discard(rt: *Runtime) void {
    if (rt.recovery.dir == null) return;
    const inst = rt.recovery.instance orelse return;
    if (rt.recovery.lock) |f| {
        f.close(rt.io);
        rt.recovery.lock = null;
    }
    std.Io.Dir.cwd().deleteTree(rt.io, inst) catch {};
    rt.gpa.free(inst);
    rt.recovery.instance = null;
    rt.recovery.tracks.clearRetainingCapacity();
    rt.recovery.skipped.clearRetainingCapacity();
}

/// `wake`, or less when a buffer still has to be written: the time until it is due (never under `Runtime.watch_min_wake_s`).
pub fn idleWake(rt: *const Runtime, wake: f32) f32 {
    if (rt.recovery.dir == null) return wake;
    // No folder (a file where one should be, no permission): nothing will be written, so nothing is waited for.
    if (rt.recovery.unavailable or rt.recovery.instance == null) return wake;
    var out = wake;
    const now = std.Io.Timestamp.now(rt.io, .awake).toMilliseconds();
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const ed = rt.ws.bufferOf(id) orelse continue;
        if (!ed.isDirty()) continue;
        const version = ed.textVersion();
        // Tried and not kept because it is too large or found no room: not until the text changes.
        if (rt.recovery.skipIndex(id)) |si| {
            if (rt.recovery.skipped.items[si].version == version) continue;
        }
        // Too large to keep: known before anything is written, so the host is not woken for it.
        if (ed.text().len() > rt.recovery.max_bytes) continue;
        var last_ms = now;
        var first_ms = now;
        if (rt.recovery.trackIndex(id)) |k| {
            const track = rt.recovery.tracks.items[k];
            if (track.seen == version) {
                // A failed write: not until the text changes.
                if (track.blocked) continue;
                if (track.written and track.written_version == version) continue;
                last_ms = track.last_ms;
                first_ms = track.first_ms orelse track.last_ms;
            }
        } else if (rt.recovery.tracks.items.len >= max_entries) {
            // No room for an entry: the service does not write it, so the host must not wait for it.
            continue;
        }
        const quiet_left = @as(i64, rt.recovery.quiet_ms) - (now - last_ms);
        const wait_left = @as(i64, rt.recovery.max_wait_ms) - (now - first_ms);
        const left = @min(quiet_left, wait_left);
        if (left <= 0) return Runtime.watch_min_wake_s;
        const seconds = @as(f32, @floatFromInt(left)) / 1000.0;
        out = @min(out, @max(Runtime.watch_min_wake_s, seconds));
    }
    return out;
}

// ---- the instance's folder ----

/// Closes the lock and forgets this process's folder, leaving whatever it holds on disk (as `deinit` does).
fn dropInstance(rt: *Runtime) void {
    if (rt.recovery.lock) |f| {
        f.close(rt.io);
        rt.recovery.lock = null;
    }
    if (rt.recovery.instance) |inst| {
        removeIfEmpty(rt.io, inst);
        rt.gpa.free(inst);
        rt.recovery.instance = null;
    }
}

/// `dropInstance`, and forgets the tracked buffers too: used when `enable` is called again with another place.
fn forgetInstance(rt: *Runtime) void {
    dropInstance(rt);
    rt.recovery.tracks.clearRetainingCapacity();
    rt.recovery.skipped.clearRetainingCapacity();
}

/// Whether this process's folder is no longer there (another editor's restore removed it, or it was made under a name that
/// another editor took).
fn instanceGone(rt: *Runtime) bool {
    const inst = rt.recovery.instance orelse return true;
    var dir = std.Io.Dir.cwd().openDir(rt.io, inst, .{}) catch return true;
    dir.close(rt.io);
    return false;
}

/// A write failed: when the folder is gone, makes a new one (with a new name, as `ensureInstance` does) and says whether a
/// retry makes sense. The entries of the old folder went with it, so every track is unwritten again.
fn renewInstanceAfterLoss(rt: *Runtime) Runtime.Error!bool {
    if (!instanceGone(rt)) return false;
    dropInstance(rt);
    for (rt.recovery.tracks.items) |*t| t.written = false;
    rt.recovery.unavailable = false;
    return try ensureInstance(rt);
}

/// Makes `recovery/` and this process's folder in it, with its lock, once. False when there is no place to keep anything.
fn ensureInstance(rt: *Runtime) Runtime.Error!bool {
    if (rt.recovery.instance != null) return true;
    if (rt.recovery.unavailable) return false;
    const dir = rt.recovery.dir orelse return false;

    const dir_perms: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
    _ = std.Io.Dir.cwd().createDirPathStatus(rt.io, dir, dir_perms) catch {
        rt.recovery.unavailable = true;
        return false;
    };

    var tries: usize = 0;
    while (tries < 4) : (tries += 1) {
        var random: u64 = undefined;
        rt.io.random(@ptrCast(&random));
        var namebuf: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&namebuf, "{x}", .{random}) catch unreachable;
        const inst = std.fs.path.join(rt.gpa, &.{ dir, name }) catch return error.OutOfMemory;
        std.Io.Dir.cwd().createDir(rt.io, inst, dir_perms) catch |err| switch (err) {
            // Another editor made (or kept) one under this name: another name is tried.
            error.PathAlreadyExists => {
                rt.gpa.free(inst);
                continue;
            },
            else => {
                rt.gpa.free(inst);
                rt.recovery.unavailable = true;
                return false;
            },
        };
        const lock_path = std.fs.path.join(rt.gpa, &.{ inst, "lock" }) catch |err| {
            std.Io.Dir.cwd().deleteDir(rt.io, inst) catch {};
            rt.gpa.free(inst);
            return err;
        };
        defer rt.gpa.free(lock_path);
        const file_perms: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
        var file = std.Io.Dir.cwd().createFile(rt.io, lock_path, .{ .read = true, .truncate = false, .permissions = file_perms }) catch {
            // The folder can be gone already (a restore between our `createDir` and this): another name is tried.
            std.Io.Dir.cwd().deleteDir(rt.io, inst) catch {};
            rt.gpa.free(inst);
            continue;
        };
        const locked = file.tryLock(rt.io, .exclusive) catch false;
        if (!locked) {
            // Another editor's restore got this folder and its lock first. It is not ours to remove: another name is tried.
            file.close(rt.io);
            rt.gpa.free(inst);
            continue;
        }
        rt.recovery.instance = inst;
        rt.recovery.lock = file;
        return true;
    }
    rt.recovery.unavailable = true;
    return false;
}

// ---- one buffer's entry ----

/// The `.zon` of one entry, and the arena its strings live in.
const Meta = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    path: []const u8,
    crlf: bool,
    disk: bool,
    mtime_ns: i96,
    size: u64,
    line: usize,
    col: usize,

    fn deinit(m: *Meta) void {
        m.arena.deinit();
    }
};

/// The shape `std.zon` reads.
const Zon = struct {
    root: []const u8 = "",
    path: []const u8 = "",
    crlf: bool = false,
    disk: bool = false,
    mtime_ns: i96 = 0,
    size: u64 = 0,
    line: usize = 0,
    col: usize = 0,
};

const Bytes = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(s: *@This()) anyerror!?[]const u8 {
        if (s.at >= s.bytes.len) return null;
        s.at = s.bytes.len;
        return s.bytes;
    }
};

/// Writes the text and then its `.zon`, atomically, into this instance's folder. The text goes first so that a `.zon` never
/// names text that is not there. False when it could not be written (the old copy, if any, is left alone).
fn writeEntry(rt: *Runtime, id: core.BufferId) Runtime.Error!bool {
    const dir = rt.recovery.instance orelse return false;
    const ed = rt.ws.bufferOf(id) orelse return false;
    const len = ed.text().len();
    if (len > rt.recovery.max_bytes) return false;

    var base_buf: [16]u8 = undefined;
    const base_name = std.fmt.bufPrint(&base_buf, "{d}", .{@backingInt(id)}) catch return false;
    var txt_buf: [24]u8 = undefined;
    const txt_file = std.fmt.bufPrint(&txt_buf, "{s}.txt", .{base_name}) catch return false;
    var zon_buf: [24]u8 = undefined;
    const zon_file = std.fmt.bufPrint(&zon_buf, "{s}.zon", .{base_name}) catch return false;
    const txt_path = try std.fs.path.join(rt.gpa, &.{ dir, txt_file });
    defer rt.gpa.free(txt_path);
    const zon_path = try std.fs.path.join(rt.gpa, &.{ dir, zon_file });
    defer rt.gpa.free(zon_path);

    // The text, piece by piece: it need not be one slice.
    const parts = ed.text().chunks(0, len);
    const TextSource = struct {
        parts: @TypeOf(parts),
        pub fn next(s: *@This()) anyerror!?[]const u8 {
            return s.parts.next();
        }
    };
    var text_source: TextSource = .{ .parts = parts };
    atomic_write.write(rt.io, rt.gpa, txt_path, &text_source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };

    var out: std.Io.Writer.Allocating = .init(rt.gpa);
    defer out.deinit();
    const w = &out.writer;
    emit(w, ".{\n    .root = ") catch return error.OutOfMemory;
    emitPath(w, rt.root) catch return error.OutOfMemory;
    emit(w, ",\n    .path = ") catch return error.OutOfMemory;
    const path = rt.ws.pathOf(id) orelse "";
    emitPath(w, path) catch return error.OutOfMemory;
    emit(w, ",\n    .crlf = ") catch return error.OutOfMemory;
    emit(w, if (rt.ws.eolOf(id) == .crlf) "true" else "false") catch return error.OutOfMemory;
    var nums: [160]u8 = undefined;
    const disk = rt.ws.diskOf(id);
    const rest = if (disk) |d|
        std.fmt.bufPrint(&nums, ",\n    .disk = true,\n    .mtime_ns = {d},\n    .size = {d},", .{ d.mtime_ns, d.size })
    else
        std.fmt.bufPrint(&nums, ",\n    .disk = false,\n    .mtime_ns = 0,\n    .size = 0,", .{});
    emit(w, rest catch return error.OutOfMemory) catch return error.OutOfMemory;
    const at = ed.position();
    const tail = std.fmt.bufPrint(&nums, "\n    .line = {d},\n    .col = {d},\n}}\n", .{ at.line, at.byte_in_line }) catch return error.OutOfMemory;
    emit(w, tail) catch return error.OutOfMemory;

    var meta_source: Bytes = .{ .bytes = out.written() };
    atomic_write.write(rt.io, rt.gpa, zon_path, &meta_source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// Removes this instance's `.txt` and `.zon` for `id`, if they are there. A failing delete is silent.
fn deleteEntry(rt: *Runtime, id: core.BufferId) void {
    const dir = rt.recovery.instance orelse return;
    var base_buf: [16]u8 = undefined;
    const base = std.fmt.bufPrint(&base_buf, "{d}", .{@backingInt(id)}) catch return;
    var ext_buf: [24]u8 = undefined;
    inline for (.{ "txt", "zon" }) |ext| {
        const name = std.fmt.bufPrint(&ext_buf, "{s}.{s}", .{ base, ext }) catch return;
        const path = std.fs.path.join(rt.gpa, &.{ dir, name }) catch return;
        defer rt.gpa.free(path);
        std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
    }
}

// ---- coming back ----

/// Restores the entries of one stale folder (a folder whose lock was free), at most `limit` of them, and removes the ones it
/// adopted from it. Returns how many buffers came back.
fn restoreFolder(rt: *Runtime, folder: []const u8, limit: usize) Runtime.Error!usize {
    const lock_path = try std.fs.path.join(rt.gpa, &.{ folder, "lock" });
    defer rt.gpa.free(lock_path);
    var lock = std.Io.Dir.cwd().openFile(rt.io, lock_path, .{ .mode = .read_write }) catch return 0;
    var lock_open = true;
    defer if (lock_open) lock.close(rt.io);
    const locked = lock.tryLock(rt.io, .exclusive) catch false;
    if (!locked) return 0;

    var dir = std.Io.Dir.cwd().openDir(rt.io, folder, .{ .iterate = true }) catch return 0;
    defer dir.close(rt.io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| rt.gpa.free(n);
        names.deinit(rt.gpa);
    }
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(rt.io) catch break) orelse break;
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zon")) continue;
        if (names.items.len >= @min(limit, max_entries)) break;
        try names.append(rt.gpa, try rt.gpa.dupe(u8, entry.name[0 .. entry.name.len - 4]));
    }

    var restored: usize = 0;
    for (names.items) |base| {
        if (restored >= limit) break;
        if (try restoreOne(rt, folder, base)) |id| {
            // Written to this instance's folder first; only then removed from the old one.
            if (try adopt(rt, id)) {
                deleteOld(rt, folder, base);
                restored += 1;
            }
        }
    }

    lock.close(rt.io);
    lock_open = false;
    removeIfEmpty(rt.io, folder);
    return restored;
}

/// Puts one entry's text in a buffer, unsaved. Null when the entry is odd (not ours, not this root, not there, not text).
fn restoreOne(rt: *Runtime, folder: []const u8, base: []const u8) Runtime.Error!?core.BufferId {
    var zon_buf: [24]u8 = undefined;
    const zon_name = std.fmt.bufPrint(&zon_buf, "{s}.zon", .{base}) catch return null;
    const zon_path = try std.fs.path.join(rt.gpa, &.{ folder, zon_name });
    defer rt.gpa.free(zon_path);
    var txt_buf: [24]u8 = undefined;
    const txt_name = std.fmt.bufPrint(&txt_buf, "{s}.txt", .{base}) catch return null;
    const txt_path = try std.fs.path.join(rt.gpa, &.{ folder, txt_name });
    defer rt.gpa.free(txt_path);

    const meta_bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, zon_path, rt.gpa, .limited(max_meta_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer rt.gpa.free(meta_bytes);
    if (!std.unicode.utf8ValidateSlice(meta_bytes)) return null;
    if (zon_guard.nestsTooDeep(meta_bytes)) return null;

    const source = try rt.gpa.dupeSentinel(u8, meta_bytes, 0);
    defer rt.gpa.free(source);
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    errdefer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(Zon, .{
        .gpa = rt.gpa,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            arena.deinit();
            return null;
        },
    };
    var meta: Meta = .{
        .arena = arena,
        .root = parsed.root,
        .path = parsed.path,
        .crlf = parsed.crlf,
        .disk = parsed.disk,
        .mtime_ns = parsed.mtime_ns,
        .size = parsed.size,
        .line = parsed.line,
        .col = parsed.col,
    };
    defer meta.deinit();

    // Only entries made under the root that is open now.
    if (!std.mem.eql(u8, meta.root, rt.root)) return null;

    const text = std.Io.Dir.cwd().readFileAlloc(rt.io, txt_path, rt.gpa, .limited(rt.recovery.max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer rt.gpa.free(text);
    // `txt` may be a folder: `readFileAlloc` refuses that, and the entry is skipped.

    if (meta.path.len == 0) return try newScratch(rt, text, meta.line, meta.col);

    const abs = try rt.resolve(meta.path);
    defer rt.gpa.free(abs);
    const opened = (try rt.open(abs)) orelse return null;
    const ed = rt.ws.bufferOf(opened) orelse return null;
    var id = opened;
    if (ed.isDirty() or rt.ws.pathOf(opened) == null) {
        // The open buffer has changes of its own: never overwrite them; the recovered text comes as a new buffer.
        id = try newScratch(rt, text, meta.line, meta.col);
    } else {
        try replaceText(ed, text, meta.line, meta.col);
    }
    rt.ws.setEol(id, if (meta.crlf) .crlf else .lf);
    rt.ws.setUtf8(id, std.unicode.utf8ValidateSlice(text));
    if (meta.disk) {
        const same = if (rt.statOf(abs)) |d|
            d.mtime_ns == meta.mtime_ns and d.size == meta.size
        else |_|
            false;
        if (!same) rt.ws.setConflict(id, true);
    }
    return id;
}

/// One new unnamed buffer holding `text`, unsaved (one undo takes it back to empty), with the caret where it was.
fn newScratch(rt: *Runtime, text: []const u8, line: usize, col: usize) Runtime.Error!core.BufferId {
    const id = try rt.ws.open("recovered", "");
    const ed = rt.ws.bufferOf(id) orelse return id;
    if (text.len > 0) try ed.transact(&.{.{ .start = 0, .end = 0, .text = text }}, .cursor_after);
    const at = offsetOf(ed, line, col);
    try ed.setSelections(&.{.{ .anchor = at, .head = at }}, 0);
    return id;
}

/// Replaces the whole text of `ed` in one undo step, and puts the caret back. The text on disk is what one undo gives back.
fn replaceText(ed: *core.Buffer, text: []const u8, line: usize, col: usize) Runtime.Error!void {
    const len = ed.text().len();
    try ed.transact(&.{.{ .start = 0, .end = len, .text = text }}, .cursor_after);
    const at = offsetOf(ed, line, col);
    try ed.setSelections(&.{.{ .anchor = at, .head = at }}, 0);
}

/// The byte offset of `col` bytes into `line` (0-based), clamped to the text as it is now and kept on a codepoint boundary.
fn offsetOf(ed: *const core.Buffer, line: usize, col: usize) usize {
    const text = ed.text();
    const n = @min(line, text.lineCount() - 1);
    const start = text.lineStart(n);
    const row = text.line(n);
    var at = @min(col, row.len);
    while (at > 0 and at < row.len and row[at] & 0xC0 == 0x80) at -= 1;
    return start + at;
}

/// Writes the buffer's text to this instance's folder and remembers that the entry is current.
fn adopt(rt: *Runtime, id: core.BufferId) Runtime.Error!bool {
    const ed = rt.ws.bufferOf(id) orelse return false;
    const version = ed.textVersion();
    const now = std.Io.Timestamp.now(rt.io, .awake).toMilliseconds();
    var k = rt.recovery.trackIndex(id);
    if (k == null and rt.recovery.tracks.items.len < max_entries) {
        try rt.recovery.tracks.append(rt.gpa, .{
            .id = id,
            .seen = version,
            .written = false,
            .written_version = 0,
            .last_ms = now,
            .first_ms = now,
        });
        k = rt.recovery.tracks.items.len - 1;
    }
    if (k) |idx| {
        rt.recovery.tracks.items[idx].seen = version;
        rt.recovery.tracks.items[idx].last_ms = now;
    }
    if (!(try writeEntry(rt, id))) return false;
    if (k) |idx| {
        rt.recovery.tracks.items[idx].written = true;
        rt.recovery.tracks.items[idx].written_version = version;
        rt.recovery.tracks.items[idx].first_ms = null;
    }
    return true;
}

/// Removes the adopted entry from the old instance's folder (its text went to this one).
fn deleteOld(rt: *Runtime, folder: []const u8, base: []const u8) void {
    var buf: [24]u8 = undefined;
    inline for (.{ "txt", "zon" }) |ext| {
        const name = std.fmt.bufPrint(&buf, "{s}.{s}", .{ base, ext }) catch return;
        const path = std.fs.path.join(rt.gpa, &.{ folder, name }) catch return;
        defer rt.gpa.free(path);
        std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
    }
}

// ---- small helpers ----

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

/// Removes `folder` when it holds nothing but `lock`: the lock file goes with it, then the folder. Other entries keep it.
fn removeIfEmpty(io: std.Io, folder: []const u8) void {
    var any = true;
    {
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
        defer dir.close(io);
        any = false;
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(io) catch break) orelse break;
            if (std.mem.eql(u8, entry.name, "lock")) continue;
            any = true;
            break;
        }
    }
    if (any) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock_path = std.fmt.bufPrint(&buf, "{s}{c}lock", .{ folder, std.fs.path.sep }) catch return;
    std.Io.Dir.cwd().deleteFile(io, lock_path) catch {};
    std.Io.Dir.cwd().deleteDir(io, folder) catch {};
}
