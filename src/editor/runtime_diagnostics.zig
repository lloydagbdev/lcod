//! The list of diagnostics: what the language servers said about the open files, as places a host shows in a list (`Runtime.diagnosticHits`). Part of
//! `Runtime`; the alias is in `runtime.zig`. The tests are `runtime_diagnostics_test.zig`.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_search = @import("runtime_search.zig");

/// The diagnostics now shown in every open buffer that has a file, as one hit each (free with `Runtime.freeHits`, with the same allocator): `path` is relative to the root
/// when the file is under it and absolute otherwise, `line` and `col` (0-based, `col` in codepoints) are where the diagnostic starts, and `text` is the severity word and
/// the message, `error: the message` (the words `error`, `warning`, `info`, `hint`), the message's first line, cut to `runtime_search.hit_text_max` bytes.
/// Order: errors first, then warnings, infos and hints; inside a severity by path, then by position. At most `core.SearchHits.hits_max` hits (`truncated` says
/// there were more). A buffer without a file, and one whose server said nothing, contribute nothing; an empty list is normal (no server, no problems).
pub fn diagnosticHits(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!core.SearchHits {
    // Every hit with the severity's rank, so the list can be ordered errors first: the `Hit` itself carries no severity.
    var found: std.ArrayList(Found) = .empty;
    errdefer {
        for (found.items) |f| {
            gpa.free(f.hit.path);
            gpa.free(f.hit.text);
        }
        found.deinit(gpa);
    }

    for (rt.lsp.docs.items) |doc| {
        if (doc.messages.len == 0) continue; // the server said nothing about it
        const ed = rt.ws.bufferOf(doc.id) orelse continue;
        const abs = rt.ws.pathOf(doc.id) orelse continue; // a buffer without a file contributes nothing
        const shown = try displayPath(rt, gpa, abs);
        defer gpa.free(shown);

        const body = ed.text();
        for (ed.decos.get(.diagnostics).items) |deco| {
            const severity = severityOf(deco.kind) orelse continue;
            if (deco.id >= doc.messages.len) continue;
            const at = @min(deco.start, body.len());
            const path = try gpa.dupe(u8, shown);
            errdefer gpa.free(path);
            const text = try diagnosticText(gpa, severity.word, doc.messages[deco.id]);
            errdefer gpa.free(text);
            try found.append(gpa, .{
                .hit = .{
                    .path = path,
                    .line = body.lineOf(at),
                    .col = columnOf(body, at),
                    .text = text,
                },
                .rank = severity.rank,
            });
        }
    }

    // Stable: hits of the same severity, path and position keep the order they came in.
    std.sort.block(Found, found.items, {}, lessThan);

    const n = @min(found.items.len, core.SearchHits.hits_max);
    const items = try gpa.alloc(core.SearchHit, n);
    for (found.items[0..n], items) |f, *hit| hit.* = f.hit;
    const truncated = found.items.len > n;
    for (found.items[n..]) |f| { // past the cap: not listed, so freed here
        gpa.free(f.hit.path);
        gpa.free(f.hit.text);
    }
    found.deinit(gpa);
    return .{ .items = items, .truncated = truncated };
}

/// A hit and the rank of its severity (`0` is an error), for the order of the list.
const Found = struct {
    hit: core.SearchHit,
    rank: u8,
};

fn lessThan(_: void, a: Found, b: Found) bool {
    if (a.rank != b.rank) return a.rank < b.rank;
    switch (std.mem.order(u8, a.hit.path, b.hit.path)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.hit.line != b.hit.line) return a.hit.line < b.hit.line;
    return a.hit.col < b.hit.col;
}

const Severity = struct {
    /// The word the text starts with: `error`, `warning`, `info`, `hint`.
    word: []const u8,
    rank: u8,
};

fn severityOf(kind: core.DecorationKind) ?Severity {
    return switch (kind) {
        .diagnostic_error => .{ .word = "error", .rank = 0 },
        .diagnostic_warning => .{ .word = "warning", .rank = 1 },
        .diagnostic_info => .{ .word = "info", .rank = 2 },
        .diagnostic_hint => .{ .word = "hint", .rank = 3 },
        else => null,
    };
}

/// The 0-based codepoint column of the byte `at` in `text`, never assuming valid UTF-8. A `\r` before the line ending is not counted, as in
/// `runtime_lsp.referenceHit`.
fn columnOf(text: *const core.Text, at: usize) usize {
    const start = text.lineStart(text.lineOf(at));
    var l = text.line(text.lineOf(at));
    if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
    const within = if (at > start) @min(at - start, l.len) else 0;
    return std.unicode.utf8CountCodepoints(l[0..within]) catch within;
}

/// The text of a hit: the severity word, `: `, and the message's first line, cut to `runtime_search.hit_text_max` bytes on a codepoint
/// boundary. Any bytes are taken (the message may be anything the server sent).
fn diagnosticText(gpa: std.mem.Allocator, word: []const u8, message: []const u8) Runtime.Error![]u8 {
    const nl = std.mem.indexOfScalar(u8, message, '\n');
    const first = if (nl) |i| message[0..i] else message;
    const full = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ word, first });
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
