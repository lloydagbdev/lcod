//! A MessagePack answer of the listener as JSON text, for an agent to read. The listener's answers are plain data (maps, arrays, strings, numbers, bools, nil), so this walks
//! the bytes and writes the JSON as it goes, with no tree in between. One key at the top may be taken out as raw text (`read_buffer`'s `text`), so a file's contents reach the
//! agent as the file and not as a string full of escapes.
const std = @import("std");
const protocol = @import("protocol");

const mp = protocol.msgpack;

/// The deepest nesting converted: the listener's answers are three or four levels deep, and a bound keeps a hostile one from using the stack.
pub const max_depth: usize = 32;

pub const Error = error{ BadAnswer, TooDeep } || std.mem.Allocator.Error || std.Io.Writer.Error;

pub const Converted = struct {
    /// The JSON text, owned by the caller.
    json: []u8,
    /// The value of the top-level key `raw_key` named, owned by the caller, when there was one (and it was a string): it is not in `json`.
    text: ?[]u8,

    pub fn deinit(c: Converted, gpa: std.mem.Allocator) void {
        gpa.free(c.json);
        if (c.text) |t| gpa.free(t);
    }
};

pub fn convert(gpa: std.mem.Allocator, payload: []const u8, raw_key: ?[]const u8) Error!Converted {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    var cur = mp.Cursor.init(payload);
    var text: ?[]u8 = null;
    errdefer if (text) |t| gpa.free(t);
    try walk(gpa, &s, &cur, raw_key, &text, 0);
    if (cur.remaining() != 0) return error.BadAnswer;
    return .{ .json = try aw.toOwnedSlice(), .text = text };
}

fn walk(gpa: std.mem.Allocator, s: *std.json.Stringify, cur: *mp.Cursor, raw_key: ?[]const u8, text: *?[]u8, depth: usize) Error!void {
    if (depth > max_depth) return error.TooDeep;
    const tag = cur.peek() catch return error.BadAnswer;
    switch (tag) {
        .nil => {
            cur.readNil() catch return error.BadAnswer;
            try s.write(null);
        },
        .boolean => try s.write(cur.readBool() catch return error.BadAnswer),
        .int, .uint => {
            if (cur.readInt()) |v| {
                try s.write(v);
            } else |_| {
                // a number past what a signed 64 bits holds: the listener sends none, but a number is not worth refusing the answer for
                try s.write(cur.readUint() catch return error.BadAnswer);
            }
        },
        .float => try s.write(cur.readFloat() catch return error.BadAnswer),
        .str => try s.write(cur.readStr() catch return error.BadAnswer),
        .array => {
            const n = cur.readArrayLen() catch return error.BadAnswer;
            try s.beginArray();
            for (0..n) |_| try walk(gpa, s, cur, raw_key, text, depth + 1);
            try s.endArray();
        },
        .map => {
            const n = cur.readMapLen() catch return error.BadAnswer;
            try s.beginObject();
            for (0..n) |_| {
                const key = cur.readStr() catch return error.BadAnswer;
                if (depth == 0 and raw_key != null and std.mem.eql(u8, key, raw_key.?)) {
                    if ((cur.peek() catch return error.BadAnswer) == .str) {
                        text.* = try gpa.dupe(u8, cur.readStr() catch return error.BadAnswer);
                        continue;
                    }
                }
                try s.objectField(key);
                try walk(gpa, s, cur, raw_key, text, depth + 1);
            }
            try s.endObject();
        },
        .bin, .ext => {
            cur.skip() catch return error.BadAnswer;
            try s.write(null);
        },
    }
}

// ---- reading what a buffers answer says, to find a buffer by its path ----

/// What `findBuffer` found.
pub const Found = struct { id: u64 };

/// The id of the buffer whose path is `want` (a path as the listener told it, or one with a leading `./`), or, when `want` is null, of the buffer the user is in. Also writes
/// the paths of every buffer into `listing`, comma separated, for an error message that says what is open.
pub fn findBuffer(gpa: std.mem.Allocator, buffers: []const u8, want: ?[]const u8, listing: *std.ArrayList(u8)) Error!?Found {
    var cur = mp.Cursor.init(buffers);
    const n = cur.readMapLen() catch return error.BadAnswer;
    var found: ?Found = null;
    for (0..n) |_| {
        const key = cur.readStr() catch return error.BadAnswer;
        if (!std.mem.eql(u8, key, "buffers")) {
            cur.skip() catch return error.BadAnswer;
            continue;
        }
        const count = cur.readArrayLen() catch return error.BadAnswer;
        for (0..count) |_| {
            const fields = cur.readMapLen() catch return error.BadAnswer;
            var id: ?u64 = null;
            var path: ?[]const u8 = null;
            var current = false;
            for (0..fields) |_| {
                const k = cur.readStr() catch return error.BadAnswer;
                if (std.mem.eql(u8, k, "id")) {
                    id = cur.readUint() catch return error.BadAnswer;
                } else if (std.mem.eql(u8, k, "path")) {
                    if ((cur.peek() catch return error.BadAnswer) == .str) path = cur.readStr() catch return error.BadAnswer else cur.skip() catch return error.BadAnswer;
                } else if (std.mem.eql(u8, k, "current")) {
                    current = cur.readBool() catch return error.BadAnswer;
                } else cur.skip() catch return error.BadAnswer;
            }
            const shown = path orelse "(untitled)";
            if (listing.items.len > 0) try listing.appendSlice(gpa, ", ");
            try listing.appendSlice(gpa, shown);
            if (found != null or id == null) continue;
            if (want) |w| {
                const wanted = if (std.mem.startsWith(u8, w, "./")) w[2..] else w;
                if (path != null and std.mem.eql(u8, path.?, wanted)) found = .{ .id = id.? };
            } else if (current) found = .{ .id = id.? };
        }
    }
    return found;
}

