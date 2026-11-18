//! Taken from the reference branch (`dev-experimental`, `src/protocol/msgpack.zig`), which took it from
//! fake-fugon `src/msgpack.zig` at 89339d1 (itself ported from nuk `src/tool/msgpack.zig` at a15beae), with
//! one fix: `lenOf` took 0 for "no 1-byte form", so the byte 0x00 (a fixint) was read as an array or map
//! header. Reworked here: the `Writer` is bounded (`limit`, `error.TooLarge`).
//!
//! msgpack: MessagePack, the encoding the typed protocol speaks when a peer cannot use `wire`, and the
//! library adapters are written with (a foreign program that speaks msgpack-rpc, `nvim --embed`, is read and
//! written with this). Std only. Encoding appends to a buffer in the smallest form; decoding is a cursor over
//! bytes that are already there (nothing is allocated, strings and binaries borrow from the buffer).
//! `messageLen` says whether a buffer begins with one whole value, so a pipe can be framed without a length
//! prefix. A decoder must never trust what the bytes claim: a declared length is checked against what is
//! there before anything is read, nesting is capped, and a value that does not fit is an error, not a wrap.
const std = @import("std");

/// The most bytes a `Writer` holds unless told another limit: the protocol's frame cap.
pub const max_message: usize = 16 * 1024 * 1024;

/// How deep arrays and maps may nest (a hostile `[[[[...` must not overflow the stack of whoever skips it).
pub const max_depth: u32 = 32;

/// The kind of value a MessagePack header byte introduces.
pub const Tag = enum { nil, boolean, int, uint, float, str, bin, array, map, ext };

/// What decoding can fail with: not all there (`NeedMore`), not MessagePack (`Bad`), the wrong type (`Type`),
/// or out of memory.
pub const Error = error{
    /// The bytes end in the middle of a value: wait for more.
    NeedMore,
    /// Not MessagePack (the byte 0xc1, a nesting too deep).
    Bad,
    /// A value of another type than asked for, or one that does not fit the type asked for.
    Type,
    OutOfMemory,
};

// ---- encoding ---------------------------------------------------------------------------------------------

/// What writing can fail with: no memory, or past the `Writer`'s `limit`.
pub const WriteError = error{ OutOfMemory, TooLarge };

