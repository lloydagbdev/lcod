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
const core = @import("root.zig");
const Runtime = core.Runtime;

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
/// The most one `.zon` may be and still be read: two paths of at most 4096 bytes, escaped, and a few numbers.
pub const max_meta_bytes: usize = 64 * 1024;
/// The most buffers written by one `poll`, so that a poll never stalls on many files.
pub const writes_per_poll = 2;

pub const State = struct {
    /// `<settings folder>/recovery`, owned. Null until `enable`: then nothing here does anything.
    dir: ?[]u8 = null,
    quiet_ms: u32 = quiet_ms_default,
    max_wait_ms: u32 = max_wait_ms_default,
    // The implementation adds what it needs: the instance's name and lock, and per buffer the change seen and written.

    /// Releases the lock and frees. The entries stay on disk (that is what a crash looks like); a folder with no entry is removed.
    pub fn deinit(s: *State, gpa: std.mem.Allocator, io: std.Io) void {
        _ = io;
        if (s.dir) |d| gpa.free(d);
        s.* = .{};
    }
};

/// Turns recovery on, in the folder of the settings file (`loadSettings` first; with no place for the settings nothing happens). The host calls it once.
pub fn enable(rt: *Runtime) Runtime.Error!void {
    const settings = rt.settings_path orelse return;
    const folder = std.fs.path.dirname(settings) orelse ".";
    const dir = try std.fs.path.join(rt.gpa, &.{ folder, dir_name });
    if (rt.recovery.dir) |old| rt.gpa.free(old);
    rt.recovery.dir = dir;
}

/// From `poll`: writes what is due, and removes the entry of a buffer that is clean again or gone. A failing write is silent (rule 4).
pub fn service(rt: *Runtime) Runtime.Error!void {
    if (rt.recovery.dir == null) return;
    @panic("TODO");
}

/// Brings back the text left by instances that are gone (their lock is free), for the current root, as unsaved changes: one undo gives the disk's text back.
/// Never writes the user's file. Returns how many buffers came back, and sets a note when there were any. A live instance's folder is not touched.
pub fn restore(rt: *Runtime) Runtime.Error!usize {
    if (rt.recovery.dir == null) return 0;
    @panic("TODO");
}

/// The user quit and meant it: this instance's entries are removed.
pub fn discard(rt: *Runtime) void {
    if (rt.recovery.dir == null) return;
    @panic("TODO");
}

/// `wake`, or less when a buffer still has to be written: the time until it is due (never under `Runtime.watch_min_wake_s`).
pub fn idleWake(rt: *const Runtime, wake: f32) f32 {
    if (rt.recovery.dir == null) return wake;
    @panic("TODO");
}
