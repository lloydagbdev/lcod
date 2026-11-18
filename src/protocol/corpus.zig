//! The conformance corpus as text another language can read. `conformance.zig` holds the conversations as typed Zig
//! values; this turns each one into JSON, one step per line, so a port does not have to read Zig to know what to test:
//!
//!     {"from":"host","channel":0,"msgpack":"<hex of the whole frame>","wire":"<hex>","json":<the message>}
//!
//! - `from` is who sent it (`host` or `tool`); `channel` is the frame's channel.
//! - `msgpack` and `wire` are the whole frame (the 8-byte header and the body) as the Zig implementation writes it,
//!   in hex. A port must read them into the same message; writing them byte for byte is the stronger test, and the
//!   one to aim for with `msgpack`, whose key order is fixed.
//! - `json` is the `msgpack` body decoded as a generic value: maps stay maps, a string stays a string, and a `bin`
//!   becomes `{"$bin":"<hex>"}`. This is the schema in action: the keys and shapes the protocol uses.
//! - `"stale":true` on a step means the picture in it is a patch against a frame the host does not hold, and the host
//!   must refuse it and keep its screen as it was.
//! - `{"screen":{"surface":0,"rows":[...]}}` is not a message: it says what the host's copy of the surface must show
//!   at that point, the text of each row with its runs joined, after the pictures before it were applied.
//!
//! The files are made by `zig build corpus` (into `conformance/`) and checked by `zig build check-corpus`, so they
//! cannot drift from the code.
const std = @import("std");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const codec = @import("codec.zig");
const conformance = @import("conformance.zig");

const Out = std.ArrayList(u8);

fn put(out: *Out, gpa: std.mem.Allocator, s: []const u8) !void {
    try out.appendSlice(gpa, s);
}

fn putFmt(out: *Out, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var buf: [64]u8 = undefined;
    try put(out, gpa, try std.fmt.bufPrint(&buf, fmt, args));
}

fn putHex(out: *Out, gpa: std.mem.Allocator, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    try out.ensureUnusedCapacity(gpa, bytes.len * 2);
    for (bytes) |b| {
        out.appendAssumeCapacity(digits[b >> 4]);
        out.appendAssumeCapacity(digits[b & 15]);
    }
}

fn putString(out: *Out, gpa: std.mem.Allocator, s: []const u8) !void {
    try put(out, gpa, "\"");
    for (s) |c| switch (c) {
        '"' => try put(out, gpa, "\\\""),
        '\\' => try put(out, gpa, "\\\\"),
        '\n' => try put(out, gpa, "\\n"),
        '\r' => try put(out, gpa, "\\r"),
        '\t' => try put(out, gpa, "\\t"),
        0...8, 11, 12, 14...31 => try putFmt(out, gpa, "\\u{x:0>4}", .{c}),
        else => try out.append(gpa, c),
    };
    try put(out, gpa, "\"");
}

/// Writes the value at the cursor as JSON.
fn putValue(out: *Out, gpa: std.mem.Allocator, c: *mp.Cursor) !void {
    switch (try c.peek()) {
        .nil => {
            try c.readNil();
            try put(out, gpa, "null");
        },
        .boolean => try put(out, gpa, if (try c.readBool()) "true" else "false"),
        .int => try putFmt(out, gpa, "{d}", .{try c.readInt()}),
        .uint => try putFmt(out, gpa, "{d}", .{try c.readUint()}),
        .float => try putFmt(out, gpa, "{d}", .{try c.readFloat()}),
        .str => try putString(out, gpa, try c.readStr()),
        .bin => {
            try put(out, gpa, "{\"$bin\":\"");
            try putHex(out, gpa, try c.readBin());
            try put(out, gpa, "\"}");
        },
        .array => {
            const n = try c.readArrayLen();
            try put(out, gpa, "[");
            for (0..n) |i| {
                if (i != 0) try put(out, gpa, ",");
                try putValue(out, gpa, c);
            }
            try put(out, gpa, "]");
        },
        .map => {
            const n = try c.readMapLen();
            try put(out, gpa, "{");
            for (0..n) |i| {
                if (i != 0) try put(out, gpa, ",");
                // The protocol's maps have string keys; anything else would not be JSON.
                try putString(out, gpa, try c.readStr());
                try put(out, gpa, ":");
                try putValue(out, gpa, c);
            }
            try put(out, gpa, "}");
        },
        .ext => return error.Unrepresentable,
    }
}

