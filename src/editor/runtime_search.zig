//! Search in files: the lines of the project's files that match the query (a literal, or a regular expression when
//! `spec.regex` is set). Reads the files from disk (what a buffer holds that was not saved is not searched). Part of
//! `Runtime`; the aliases are in `runtime.zig`.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const search = @import("search.zig");

/// One matching line: the first match on it.
pub const Hit = struct {
    /// Relative to the root, with `/`; owned.
    path: []u8,
    /// 0-based line, and the 0-based codepoint column of the match in it.
    line: usize,
    col: usize,
    /// The line without its leading blanks and without its line ending, cut to `hit_text_max` bytes (on a codepoint boundary); owned.
    text: []u8,
};

pub const Hits = struct {
    items: []Hit,
    /// There were more than `hits_max` matching lines: the rest are not listed.
    truncated: bool,

    /// The cap on the matching lines listed, also readable as `editor.SearchHits.hits_max`.
    pub const hits_max = 500;
};

pub const hits_max = Hits.hits_max;
pub const hit_text_max = 200;
/// A file with a NUL in its first `binary_probe` bytes is binary and not searched; a file over `file_size_max` is not searched either.
pub const binary_probe = 8192;
pub const file_size_max = 2 * 1024 * 1024;

/// The matching lines of the files `projectFiles` lists, in the order of the paths and then of the lines. One hit per line (its first match),
/// at most `hits_max` of them. `spec.query` empty gives no hits. Search options are `spec` (smart case by default); a pattern is run on one
/// line at a time, so `^` and `$` are the line. A file that cannot be read is skipped. Free the result with `freeHits`.
pub fn searchProject(rt: *Runtime, gpa: std.mem.Allocator, spec: core.SearchSpec) Runtime.Error!Hits {
    var hits: std.ArrayList(Hit) = .empty;
    errdefer freeHits(gpa, .{ .items = hits.items, .truncated = false });
    if (spec.query.len == 0) return .{ .items = &.{}, .truncated = false };

    const paths = try rt.projectFiles(gpa);
    defer Runtime.freeFiles(gpa, paths);

    var matches: std.ArrayList(search.Match) = .empty;
    defer matches.deinit(gpa);

    var truncated = false;
    for (paths) |path| {
        {
            const abs = try std.fs.path.join(gpa, &.{ rt.root, path });
            defer gpa.free(abs);
            const bytes = (try readProjectFile(rt, abs)) orelse continue;
            defer rt.gpa.free(bytes);

            var line_no: usize = 0;
            var rest = bytes;
            while (true) {
                const nl = std.mem.indexOfScalar(u8, rest, '\n');
                const all = if (nl) |i| rest[0..i] else rest;
                // the line ending is not part of the line: a `\r` before the `\n` goes too
                const raw = if (all.len > 0 and all[all.len - 1] == '\r') all[0 .. all.len - 1] else all;

                matches.clearRetainingCapacity();
                _ = try search.findAll(gpa, raw, spec, &matches);
                if (matches.items.len > 0) {
                    if (hits.items.len >= hits_max) {
                        truncated = true;
                        break;
                    }
                    const at = matches.items[0].start;
                    const col = std.unicode.utf8CountCodepoints(raw[0..at]) catch at;
                    const text = try hitText(gpa, raw);
                    errdefer gpa.free(text);
                    const hit_path = try gpa.dupe(u8, path);
                    errdefer gpa.free(hit_path);
                    try hits.append(gpa, .{ .path = hit_path, .line = line_no, .col = col, .text = text });
                }

                if (nl == null) break;
                rest = rest[nl.? + 1 ..];
                line_no += 1;
                if (rest.len == 0) break; // a trailing newline does not start another line
            }
        }
        if (truncated) break;
    }

    return .{ .items = try hits.toOwnedSlice(gpa), .truncated = truncated };
}

/// Whether `spec`'s query can be searched at all: a literal always can, a regular expression when it compiles (`search.isValid`). Search in
/// files asks this before walking the project, so an invalid pattern is a message and no list. Only memory running out is an error.
pub fn patternValid(rt: *const Runtime, spec: core.SearchSpec) Runtime.Error!bool {
    return search.isValid(rt.gpa, spec);
}

