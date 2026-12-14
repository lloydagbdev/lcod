//! Line endings of a file. The editor's text always ends its lines with `\n`; a file that uses `\r\n` throughout is read
//! with the `\r` taken off and written back with it, so opening and saving such a file changes nothing, and typing Enter
//! in it continues the file's convention. Anything else is left exactly as it is: a file with no `\r\n`, and a file that
//! mixes the two (its `\r` stay in the text, as characters, and are written back as they came). Nothing is lost either way.
const std = @import("std");

pub const Eol = enum { lf, crlf };

/// `crlf` when `bytes` has at least one `\n` and every `\n` is right after a `\r`; otherwise `lf`.
pub fn detect(bytes: []const u8) Eol {
    var any = false;
    for (bytes, 0..) |c, i| {
        if (c != '\n') continue;
        if (i == 0 or bytes[i - 1] != '\r') return .lf;
        any = true;
    }
    return if (any) .crlf else .lf;
}

/// Whether text given piece by piece is valid UTF-8 as a whole (a character may be split between two pieces), for a save, which has no one slice.
pub const Utf8Check = struct {
    pending: [4]u8 = undefined,
    have: usize = 0,
    need: usize = 0,
    bad: bool = false,

    pub fn add(c: *Utf8Check, bytes: []const u8) void {
        for (bytes) |b| {
            if (c.bad) return;
            if (c.need == 0) {
                if (b < 0x80) continue;
                c.need = std.unicode.utf8ByteSequenceLength(b) catch {
                    c.bad = true;
                    return;
                };
                c.have = 0;
            }
            c.pending[c.have] = b;
            c.have += 1;
            if (c.have < c.need) continue;
            c.bad = !std.unicode.utf8ValidateSlice(c.pending[0..c.need]);
            c.need = 0;
        }
    }

    /// After the last piece: nothing was wrong and no character was left unfinished.
    pub fn valid(c: *const Utf8Check) bool {
        return !c.bad and c.need == 0;
    }
};

/// `bytes` without the `\r` of each `\r\n` (the caller frees the result). Only meant for text `detect` says is `crlf`: a lone
/// `\r` (not before a `\n`) is kept, and in `\r\r\n` only the last `\r` goes.
pub fn toLf(gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]u8 {
    var drops: usize = 0;
    for (bytes, 0..) |c, i| {
        if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') drops += 1;
    }
    const out = try gpa.alloc(u8, bytes.len - drops);
    var n: usize = 0;
    for (bytes, 0..) |c, i| {
        if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        out[n] = c;
        n += 1;
    }
    return out;
}

/// Wraps a source of text pieces (anything with `next() !?[]const u8`) and gives the same text with every `\n` as `\r\n`, in
/// pieces: the pieces of the inner source, cut at each `\n`, with `"\r\n"` in place of it. Allocates nothing.
pub fn CrlfSource(comptime Inner: type) type {
    return struct {
        inner: Inner,
        /// What is left of the inner source's current piece.
        rest: []const u8 = "",

        pub fn init(inner: Inner) @This() {
            return .{ .inner = inner };
        }

        pub fn next(s: *@This()) anyerror!?[]const u8 {
            while (true) {
                if (s.rest.len == 0) {
                    s.rest = (try s.inner.next()) orelse return null;
                    if (s.rest.len == 0) continue; // an empty piece would be taken for the end
                }
                if (std.mem.indexOfScalar(u8, s.rest, '\n')) |i| {
                    if (i == 0) {
                        s.rest = s.rest[1..];
                        return "\r\n";
                    }
                    const before = s.rest[0..i];
                    s.rest = s.rest[i..]; // the `\n` stays for the next call
                    return before;
                }
                const all = s.rest;
                s.rest = "";
                return all;
            }
        }
    };
}

const testing = std.testing;

test "detect: crlf only when every newline has its carriage return" {
    try testing.expectEqual(Eol.lf, detect(""));
    try testing.expectEqual(Eol.lf, detect("no newline at all"));
    try testing.expectEqual(Eol.lf, detect("a\nb\n"));
    try testing.expectEqual(Eol.crlf, detect("a\r\nb\r\n"));
    try testing.expectEqual(Eol.crlf, detect("a\r\nb")); // no final newline
    try testing.expectEqual(Eol.crlf, detect("\r\n"));
    try testing.expectEqual(Eol.lf, detect("a\r\nb\n")); // mixed
    try testing.expectEqual(Eol.lf, detect("a\nb\r\n"));
    try testing.expectEqual(Eol.lf, detect("a\rb")); // a lone carriage return is not a line ending
    try testing.expectEqual(Eol.lf, detect("\n")); // the first byte is a newline: nothing before it
}

test "Utf8Check agrees with the whole-slice check, wherever the pieces are cut" {
    const cases = [_][]const u8{ "", "abc", "h\xc3\xa9", "\xe2\x82\xac!", "\xf0\x9f\x98\x80", "a\xff", "\x80", "\xc3", "\xc3a", "\xc0\xaf", "\xed\xa0\x80" };
    for (cases) |text| {
        for (0..text.len + 1) |i| {
            for (i..text.len + 1) |j| {
                var check: Utf8Check = .{};
                check.add(text[0..i]);
                check.add(text[i..j]);
                check.add(text[j..]);
                try testing.expectEqual(std.unicode.utf8ValidateSlice(text), check.valid());
            }
        }
    }
}

test "toLf takes the carriage return off each crlf, and only that" {
    const out = try toLf(testing.allocator, "a\r\nb\r\r\nc\rd\r\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\nb\r\nc\rd\n", out);
    const none = try toLf(testing.allocator, "");
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);
}

const Pieces = struct {
    list: []const []const u8,
    at: usize = 0,
    pub fn next(p: *Pieces) anyerror!?[]const u8 {
        if (p.at == p.list.len) return null;
        p.at += 1;
        return p.list[p.at - 1];
    }
};

fn collect(list: []const []const u8) ![]u8 {
    var src = CrlfSource(Pieces).init(.{ .list = list });
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try src.next()) |piece| {
        try testing.expect(piece.len > 0); // no empty pieces: a writer may take one for the end
        try out.appendSlice(testing.allocator, piece);
    }
    return out.toOwnedSlice(testing.allocator);
}

test "CrlfSource gives every newline as a carriage return and a newline, whatever the pieces" {
    for ([_][]const []const u8{
        &.{"a\nb\n"},
        &.{ "a", "\n", "b", "\n" },
        &.{ "\n\n", "x" },
        &.{ "", "a\nb", "", "\nc" },
    }) |list| {
        const out = try collect(list);
        defer testing.allocator.free(out);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(testing.allocator);
        for (list) |piece| for (piece) |c| {
            if (c == '\n') try want.append(testing.allocator, '\r');
            try want.append(testing.allocator, c);
        };
        try testing.expectEqualStrings(want.items, out);
    }
    const none = try collect(&.{});
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);
}
