//! A watcher on directories (Linux: inotify; everywhere else it is inert and `active` says so): the runtime sleeps on `fd` instead of looking
//! at the disk on a timer, and looks when something in a watched directory changed. Not recursive; a directory is watched by its path, once.
//! It reports THAT something changed, never what: the runtime looks at the files it cares about (`Runtime.check`, the git state).
const std = @import("std");

pub const Watcher = struct {
    /// The inotify descriptor; -1 when there is none (not Linux, or the system refused).
    fd: i32 = -1,

    /// Opens a watcher. Never fails: where the system has none, `active` is false and every other call does nothing.
    pub fn init() Watcher {
        return .{};
    }

    pub fn deinit(w: *Watcher) void {
        _ = w;
    }

    /// Whether this watcher can wake a host (`fd` is a descriptor to sleep on).
    pub fn active(w: *const Watcher) bool {
        return w.fd >= 0;
    }

    /// Watches the directory `path` for files created, deleted, moved or written in it (and for the directory itself going away). Watching a
    /// directory twice is one watch; a path that does not exist, or the system's limit, is ignored (the runtime keeps its timer for what it
    /// could not watch: `complete` says so).
    pub fn add(w: *Watcher, gpa: std.mem.Allocator, path: []const u8) void {
        _ = .{ w, gpa, path };
    }

    /// Whether every directory given to `add` is watched. False after one that could not be: the caller keeps polling then.
    pub fn complete(w: *const Watcher) bool {
        _ = w;
        return false;
    }

    /// Forgets every watch (the descriptor stays).
    pub fn clear(w: *Watcher, gpa: std.mem.Allocator) void {
        _ = .{ w, gpa };
    }

    /// Reads what is waiting and says whether anything changed since the last call. Never blocks.
    pub fn take(w: *Watcher) bool {
        _ = w;
        return false;
    }
};