/// The line without its leading blanks, cut to `hit_text_max` bytes on a codepoint boundary.
pub fn hitText(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var start: usize = 0;
    while (start < raw.len and (raw[start] == ' ' or raw[start] == '\t')) start += 1;
    var len = raw.len - start;
    if (len > hit_text_max) {
        len = hit_text_max;
        while (len > 0 and (raw[start + len] & 0xC0) == 0x80) len -= 1;
    }
    return gpa.dupe(u8, raw[start .. start + len]);
}

/// The file's bytes, or null when it is not searched: over `file_size_max`, binary (a NUL in the first `binary_probe` bytes),
/// unreadable, or not valid UTF-8 (search is text on text: `Runtime.read` accepts such bytes, a search skips them). The bytes are
/// owned by the caller, and are freed with the runtime's allocator. Only memory running out is an error.
pub fn readProjectFile(rt: *Runtime, abs: []const u8) error{OutOfMemory}!?[]u8 {
    const disk = rt.statOf(abs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (disk.size > file_size_max) return null;
    const read = rt.read(abs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (isBinary(read.bytes) or !std.unicode.utf8ValidateSlice(read.bytes)) {
        rt.gpa.free(read.bytes);
        return null;
    }
    return read.bytes;
}

fn isBinary(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, binary_probe)], 0) != null;
}

/// What `Runtime.replaceInProject` did.
pub const ReplaceReport = struct {
    /// How many matches were replaced, in how many files.
    matches: usize = 0,
    files: usize = 0,
    /// Files that were not touched: unreadable, binary, too big, not UTF-8 (the files search in files does not search), or a buffer that could not be edited.
    skipped: usize = 0,
    /// The pattern is not valid: nothing was done.
    invalid: bool = false,
    /// More than `replace_files_max` files have matches: nothing was done, the search has to be narrowed.
    too_many: bool = false,
};

/// The most files one replace in files touches: each becomes a buffer, so this keeps a careless pattern from opening the whole project.
pub const replace_files_max = 100;

