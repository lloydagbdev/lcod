//! Search in files: the lines of the project's files that contain a text. Reads the files from disk (what a buffer holds that was not saved is
//! not searched). Part of `Runtime`; the aliases are in `runtime.zig`.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;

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
};

pub const hits_max = 500;
pub const hit_text_max = 200;
/// A file with a NUL in its first `binary_probe` bytes is binary and not searched; a file over `file_size_max` is not searched either.
pub const binary_probe = 8192;
pub const file_size_max = 2 * 1024 * 1024;

/// The matching lines of the files `projectFiles` lists, in the order of the paths and then of the lines. One hit per line (its first match),
/// at most `hits_max` of them. `spec.query` empty gives no hits. Search options are `spec` (smart case by default). A file that cannot be read
/// is skipped. Free the result with `freeHits`.
pub fn searchProject(rt: *Runtime, gpa: std.mem.Allocator, spec: core.SearchSpec) Runtime.Error!Hits {
    _ = .{ rt, gpa, spec };
    @panic("TODO");
}

pub fn freeHits(gpa: std.mem.Allocator, hits: Hits) void {
    _ = .{ gpa, hits };
    @panic("TODO");
}
