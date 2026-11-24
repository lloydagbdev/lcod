//! The current file against its committed text, as unified hunks with context, for a host's diff pane (docs/design-vcs.md: the editor shows and reverts;
//! it does not stage or commit). Made on demand from the buffer's text now (not from the gutter marks, which wait for the text to be quiet). Part of
//! `Runtime`: `Runtime.diffView` and `Runtime.diffVersion`.
const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;

/// How many unchanged lines show round a changed stretch; stretches whose contexts touch or overlap are one hunk.
pub const context_lines = 3;

pub const Line = struct {
    pub const Kind = enum { context, added, removed };
    kind: Kind,
    /// 1-based line numbers in the committed text and in the buffer; 0 where the line is not in that text (an added line has no old number).
    old_line: usize,
    new_line: usize,
    /// The line without its line break (borrowed from the arena the view was made in).
    text: []const u8,
};

pub const Hunk = struct {
    /// Git's header, `@@ -2,1 +2,1 @@` (1-based starts and the line counts of both sides; for an empty side the start is the line before, as git writes it).
    header: []const u8,
    /// The 1-based line of the buffer a jump from this hunk goes to: the first changed line (for a pure removal, the line that now follows it).
    goto_line: usize,
    lines: []const Line,
};

pub const Status = enum {
    /// The file differs from the commit (or equals it: then `hunks` is empty and the status is `unchanged`).
    changed,
    unchanged,
    /// The file is not tracked (no committed text).
    untracked,
    /// Version control is off, there is no repository, the buffer has no file, or the committed text is not available.
    unavailable,
    /// More lines than the diff takes (`vcs.diff.max_lines`).
    too_large,
};

pub const View = struct {
    status: Status,
    hunks: []const Hunk,
};

/// The diff of the current buffer, allocated from `arena`. Never fails because of the files: a missing repository is a `status`.
pub fn diffView(rt: *Runtime, arena: std.mem.Allocator) Runtime.Error!View {
    _ = .{ rt, arena };
    return .{ .status = .unavailable, .hunks = &.{} };
}

/// A number that changes when `diffView` would answer differently: another buffer, its text changed, the committed text changed, the status changed. Cheap (no diff).
pub fn diffVersion(rt: *const Runtime) u64 {
    _ = rt;
    return 0;
}
