//! Version control in the runtime: the repository the root is in, the branch, and for each open file the committed text and the marks of how the
//! buffer differs from it (`vcs` module, `docs/design-vcs.md`). Off unless the host turns it on (`FUGON_NO_VCS=1` keeps it off, like the language
//! servers' `FUGON_NO_LSP`); with it off the runtime starts no process and reads no `.git`. Part of `Runtime`; the aliases are in `runtime.zig`.
const std = @import("std");
const core = @import("root.zig");
const vcs = @import("vcs");
const Runtime = @import("runtime.zig").Runtime;

/// One open file that is compared with its committed text.
pub const Entry = struct {
    id: core.BufferId,
    /// What the last commit has of the file: its text (owned), or no comparison (untracked, unavailable).
    base: vcs.git.Base,
    /// The buffer's `changeSeq` the marks were made for, and the time (monotonic nanoseconds) it was first seen to differ from it: the marks are made
    /// again once the text has been quiet for `State.quiet_ms`.
    seq: u64,
    changed_at: ?i96 = null,
};

pub const State = struct {
    /// Off until a host turns it on. Everything below is dormant while it is off.
    enabled: bool = false,
    /// How long the text must be unchanged before the marks are made again: typing does not wait for a diff.
    quiet_ms: u32 = 150,
    /// How often `.git/HEAD` is looked at (a checkout, a commit); every `poll` when 0.
    head_poll_ms: u32 = 500,
    /// The repository the runtime's root is in (null when it is in none) and what `HEAD` said last.
    repo: ?vcs.gitdir.Repo = null,
    head: ?vcs.gitdir.Head = null,
    last_head_check: ?i96 = null,
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        _ = .{ s, gpa };
        @panic("TODO");
    }
};

/// What the status bar shows: the branch, `@` and the short commit when the head is detached, "" when there is no repository or `enabled` is off.
pub fn vcsBranch(rt: *const Runtime) []const u8 {
    _ = rt;
    @panic("TODO");
}

/// Called by `poll`. Does nothing when `enabled` is off. Otherwise: finds the repository when it has not (the root changes with `set_root`: look
/// again then), re-reads `HEAD` every `head_poll_ms` and, when it changed (a different branch or commit), loads the committed text of every
/// entry again and makes its marks; for each open file with an entry, when the buffer's text changed since the marks were made and has been quiet
/// for `quiet_ms`, makes the marks again; and gives the buffer the marks (`Buffer.setChangeMarks`).
pub fn serviceVcs(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    @panic("TODO");
}

/// A file was opened, saved, reloaded or renamed (`save_as`): loads its committed text (`git show HEAD:<path>`; only for a file inside the repository)
/// and makes its marks at once. A file with no committed text has no marks. Does nothing when `enabled` is off.
pub fn vcsFileChanged(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    _ = .{ rt, id };
    @panic("TODO");
}
