//! Ported from the author's fcod (`src/services/lsp/proto.zig`).
//! The wire format of the Language Server Protocol, pure: UTF-16 columns, `file://` URIs, the JSON navigation the
//! client needs, and the JSON-RPC message builders. Framing and the JSON helpers come from `rpc` (shared with the debugger).
const std = @import("std");
const frame_mod = @import("frame.zig");

pub const frame = frame_mod.frame;
pub const Framer = frame_mod.Framer;

// ----------------------------------------------------------------- JSON

pub const Value = std.json.Value;

/// An empty JSON object (a bare `.{}` prints as an empty array).
pub const Empty = struct {};
pub const empty: Empty = .{};

/// `v.object.get(key)` that tolerates a non-object.
pub fn get(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(key);
}

pub fn getString(v: Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string) x.string else null;
}

pub fn getInt(v: Value, key: []const u8) ?i64 {
    const x = get(v, key) orelse return null;
    return if (x == .integer) x.integer else null;
}

// -------------------------------------------------------------- columns

/// LSP columns count UTF-16 code units; the editor's are byte offsets.
pub fn utf16Col(line: []const u8, off: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    const end = @min(off, line.len);
    while (i < end) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return n;
}

/// The byte offset of UTF-16 column `col` in `line` (the end of the line when past it).
pub fn byteOff(line: []const u8, col: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < col) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i = @min(line.len, i + len);
    }
    return i;
}

// ----------------------------------------------------------------- URIs

fn unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~/:", c) != null;
}

/// `file:///abs/path` for an absolute path (percent-encoded), owned.
pub fn pathToUri(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "file://");
    if (path.len == 0 or path[0] != '/') try out.append(alloc, '/'); // a Windows drive path
    for (path) |raw| {
        // A Windows path's separators are `/` in a URI (elsewhere a backslash is a file-name character).
        const c = if (raw == '\\' and @import("builtin").os.tag == .windows) '/' else raw;
        if (unreserved(c)) {
            try out.append(alloc, c);
        } else try out.print(alloc, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(alloc);
}

/// The path in a `file://` URI, owned; null for other schemes.
pub fn uriToPath(alloc: std.mem.Allocator, uri: []const u8) !?[]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    const rest = uri[prefix.len..];
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 ..][0..2], 16)) |b| {
                try out.append(alloc, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(alloc, rest[i]);
    }
    if (@import("builtin").os.tag == .windows) {
        // `/c:/dir/a.zig` is the path `C:\dir\a.zig`: no slash before the drive,
        // an upper-case letter (zls sends it lower-case), backslashes.
        var p = out.items;
        if (p.len >= 3 and p[0] == '/' and std.ascii.isAlphabetic(p[1]) and p[2] == ':') {
            std.mem.copyForwards(u8, p[0 .. p.len - 1], p[1..]);
            out.shrinkRetainingCapacity(p.len - 1);
            p = out.items;
            p[0] = std.ascii.toUpper(p[0]);
        }
        std.mem.replaceScalar(u8, p, '/', '\\');
    }
    return try out.toOwnedSlice(alloc);
}

/// Whether two URIs name the same file. Servers do not always echo the URI
/// we sent: zls canonicalises a Windows drive letter (`file:///C:/...` we
/// sent comes back as `file:///c:/...`). Compare the decoded paths, and on
/// Windows treat the drive letter and separators as case-insensitive, so a
/// diagnostic matches its buffer. Elsewhere this is a plain byte compare.
pub fn sameUri(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (std.mem.startsWith(u8, a, "file://") != std.mem.startsWith(u8, b, "file://")) return false;
    if (!std.mem.startsWith(u8, a, "file://")) return false;
    const pa = a["file://".len..];
    const pb = b["file://".len..];
    if (pa.len != pb.len) return false;
    const windows = @import("builtin").os.tag == .windows;
    for (pa, pb, 0..) |ca, cb, i| {
        if (ca == cb) continue;
        if (windows) {
            // Separators are interchangeable, and the drive/UNC part (before
            // the first separator after the leading slashes) is case-insensitive.
            if ((ca == '/' or ca == '\\') and (cb == '/' or cb == '\\')) continue;
            if (i < 4 and std.ascii.toLower(ca) == std.ascii.toLower(cb)) continue;
        }
        return false;
    }
    return true;
}

/// JSON writer can print), owned. `id` null makes a notification.
pub fn message(alloc: std.mem.Allocator, id: ?i64, method: []const u8, params: anytype) ![]u8 {
    if (id) |i| return std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = i, .method = method, .params = params }, .{});
    return std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .method = method, .params = params }, .{});
}

/// The answer to a request the server made (`null` result: we have nothing to give).
pub fn emptyResponse(alloc: std.mem.Allocator, id: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = id, .result = null }, .{});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "UTF-16 columns: ascii, accents, astral characters" {
    const l = "a\u{e9}\u{1F600}b";
    try testing.expectEqual(@as(usize, 0), utf16Col(l, 0));
    try testing.expectEqual(@as(usize, 2), utf16Col(l, 3)); // after é
    try testing.expectEqual(@as(usize, 4), utf16Col(l, 7)); // after the emoji (2 units)
    try testing.expectEqual(@as(usize, 7), byteOff(l, 4));
    try testing.expectEqual(@as(usize, l.len), byteOff(l, 99));
    try testing.expectEqual(@as(usize, 3), byteOff(l, 2));
}

test "URIs round-trip, with spaces and non-ASCII" {
    const u = try pathToUri(testing.allocator, "/home/me/my proj/é.zig");
    defer testing.allocator.free(u);
    try testing.expectEqualStrings("file:///home/me/my%20proj/%C3%A9.zig", u);
    const p = (try uriToPath(testing.allocator, u)).?;
    defer testing.allocator.free(p);
    // (a Windows path comes back with backslashes)
    const want = try testing.allocator.dupe(u8, "/home/me/my proj/é.zig");
    defer testing.allocator.free(want);
    if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, want, '/', '\\');
    try testing.expectEqualStrings(want, p);
    try testing.expect((try uriToPath(testing.allocator, "https://x")) == null);
}

test "a Windows drive URI becomes a drive path" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const p = (try uriToPath(testing.allocator, "file:///c:/Users/me/a%20b.zig")).?;
    defer testing.allocator.free(p);
    try testing.expectEqualStrings("C:\\Users\\me\\a b.zig", p);
}

test "sameUri: servers may re-case a Windows drive letter" {
    try testing.expect(sameUri("file:///C:/a/b.zig", "file:///C:/a/b.zig"));
    if (@import("builtin").os.tag == .windows) {
        // The case tolerance is Windows-only (the drive letter is not part of
        // the path there the way a POSIX case distinction is).
        try testing.expect(sameUri("file:///C:/a/b.zig", "file:///c:/a/b.zig"));
    } else {
        try testing.expect(!sameUri("file:///C:/a/b.zig", "file:///c:/a/b.zig"));
    }
    try testing.expect(!sameUri("file:///C:/a/b.zig", "file:///c:/a/c.zig"));
    try testing.expect(!sameUri("file:///C:/a/b.zig", "https://x/C:/a/b.zig"));
}

test "messages are JSON-RPC with or without an id" {
    const r = try message(testing.allocator, 3, "textDocument/hover", .{ .textDocument = .{ .uri = "file:///a" }, .position = .{ .line = 1, .character = 2 } });
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/hover\",\"params\":{\"textDocument\":{\"uri\":\"file:///a\"},\"position\":{\"line\":1,\"character\":2}}}", r);
    const n = try message(testing.allocator, null, "initialized", empty);
    defer testing.allocator.free(n);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}", n);
}
