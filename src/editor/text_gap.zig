//! A second implementation of the storage seam (`text.zig` has the contract): a gap buffer. The text is one array with
//! a hole in it, kept where the last edit was, so typing is cheap and nothing is ever contiguous across the hole. It
//! exists to keep the seam honest: everything that is not this file or `text.zig` has to work on both, which
//! `conformance.zig` checks. It is not the planned final storage (that is a measured choice, see the roadmap).
//!
//! Queries are written over `byteAt` and `chunks` only, the way the rest of the core has to read text.
const std = @import("std");
const Chunks = @import("text.zig").Chunks;

pub const GapText = struct {
    gpa: std.mem.Allocator,
    /// Private to this file: the bytes before the gap, the gap, the bytes after it.
    buf: []u8 = &.{},
    gap_start: usize = 0,
    gap_end: usize = 0,
    /// Where `line` joins a line that the gap cuts in two (and lends it out until the next call).
    scratch: std.ArrayList(u8) = .empty,

    pub fn deinit(b: *GapText) void {
        b.gpa.free(b.buf);
        b.scratch.deinit(b.gpa);
    }

    pub fn len(b: *const GapText) usize {
        return b.buf.len - (b.gap_end - b.gap_start);
    }

    fn gapLen(b: *const GapText) usize {
        return b.gap_end - b.gap_start;
    }

    pub fn byteAt(b: *const GapText, at: usize) u8 {
        return if (at < b.gap_start) b.buf[at] else b.buf[at + b.gapLen()];
    }

    /// Room for `extra` more bytes in the gap.
    pub fn reserve(b: *GapText, extra: usize) !void {
        if (b.gapLen() >= extra) return;
        const used = b.len();
        const new_len = @max(b.buf.len * 2, used + extra + 16);
        const fresh = try b.gpa.alloc(u8, new_len);
        @memcpy(fresh[0..b.gap_start], b.buf[0..b.gap_start]);
        const tail = b.buf.len - b.gap_end;
        @memcpy(fresh[new_len - tail ..], b.buf[b.gap_end..]);
        b.gpa.free(b.buf);
        b.buf = fresh;
        b.gap_end = new_len - tail;
    }

    fn moveGap(b: *GapText, to: usize) void {
        if (to < b.gap_start) {
            const n = b.gap_start - to;
            std.mem.copyBackwards(u8, b.buf[b.gap_end - n .. b.gap_end], b.buf[to..b.gap_start]);
            b.gap_start = to;
            b.gap_end -= n;
        } else if (to > b.gap_start) {
            const n = to - b.gap_start;
            std.mem.copyForwards(u8, b.buf[b.gap_start .. b.gap_start + n], b.buf[b.gap_end .. b.gap_end + n]);
            b.gap_start += n;
            b.gap_end += n;
        }
    }

    pub fn setAll(b: *GapText, contents: []const u8) !void {
        b.gap_start = 0;
        b.gap_end = b.buf.len;
        try b.reserve(contents.len);
        @memcpy(b.buf[0..contents.len], contents);
        b.gap_start = contents.len;
    }

    pub fn insert(b: *GapText, at: usize, text: []const u8) !void {
        try b.replace(at, at, text);
    }

    pub fn remove(b: *GapText, start: usize, end: usize) void {
        b.replace(start, end, &.{}) catch unreachable; // shrinking cannot fail
    }

    pub fn replace(b: *GapText, start: usize, end: usize, text: []const u8) !void {
        if (text.len > end - start) try b.reserve(text.len - (end - start));
        b.moveGap(start);
        b.gap_end += end - start; // the removed bytes join the gap
        @memcpy(b.buf[b.gap_start..][0..text.len], text);
        b.gap_start += text.len;
    }

    pub fn chunks(b: *const GapText, start: usize, end: usize) Chunks {
        const g = b.gap_start;
        const gl = b.gapLen();
        if (end <= g) return .single(b.buf[start..end]);
        if (start >= g) return .single(b.buf[start + gl .. end + gl]);
        return .pair(b.buf[start..g], b.buf[g + gl .. end + gl]);
    }

    pub fn copyRange(b: *const GapText, gpa: std.mem.Allocator, start: usize, end: usize) ![]u8 {
        const out = try gpa.alloc(u8, end - start);
        var it = b.chunks(start, end);
        var at: usize = 0;
        while (it.next()) |part| {
            @memcpy(out[at..][0..part.len], part);
            at += part.len;
        }
        return out;
    }

    pub fn toOwned(b: *const GapText, gpa: std.mem.Allocator) ![]u8 {
        return b.copyRange(gpa, 0, b.len());
    }

    pub fn prev(b: *const GapText, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (b.byteAt(i) & 0xC0 != 0x80) break;
        }
        return i;
    }

    pub fn next(b: *const GapText, at: usize) usize {
        var i = at;
        if (i >= b.len()) return i;
        i += 1;
        while (i < b.len() and b.byteAt(i) & 0xC0 == 0x80) i += 1;
        return i;
    }

    fn countNewlines(b: *const GapText, start: usize, end: usize) usize {
        var n: usize = 0;
        var it = b.chunks(start, end);
        while (it.next()) |part| n += std.mem.count(u8, part, "\n");
        return n;
    }

    pub fn lineCount(b: *const GapText) usize {
        return b.countNewlines(0, b.len()) + 1;
    }

    pub fn lineStart(b: *const GapText, n: usize) usize {
        if (n == 0) return 0;
        var seen: usize = 0;
        var at: usize = 0;
        var it = b.chunks(0, b.len());
        while (it.next()) |part| {
            for (part, 0..) |c, i| {
                if (c != '\n') continue;
                seen += 1;
                if (seen == n) return at + i + 1;
            }
            at += part.len;
        }
        return b.len();
    }

    fn lineEnd(b: *const GapText, start: usize) usize {
        var at: usize = start;
        var it = b.chunks(start, b.len());
        while (it.next()) |part| {
            if (std.mem.indexOfScalar(u8, part, '\n')) |i| return at + i;
            at += part.len;
        }
        return b.len();
    }

    /// The line without its newline. Valid until the next call on this `GapText`: a line the gap cuts in two is joined
    /// into a scratch buffer first.
    pub fn line(b: *const GapText, n: usize) []const u8 {
        const start = b.lineStart(n);
        const end = b.lineEnd(start);
        var it = b.chunks(start, end);
        const first = it.next() orelse return &.{};
        const second = it.next() orelse return first;
        const scratch: *std.ArrayList(u8) = @constCast(&b.scratch); // a lent buffer, not part of the text
        scratch.clearRetainingCapacity();
        scratch.appendSlice(b.gpa, first) catch return first; // out of memory: the first piece is the best that can be lent
        scratch.appendSlice(b.gpa, second) catch return first;
        return scratch.items;
    }

    pub fn lineOf(b: *const GapText, at: usize) usize {
        return b.countNewlines(0, at);
    }

    pub fn column(b: *const GapText, at: usize) usize {
        const start = b.lineStart(b.lineOf(at));
        var n: usize = 0;
        var i = start;
        while (i < at) : (i += 1) {
            if (b.byteAt(i) & 0xC0 != 0x80) n += 1;
        }
        return n;
    }

    pub fn offsetAt(b: *const GapText, n: usize, col: usize) usize {
        const start = b.lineStart(n);
        const end = b.lineEnd(start);
        var i = start;
        var c: usize = 0;
        while (c < col and i < end) : (c += 1) i = b.next(i);
        return @min(i, end);
    }
};
