//! Ported from the author's fcod.
//! rpc/frame: `Content-Length` framing, the header every JSON message of the language server and the debug adapter
//! protocols carries. Pure: bytes in, complete bodies out.
const std = @import("std");

// ------------------------------------------------------------- framing

/// `Content-Length: N\r\n\r\n` + `body`, owned.
pub fn frame(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// How a protocol cuts its messages out of a byte stream. The language server and debug adapter protocols use `content_length`; the
/// Agent Client Protocol writes one JSON message per line (`lines`: UTF-8, no new line inside a message).
pub const Mode = enum { content_length, lines };

/// `body` as it goes on the wire in `mode`, owned. A body for `lines` that holds a new line cannot be told from two messages: refused.
pub fn encode(alloc: std.mem.Allocator, mode: Mode, body: []const u8) ![]u8 {
    switch (mode) {
        .content_length => return frame(alloc, body),
        .lines => {
            if (std.mem.indexOfScalar(u8, body, '\n') != null) return error.NewLineInMessage;
            return std.fmt.allocPrint(alloc, "{s}\n", .{body});
        },
    }
}

/// Collects bytes as they arrive and hands out complete message bodies.
pub const Framer = struct {
    mode: Mode = .content_length,
    alloc: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Where the unread part of `buf` starts.
    start: usize = 0,

    pub const max_message: usize = 64 << 20;

    pub fn init(alloc: std.mem.Allocator) Framer {
        return .{ .alloc = alloc };
    }

    pub fn initMode(alloc: std.mem.Allocator, mode: Mode) Framer {
        return .{ .alloc = alloc, .mode = mode };
    }

    pub fn deinit(self: *Framer) void {
        self.buf.deinit(self.alloc);
    }

    pub fn push(self: *Framer, bytes: []const u8) !void {
        if (self.start > 0 and self.start * 2 > self.buf.items.len) {
            const rest = self.buf.items.len - self.start;
            std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[self.start..]);
            self.buf.items.len = rest;
            self.start = 0;
        }
        try self.buf.appendSlice(self.alloc, bytes);
    }

    /// The next complete body (a slice into the framer, valid until the next
    /// `push`), null when more bytes are needed, an error for a malformed header.
    pub fn next(self: *Framer) !?[]const u8 {
        if (self.mode == .lines) return nextLine(self);
        const data = self.buf.items[self.start..];
        const sep = std.mem.indexOf(u8, data, "\r\n\r\n") orelse {
            if (data.len > 8192) return error.BadHeader; // no header is this long
            return null;
        };
        var len: ?usize = null;
        var lines = std.mem.splitSequence(u8, data[0..sep], "\r\n");
        while (lines.next()) |h| {
            const colon = std.mem.indexOfScalar(u8, h, ':') orelse return error.BadHeader;
            if (std.ascii.eqlIgnoreCase(h[0..colon], "content-length")) {
                len = std.fmt.parseInt(usize, std.mem.trim(u8, h[colon + 1 ..], " "), 10) catch return error.BadHeader;
            }
        }
        const n = len orelse return error.BadHeader;
        if (n > max_message) return error.BadHeader;
        const body_at = sep + 4;
        if (data.len < body_at + n) return null;
        self.start += body_at + n;
        return data[body_at..][0..n];
    }
};

/// `lines` mode: the next non-empty line without its `\n` (and a `\r` before it). Whether a line is a good message is the session's
/// business (one that is not JSON is skipped there), so the only error is a line too long to be one.
fn nextLine(self: *Framer) !?[]const u8 {
    while (true) {
        const data = self.buf.items[self.start..];
        const nl = std.mem.indexOfScalar(u8, data, '\n') orelse {
            if (data.len > Framer.max_message) return error.BadHeader;
            return null;
        };
        self.start += nl + 1;
        const line = std.mem.trimEnd(u8, data[0..nl], "\r");
        if (line.len == 0) continue;
        return line;
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "framing: split reads, several messages in one, bad headers" {
    var f = Framer.init(testing.allocator);
    defer f.deinit();
    const a = try frame(testing.allocator, "{\"a\":1}");
    defer testing.allocator.free(a);
    const b = try frame(testing.allocator, "{\"bb\":22}");
    defer testing.allocator.free(b);
    try f.push(a[0..10]);
    try testing.expect((try f.next()) == null);
    try f.push(a[10..]);
    try f.push(b);
    try testing.expectEqualStrings("{\"a\":1}", (try f.next()).?);
    try testing.expectEqualStrings("{\"bb\":22}", (try f.next()).?);
    try testing.expect((try f.next()) == null);
    try f.push("Content-Length: nope\r\n\r\n");
    try testing.expectError(error.BadHeader, f.next());
}

test "framing: other headers are ignored and the length counts bytes" {
    var f = Framer.init(testing.allocator);
    defer f.deinit();
    try f.push("Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncontent-length: 4\r\n\r\n\xc3\xa9!?");
    try testing.expectEqualStrings("\xc3\xa9!?", (try f.next()).?);
}

test "lines: one message per line, split reads, several in one read, blank lines and a carriage return ignored" {
    var f = Framer.initMode(testing.allocator, .lines);
    defer f.deinit();
    try f.push("{\"a\":1}\n{\"bb\"");
    try testing.expectEqualStrings("{\"a\":1}", (try f.next()).?);
    try testing.expect((try f.next()) == null); // the second line is not finished
    try f.push(":22}\r\n\n\n{\"c\":3}\n");
    try testing.expectEqualStrings("{\"bb\":22}", (try f.next()).?);
    try testing.expectEqualStrings("{\"c\":3}", (try f.next()).?);
    try testing.expect((try f.next()) == null);
}

test "lines: a line that is not JSON is still a line, and a line with no end that is far too long is an error" {
    var f = Framer.initMode(testing.allocator, .lines);
    defer f.deinit();
    try f.push("not json at all\n{\"ok\":true}\n");
    try testing.expectEqualStrings("not json at all", (try f.next()).?); // the session decides what to do with it
    try testing.expectEqualStrings("{\"ok\":true}", (try f.next()).?);
    const big = try testing.allocator.alloc(u8, Framer.max_message + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try f.push(big);
    try testing.expectError(error.BadHeader, f.next());
}

test "encode: lines adds one new line and refuses a body that has its own" {
    const a = try encode(testing.allocator, .lines, "{\"x\":1}");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("{\"x\":1}\n", a);
    try testing.expectError(error.NewLineInMessage, encode(testing.allocator, .lines, "{\"x\":\n1}"));
    const b = try encode(testing.allocator, .content_length, "hi");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("Content-Length: 2\r\n\r\nhi", b);
}
