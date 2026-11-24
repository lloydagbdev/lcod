//! The current file against its committed text, as unified hunks with context, for a host's diff pane (docs/design-vcs.md: the editor shows and reverts;
//! it does not stage or commit). Made on demand from the buffer's text now (not from the gutter marks, which wait for the text to be quiet). Part of
//! `Runtime`: `Runtime.diffView` and `Runtime.diffVersion`.
const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const runtime_vcs = @import("runtime_vcs.zig");
const vcs = @import("vcs");

/// How many unchanged lines show round a changed stretch; stretches whose contexts touch or overlap are one hunk.
pub const context_lines = 3;

/// The most lines one view carries. A host draws a screenful at a time, and a file whose diff would fill hundreds of screens is not worth
/// building in full on demand: past this many lines the hunks stop and `View.truncated` says so.
pub const max_view_lines = 5000;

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
    /// The diff has more lines than `max_view_lines`: the hunks are the first ones that fit, and there are more.
    truncated: bool = false,
};

/// The diff of the current buffer, allocated from `arena`. Never fails because of the files: a missing repository is a `status`.
pub fn diffView(rt: *Runtime, arena: std.mem.Allocator) Runtime.Error!View {
    if (!rt.vcs.enabled) return .{ .status = .unavailable, .hunks = &.{} };
    const id = rt.ws.currentId();
    const ed = rt.ws.bufferOf(id) orelse return .{ .status = .unavailable, .hunks = &.{} };
    if (rt.ws.pathOf(id) == null) return .{ .status = .unavailable, .hunks = &.{} };
    const e = runtime_vcs.entryOf(rt, id) orelse return .{ .status = .unavailable, .hunks = &.{} };
    const base: []const u8 = switch (e.base) {
        .text => |t| t,
        .untracked => return .{ .status = .untracked, .hunks = &.{} },
        .unavailable => return .{ .status = .unavailable, .hunks = &.{} },
    };

    // The line counts first: a text too large for the diff is not copied into the arena at all.
    if (vcs.diff.lineCount(base) > vcs.diff.max_lines or ed.text().lineCount() > vcs.diff.max_lines) {
        return .{ .status = .too_large, .hunks = &.{} };
    }
    const text = try ed.text().toOwned(arena);
    return build(arena, base, text);
}

/// The view of `text` against `base` (the committed text), both split into lines as `vcs.diff` does. Pure: `diffView` is this with the base
/// taken from the buffer's entry. Never fails because of the text: a text too large for the diff is a `status`.
pub fn build(arena: std.mem.Allocator, base: []const u8, text: []const u8) Runtime.Error!View {
    const base_count = vcs.diff.lineCount(base);
    const new_count = vcs.diff.lineCount(text);
    if (base_count > vcs.diff.max_lines or new_count > vcs.diff.max_lines) {
        return .{ .status = .too_large, .hunks = &.{} };
    }
    const diff = (try vcs.diff.diffLines(arena, base, text)) orelse return .{ .status = .too_large, .hunks = &.{} };
    if (diff.len == 0) return .{ .status = .unchanged, .hunks = &.{} };

    const base_lines = try lineSlices(arena, base);
    const new_lines = try lineSlices(arena, text);

    var out: std.ArrayList(Hunk) = .empty;
    var total: usize = 0;
    var truncated = false;
    var i: usize = 0;
    while (i < diff.len) {
        // The group: hunks whose contexts touch or overlap. Between two hunks stands a run of lines equal in both texts, and when that run
        // is no longer than the two contexts the hunks become one.
        const group_start = i;
        var j = i;
        while (j + 1 < diff.len) {
            const a = diff[j];
            const b = diff[j + 1];
            const gap_old = b.base_start -| (a.base_start + a.base_len);
            const gap_new = b.new_start -| (a.new_start + a.new_len);
            if (gap_old > 2 * context_lines or gap_new > 2 * context_lines) break;
            j += 1;
        }
        i = j + 1;

        const first = diff[group_start];
        const last = diff[j];
        const group = diff[group_start .. j + 1];

        // The context round the group, clamped at the top and the bottom of the texts and by the previous group (a hunk right after another
        // group's context shows no lines between them: the run of equal lines there is shorter than the context).
        const prev_base_end: usize = if (group_start == 0) 0 else c: {
            const p = diff[group_start - 1];
            break :c p.base_start + p.base_len;
        };
        const prev_new_end: usize = if (group_start == 0) 0 else n: {
            const p = diff[group_start - 1];
            break :n p.new_start + p.new_len;
        };
        const lead = @min(context_lines, @min(first.base_start -| prev_base_end, first.new_start -| prev_new_end));
        const old_from = first.base_start - lead;
        const new_from = first.new_start - lead;
        const last_old_end = last.base_start + last.base_len;
        const last_new_end = last.new_start + last.new_len;
        const trail = @min(context_lines, @min(base_count -| last_old_end, new_count -| last_new_end));
        const old_to = last_old_end + trail;
        const new_to = last_new_end + trail;

        // What the group shows, counted as lines (a context line is one line, not one per side).
        var count: usize = 0;
        {
            var oi = old_from;
            for (group) |h| {
                count += h.base_start - oi; // the context before the hunk
                count += h.base_len + h.new_len;
                oi = h.base_start + h.base_len;
            }
            count += old_to - oi; // the context after the last hunk (the same number on the new side)
        }
        if (total + count > max_view_lines) {
            truncated = true;
            break;
        }

        const lines = try arena.alloc(Line, count);
        var oi = old_from;
        var ni = new_from;
        var n: usize = 0;
        for (group) |h| {
            while (oi < h.base_start) : ({
                oi += 1;
                ni += 1;
            }) {
                lines[n] = .{ .kind = .context, .old_line = oi + 1, .new_line = ni + 1, .text = new_lines[ni] };
                n += 1;
            }
            for (0..h.base_len) |k| {
                lines[n] = .{ .kind = .removed, .old_line = oi + k + 1, .new_line = 0, .text = base_lines[oi + k] };
                n += 1;
            }
            oi += h.base_len;
            for (0..h.new_len) |k| {
                lines[n] = .{ .kind = .added, .old_line = 0, .new_line = ni + k + 1, .text = new_lines[ni + k] };
                n += 1;
            }
            ni += h.new_len;
        }
        while (oi < old_to and ni < new_to) : ({
            oi += 1;
            ni += 1;
        }) {
            lines[n] = .{ .kind = .context, .old_line = oi + 1, .new_line = ni + 1, .text = new_lines[ni] };
            n += 1;
        }
        std.debug.assert(n == count);

        const goto_line = if (first.new_len > 0)
            first.new_start + 1
        else if (new_count == 0)
            1
        else
            @min(first.new_start, new_count - 1) + 1;
        try out.append(arena, .{
            .header = try header(arena, old_from, old_to - old_from, new_from, new_to - new_from),
            .goto_line = goto_line,
            .lines = lines,
        });
        total += n;
    }

    return .{
        .status = if (out.items.len == 0 and !truncated) .unchanged else .changed,
        .hunks = try out.toOwnedSlice(arena),
        .truncated = truncated,
    };
}