/// An encoder: appends the smallest MessagePack form to `buf`, which it owns and the caller reads with
/// `bytes`. It never holds more than `limit` bytes: a write that would go past it fails with `TooLarge` and
/// leaves the buffer as it was before that write.
pub const Writer = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    limit: usize = max_message,

    /// Frees the encoded buffer.
    pub fn deinit(self: *Writer) void {
        self.buf.deinit(self.gpa);
    }

    /// The encoded bytes so far; valid until the next write or `deinit`.
    pub fn bytes(self: *const Writer) []const u8 {
        return self.buf.items;
    }

    /// Empties the buffer but keeps its capacity for the next message.
    pub fn clear(self: *Writer) void {
        self.buf.clearRetainingCapacity();
    }

    fn put(self: *Writer, bytes_: []const u8) WriteError!void {
        if (bytes_.len > self.limit - @min(self.limit, self.buf.items.len)) return error.TooLarge;
        try self.buf.appendSlice(self.gpa, bytes_);
    }

    /// Appends raw bytes, as they are (for the codecs that are not MessagePack and write into the same
    /// buffer). Past `limit` it is `TooLarge`; unlike the MessagePack writes it does not undo itself, so a
    /// caller that writes several pieces takes `bytes().len` first and `shrink`s back to it on an error.
    pub fn append(self: *Writer, bytes_: []const u8) WriteError!void {
        try self.put(bytes_);
    }

    /// Appends `n` zero bytes and returns them to be filled in place (a header whose fields are known last, a
    /// column written by a loop). The slice is valid until the next write.
    pub fn extend(self: *Writer, n: usize) WriteError![]u8 {
        if (n > self.limit - @min(self.limit, self.buf.items.len)) return error.TooLarge;
        const at = self.buf.items.len;
        try self.buf.appendNTimes(self.gpa, 0, n);
        return self.buf.items[at..][0..n];
    }

    /// What was written from byte `from` on, to be changed in place (a header filled in once its fields are
    /// known). Valid until the next write.
    pub fn tail(self: *Writer, from: usize) []u8 {
        return self.buf.items[from..];
    }

    /// Drops what was written after the first `len` bytes (to undo a partial message).
    pub fn shrink(self: *Writer, len: usize) void {
        self.buf.shrinkRetainingCapacity(len);
    }

    fn byte(self: *Writer, b: u8) WriteError!void {
        try self.put(&.{b});
    }

    fn be(self: *Writer, comptime T: type, v: T) WriteError!void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .big);
        try self.put(&tmp);
    }

    /// Writes the nil value (0xc0).
    pub fn nil(self: *Writer) WriteError!void {
        try self.byte(0xc0);
    }

    /// Writes a bool.
    pub fn boolean(self: *Writer, v: bool) WriteError!void {
        try self.byte(if (v) 0xc3 else 0xc2);
    }

    /// Writes a non-negative integer in the smallest form.
    pub fn uint(self: *Writer, v: u64) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        if (v < 128) return self.byte(@intCast(v));
        if (v <= std.math.maxInt(u8)) {
            try self.byte(0xcc);
            return self.byte(@intCast(v));
        }
        if (v <= std.math.maxInt(u16)) {
            try self.byte(0xcd);
            return self.be(u16, @intCast(v));
        }
        if (v <= std.math.maxInt(u32)) {
            try self.byte(0xce);
            return self.be(u32, @intCast(v));
        }
        try self.byte(0xcf);
        try self.be(u64, v);
    }

    /// Writes a signed integer in the smallest form; a non-negative value uses the unsigned forms.
    pub fn int(self: *Writer, v: i64) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        if (v >= 0) return self.uint(@intCast(v));
        if (v >= -32) return self.byte(@bitCast(@as(i8, @intCast(v))));
        if (v >= std.math.minInt(i8)) {
            try self.byte(0xd0);
            return self.byte(@bitCast(@as(i8, @intCast(v))));
        }
        if (v >= std.math.minInt(i16)) {
            try self.byte(0xd1);
            return self.be(i16, @intCast(v));
        }
        if (v >= std.math.minInt(i32)) {
            try self.byte(0xd2);
            return self.be(i32, @intCast(v));
        }
        try self.byte(0xd3);
        try self.be(i64, v);
    }

    /// Writes a float as 64-bit (0xcb).
    pub fn float(self: *Writer, v: f64) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        try self.byte(0xcb);
        try self.be(u64, @bitCast(v));
    }

    /// Writes a UTF-8 string, borrowing its bytes; the bytes are not checked for UTF-8.
    pub fn str(self: *Writer, s: []const u8) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        const n = s.len;
        if (n < 32) {
            try self.byte(0xa0 | @as(u8, @intCast(n)));
        } else if (n <= std.math.maxInt(u8)) {
            try self.byte(0xd9);
            try self.byte(@intCast(n));
        } else if (n <= std.math.maxInt(u16)) {
            try self.byte(0xda);
            try self.be(u16, @intCast(n));
        } else {
            try self.byte(0xdb);
            try self.be(u32, std.math.cast(u32, n) orelse return error.TooLarge);
        }
        try self.put(s);
    }

    /// Writes a byte string that is not text, borrowing its bytes.
    pub fn bin(self: *Writer, s: []const u8) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        const n = s.len;
        if (n <= std.math.maxInt(u8)) {
            try self.byte(0xc4);
            try self.byte(@intCast(n));
        } else if (n <= std.math.maxInt(u16)) {
            try self.byte(0xc5);
            try self.be(u16, @intCast(n));
        } else {
            try self.byte(0xc6);
            try self.be(u32, std.math.cast(u32, n) orelse return error.TooLarge);
        }
        try self.put(s);
    }

    /// The header of an array of `n` values: write the `n` values next.
    pub fn array(self: *Writer, n: usize) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        if (n < 16) return self.byte(0x90 | @as(u8, @intCast(n)));
        if (n <= std.math.maxInt(u16)) {
            try self.byte(0xdc);
            return self.be(u16, @intCast(n));
        }
        try self.byte(0xdd);
        try self.be(u32, std.math.cast(u32, n) orelse return error.TooLarge);
    }

    /// The header of a map of `n` pairs: write the keys and values next, alternating.
    pub fn map(self: *Writer, n: usize) WriteError!void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start); // a failed write leaves nothing of itself
        if (n < 16) return self.byte(0x80 | @as(u8, @intCast(n)));
        if (n <= std.math.maxInt(u16)) {
            try self.byte(0xde);
            return self.be(u16, @intCast(n));
        }
        try self.byte(0xdf);
        try self.be(u32, std.math.cast(u32, n) orelse return error.TooLarge);
    }
};

