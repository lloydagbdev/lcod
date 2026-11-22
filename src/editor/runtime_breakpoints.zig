//! The list of breakpoints: the breakpoints of the open files as places a host shows in a list (`Runtime.breakpointHits`). Part of `Runtime`; the alias is in `runtime.zig`.
//! The tests are `runtime_breakpoints_test.zig`.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_search = @import("runtime_search.zig");

/// One hit per breakpoint (`Buffer` marks, toggled by `.debug_breakpoint`) of every open buffer that has a file: `path` relative to the root when the file is under it and
/// absolute otherwise, `line` the 0-based line (it follows edits), `col` 0, `text` the line as search in files shows it. Order: by path, then by line. At most
/// `core.SearchHits.hits_max` (`truncated`). None: an empty list. Free with `Runtime.freeHits` and the same allocator.
pub fn breakpointHits(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!core.SearchHits {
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
        const abs = rt.ws.pathAtIndex(i) orelse continue; // a buffer without a file contributes nothing
        const ed = rt.ws.bufferOf(id) orelse continue;
        const body = ed.text();
        const shown = try displayPath(rt, gpa, abs);
        defer gpa.free(shown);

        for (ed.decos.get(.debug).items) |deco| {
            if (deco.kind != .breakpoint) continue;
            const at = @min(deco.start, body.len());
            const line = body.lineOf(at);
            var raw = body.line(line);
            // the line ending is not part of the line: a `\r` before the `\n` goes too
            if (raw.len > 0 and raw[raw.len - 1] == '\r') raw = raw[0 .. raw.len - 1];
            const path = try gpa.dupe(u8, shown);
            errdefer gpa.free(path);
            const text = try runtime_search.hitText(gpa, raw);
            errdefer gpa.free(text);
            try found.append(gpa, .{ .path = path, .line = line, .col = 0, .text = text });
        }
    }

    // Stable: breakpoints of the same path and line keep the order they came in.
    std.sort.block(core.SearchHit, found.items, {}, lessThan);

    const n = @min(found.items.len, core.SearchHits.hits_max);
    const items = try gpa.alloc(core.SearchHit, n);
    for (found.items[0..n], items) |hit, *out| out.* = hit;
    // The hits beyond the cap are not listed: free what they own before dropping them.
    for (found.items[n..]) |hit| {
        gpa.free(hit.path);
        gpa.free(hit.text);
    }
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

/// The path to show for a hit: relative to the root (with `/`) when it is under it, as search in files and the references list show their
/// hits, else absolute; owned by the caller.
fn displayPath(rt: *const Runtime, gpa: std.mem.Allocator, abs: []const u8) Runtime.Error![]u8 {
    const under = abs.len > rt.root.len and std.mem.startsWith(u8, abs, rt.root) and std.fs.path.isSep(abs[rt.root.len]);
    if (!under) return gpa.dupe(u8, abs);
    const rel = try gpa.dupe(u8, abs[rt.root.len + 1 ..]);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, rel, '\\', '/');
    return rel;
}