// ---- tests ----

const testing = std.testing;

test "an answer becomes JSON: maps, arrays, strings, numbers, bools and nil" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try w.map(5);
    try w.str("n");
    try w.uint(42);
    try w.str("neg");
    try w.int(-7);
    try w.str("ok");
    try w.boolean(true);
    try w.str("none");
    try w.nil();
    try w.str("list");
    try w.array(2);
    try w.str("a\"b\n");
    try w.map(1);
    try w.str("k");
    try w.uint(1);
    const c = try convert(testing.allocator, w.bytes(), null);
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"n\":42,\"neg\":-7,\"ok\":true,\"none\":null,\"list\":[\"a\\\"b\\n\",{\"k\":1}]}", c.json);
    try testing.expect(c.text == null);
    // and what comes out is JSON
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, c.json, .{});
    parsed.deinit();
}

test "a top-level string key can be taken out as raw text, and only at the top" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try w.map(3);
    try w.str("version");
    try w.uint(3);
    try w.str("text");
    try w.str("line one\nline \"two\"\n");
    try w.str("inner");
    try w.map(1);
    try w.str("text"); // not the top: stays
    try w.str("kept");
    const c = try convert(testing.allocator, w.bytes(), "text");
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"version\":3,\"inner\":{\"text\":\"kept\"}}", c.json);
    try testing.expectEqualStrings("line one\nline \"two\"\n", c.text.?);
}

test "an answer that is damaged, trails bytes, or nests too deep is an error, not a panic" {
    try testing.expectError(error.BadAnswer, convert(testing.allocator, "\x82\xa1k", null));
    try testing.expectError(error.BadAnswer, convert(testing.allocator, "\x01\x02", null));
    try testing.expectError(error.BadAnswer, convert(testing.allocator, "", null));
    var deep: [64]u8 = undefined;
    @memset(&deep, 0x91); // an array of one element, 64 times
    try testing.expectError(error.TooDeep, convert(testing.allocator, &deep, null));
    var prng = std.Random.DefaultPrng.init(0x3c9);
    const rand = prng.random();
    var buf: [48]u8 = undefined;
    for (0..2000) |_| {
        const n = rand.uintLessThan(usize, buf.len + 1);
        rand.bytes(buf[0..n]);
        if (convert(testing.allocator, buf[0..n], "text")) |c| c.deinit(testing.allocator) else |_| {}
    }
}

test "findBuffer finds a buffer by its path, or the one the user is in, and lists what is open" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try w.map(2);
    try w.str("buffers");
    try w.array(3);
    const rows = [_]struct { id: u64, path: ?[]const u8, current: bool }{
        .{ .id = 4, .path = "a.txt", .current = false },
        .{ .id = 9, .path = "src/b.zig", .current = true },
        .{ .id = 11, .path = null, .current = false },
    };
    for (rows) |r| {
        try w.map(3);
        try w.str("id");
        try w.uint(r.id);
        try w.str("path");
        if (r.path) |p| try w.str(p) else try w.nil();
        try w.str("current");
        try w.boolean(r.current);
    }
    try w.str("truncated");
    try w.boolean(false);

    var listing: std.ArrayList(u8) = .empty;
    defer listing.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 4), (try findBuffer(testing.allocator, w.bytes(), "a.txt", &listing)).?.id);
    try testing.expectEqualStrings("a.txt, src/b.zig, (untitled)", listing.items);
    listing.clearRetainingCapacity();
    try testing.expectEqual(@as(u64, 9), (try findBuffer(testing.allocator, w.bytes(), "./src/b.zig", &listing)).?.id);
    listing.clearRetainingCapacity();
    try testing.expectEqual(@as(u64, 9), (try findBuffer(testing.allocator, w.bytes(), null, &listing)).?.id); // the current one
    listing.clearRetainingCapacity();
    try testing.expect((try findBuffer(testing.allocator, w.bytes(), "nope.txt", &listing)) == null);
    try testing.expectError(error.BadAnswer, findBuffer(testing.allocator, "\x82\xa7buffers", "x", &listing));
}