/// Replaces the matches of `spec` (a literal or a pattern, as search in files reads it: one line at a time, `with` may use `$1` for a pattern) by `with` in
/// every file of the project that search in files would list (`projectFiles`), skipping what search skips. A file that is open in a buffer is edited in its
/// buffer, on the text the buffer has; any other file with matches is opened as a buffer and edited. Every file is ONE undo step, and nothing is written
/// to disk: the buffers are left unsaved (`file.save_all` writes them). The buffer that was current is current when it returns. Before anything is
/// touched the files with matches are counted: more than `replace_files_max` is `too_many` and nothing is done; an invalid pattern is `invalid`.
/// Only memory running out is an error.
pub fn replaceInProject(rt: *Runtime, gpa: std.mem.Allocator, spec: core.SearchSpec, with: []const u8) Runtime.Error!ReplaceReport {
    if (spec.query.len == 0) return .{};
    // An invalid pattern says so and touches nothing: there would be no match to replace.
    if (!try search.isValid(gpa, spec)) return .{ .invalid = true };

    const paths = try rt.projectFiles(gpa);
    defer Runtime.freeFiles(gpa, paths);

    // Compiled once for every file, the literal case included.
    var replacer = search.Replacer.init(gpa, spec) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `isValid` said the same pattern compiles; a second answer cannot leave the project half edited.
        error.InvalidPattern => return .{ .invalid = true },
    };
    defer replacer.deinit(gpa);

    // Pass 1, no edits: the paths with matches, and the files search in files would not read.
    var plan: std.ArrayList(usize) = .empty;
    defer plan.deinit(gpa);
    var skipped: usize = 0;
    var matches: std.ArrayList(search.Match) = .empty;
    defer matches.deinit(gpa);
    for (paths, 0..) |path, i| {
        const abs = try rt.resolve(path);
        defer gpa.free(abs);
        var text = (try fileText(rt, gpa, abs)) orelse {
            skipped += 1;
            continue;
        };
        defer text.deinit();
        if (try hasMatch(gpa, text.bytes, spec, &matches)) try plan.append(gpa, i);
    }
    if (plan.items.len > replace_files_max) return .{ .too_many = true };

    // Pass 2: one transaction per buffer, so one undo step per file.
    var report: ReplaceReport = .{ .skipped = skipped };
    const original = rt.ws.currentId();
    defer rt.ws.run(.{ .buffer = .{ .switch_to = original } }) catch {};

    for (plan.items) |i| {
        const abs = try rt.resolve(paths[i]);
        defer gpa.free(abs);
        var id = rt.ws.findByPath(abs);
        if (id == null) id = try rt.openFile(abs);
        if (id == null) {
            report.skipped += 1; // it could not be opened (the event says why)
            continue;
        }
        const ed = rt.ws.bufferOf(id.?) orelse {
            report.skipped += 1;
            continue;
        };
        const hay = try ed.text().toOwned(gpa);
        defer gpa.free(hay);

        // The expanded texts live until the transaction has copied them.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const expanded = arena.allocator();
        var edits: std.ArrayList(core.Edit) = .empty;
        defer edits.deinit(gpa);

        var line_start: usize = 0;
        var rest = hay;
        while (true) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const all = if (nl) |j| rest[0..j] else rest;
            // the line ending is not part of the line: a `\r` before the `\n` goes too (and stays in the text)
            const raw = if (all.len > 0 and all[all.len - 1] == '\r') all[0 .. all.len - 1] else all;

            matches.clearRetainingCapacity();
            _ = try search.findAll(gpa, raw, spec, &matches);
            for (matches.items) |m| {
                var text: std.ArrayList(u8) = .empty;
                try replacer.expand(expanded, raw, m, with, &text);
                try edits.append(gpa, .{ .start = line_start + m.start, .end = line_start + m.end, .text = text.items });
            }

            if (nl == null) break;
            line_start += nl.? + 1;
            rest = rest[nl.? + 1 ..];
            if (rest.len == 0) break; // a trailing newline does not start another line
        }
        if (edits.items.len == 0) continue; // the text changed under the plan: nothing to do here
        try ed.transact(edits.items, .keep);
        report.matches += edits.items.len;
        report.files += 1;
    }

    try rt.afterEdit(); // the same follow-up `run` does: comment prefixes, settings and the parser
    return report;
}

/// The bytes a file has for replace in files: its buffer's text when one has it open (unsaved changes included), else the disk's,
/// as search in files reads it (null for a file it would not search). The bytes are freed with the allocator recorded.
const FileText = struct {
    bytes: []u8,
    gpa: std.mem.Allocator,

    fn deinit(t: *FileText) void {
        t.gpa.free(t.bytes);
    }
};

fn fileText(rt: *Runtime, gpa: std.mem.Allocator, abs: []const u8) Runtime.Error!?FileText {
    if (rt.ws.findByPath(abs)) |id| {
        const ed = rt.ws.bufferOf(id) orelse return null;
        return .{ .bytes = try ed.text().toOwned(gpa), .gpa = gpa };
    }
    const bytes = (try readProjectFile(rt, abs)) orelse return null;
    return .{ .bytes = bytes, .gpa = rt.gpa };
}

/// Whether `bytes` has a match of `spec`, one line at a time as `searchProject` reads them; `matches` is scratch space.
fn hasMatch(gpa: std.mem.Allocator, bytes: []const u8, spec: core.SearchSpec, matches: *std.ArrayList(search.Match)) Runtime.Error!bool {
    var rest = bytes;
    while (true) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n');
        const all = if (nl) |i| rest[0..i] else rest;
        const raw = if (all.len > 0 and all[all.len - 1] == '\r') all[0 .. all.len - 1] else all;
        matches.clearRetainingCapacity();
        _ = try search.findAll(gpa, raw, spec, matches);
        if (matches.items.len > 0) return true;
        if (nl == null) break;
        rest = rest[nl.? + 1 ..];
        if (rest.len == 0) break;
    }
    return false;
}

pub fn freeHits(gpa: std.mem.Allocator, hits: Hits) void {
    for (hits.items) |hit| {
        gpa.free(hit.path);
        gpa.free(hit.text);
    }
    gpa.free(hits.items);
}