// ---- decoding ---------------------------------------------------------------------------------------------

/// A decoder: a position in bytes that are already there. Every read borrows from the buffer and none
/// allocates.
pub const Cursor = struct {
    buf: []const u8,
    pos: usize = 0,

    /// A cursor at the start of `buf`.
    pub fn init(buf: []const u8) Cursor {
        return .{ .buf = buf };
    }

    /// How many bytes are left after the cursor.
    pub fn remaining(self: *const Cursor) usize {
        return self.buf.len - self.pos;
    }

    fn need(self: *const Cursor, n: usize) Error!void {
        if (self.remaining() < n) return error.NeedMore;
    }

    fn u8At(self: *const Cursor) Error!u8 {
        try self.need(1);
        return self.buf[self.pos];
    }

    fn take(self: *Cursor, comptime T: type) Error!T {
        try self.need(@sizeOf(T));
        const v = std.mem.readInt(T, self.buf[self.pos..][0..@sizeOf(T)], .big);
        self.pos += @sizeOf(T);
        return v;
    }

    /// What kind of value is next (not consumed).
    pub fn peek(self: *const Cursor) Error!Tag {
        const b = try self.u8At();
        return switch (b) {
            0x00...0x7f => .uint,
            0x80...0x8f => .map,
            0x90...0x9f => .array,
            0xa0...0xbf => .str,
            0xc0 => .nil,
            0xc1 => error.Bad,
            0xc2, 0xc3 => .boolean,
            0xc4...0xc6 => .bin,
            0xc7...0xc9 => .ext,
            0xca, 0xcb => .float,
            0xcc...0xcf => .uint,
            0xd0...0xd3 => .int,
            0xd4...0xd8 => .ext,
            0xd9...0xdb => .str,
            0xdc, 0xdd => .array,
            0xde, 0xdf => .map,
            0xe0...0xff => .int,
        };
    }

    /// Consumes a nil; a value of another type is `Type` and is left unconsumed.
    pub fn readNil(self: *Cursor) Error!void {
        if (try self.u8At() != 0xc0) return error.Type;
        self.pos += 1;
    }

    /// Consumes a bool; a value of another type is `Type` and is left unconsumed.
    pub fn readBool(self: *Cursor) Error!bool {
        const b = try self.u8At();
        if (b != 0xc2 and b != 0xc3) return error.Type;
        self.pos += 1;
        return b == 0xc3;
    }

    /// Any integer that fits an i64 (a uint above that is a `Type` error).
    pub fn readInt(self: *Cursor) Error!i64 {
        const save = self.pos;
        errdefer self.pos = save;
        const b = try self.u8At();
        self.pos += 1;
        return switch (b) {
            0x00...0x7f => b,
            0xe0...0xff => @as(i8, @bitCast(b)),
            0xcc => try self.take(u8),
            0xcd => try self.take(u16),
            0xce => try self.take(u32),
            0xcf => std.math.cast(i64, try self.take(u64)) orelse error.Type,
            0xd0 => try self.take(i8),
            0xd1 => try self.take(i16),
            0xd2 => try self.take(i32),
            0xd3 => try self.take(i64),
            else => error.Type,
        };
    }

    /// Any non-negative integer.
    pub fn readUint(self: *Cursor) Error!u64 {
        const save = self.pos;
        errdefer self.pos = save;
        if (try self.u8At() == 0xcf) {
            self.pos += 1;
            return self.take(u64);
        }
        const v = try self.readInt();
        return std.math.cast(u64, v) orelse error.Type;
    }

    /// A float, or an integer (as a float).
    pub fn readFloat(self: *Cursor) Error!f64 {
        const save = self.pos;
        errdefer self.pos = save;
        const b = try self.u8At();
        switch (b) {
            0xca => {
                self.pos += 1;
                return @as(f32, @bitCast(try self.take(u32)));
            },
            0xcb => {
                self.pos += 1;
                return @bitCast(try self.take(u64));
            },
            else => return @floatFromInt(try self.readInt()),
        }
    }

    /// The length a header byte says: in the byte itself (`fixed_mask` bits above `fixed_base`), or in the 1,
    /// 2 or 4 bytes after it when `b` is the matching code (`null`: there is no form with that width). Any
    /// other byte is `Type`.
    fn lenOf(
        self: *Cursor,
        b: u8,
        comptime fixed_mask: u8,
        comptime fixed_base: u8,
        comptime codes: [3]?u8,
    ) Error!usize {
        if (fixed_mask != 0 and (b & ~fixed_mask) == fixed_base) return b & fixed_mask;
        if (codes[0] != null and b == codes[0].?) return try self.take(u8);
        if (codes[1] != null and b == codes[1].?) return try self.take(u16);
        if (codes[2] != null and b == codes[2].?) return try self.take(u32);
        return error.Type;
    }

    /// The bytes of a string (borrowed from the buffer; UTF-8 is not checked).
    pub fn readStr(self: *Cursor) Error![]const u8 {
        const save = self.pos;
        errdefer self.pos = save;
        const b = try self.u8At();
        self.pos += 1;
        const n = try self.lenOf(b, 0x1f, 0xa0, .{ 0xd9, 0xda, 0xdb });
        try self.need(n);
        defer self.pos += n;
        return self.buf[self.pos..][0..n];
    }

    /// Consumes a byte string and returns a borrow of it; a value of another type is `Type` and is left
    /// unconsumed.
    pub fn readBin(self: *Cursor) Error![]const u8 {
        const save = self.pos;
        errdefer self.pos = save;
        const b = try self.u8At();
        self.pos += 1;
        const n = try self.lenOf(b, 0, 0, .{ 0xc4, 0xc5, 0xc6 });
        try self.need(n);
        defer self.pos += n;
        return self.buf[self.pos..][0..n];
    }

    /// The number of elements of the array that starts here; the elements follow.
    pub fn readArrayLen(self: *Cursor) Error!usize {
        const save = self.pos;
        errdefer self.pos = save;
        const b = try self.u8At();
        self.pos += 1;
        return self.lenOf(b, 0x0f, 0x90, .{ null, 0xdc, 0xdd });
    }

    /// The number of pairs of the map that starts here; keys and values follow, alternating.
    pub fn readMapLen(self: *Cursor) Error!usize {
        const save = self.pos;
        errdefer self.pos = save;
        const b = try self.u8At();
        self.pos += 1;
        return self.lenOf(b, 0x0f, 0x80, .{ null, 0xde, 0xdf });
    }

    /// Steps over one whole value, whatever it is, and what it holds. `NeedMore` when it is not all here yet.
    pub fn skip(self: *Cursor) Error!void {
        const save = self.pos;
        errdefer self.pos = save;
        var depth: u32 = 0;
        // values still to step over at each nesting level; each is at least a byte, so this ends with the
        // buffer
        var todo: [max_depth + 1]u64 = undefined;
        todo[0] = 1;
        while (true) {
            while (todo[depth] == 0) {
                if (depth == 0) return;
                depth -= 1;
            }
            todo[depth] -= 1;
            const b = try self.u8At();
            self.pos += 1;
            switch (b) {
                0x00...0x7f, 0xe0...0xff, 0xc0, 0xc2, 0xc3 => {},
                0x80...0x8f, 0x90...0x9f, 0xdc, 0xdd, 0xde, 0xdf => {
                    const is_map = (b >= 0x80 and b <= 0x8f) or b == 0xde or b == 0xdf;
                    const n: u64 = switch (b) {
                        0x80...0x8f => b & 0x0f,
                        0x90...0x9f => b & 0x0f,
                        0xdc, 0xde => try self.take(u16),
                        else => try self.take(u32),
                    };
                    const total = if (is_map) n * 2 else n;
                    if (total == 0) continue;
                    if (depth + 1 > max_depth) return error.Bad;
                    depth += 1;
                    todo[depth] = total;
                },
                0xa0...0xbf => try self.skipBytes(b & 0x1f),
                0xc1 => return error.Bad,
                0xc4, 0xd9 => try self.skipBytes(try self.take(u8)),
                0xc5, 0xda => try self.skipBytes(try self.take(u16)),
                0xc6, 0xdb => try self.skipBytes(try self.take(u32)),
                0xc7 => try self.skipBytes(@as(u64, try self.take(u8)) + 1),
                0xc8 => try self.skipBytes(@as(u64, try self.take(u16)) + 1),
                0xc9 => try self.skipBytes(@as(u64, try self.take(u32)) + 1),
                0xca => try self.skipBytes(4),
                0xcb => try self.skipBytes(8),
                0xcc, 0xd0 => try self.skipBytes(1),
                0xcd, 0xd1 => try self.skipBytes(2),
                0xce, 0xd2 => try self.skipBytes(4),
                0xcf, 0xd3 => try self.skipBytes(8),
                0xd4 => try self.skipBytes(2),
                0xd5 => try self.skipBytes(3),
                0xd6 => try self.skipBytes(5),
                0xd7 => try self.skipBytes(9),
                0xd8 => try self.skipBytes(17),
            }
        }
    }

    fn skipBytes(self: *Cursor, n: u64) Error!void {
        if (n > self.remaining()) return error.NeedMore;
        self.pos += @intCast(n);
    }
};