/// One message step: who, which channel, both encodings and the decoded map.
fn putMessage(
    out: *Out,
    gpa: std.mem.Allocator,
    from: []const u8,
    channel: message.Channel,
    m: message.Message,
    stale: bool,
) !void {
    var w: mp.Writer = .{ .gpa = gpa };
    defer w.deinit();
    try codec.encodeOn(.msgpack, &w, channel, m);
    const mpk = w.bytes();
    const body = mpk[codec.header_len..];

    var ww: mp.Writer = .{ .gpa = gpa };
    defer ww.deinit();
    try codec.encodeOn(.wire, &ww, channel, m);

    try put(out, gpa, "{\"from\":\"");
    try put(out, gpa, from);
    try putFmt(out, gpa, "\",\"channel\":{d},", .{channel});
    if (stale) try put(out, gpa, "\"stale\":true,");
    try put(out, gpa, "\"msgpack\":\"");
    try putHex(out, gpa, mpk);
    try put(out, gpa, "\",\"wire\":\"");
    try putHex(out, gpa, ww.bytes());
    try put(out, gpa, "\",\"json\":");
    var c = mp.Cursor.init(body);
    try putValue(out, gpa, &c);
    try put(out, gpa, "}");
}

/// Renders one conversation as the text of its corpus file.
pub fn render(gpa: std.mem.Allocator, name: []const u8, steps: []const conformance.Step) !Out {
    var out: Out = .empty;
    errdefer out.deinit(gpa);
    try put(&out, gpa, "{\"conversation\":");
    try putString(&out, gpa, name);
    try put(&out, gpa, ",\"steps\":[\n");
    for (steps, 0..) |step, i| {
        try put(&out, gpa, "  ");
        switch (step) {
            .host => |m| try putMessage(&out, gpa, "host", 0, m, false),
            .tool => |m| try putMessage(&out, gpa, "tool", 0, m, false),
            .tool_stale => |m| try putMessage(&out, gpa, "tool", 0, m, true),
            .host_on => |x| try putMessage(&out, gpa, "host", x.channel, x.msg, false),
            .tool_on => |x| try putMessage(&out, gpa, "tool", x.channel, x.msg, false),
            .screen => |s| {
                try putFmt(&out, gpa, "{{\"screen\":{{\"surface\":{d},\"rows\":[", .{s.surface});
                for (s.rows, 0..) |row, j| {
                    if (j != 0) try put(&out, gpa, ",");
                    try putString(&out, gpa, row);
                }
                try put(&out, gpa, "]}}");
            },
        }
        try put(&out, gpa, if (i + 1 == steps.len) "\n" else ",\n");
    }
    try put(&out, gpa, "]}\n");
    return out;
}

/// The names of the conversations, in the order of `conformance.conversations`.
pub const names = [_][]const u8{ "echo", "game", "surfaces", "service", "watcher", "controls", "wide" };

/// Renders conversation `i` of `conformance.conversations`.
pub fn renderIndex(gpa: std.mem.Allocator, i: usize) !Out {
    inline for (conformance.conversations, 0..) |convo, k| {
        if (k == i) return render(gpa, names[k], &convo);
    }
    return error.NoSuchConversation;
}

test "every conversation renders, and the pictures in it are in the text" {
    for (0..names.len) |i| {
        var out = try renderIndex(std.testing.allocator, i);
        defer out.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "\"msgpack\":\"") != null);
    }
    var echo = try renderIndex(std.testing.allocator, 0);
    defer echo.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, echo.items, "\"stale\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, echo.items, "{\"screen\":{\"surface\":0,\"rows\":[\"echo\",\"> hi\"]}}") != null);
}

test "rendering is the same twice" {
    var a = try renderIndex(std.testing.allocator, 1);
    defer a.deinit(std.testing.allocator);
    var b = try renderIndex(std.testing.allocator, 1);
    defer b.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(a.items, b.items);
}
