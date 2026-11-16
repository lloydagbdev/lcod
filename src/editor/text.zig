//! The text and nothing else: the storage seam of the editor core. Offsets are bytes, and every offset that leaves this
//! type is on a codepoint boundary. This file is the contract (`Contract` below says what an implementation must
//! provide, and `conformance.zig` checks it) and the first implementation, a flat byte array that scans for lines.
//!
//! What the rest of the core may rely on, and so what a gap buffer, a piece table or a rope has to offer:
//!   - Edits go through `replace` (and its two special cases) and nowhere else. `reserve` makes the next edits that
//!     add at most that many bytes unable to fail, so the editor can apply a whole transaction without half-applying it.
//!   - Reads never assume the text is one slice: `chunks` walks it as a few contiguous pieces, `copyRange` and
//!     `toOwned` copy it out, `byteAt` reads one byte.
//!   - `line` is a convenience for one line at a time: the slice is valid until the next call on the same `Text` (any
//!     call), because an implementation that keeps a line in two pieces joins it into a scratch buffer. Whoever needs two
//!     lines at once copies them.
//!   - Nothing outside this file touches the storage field.
const std = @import("std");

/// What an implementation provides. Checked at compile time by `conformance.zig` (`checkContract`).
pub const Contract = .{
    "deinit",   "setAll",    "insert",    "remove",    "replace", "reserve",
    "len",      "byteAt",    "chunks",    "copyRange", "toOwned", "prev",
    "next",     "lineCount", "lineStart", "line",      "lineOf",  "column",
    "offsetAt",
};

/// A walk over `[start, end)` as contiguous pieces, in order. An implementation with one piece returns one.
pub const Chunks = struct {
    parts: [2][]const u8,
    n: usize,
    i: usize = 0,

    pub fn single(s: []const u8) Chunks {
        return .{ .parts = .{ s, &.{} }, .n = 1 };
    }

    pub fn pair(a: []const u8, b: []const u8) Chunks {
        return .{ .parts = .{ a, b }, .n = 2 };
    }

    pub fn next(c: *Chunks) ?[]const u8 {
        while (c.i < c.n) {
            const part = c.parts[c.i];
            c.i += 1;
            if (part.len > 0) return part;
        }
        return null;
    }
};

pub const Text = struct {
    gpa: std.mem.Allocator,
    /// Private to this file. The flat implementation keeps everything in one array.
    flat: std.ArrayList(u8) = .empty,

    pub fn deinit(b: *Text) void {
        b.flat.deinit(b.gpa);
    }

    /// Replaces the whole text (opening or reloading a document).
    pub fn setAll(b: *Text, contents: []const u8) !void {
        try b.flat.ensureTotalCapacity(b.gpa, contents.len);
        b.flat.clearRetainingCapacity();
        b.flat.appendSliceAssumeCapacity(contents);
    }

    pub fn insert(b: *Text, at: usize, text: []const u8) !void {
        try b.flat.insertSlice(b.gpa, at, text);
    }

    pub fn remove(b: *Text, start: usize, end: usize) void {
        b.flat.replaceRange(b.gpa, start, end - start, &.{}) catch unreachable; // shrinking cannot fail
    }

    /// Replaces `[start, end)` with `text`. The one mutation the editor's edits go through.
    pub fn replace(b: *Text, start: usize, end: usize, text: []const u8) !void {
        try b.flat.replaceRange(b.gpa, start, end - start, text);
    }

    /// Makes room for `extra` more bytes, so that edits that add at most that many cannot fail.
    pub fn reserve(b: *Text, extra: usize) !void {
        try b.flat.ensureUnusedCapacity(b.gpa, extra);
    }

    pub fn len(b: *const Text) usize {
        return b.flat.items.len;
    }

    pub fn byteAt(b: *const Text, at: usize) u8 {
        return b.flat.items[at];
    }

    pub fn chunks(b: *const Text, start: usize, end: usize) Chunks {
        return .single(b.flat.items[start..end]);
    }

    /// A copy of `[start, end)`; the caller frees it.
    pub fn copyRange(b: *const Text, gpa: std.mem.Allocator, start: usize, end: usize) ![]u8 {
        return gpa.dupe(u8, b.flat.items[start..end]);
    }

    /// A copy of the whole text; the caller frees it.
    pub fn toOwned(b: *const Text, gpa: std.mem.Allocator) ![]u8 {
        return b.copyRange(gpa, 0, b.len());
    }

    pub fn prev(b: *const Text, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (b.flat.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    pub fn next(b: *const Text, at: usize) usize {
        var i = at;
        if (i >= b.len()) return i;
        i += 1;
        while (i < b.len() and b.flat.items[i] & 0xC0 == 0x80) i += 1;
        return i;
    }

    pub fn lineCount(b: *const Text) usize {
        return std.mem.count(u8, b.flat.items, "\n") + 1;
    }

    /// Offset of the first byte of line `n` (0-based), or the end of the text past the last line.
    pub fn lineStart(b: *const Text, n: usize) usize {
        var at: usize = 0;
        var passed: usize = 0;
        while (passed < n) : (passed += 1) {
            at = std.mem.indexOfScalarPos(u8, b.flat.items, at, '\n') orelse return b.len();
            at += 1;
        }
        return at;
    }

    /// The line without its newline. Valid until the next call on this `Text`.
    pub fn line(b: *const Text, n: usize) []const u8 {
        const start = b.lineStart(n);
        const end = std.mem.indexOfScalarPos(u8, b.flat.items, start, '\n') orelse b.len();
        return b.flat.items[start..end];
    }

    pub fn lineOf(b: *const Text, at: usize) usize {
        return std.mem.count(u8, b.flat.items[0..at], "\n");
    }

    /// Codepoints between the start of the line `at` is on and `at`.
    pub fn column(b: *const Text, at: usize) usize {
        const start = b.lineStart(b.lineOf(at));
        return std.unicode.utf8CountCodepoints(b.flat.items[start..at]) catch at - start;
    }

    /// The offset `col` codepoints into line `n`, or the end of that line when it is shorter.
    pub fn offsetAt(b: *const Text, n: usize, col: usize) usize {
        const start = b.lineStart(n);
        const text = b.line(n);
        var i: usize = 0;
        var c: usize = 0;
        while (c < col and i < text.len) : (c += 1) {
            i += 1;
            while (i < text.len and text[i] & 0xC0 == 0x80) i += 1;
        }
        return start + i;
    }
};

/// Whether the text is exactly `want`, without assuming it is one slice.
pub fn equals(text: anytype, want: []const u8) bool {
    if (text.len() != want.len) return false;
    var it = text.chunks(0, text.len());
    var at: usize = 0;
    while (it.next()) |part| {
        if (!std.mem.eql(u8, part, want[at..][0..part.len])) return false;
        at += part.len;
    }
    return true;
}

/// For tests: the text is `want`, with a readable diff when it is not.
pub fn expectEqual(text: anytype, want: []const u8) !void {
    const got = try text.toOwned(std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}
