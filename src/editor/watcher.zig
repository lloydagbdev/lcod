//! A watcher on directories (Linux: inotify; everywhere else it is inert and `active` says so): the runtime sleeps on `fd` instead of looking
//! at the disk on a timer, and looks when something in a watched directory changed. Not recursive; a directory is watched by its path, once.
//! It reports THAT something changed, never what: the runtime looks at the files it cares about (`Runtime.check`, the git state).
const std = @import("std");
const builtin = @import("builtin");

pub const Watcher = struct {
    /// The inotify descriptor; -1 when there is none (not Linux, or the system refused).
    fd: i32 = -1,
    /// The directories asked for, in the order they were added, with the ids the system gave them: so `add` is idempotent and `clear` can
    /// let go of every watch. The paths are owned copies; they are freed by `clear` or `deinit`.
    entries: std.ArrayList(Entry) = .empty,
    /// The allocator the paths were made with. `deinit` takes none, so the first `add` remembers it here.
    gpa: ?std.mem.Allocator = null,
    /// A path that could not be watched: the set is not complete, and the caller keeps its timer.
    missing: bool = false,

    const Entry = struct {
        path: []u8,
        wd: i32,
    };

    /// How much a `take` reads at once. An inotify event is at most a name plus 16 bytes, and a directory's files can change faster than one
    /// read: a few parallel builds fit, and a read that fills it is simply followed by another.
    const read_bytes = 16 * 1024;

    /// The events the watcher asks for: a name made, removed, moved in or out, written, changed in its metadata, and the watched directory
    /// itself removed or moved. `IN_IGNORED` is always delivered and is not asked for.
    const mask: u32 = IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_CLOSE_WRITE | IN_MODIFY | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF;

    // The inotify bits (linux/inotify.h); std has no names for them.
    const IN_MODIFY: u32 = 0x0000_0002;
    const IN_ATTRIB: u32 = 0x0000_0004;
    const IN_CLOSE_WRITE: u32 = 0x0000_0008;
    const IN_MOVED_FROM: u32 = 0x0000_0040;
    const IN_MOVED_TO: u32 = 0x0000_0080;
    const IN_CREATE: u32 = 0x0000_0100;
    const IN_DELETE: u32 = 0x0000_0200;
    const IN_DELETE_SELF: u32 = 0x0000_0400;
    const IN_MOVE_SELF: u32 = 0x0000_0800;

    /// Opens a watcher. Never fails: where the system has none, `active` is false and every other call does nothing.
    pub fn init() Watcher {
        if (builtin.os.tag != .linux) return .{};
        const flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true, .CLOEXEC = true });
        const rc = std.os.linux.inotify_init1(flags);
        if (std.os.linux.errno(rc) != .SUCCESS) return .{};
        return .{ .fd = @intCast(rc) };
    }

    pub fn deinit(w: *Watcher) void {
        if (w.gpa) |gpa| {
            for (w.entries.items) |e| gpa.free(e.path);
            w.entries.deinit(gpa);
        }
        w.entries = .empty;
        w.gpa = null;
        if (w.fd >= 0) {
            _ = std.os.linux.close(w.fd);
            w.fd = -1;
        }
    }

    /// Whether this watcher can wake a host (`fd` is a descriptor to sleep on).
    pub fn active(w: *const Watcher) bool {
        return w.fd >= 0;
    }

    /// Watches the directory `path` for files created, deleted, moved or written in it (and for the directory itself going away). Watching a
    /// directory twice is one watch; a path that does not exist, or the system's limit, is ignored (the runtime keeps its timer for what it
    /// could not watch: `complete` says so).
    pub fn add(w: *Watcher, gpa: std.mem.Allocator, path: []const u8) void {
        if (!w.active()) return;
        for (w.entries.items) |e| {
            if (std.mem.eql(u8, e.path, path)) return; // watched already: one watch
        }
        const path_z = std.posix.toPosixPath(path) catch {
            w.missing = true;
            return;
        };
        const rc = std.os.linux.inotify_add_watch(w.fd, &path_z, mask);
        if (std.os.linux.errno(rc) != .SUCCESS) {
            w.missing = true;
            return;
        }
        const wd: i32 = @intCast(rc);
        const copy = gpa.dupe(u8, path) catch {
            _ = std.os.linux.inotify_rm_watch(w.fd, wd);
            w.missing = true;
            return;
        };
        w.entries.append(gpa, .{ .path = copy, .wd = wd }) catch {
            gpa.free(copy);
            _ = std.os.linux.inotify_rm_watch(w.fd, wd);
            w.missing = true;
            return;
        };
        w.gpa = gpa;
    }

    /// Whether every directory given to `add` is watched. False after one that could not be: the caller keeps polling then.
    pub fn complete(w: *const Watcher) bool {
        return w.active() and !w.missing;
    }

    /// Forgets every watch (the descriptor stays).
    pub fn clear(w: *Watcher, gpa: std.mem.Allocator) void {
        for (w.entries.items) |e| {
            _ = std.os.linux.inotify_rm_watch(w.fd, e.wd);
            gpa.free(e.path);
        }
        w.entries.clearRetainingCapacity();
        w.missing = false;
        // Removing a watch leaves an `IN_IGNORED` event behind; it is not a change the caller asked about.
        _ = w.take();
    }

    /// Reads what is waiting and says whether anything changed since the last call. Never blocks.
    pub fn take(w: *Watcher) bool {
        if (!w.active()) return false;
        var buf: [read_bytes]u8 = undefined;
        var changed = false;
        while (true) {
            // The Linux syscall rather than `std.posix.read`: the descriptor is an `i32` on every target this compiles for, while
            // `std.posix` spells it as a handle elsewhere, even in code that never runs there.
            const rc = std.os.linux.read(w.fd, &buf, buf.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    changed = true;
                },
                .INTR => continue,
                // Nothing waiting (the descriptor is non-blocking), or a descriptor that cannot be read: no watcher this poll, and
                // the runtime keeps its safety net.
                else => break,
            }
        }
        return changed;
    }
};