/// Whether `buf` begins with one whole value, and how long it is.
pub const Framed = union(enum) { complete: usize, need_more, bad };

/// Whether `buf` begins with one whole MessagePack value, and how many bytes it takes: how a pipe is framed
/// without a length prefix. A cut value is `.need_more`, never an error.
pub fn messageLen(buf: []const u8) Framed {
    var c = Cursor.init(buf);
    c.skip() catch |e| return switch (e) {
        error.NeedMore => .need_more,
        else => .bad,
    };
    return .{ .complete = c.pos };
}

// ---- tests ------------------------------------------------------------------------------------------------

const tst = std.testing;

/// `**` is gone in Zig 0.17; tests build their long inputs with this.
fn rep(comptime c: u8, comptime n: usize) *const [n]u8 {
    const a: [n]u8 = @splat(c);
    return &a;
}

test "a writer never holds more than its limit, and a write that does not fit leaves nothing of itself" {
    var w: Writer = .{ .gpa = std.testing.allocator, .limit = 8 };
    defer w.deinit();
    try w.array(2);
    try w.uint(300); // 3 bytes: 4 in all
    try std.testing.expectEqual(@as(usize, 4), w.bytes().len);
    try std.testing.expectError(error.TooLarge, w.str("hello")); // header 1 + 5 = 6: 10 in all
    try std.testing.expectEqual(@as(usize, 4), w.bytes().len); // not even the header stayed
    try w.str("abc"); // 4: 8 in all, exactly the limit
    try std.testing.expectEqual(@as(usize, 8), w.bytes().len);
    // what was written reads back, the refused write is not in it
    var c = Cursor.init(w.bytes());
    try std.testing.expectEqual(@as(usize, 2), try c.readArrayLen());
    try std.testing.expectEqual(@as(u64, 300), try c.readUint());
    try std.testing.expectEqualStrings("abc", try c.readStr());
    try std.testing.expectEqual(@as(usize, 0), c.remaining());
    try std.testing.expectError(error.TooLarge, w.nil());
    try std.testing.expectError(error.TooLarge, w.uint(1));
    w.clear(); // the next message starts over
    try w.map(1);
    try std.testing.expectEqual(@as(usize, 1), w.bytes().len);
}

