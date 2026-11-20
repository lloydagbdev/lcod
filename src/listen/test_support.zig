//! What the listener's tests share: a MessagePack value read into a tree, a Zig value written as MessagePack, and the frames of a connection's output read back as replies.
const std = @import("std");
const protocol = @import("protocol");

const mp = protocol.msgpack;

pub const Pair = struct { key: []const u8, value: Node };

pub const Node = union(enum) {
    nil,
    boolean: bool,
    int: i64,
    str: []const u8,
    array: []Node,
    map: []Pair,

    pub fn field(n: Node, key: []const u8) !Node {
        switch (n) {
            .map => |m| {
                for (m) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
                return error.MissingKey;
            },
            else => return error.NotAMap,
        }
    }

    pub fn has(n: Node, key: []const u8) bool {
        return if (n.field(key)) |_| true else |_| false;
    }

    pub fn num(n: Node) !i64 {
        return switch (n) {
            .int => |v| v,
            else => error.NotANumber,
        };
    }

    pub fn text(n: Node) ![]const u8 {
        return switch (n) {
            .str => |s| s,
            else => error.NotAString,
        };
    }

    pub fn list(n: Node) ![]Node {
        return switch (n) {
            .array => |a| a,
            else => error.NotAnArray,
        };
    }

    pub fn flag(n: Node) !bool {
        return switch (n) {
            .boolean => |b| b,
            else => error.NotABool,
        };
    }

    pub fn isNil(n: Node) bool {
        return n == .nil;
    }
};

pub fn decode(a: std.mem.Allocator, cur: *mp.Cursor) !Node {
    switch (try cur.peek()) {
        .nil => {
            try cur.readNil();
            return .nil;
        },
        .boolean => return .{ .boolean = try cur.readBool() },
        .int, .uint => return .{ .int = try cur.readInt() },
        .str => return .{ .str = try cur.readStr() },
        .array => {
            const n = try cur.readArrayLen();
            const items = try a.alloc(Node, n);
            for (items) |*it| it.* = try decode(a, cur);
            return .{ .array = items };
        },
        .map => {
            const n = try cur.readMapLen();
            const pairs = try a.alloc(Pair, n);
            for (pairs) |*p| p.* = .{ .key = try cur.readStr(), .value = try decode(a, cur) };
            return .{ .map = pairs };
        },
        else => return error.Unsupported,
    }
}

/// Writes a Zig value as MessagePack: a struct is a map, a string a `str`, an integer or enum a number, null nil.
pub fn pack(w: *mp.Writer, v: anytype) !void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .int, .comptime_int => try w.uint(@intCast(v)),
        .@"enum" => try w.uint(@backingInt(v)),
        .bool => try w.boolean(v),
        .null => try w.nil(),
        .optional => if (v) |x| try pack(w, x) else try w.nil(),
        .pointer => try w.str(v),
        .@"struct" => {
            const names = @typeInfo(T).@"struct".field_names;
            try w.map(names.len);
            inline for (names) |name| {
                try w.str(name);
                try pack(w, @field(v, name));
            }
        },
        else => @compileError("cannot pack " ++ @typeName(T)),
    }
}

/// One reply read from the bytes a `Connection` wrote.
pub const Parsed = struct {
    id: protocol.Id,
    kind: enum { hello, ext, err, other },
    /// `err` only.
    code: protocol.ErrorCode = .failed,
    text: []const u8 = "",
    /// `ext` only: the op's answer, the MessagePack value as it came (a copy in the arena).
    payload: []const u8 = "",
    /// `hello` only: the codec the service named, and whether it said it can show a grid (it must not).
    codec: protocol.Codec = .msgpack,
};

/// Every frame in `bytes` as a reply. Anything that is not a reply (an event) is skipped; a frame that does not read is an error.
pub fn parseReplies(a: std.mem.Allocator, bytes: []const u8) ![]Parsed {
    var out: std.ArrayList(Parsed) = .empty;
    var rest = bytes;
    while (rest.len > 0) {
        switch (protocol.codec.next(rest)) {
            .frame => |f| {
                const msg = try protocol.codec.decode(.msgpack, f.body, a);
                switch (msg) {
                    .reply => |r| switch (r.result) {
                        .ok => |ok| switch (ok) {
                            .hello => |h| try out.append(a, .{ .id = r.id, .kind = .hello, .codec = h.codec }),
                            .ext => |e| try out.append(a, .{ .id = r.id, .kind = .ext, .payload = try a.dupe(u8, e.payload) }),
                            else => try out.append(a, .{ .id = r.id, .kind = .other }),
                        },
                        .err => |e| try out.append(a, .{ .id = r.id, .kind = .err, .code = e.code, .text = try a.dupe(u8, e.text) }),
                    },
                    else => {},
                }
                rest = rest[f.used..];
            },
            .need_more => return error.TruncatedFrame,
            .too_large => return error.FrameTooLarge,
        }
    }
    return out.toOwnedSlice(a);
}

/// A request framed for the wire: `hello`, or an `ext` op with `args` packed as its payload.
pub fn requestBytes(w: *mp.Writer, id: protocol.Id, op: ?[]const u8, args: anytype) !void {
    if (op) |name| {
        var payload: mp.Writer = .{ .gpa = w.gpa };
        defer payload.deinit();
        try pack(&payload, args);
        try protocol.codec.encode(.msgpack, w, .{ .request = .{ .id = id, .body = .{ .ext = .{ .op = name, .payload = payload.bytes() } } } });
    } else {
        try protocol.codec.encode(.msgpack, w, .{ .request = .{ .id = id, .body = .{ .hello = .{ .client = "test" } } } });
    }
}
