//! The diff pane's model, shared by both hosts: the current file against its commit as one list of rows (a header per hunk, then its lines), a cursor, and what a key
//! does to it. Pure: it reads an `editor.DiffView` (`Runtime.diffView`) and answers with an `Effect` the host carries out. The host draws `view`; it owns no colours
//! here, only `Tone`s. The editor shows and reverts changes; it never stages or commits (docs/design-vcs.md). The tests in `diff_pane_test.zig` are the specification.
const std = @import("std");
const editor = @import("editor");

pub const Key = enum { up, down, page_up, page_down, home, end, next_hunk, prev_hunk, enter, revert };

/// What the host does after a key.
pub const Effect = union(enum) {
    none,
    /// Move the primary caret to this 1-based line of the buffer (and give the buffer the focus).
    goto: usize,
    /// Move the primary caret to this 1-based line, then run `Command.vcs_revert_hunk`.
    revert: usize,
};

pub const Tone = enum { normal, header, added, removed, dim };

pub const Line = struct {
    /// `@` for a hunk's header, `+` added, `-` removed, ` ` context, ` ` for a note.
    sign: u8,
    /// The line's numbers in the committed text and in the buffer; 0 where it has none (and for headers and notes).
    old_line: usize,
    new_line: usize,
    /// The hunk header, the line's text, or the note's words (made in the frame's memory or borrowed from the view).
    text: []const u8,
    tone: Tone,
    cursor: bool,
};

pub const View = struct {
    /// At most `rows` lines from the scroll position, the cursor's among them.
    lines: []const Line,
    /// Shown when the view has no rows: "no changes", "not tracked by git", "no comparison here", "too large to compare". Never empty when `lines` is.
    note: []const u8,
};

pub const Pane = struct {
    /// The row index (0-based; clamped at each use) and the first row shown.
    cursor: usize = 0,
    top: usize = 0,

    /// How many rows the view has: per hunk one header and its lines, and one note row at the end when the diff was cut short (`truncated`).
    pub fn rowCount(p: *const Pane, v: editor.DiffView) usize {
        _ = .{ p, v };
        return 0;
    }

    /// A key; `rows` is how many rows the host can show (the page keys move by it, and the scroll keeps the cursor in view).
    pub fn key(p: *Pane, v: editor.DiffView, k: Key, rows: usize) Effect {
        _ = .{ p, v, k, rows };
        return .none;
    }

    /// The rows to draw, made in `frame`'s memory.
    pub fn view(p: *Pane, frame: std.mem.Allocator, v: editor.DiffView, rows: usize) !View {
        _ = .{ p, frame, v, rows };
        return .{ .lines = &.{}, .note = "" };
    }

    /// Forgets the cursor and the scroll (another file, another diff).
    pub fn reset(p: *Pane) void {
        p.* = .{};
    }
};

/// The key a typed character is in the pane, if any: `n` next hunk, `p` previous hunk, `r` revert the hunk.
pub fn charKey(cp: u21) ?Key {
    _ = cp;
    return null;
}