test "a length too large for the format is refused, not wrapped" {
    var w: Writer = .{ .gpa = std.testing.allocator, .limit = std.math.maxInt(usize) };
    defer w.deinit();
    try std.testing.expectError(error.TooLarge, w.array(@as(usize, std.math.maxInt(u32)) + 1));
    try std.testing.expectError(error.TooLarge, w.map(@as(usize, std.math.maxInt(u32)) + 1));
    try std.testing.expectEqual(@as(usize, 0), w.bytes().len);
}

test "every integer width round-trips in its smallest form" {
    var w: Writer = .{ .gpa = tst.allocator };
    defer w.deinit();
    const ints = [_]i64{
        0,
        1,
        127,
        128,
        255,
        256,
        65535,
        65536,
        4294967295,
        4294967296,
        std.math.maxInt(i64),
        -1,
        -32,
        -33,
        -128,
        -129,
        -32768,
        -32769,
        -2147483648,
        -2147483649,
        std.math.minInt(i64),
    };
    for (ints) |v| try w.int(v);
    var c = Cursor.init(w.bytes());
    for (ints) |v| try tst.expectEqual(v, try c.readInt());
    try tst.expectEqual(@as(usize, 0), c.remaining());
    // the smallest form
    w.clear();
    try w.int(5);
    try w.int(-5);
    try w.int(200);
    try w.int(-100);
    try tst.expectEqualSlices(u8, &.{ 0x05, 0xfb, 0xcc, 200, 0xd0, 0x9c }, w.bytes());
    // an unsigned above i64 round-trips as a uint and is refused as an int
    w.clear();
    try w.uint(std.math.maxInt(u64));
    var u = Cursor.init(w.bytes());
    try tst.expectError(error.Type, u.readInt());
    try tst.expectEqual(@as(usize, 0), u.pos); // a refusal consumes nothing
    try tst.expectEqual(std.math.maxInt(u64), try u.readUint());
    // a negative is no uint
    w.clear();
    try w.int(-1);
    var n = Cursor.init(w.bytes());
    try tst.expectError(error.Type, n.readUint());
}