/// A number that changes when `diffView` would answer differently: another buffer, its text changed, the committed text changed, the status changed. Cheap (no diff).
pub fn diffVersion(rt: *const Runtime) u64 {
    var h = std.hash.Wyhash.init(0x646966665f766965); // "diff_vie"
    const on: u8 = if (rt.vcs.enabled) 1 else 0;
    h.update(std.mem.asBytes(&on));
    const id = rt.ws.currentId();
    const id_num = @backingInt(id);
    h.update(std.mem.asBytes(&id_num));
    if (rt.ws.bufferOf(id)) |ed| {
        const seq = ed.changeSeq();
        h.update(std.mem.asBytes(&seq));
    }
    if (runtime_vcs.entryOf(rt, id)) |e| {
        h.update(&.{1}); // an entry: its kind and, for text, where the base is
        switch (e.base) {
            .text => |t| {
                h.update(&.{0});
                const ptr = @intFromPtr(t.ptr);
                const len = t.len;
                h.update(std.mem.asBytes(&ptr));
                h.update(std.mem.asBytes(&len));
            },
            .untracked => h.update(&.{1}),
            .unavailable => h.update(&.{2}),
        }
    } else {
        h.update(&.{0});
    }
    return h.final();
}

/// The text split the way the diff sees it (the piece after a final newline is not a line), each line without its `\n` or a `\r` before it.
fn lineSlices(arena: std.mem.Allocator, text: []const u8) Runtime.Error![]const []const u8 {
    const lines = try arena.alloc([]const u8, vcs.diff.lineCount(text));
    var start: usize = 0;
    for (lines) |*line| {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        var body = text[start..end];
        if (body.len > 0 and body[body.len - 1] == '\r') body = body[0 .. body.len - 1];
        line.* = body;
        start = end + 1;
    }
    return lines;
}

/// Git's hunk header from the 0-based start and the length of each side: an empty side starts at the line before it (0 at the top).
fn header(arena: std.mem.Allocator, old_start: usize, old_len: usize, new_start: usize, new_len: usize) Runtime.Error![]const u8 {
    const old_from = if (old_len == 0) old_start else old_start + 1;
    const new_from = if (new_len == 0) new_start else new_start + 1;
    return std.fmt.allocPrint(arena, "@@ -{d},{d} +{d},{d} @@", .{ old_from, old_len, new_from, new_len });
}

const testing = std.testing;

fn expectLine(l: Line, kind: Line.Kind, old_line: usize, new_line: usize, text: []const u8) !void {
    try testing.expectEqual(kind, l.kind);
    try testing.expectEqual(old_line, l.old_line);
    try testing.expectEqual(new_line, l.new_line);
    try testing.expectEqualStrings(text, l.text);
}

