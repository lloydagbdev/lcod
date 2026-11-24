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
        _ = p;
        if (v.status != .changed) return 0;
        var n: usize = 0;
        for (v.hunks) |h| n += 1 + h.lines.len;
        if (v.truncated) n += 1;
        return n;
    }

    /// A key; `rows` is how many rows the host can show (the page keys move by it, and the scroll keeps the cursor in view).
    pub fn key(p: *Pane, v: editor.DiffView, k: Key, rows: usize) Effect {
        const count = p.rowCount(v);
        p.clamp(count, rows);

        var effect: Effect = .none;
        switch (k) {
            .up => {
                if (p.cursor > 0) p.cursor -= 1;
            },
            .down => {
                if (count != 0 and p.cursor + 1 < count) p.cursor += 1;
            },
            .page_up, .page_down => {
                const step = @max(rows, 1);
                if (k == .page_down) {
                    const last = if (count == 0) 0 else count - 1;
                    p.cursor = @min(p.cursor +| step, last);
                } else {
                    p.cursor = p.cursor -| step;
                }
            },
            .home => {
                p.cursor = 0;
            },
            .end => {
                p.cursor = if (count == 0) 0 else count - 1;
            },
            .next_hunk => {
                if (count != 0) p.cursor = nextHeaderRow(v, p.cursor) orelse p.cursor;
            },
            .prev_hunk => {
                if (count != 0) p.cursor = prevHeaderRow(v, p.cursor) orelse p.cursor;
            },
            .enter => {
                if (count != 0) effect = enterEffect(v, p.cursor);
            },
            .revert => {
                if (count != 0) effect = revertEffect(v, p.cursor);
            },
        }
        p.follow(rows);
        return effect;
    }

    /// The rows to draw, made in `frame`'s memory.
    pub fn view(p: *Pane, frame: std.mem.Allocator, v: editor.DiffView, rows: usize) !View {
        const count = p.rowCount(v);
        p.clamp(count, rows);
        if (count == 0) return .{ .lines = &.{}, .note = noRowsNote(v) };
        p.follow(rows);

        const shown = if (rows == 0) 0 else @min(rows, count - p.top);
        const lines = try frame.alloc(Line, shown);
        errdefer frame.free(lines);
        for (lines, 0..) |*line, i| {
            const index = p.top + i;
            line.* = rowLine(v, index);
            line.cursor = index == p.cursor;
        }
        return .{ .lines = lines, .note = if (shown == 0) "no room" else "" };
    }

    /// Forgets the cursor and the scroll (another file, another diff).
    pub fn reset(p: *Pane) void {
        p.* = .{};
    }

    /// Keeps the cursor on a row and the scroll on a full page before a key or a draw uses them.
    fn clamp(p: *Pane, count: usize, rows: usize) void {
        if (count == 0) {
            p.cursor = 0;
            p.top = 0;
            return;
        }
        if (p.cursor >= count) p.cursor = count - 1;
        const last_top = if (rows == 0) count - 1 else count -| rows;
        if (p.top > last_top) p.top = last_top;
    }

    /// Keeps the cursor inside the `rows` shown, moving the scroll to it.
    fn follow(p: *Pane, rows: usize) void {
        if (rows == 0) {
            p.top = p.cursor;
            return;
        }
        if (p.cursor < p.top) {
            p.top = p.cursor;
        } else if (p.cursor - p.top >= rows) {
            p.top = p.cursor - rows + 1;
        }
    }
};

/// The note shown when the view has no rows at all.
fn noRowsNote(v: editor.DiffView) []const u8 {
    return switch (v.status) {
        .unchanged => "no changes",
        .untracked => "not tracked by git",
        .unavailable => "no comparison here",
        .too_large => "too large to compare",
        .changed => "no changes",
    };
}

/// The words of the row that says the diff was cut short.
const cut_note = "more changes are not shown";

/// The row at `index`: a hunk's header, one of its lines, or the cut-short note.
fn rowLine(v: editor.DiffView, index: usize) Line {
    var row = index;
    for (v.hunks) |h| {
        if (row == 0) return .{ .sign = '@', .old_line = 0, .new_line = 0, .text = h.header, .tone = .header, .cursor = false };
        if (row <= h.lines.len) {
            const l = h.lines[row - 1];
            const sign: u8 = switch (l.kind) {
                .context => ' ',
                .removed => '-',
                .added => '+',
            };
            const tone: Tone = switch (l.kind) {
                .context => .normal,
                .removed => .removed,
                .added => .added,
            };
            return .{ .sign = sign, .old_line = l.old_line, .new_line = l.new_line, .text = l.text, .tone = tone, .cursor = false };
        }
        row -= 1 + h.lines.len;
    }
    return .{ .sign = ' ', .old_line = 0, .new_line = 0, .text = cut_note, .tone = .dim, .cursor = false };
}

/// What Enter does on the row at `index`: a header or a removed line goes to the hunk's line, a context or added line to its own.
fn enterEffect(v: editor.DiffView, index: usize) Effect {
    var row = index;
    for (v.hunks) |h| {
        if (row == 0) return .{ .goto = h.goto_line };
        if (row <= h.lines.len) {
            const l = h.lines[row - 1];
            return .{ .goto = switch (l.kind) {
                .context, .added => if (l.new_line == 0) h.goto_line else l.new_line,
                .removed => h.goto_line,
            } };
        }
        row -= 1 + h.lines.len;
    }
    return .none; // the cut-short note
}

/// Revert on any row of a hunk goes to that hunk's first line; the note row reverts nothing.
fn revertEffect(v: editor.DiffView, index: usize) Effect {
    var row = index;
    for (v.hunks) |h| {
        if (row <= h.lines.len) return .{ .revert = h.goto_line };
        row -= 1 + h.lines.len;
    }
    return .none;
}

/// The first hunk header after `index`, if there is one.
fn nextHeaderRow(v: editor.DiffView, index: usize) ?usize {
    var start: usize = 0;
    for (v.hunks) |h| {
        if (start > index) return start;
        start += 1 + h.lines.len;
    }
    return null;
}

/// The last hunk header before `index` (a header itself goes to the one before it), if there is one.
fn prevHeaderRow(v: editor.DiffView, index: usize) ?usize {
    var start: usize = 0;
    var found: ?usize = null;
    for (v.hunks) |h| {
        if (start >= index) break;
        found = start;
        start += 1 + h.lines.len;
    }
    return found;
}

/// The key a typed character is in the pane, if any: `n` next hunk, `p` previous hunk, `r` revert the hunk.
pub fn charKey(cp: u21) ?Key {
    return switch (cp) {
        'n' => .next_hunk,
        'p' => .prev_hunk,
        'r' => .revert,
        else => null,
    };
}