test "nil, bool, floats, strings, binaries, arrays and maps round-trip, at every length class" {
    var w: Writer = .{ .gpa = tst.allocator };
    defer w.deinit();
    try w.nil();
    try w.boolean(true);
    try w.boolean(false);
    try w.float(-1.5);
    const long: []const u8 = rep('x', 70000);
    for ([_][]const u8{
        "",
        "a",
        rep('x', 31),
        rep('x', 32),
        rep('x', 255),
        rep('x', 256),
        long,
    }) |s| try w.str(s);
    for ([_][]const u8{ "", "\x00\x01", rep('y', 300), long }) |s| try w.bin(s);
    try w.array(3);
    try w.int(1);
    try w.str("two");
    try w.map(1);
    try w.str("k");
    try w.nil();
    var c = Cursor.init(w.bytes());
    try c.readNil();
    try tst.expect(try c.readBool());
    try tst.expect(!try c.readBool());
    try tst.expectEqual(@as(f64, -1.5), try c.readFloat());
    for ([_]usize{ 0, 1, 31, 32, 255, 256, 70000 }) |n| try tst.expectEqual(n, (try c.readStr()).len);
    for ([_]usize{ 0, 2, 300, 70000 }) |n| try tst.expectEqual(n, (try c.readBin()).len);
    try tst.expectEqual(@as(usize, 3), try c.readArrayLen());
    try tst.expectEqual(@as(i64, 1), try c.readInt());
    try tst.expectEqualStrings("two", try c.readStr());
    try tst.expectEqual(@as(usize, 1), try c.readMapLen());
    try tst.expectEqualStrings("k", try c.readStr());
    try c.readNil();
    try tst.expectEqual(@as(usize, 0), c.remaining());
    // wide headers
    w.clear();
    try w.array(20);
    try w.array(70000);
    try w.map(16);
    try w.map(70000);
    var h = Cursor.init(w.bytes());
    try tst.expectEqual(@as(usize, 20), try h.readArrayLen());
    try tst.expectEqual(@as(usize, 70000), try h.readArrayLen());
    try tst.expectEqual(@as(usize, 16), try h.readMapLen());
    try tst.expectEqual(@as(usize, 70000), try h.readMapLen());
}

test "float32 and integers read as floats; a string is no integer" {
    var c = Cursor.init(&.{ 0xca, 0x3f, 0xc0, 0x00, 0x00, 0x07, 0xa1, 'a' });
    try tst.expectEqual(@as(f64, 1.5), try c.readFloat());
    try tst.expectEqual(@as(f64, 7), try c.readFloat());
    try tst.expectError(error.Type, c.readInt());
    try tst.expectEqualStrings("a", try c.readStr());
}

test "skip steps over any value, ext types and nesting included; messageLen frames a stream" {
    var w: Writer = .{ .gpa = tst.allocator };
    defer w.deinit();
    try w.array(2);
    try w.map(1);
    try w.str("a");
    try w.array(2);
    try w.int(1);
    try w.bin("zz");
    try w.float(2);
    const first = w.bytes().len;
    try w.str("next");
    // ext: fixext 1, ext8 with 3 bytes
    try w.buf.appendSlice(tst.allocator, &.{ 0xd4, 5, 9, 0xc7, 3, 7, 1, 2, 3 });
    var c = Cursor.init(w.bytes());
    try c.skip();
    try tst.expectEqual(first, c.pos);
    try tst.expectEqualStrings("next", try c.readStr());
    try c.skip();
    try c.skip();
    try tst.expectEqual(@as(usize, 0), c.remaining());
    try tst.expectEqual(Framed{ .complete = first }, messageLen(w.bytes()));
    // every cut of a whole value is "need more", never "complete" or "bad"
    for (0..first) |cut| try tst.expectEqual(Framed.need_more, messageLen(w.bytes()[0..cut]));
    // a refused skip puts the cursor back
    var part = Cursor.init(w.bytes()[0 .. first - 1]);
    try tst.expectError(error.NeedMore, part.skip());
    try tst.expectEqual(@as(usize, 0), part.pos);
}