test "the header of a pure add has an empty old side, starting at the line before (0 at the top)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const v = try build(a, "", "a\nb\n");
        try testing.expectEqual(Status.changed, v.status);
        try testing.expect(!v.truncated);
        try testing.expectEqual(@as(usize, 1), v.hunks.len);
        try testing.expectEqualStrings("@@ -0,0 +1,2 @@", v.hunks[0].header);
        try testing.expectEqual(@as(usize, 1), v.hunks[0].goto_line);
        try testing.expectEqual(@as(usize, 2), v.hunks[0].lines.len);
        try expectLine(v.hunks[0].lines[0], .added, 0, 1, "a");
        try expectLine(v.hunks[0].lines[1], .added, 0, 2, "b");
    }
    {
        const v = try build(a, "a\nb\n", "");
        try testing.expectEqual(Status.changed, v.status);
        try testing.expectEqual(@as(usize, 1), v.hunks.len);
        try testing.expectEqualStrings("@@ -1,2 +0,0 @@", v.hunks[0].header);
        try testing.expectEqual(@as(usize, 1), v.hunks[0].goto_line); // an empty text: the only line
        try expectLine(v.hunks[0].lines[0], .removed, 1, 0, "a");
        try expectLine(v.hunks[0].lines[1], .removed, 2, 0, "b");
    }
    // an add in the middle: the lines round it are context, so both sides have lines
    {
        const v = try build(a, "a\nb\nc\n", "a\nb\nX\nc\n");
        try testing.expectEqualStrings("@@ -1,3 +1,4 @@", v.hunks[0].header);
        try testing.expectEqual(@as(usize, 3), v.hunks[0].goto_line);
        try expectLine(v.hunks[0].lines[2], .added, 0, 3, "X");
    }
}

test "line breaks: CRLF is compared without its \\r, and a last line without a final newline is its text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const v = try build(a, "a\r\nb\r\nc\r\n", "a\r\nB\r\nc\r\n");
        try testing.expectEqual(@as(usize, 1), v.hunks.len);
        try testing.expectEqualStrings("@@ -1,3 +1,3 @@", v.hunks[0].header);
        try expectLine(v.hunks[0].lines[0], .context, 1, 1, "a");
        try expectLine(v.hunks[0].lines[1], .removed, 2, 0, "b");
        try expectLine(v.hunks[0].lines[2], .added, 0, 2, "B");
        try expectLine(v.hunks[0].lines[3], .context, 3, 3, "c");
    }
    {
        // no final newline on either side: the last line is just its text
        const v = try build(a, "a\nb", "a\nc");
        try testing.expectEqual(@as(usize, 1), v.hunks.len);
        try testing.expectEqualStrings("@@ -1,2 +1,2 @@", v.hunks[0].header);
        try expectLine(v.hunks[0].lines[1], .removed, 2, 0, "b");
        try expectLine(v.hunks[0].lines[2], .added, 0, 2, "c");
    }
    {
        // a final newline added or dropped is not a change
        const v = try build(a, "a\nb", "a\nb\n");
        try testing.expectEqual(Status.unchanged, v.status);
        try testing.expectEqual(@as(usize, 0), v.hunks.len);
    }
}

test "a text past the diff's line limit is too large, not a diff" {
    const gpa = testing.allocator;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    for (0..vcs.diff.max_lines + 1) |i| try big.print(gpa, "l{d}\n", .{i});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = try build(arena.allocator(), "", big.items);
    try testing.expectEqual(Status.too_large, v.status);
    try testing.expectEqual(@as(usize, 0), v.hunks.len);
}

test "a view never passes max_view_lines: the hunks that fit, then truncated" {
    const gpa = testing.allocator;
    // one hunk of 6000 lines: nothing of it fits
    {
        var base: std.ArrayList(u8) = .empty;
        defer base.deinit(gpa);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..3000) |i| {
            try base.print(gpa, "old {d}\n", .{i});
            try text.print(gpa, "new {d}\n", .{i});
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const v = try build(arena.allocator(), base.items, text.items);
        try testing.expectEqual(Status.changed, v.status);
        try testing.expect(v.truncated);
        try testing.expectEqual(@as(usize, 0), v.hunks.len);
    }
    // 700 changes, 8 lines each (three lines of context, the old one, the new one, three): the cut comes after 5000 lines
    {
        var base: std.ArrayList(u8) = .empty;
        defer base.deinit(gpa);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..5600) |i| {
            if (i % 8 == 3) {
                try base.print(gpa, "base {d}\n", .{i});
                try text.print(gpa, "new {d}\n", .{i});
            } else {
                try base.print(gpa, "same {d}\n", .{i});
                try text.print(gpa, "same {d}\n", .{i});
            }
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const v = try build(arena.allocator(), base.items, text.items);
        try testing.expectEqual(Status.changed, v.status);
        try testing.expect(v.truncated);
        var total: usize = 0;
        for (v.hunks) |h| total += h.lines.len;
        try testing.expectEqual(@as(usize, 625), v.hunks.len);
        try testing.expectEqual(max_view_lines, total);
        try testing.expectEqualStrings("@@ -1,7 +1,7 @@", v.hunks[0].header);
        try testing.expectEqual(@as(usize, 4), v.hunks[0].goto_line);
    }
}
