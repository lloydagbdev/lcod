//! The list of changes: the hunks of the open files against the committed text, as places a host shows in a list (`Runtime.changeHits`). Part of `Runtime`; the alias is in
//! `runtime.zig`. The tests are `runtime_changes_test.zig`.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_search = @import("runtime_search.zig");

/// One hit per hunk of every open buffer that has a file and change marks (`Buffer.changeMarks`): a hunk is a run of consecutive lines with the same mark (`added` or `modified`),
/// or one line with the mark `removed` (the line that follows removed lines). `path` is relative to the root when the file is under it and absolute otherwise, `line` is
/// the hunk's first line (0-based), `col` is 0, and `text` is the mark's word, `: ` and the first line of the hunk as search in files shows a line (`added: let x = 1;`,
/// `modified: ...`, `removed: ...`). Order: by path, then by line. At most `core.SearchHits.hits_max` hits (`truncated` says there were more). Free with `Runtime.freeHits`
/// and the same allocator. No version control, or nothing changed: an empty list (no error).
pub fn changeHits(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!core.SearchHits {
    var found: std.ArrayList(core.SearchHit) = .empty;
    errdefer {
        for (found.items) |hit| {
            gpa.free(hit.path);
            gpa.free(hit.text);
        }
        found.deinit(gpa);
    }

    for (0..rt.ws.count()) |i| {
        const id = rt.ws.idAt(i);
        const ed = rt.ws.bufferOf(id) orelse continue;
        const abs = rt.ws.pathOf(id) orelse continue; // a buffer without a file contributes nothing
        const marks = ed.changeMarks();
        if (marks.len == 0) continue;
        const shown = try displayPath(rt, gpa, abs);
        defer gpa.free(shown);

        const body = ed.text();
        const lines = @min(marks.len, body.lineCount());
        var line: usize = 0;
        while (line < lines) : (line += 1) {
            const mark = marks[line];
            if (mark == .none) continue;
            // A run of the same added or modified mark is one hunk, listed at its first line; every `removed` line is a hunk of its own.
            if (mark != .removed and line > 0 and marks[line - 1] == mark) continue;
            const word = switch (mark) {
                .added => "added",
                .modified => "modified",
                .removed => "removed",
                .none => unreachable,
            };
            const path = try gpa.dupe(u8, shown);
            errdefer gpa.free(path);
            const text = try hitText(gpa, word, body.line(line));
            errdefer gpa.free(text);
            try found.append(gpa, .{ .path = path, .line = line, .col = 0, .text = text });
        }
    }

    // Stable: hits of the same path and line keep the order they came in.
    std.sort.block(core.SearchHit, found.items, {}, lessThan);

    const n = @min(found.items.len, core.SearchHits.hits_max);
    const items = try gpa.alloc(core.SearchHit, n);
    for (found.items[0..n], items) |hit, *out| out.* = hit;
    const truncated = found.items.len > n;
    found.deinit(gpa);
    return .{ .items = items, .truncated = truncated };
}

fn lessThan(_: void, a: core.SearchHit, b: core.SearchHit) bool {
    switch (std.mem.order(u8, a.path, b.path)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return a.line < b.line;
}

/// The text of a hit: the mark's word, `: `, and the line as search in files shows it, cut to `runtime_search.hit_text_max` bytes on a
/// codepoint boundary. Any bytes are taken (the line may be anything).
fn hitText(gpa: std.mem.Allocator, word: []const u8, raw: []const u8) Runtime.Error![]u8 {
    // the line ending is not part of the line: a `\r` before the `\n` goes too
    const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
    const shown = try runtime_search.hitText(gpa, line);
    defer gpa.free(shown);
    const full = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ word, shown });
    if (full.len <= runtime_search.hit_text_max) return full;
    errdefer gpa.free(full);
    var n: usize = runtime_search.hit_text_max;
    while (n > 0 and (full[n] & 0xC0) == 0x80) n -= 1;
    return try gpa.realloc(full, n);
}

/// The path to show for a hit: relative to the root (with `/`) when it is under it, as search in files and the references list show their
/// hits, else absolute; owned by the caller.
fn displayPath(rt: *const Runtime, gpa: std.mem.Allocator, abs: []const u8) Runtime.Error![]u8 {
    const under = abs.len > rt.root.len and std.mem.startsWith(u8, abs, rt.root) and std.fs.path.isSep(abs[rt.root.len]);
    if (!under) return gpa.dupe(u8, abs);
    const rel = try gpa.dupe(u8, abs[rt.root.len + 1 ..]);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, rel, '\\', '/');
    return rel;
}