test "lengths are not trusted: huge lengths wait, nesting is capped, 0xc1 is bad" {
    // a string that says it is 4 GB long, with 3 bytes after it
    try tst.expectEqual(Framed.need_more, messageLen(&.{ 0xdb, 0xff, 0xff, 0xff, 0xff, 'a', 'b', 'c' }));
    // an array of 4 billion elements, with none
    try tst.expectEqual(Framed.need_more, messageLen(&.{ 0xdd, 0xff, 0xff, 0xff, 0xff }));
    // a map of 4 billion pairs and a few values: each is a byte, so it ends with the buffer
    try tst.expectEqual(
        Framed.need_more,
        messageLen(&([_]u8{ 0xdf, 0xff, 0xff, 0xff, 0xff } ++ rep(0x01, 20).*)),
    );
    // nesting deeper than the cap is bad, not a stack overflow
    const deep = rep(0x91, 100).* ++ [_]u8{0xc0};
    try tst.expectEqual(Framed.bad, messageLen(&deep));
    // at the cap it is fine
    const ok = rep(0x91, max_depth).* ++ [_]u8{0xc0};
    try tst.expectEqual(Framed{ .complete = ok.len }, messageLen(&ok));
    try tst.expectEqual(Framed.bad, messageLen(&.{0xc1}));
    // a reader asked for a string on a number
    var c = Cursor.init(&.{ 0xdb, 0xff, 0xff, 0xff, 0xff, 'a' });
    try tst.expectError(error.NeedMore, c.readStr());
    try tst.expectEqual(@as(usize, 0), c.pos);
}

test "random bytes and damaged messages never panic, whatever they say" {
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const rnd = prng.random();
    var w: Writer = .{ .gpa = tst.allocator };
    defer w.deinit();
    try w.array(4);
    try w.int(0);
    try w.int(7);
    try w.str("method");
    try w.map(2);
    try w.str("a");
    try w.array(3);
    try w.float(1);
    try w.bin("bb");
    try w.nil();
    try w.str("b");
    try w.int(-3);
    const good = w.bytes();
    for (0..3000) |_| {
        var buf: [200]u8 = undefined;
        const n = rnd.uintLessThan(usize, buf.len);
        if (rnd.boolean()) {
            rnd.bytes(buf[0..n]);
        } else {
            const m = @min(good.len, buf.len);
            @memcpy(buf[0..m], good[0..m]);
            for (0..rnd.uintLessThan(usize, 5)) |_| buf[rnd.uintLessThan(usize, m)] = rnd.int(u8);
        }
        const len = if (n > 0) n else 1;
        _ = messageLen(buf[0..len]);
        var c = Cursor.init(buf[0..len]);
        _ = c.readArrayLen() catch {};
        _ = c.readInt() catch {};
        _ = c.readStr() catch {};
        _ = c.readFloat() catch {};
        _ = c.readMapLen() catch {};
        c.skip() catch {};
    }
}

test "a byte that is not a header is not read as one, whatever follows it" {
    // 0x00 is the integer 0: it must not be taken for an array or map header with a one-byte length after it
    var c = Cursor.init(&.{ 0x00, 0x02, 0x01, 0x01 });
    try tst.expectError(error.Type, c.readArrayLen());
    try tst.expectError(error.Type, c.readMapLen());
    try tst.expectEqual(@as(usize, 0), c.pos);
    // and the real headers still read, at every width
    var d = Cursor.init(&.{
        0x92,
        0xdc,
        0x00,
        0x03,
        0xdd,
        0x00,
        0x00,
        0x00,
        0x04,
        0x82,
        0xde,
        0x00,
        0x05,
        0xdf,
        0x00,
        0x00,
        0x00,
        0x06,
    });
    try tst.expectEqual(@as(usize, 2), try d.readArrayLen());
    try tst.expectEqual(@as(usize, 3), try d.readArrayLen());
    try tst.expectEqual(@as(usize, 4), try d.readArrayLen());
    try tst.expectEqual(@as(usize, 2), try d.readMapLen());
    try tst.expectEqual(@as(usize, 5), try d.readMapLen());
    try tst.expectEqual(@as(usize, 6), try d.readMapLen());
}
