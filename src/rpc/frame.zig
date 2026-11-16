//! Ported from the author's fcod (`src/services/rpc/frame.zig`).
//! rpc/frame: `Content-Length` framing, the header every JSON message of the language server and the debug adapter
//! protocols carries. Pure: bytes in, complete bodies out.
const std = @import("std");

// ------------------------------------------------------------- framing

/// `Content-Length: N\r\n\r\n` + `body`, owned.
pub fn frame(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// Collects bytes as they arrive and hands out complete message bodies.
pub const Framer = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Where the unread part of `buf` starts.
    start: usize = 0,

    pub const max_message: usize = 64 << 20;

    pub fn init(alloc: std.mem.Allocator) Framer {
        return .{ .alloc = alloc };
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
