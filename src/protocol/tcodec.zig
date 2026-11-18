//! A binary codec for Zig types, derived at compile time: whatever a protocol message is declared as (a
//! struct, a tagged union, an enum, integers, optionals, strings, slices) is its own schema. There is no text
//! in between and no schema file: `encode` writes the value, `decode` reads it back, `format` prints it for a
//! person. This is how the `wire` codec carries every message that is not a picture (`wire.zig`): the same
//! unions the services already handle, without a tree or a text in between.
//!
//! Layout (little-endian, packed, no padding; the reader never casts, so nothing needs to be aligned):
//!
//! ```
//! bool, u8..u64, i8..i64, f32, f64   their bytes (an enum is its tag type; a bool is 0 or 1, anything
//!                                    else is refused)
//! ?T                                 one byte, 0 or 1, then the T when 1
//! struct                             its fields, in order (defaults are not sent: every field is)
//! union(enum)                        the tag as u16, then the payload (none for void)
//! []const u8                         u32 length, then the bytes; UTF-8, checked on decode, except in a
//!                                    field named `payload`
//! []const T, [N]T                    u32 count then the elements; an array has no count
//! ```
//!
//! Encoding goes into the bounded `msgpack.Writer` every codec writes to; a value that does not fit is
//! `TooLarge` and leaves nothing. A struct field named `payload` of `[]const u8` holds opaque bytes, not text
//! (the data a capability or an `ext` message carries, MessagePack in practice): it is written like any byte
//! string and read without the UTF-8 check. Decoding is for bytes that are not trusted: every length is
//! checked against what is left before anything is allocated, an enum or union tag that is not one of the
//! type's is refused, text that is not UTF-8 is refused, nesting is capped, and trailing bytes are refused.
//! Strings borrow from the input; a slice of anything but bytes is made in the allocator given (a bump
//! allocator, reset per message, which also bounds it). `schema(T)` is a hash of a type's shape that a
//! message can carry so that a reader built from another declaration refuses it instead of misreading it.
const std = @import("std");
const mp = @import("msgpack.zig");

/// Everything decoding a typed value can fail with.
pub const Error = error{
    /// Not one whole value of the type: too short, too long, a tag or a bool that is not one, text that is
    /// not UTF-8.
    BadValue,
} || std.mem.Allocator.Error;

/// The nesting a value may have (a union of unions of ...) before decode gives up: a type is finite, but a
/// slice of slices of ... is bounded by this, not by the input.
pub const max_depth = 16;

// ---- encode -----------------------------------------------------------------------------------------------

/// Appends `v` to `w`. On an error `w` is left as it was.
pub fn encode(comptime T: type, w: *mp.Writer, v: T) mp.WriteError!void {
    const start = w.bytes().len;
    errdefer w.shrink(start);
    try put(T, w, v);
}

fn put(comptime T: type, w: *mp.Writer, v: T) mp.WriteError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.append(&.{@intFromBool(v)}),
        .int => |i| {
            const bytes = (i.bits + 7) / 8;
            const U = @Int(.unsigned, bytes * 8);
            var buf: [8]u8 = undefined;
            std.mem.writeInt(
                U,
                buf[0..bytes],
                @as(U, @bitCast(@as(@Int(i.signedness, bytes * 8), v))),
                .little,
            );
            try w.append(buf[0..bytes]);
        },
        .float => |f| {
            const U = @Int(.unsigned, f.bits);
            var buf: [8]u8 = undefined;
            std.mem.writeInt(U, buf[0 .. f.bits / 8], @bitCast(v), .little);
            try w.append(buf[0 .. f.bits / 8]);
        },
        .@"enum" => |e| try put(e.tag_type, w, @backingInt(v)),
        .optional => |o| if (v) |x| {
            try w.append(&.{1});
            try put(o.child, w, x);
        } else try w.append(&.{0}),
        .@"struct" => |s| inline for (s.field_names) |name| try put(@FieldType(T, name), w, @field(v, name)),
        .@"union" => |u| {
            const Tag = u.tag_type orelse @compileError("tcodec: a union must be tagged: " ++ @typeName(T));
            const tag: u16 = @intCast(@backingInt(@as(Tag, v)));
            try put(u16, w, tag);
            inline for (u.field_names) |name| if (@backingInt(@field(Tag, name)) == tag) {
                if (@FieldType(T, name) != void) try put(@FieldType(T, name), w, @field(v, name));
            };
        },
        .array => |a| for (v) |x| try put(a.child, w, x),
        .pointer => |p| {
            if (p.size != .slice) @compileError("tcodec: only slices are supported: " ++ @typeName(T));
            try put(u32, w, std.math.cast(u32, v.len) orelse return error.TooLarge);
            if (p.child == u8) {
                try w.append(v);
            } else for (v) |x| try put(p.child, w, x);
        },
        else => @compileError("tcodec: unsupported type " ++ @typeName(T)),
    }
}

// ---- decode -----------------------------------------------------------------------------------------------

/// The smallest number of bytes a value of `T` takes on the wire: what a count is checked against before a
/// slice is allocated.
fn minSize(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => |i| (i.bits + 7) / 8,
        .float => |f| f.bits / 8,
        .@"enum" => |e| minSize(e.tag_type),
        .optional => 1,
        .@"struct" => |s| comptime blk: {
            var n: usize = 0;
            for (s.field_types) |ft| n += minSize(ft);
            break :blk n;
        },
        .@"union" => 2,
        .array => |a| a.len * minSize(a.child),
        .pointer => 4,
        else => @compileError("tcodec: unsupported type " ++ @typeName(T)),
    };
}

/// A field that holds bytes and not text: named `payload`, of `[]const u8`. Written like any byte string,
/// read without the UTF-8 check, because what it holds is the receiver's to interpret.
fn isOpaque(comptime name: []const u8, comptime F: type) bool {
    return F == []const u8 and std.mem.eql(u8, name, "payload");
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.bytes.len - self.at) return error.BadValue;
        const s = self.bytes[self.at..][0..n];
        self.at += n;
        return s;
    }

    fn left(self: *const Reader) usize {
        return self.bytes.len - self.at;
    }
};

/// One whole value of `T` from `bytes` (nothing may follow it). Strings point into `bytes`; other slices are
/// made in `arena`.
pub fn decode(comptime T: type, bytes: []const u8, arena: std.mem.Allocator) Error!T {
    var r: Reader = .{ .bytes = bytes };
    const v = try read(T, &r, arena, 0);
    if (r.left() != 0) return error.BadValue;
    return v;
}

fn read(comptime T: type, r: *Reader, arena: std.mem.Allocator, depth: u32) Error!T {
    if (depth > max_depth) return error.BadValue;
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => {
            const b = (try r.take(1))[0];
            if (b > 1) return error.BadValue;
            return b == 1;
        },
        .int => |i| {
            const bytes = (i.bits + 7) / 8;
            const U = @Int(.unsigned, bytes * 8);
            const raw = std.mem.readInt(U, (try r.take(bytes))[0..bytes], .little);
            // an odd width (u3, i5) is stored in the next whole number of bytes: a value that does not fit is
            // refused
            const S = @Int(i.signedness, bytes * 8);
            const whole: S = @bitCast(raw);
            return std.math.cast(T, whole) orelse error.BadValue;
        },
        .float => |f| {
            const U = @Int(.unsigned, f.bits);
            return @bitCast(std.mem.readInt(U, (try r.take(f.bits / 8))[0 .. f.bits / 8], .little));
        },
        .@"enum" => |e| {
            const raw = try read(e.tag_type, r, arena, depth);
            return std.enums.fromInt(T, raw) orelse error.BadValue;
        },
        .optional => |o| {
            const b = (try r.take(1))[0];
            if (b > 1) return error.BadValue;
            return if (b == 1) try read(o.child, r, arena, depth + 1) else null;
        },
        .@"struct" => |s| {
            var v: T = undefined;
            inline for (s.field_names) |name| {
                const F = @FieldType(T, name);
                if (comptime isOpaque(name, F)) {
                    const n: usize = try read(u32, r, arena, depth + 1);
                    @field(v, name) = try r.take(n);
                } else @field(v, name) = try read(F, r, arena, depth + 1);
            }
            return v;
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const tag = try read(u16, r, arena, depth);
            inline for (u.field_names) |name| if (@backingInt(@field(Tag, name)) == tag) {
                if (@FieldType(T, name) == void) return @unionInit(T, name, {});
                return @unionInit(T, name, try read(@FieldType(T, name), r, arena, depth + 1));
            };
            return error.BadValue;
        },
        .array => |a| {
            var v: T = undefined;
            for (&v) |*x| x.* = try read(a.child, r, arena, depth + 1);
            return v;
        },
        .pointer => |p| {
            const n: usize = try read(u32, r, arena, depth);
            if (p.child == u8) {
                const s = try r.take(n);
                if (!std.unicode.utf8ValidateSlice(s)) return error.BadValue;
                return s;
            }
            // a count the rest of the input cannot hold is refused before anything is allocated
            if (n > r.left() / @max(minSize(p.child), 1) and minSize(p.child) > 0) return error.BadValue;
            if (minSize(p.child) == 0 and n > 1 << 16) return error.BadValue;
            const items = try arena.alloc(p.child, n);
            for (items) |*x| x.* = try read(p.child, r, arena, depth + 1);
            return items;
        },
        else => @compileError("tcodec: unsupported type " ++ @typeName(T)),
    }
}

// ---- schema -----------------------------------------------------------------------------------------------

/// A number for the shape of `T`: its fields' names and types, a union's tags, an enum's names and values.
/// Two declarations with the same shape have the same number; a field added, renamed, reordered or retyped
/// changes it.
pub fn schema(comptime T: type) u32 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var h = std.hash.Wyhash.init(0x7c0dec);
        hashType(T, &h, 0);
        break :blk @truncate(h.final());
    };
}

/// How deep a type's shape is followed: a recursive type (a layout node that holds layout nodes) is cut here,
/// which keeps the number a function of the declaration and the walk finite.
const schema_depth = 6;

fn hashType(comptime T: type, h: *std.hash.Wyhash, comptime depth: u32) void {
    if (depth > schema_depth) return h.update("...");
    switch (@typeInfo(T)) {
        .void => h.update("void"),
        .bool => h.update("bool"),
        .int => |i| h.update(std.fmt.comptimePrint(
            "{s}{d}",
            .{ if (i.signedness == .signed) "i" else "u", i.bits },
        )),
        .float => |f| h.update(std.fmt.comptimePrint("f{d}", .{f.bits})),
        .@"enum" => |e| {
            h.update("enum");
            hashType(e.tag_type, h, depth + 1);
            inline for (e.field_names, e.field_values) |name, value| h.update(std.fmt.comptimePrint(
                "{s}={d};",
                .{ name, value },
            ));
        },
        .optional => |o| {
            h.update("?");
            hashType(o.child, h, depth + 1);
        },
        .@"struct" => |s| {
            h.update("struct{");
            inline for (s.field_names, s.field_types) |name, ft| {
                h.update(name);
                h.update(":");
                hashType(ft, h, depth + 1);
                h.update(";");
            }
            h.update("}");
        },
        .@"union" => |u| {
            h.update("union{");
            inline for (u.field_names, u.field_types, 0..) |name, ft, i| {
                h.update(std.fmt.comptimePrint("{d}={s}:", .{ i, name }));
                hashType(ft, h, depth + 1);
                h.update(";");
            }
            h.update("}");
        },
        .array => |a| {
            h.update(std.fmt.comptimePrint("[{d}]", .{a.len}));
            hashType(a.child, h, depth + 1);
        },
        .pointer => |p| {
            h.update("[]");
            hashType(p.child, h, depth + 1);
        },
        else => @compileError("tcodec: unsupported type " ++ @typeName(T)),
    }
}

// ---- format -----------------------------------------------------------------------------------------------

/// `v` as a short line a person can read: a union as its tag then its fields (`key name="left" ctrl=true`),
/// text in quotes, a missing optional left out. For logs and debugging; nothing parses it.
pub fn format(comptime T: type, w: *std.Io.Writer, v: T) std.Io.Writer.Error!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeAll(if (v) "true" else "false"),
        .int, .float => try w.print("{d}", .{v}),
        .@"enum" => try w.writeAll(@tagName(v)),
        .optional => if (v) |x| try format(@TypeOf(x), w, x) else try w.writeAll("-"),
        .@"struct" => |s| {
            var first = true;
            inline for (s.field_names, s.field_types) |name, ft| {
                const skip = @typeInfo(ft) == .optional and @field(v, name) == null;
                if (!skip) {
                    if (!first) try w.writeByte(' ');
                    first = false;
                    try w.print("{s}=", .{name});
                    try format(ft, w, @field(v, name));
                }
            }
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            inline for (u.field_names) |name| if (@as(Tag, v) == @field(Tag, name)) {
                try w.writeAll(name);
                if (@FieldType(T, name) != void) {
                    try w.writeByte(' ');
                    try format(@FieldType(T, name), w, @field(v, name));
                }
            };
        },
        .array => |a| {
            try w.writeByte('[');
            for (v, 0..) |x, i| {
                if (i > 0) try w.writeByte(' ');
                try format(a.child, w, x);
            }
            try w.writeByte(']');
        },
        .pointer => |p| {
            if (p.child == u8) {
                try w.print("\"{f}\"", .{std.zig.fmtString(v)});
            } else {
                try w.writeByte('[');
                for (v, 0..) |x, i| {
                    if (i > 0) try w.writeByte(' ');
                    try format(p.child, w, x);
                }
                try w.writeByte(']');
            }
        },
        else => @compileError("tcodec: unsupported type " ++ @typeName(T)),
    }
}

// ---- tests ------------------------------------------------------------------------------------------------

const testing = std.testing;

const Color = enum(u8) { red, green = 5, blue };
const Point = struct { x: i32, y: i32 };
const Shape = union(enum) {
    none,
    dot: Point,
    line: struct { from: Point, to: Point, color: ?Color = null },
    label: struct { at: Point, text: []const u8, tags: []const []const u8 },
    poly: []const Point,
    grid: [3]u8,
};
const Msg = struct {
    id: u32,
    ok: bool,
    ratio: f64,
    small: u3,
    neg: i16,
    shape: Shape,
    shapes: []const Shape,
};

fn roundTrip(comptime T: type, v: T) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: mp.Writer = .{ .gpa = testing.allocator };
    defer out.deinit();
    try encode(T, &out, v);
    const back = try decode(T, out.bytes(), arena.allocator());
    var wa: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wa.deinit();
    var wb: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wb.deinit();
    try format(T, &wa.writer, v);
    try format(T, &wb.writer, back);
    try testing.expectEqualStrings(wa.written(), wb.written());
    // and encoding what came back gives the same bytes
    var again: mp.Writer = .{ .gpa = testing.allocator };
    defer again.deinit();
    try encode(T, &again, back);
    try testing.expectEqualSlices(u8, out.bytes(), again.bytes());
}

test "values of every kind of type go through and come back" {
    const tags = [_][]const u8{ "a", "héllo", "" };
    const pts = [_]Point{ .{ .x = -1, .y = 2 }, .{ .x = 3, .y = -4 } };
    try roundTrip(Shape, .none);
    try roundTrip(Shape, .{ .dot = .{ .x = 1, .y = -2 } });
    try roundTrip(
        Shape,
        .{ .line = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 9, .y = 9 }, .color = .blue } },
    );
    try roundTrip(
        Shape,
        .{ .line = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 9, .y = 9 } } },
    );
    try roundTrip(
        Shape,
        .{ .label = .{ .at = .{ .x = 5, .y = 5 }, .text = "he said \"hi\"\n", .tags = &tags } },
    );
    try roundTrip(Shape, .{ .poly = &pts });
    try roundTrip(Shape, .{ .poly = &.{} });
    try roundTrip(Shape, .{ .grid = .{ 1, 2, 3 } });
    const shapes = [_]Shape{ .none, .{ .dot = .{ .x = 7, .y = 7 } } };
    try roundTrip(Msg, .{
        .id = 4_000_000_000,
        .ok = true,
        .ratio = 0.25,
        .small = 7,
        .neg = -32768,
        .shape = .none,
        .shapes = &shapes,
    });
}

test "a field named payload holds bytes that need not be text, and every other byte string is UTF-8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Call = struct { op: []const u8, payload: []const u8 };
    try roundTrip(Call, .{ .op = "add", .payload = &.{ 0x92, 0x01, 0xFF } });
    // the op is text
    try testing.expectError(
        error.BadValue,
        decode(Call, &.{ 1, 0, 0, 0, 0xFF, 0, 0, 0, 0 }, arena.allocator()),
    );
    const ok = try decode(Call, &.{ 1, 0, 0, 0, 'a', 2, 0, 0, 0, 0xFF, 0xFE }, arena.allocator());
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0xFE }, ok.payload);
}

test "the layout is the one written down: little-endian, no padding" {
    var out: mp.Writer = .{ .gpa = testing.allocator };
    defer out.deinit();
    try encode(Shape, &out, .{ .line = .{
        .from = .{ .x = 1, .y = 2 },
        .to = .{ .x = 3, .y = 4 },
        .color = .green,
    } });
    try testing.expectEqualSlices(
        u8,
        &.{ 2, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0, 1, 5 },
        out.bytes(),
    );
    out.clear();
    try encode(struct { a: []const u8, b: ?u16 }, &out, .{ .a = "hi", .b = null });
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 'h', 'i', 0 }, out.bytes());
}

test "bytes that are not one whole value are refused, never misread" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.BadValue, decode(Shape, &.{ 9, 0 }, a)); // no such tag
    try testing.expectError(error.BadValue, decode(Shape, &.{ 1, 0, 1, 0 }, a)); // short
    try testing.expectError(error.BadValue, decode(Shape, &.{ 0, 0, 0 }, a)); // trailing byte
    try testing.expectError(error.BadValue, decode(struct { c: Color }, &.{2}, a)); // not a Color
    try testing.expectError(error.BadValue, decode(struct { b: bool }, &.{2}, a));
    try testing.expectError(error.BadValue, decode(struct { o: ?u8 }, &.{ 2, 0 }, a));
    // not UTF-8
    try testing.expectError(
        error.BadValue,
        decode(struct { s: []const u8 }, &.{ 2, 0, 0, 0, 0xFF, 0xFE }, a),
    );
    // longer than what is left
    try testing.expectError(error.BadValue, decode(struct { s: []const u8 }, &.{ 9, 0, 0, 0, 'a' }, a));
    try testing.expectError(error.BadValue, decode(struct { v: u3 }, &.{9}, a)); // does not fit 3 bits
    // a count that could not be held is refused before anything is allocated (4 billion points in 8 bytes)
    try testing.expectError(
        error.BadValue,
        decode([]const Point, &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 }, a),
    );
}

test "a decode that needs more room than it was given is out of memory, not a crash" {
    var buf: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    var out: mp.Writer = .{ .gpa = testing.allocator };
    defer out.deinit();
    var pts: [40]Point = undefined;
    for (&pts, 0..) |*p, i| p.* = .{ .x = @intCast(i), .y = 0 };
    try encode([]const Point, &out, &pts);
    try testing.expectError(error.OutOfMemory, decode([]const Point, out.bytes(), fba.allocator()));
}

test "an encode past the writer's limit is refused and leaves nothing" {
    var out: mp.Writer = .{ .gpa = testing.allocator, .limit = 10 };
    defer out.deinit();
    try encode(u32, &out, 7);
    try testing.expectError(error.TooLarge, encode(struct { a: u64, b: u64 }, &out, .{ .a = 1, .b = 2 }));
    try testing.expectEqual(@as(usize, 4), out.bytes().len);
}

test "every byte of a message flipped never crashes the decoder, and every prefix is refused" {
    var out: mp.Writer = .{ .gpa = testing.allocator };
    defer out.deinit();
    const tags = [_][]const u8{ "x", "yz" };
    const shapes = [_]Shape{
        .none,
        .{ .label = .{ .at = .{ .x = 1, .y = 2 }, .text = "abc", .tags = &tags } },
        .{ .poly = &.{.{ .x = 1, .y = 1 }} },
    };
    try encode(Msg, &out, .{
        .id = 1,
        .ok = true,
        .ratio = 1.5,
        .small = 3,
        .neg = -1,
        .shape = .{ .grid = .{ 1, 2, 3 } },
        .shapes = &shapes,
    });
    const len = out.bytes().len;
    var copy: [256]u8 = undefined;
    for (0..len) |i| for ([_]u8{ 0x00, 0xFF, 0x80, 0x01 }) |val| {
        @memcpy(copy[0..len], out.bytes());
        copy[i] = val;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = decode(Msg, copy[0..len], arena.allocator()) catch continue;
    };
    for (0..len) |n| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.BadValue, decode(Msg, out.bytes()[0..n], arena.allocator()));
    }
}

test "the schema number follows the shape" {
    const A = struct { a: u8, b: []const u8 };
    const B = struct { a: u8, b: []const u8 };
    const C = struct { a: u8, c: []const u8 };
    const D = struct { a: u16, b: []const u8 };
    try testing.expectEqual(schema(A), schema(B));
    try testing.expect(schema(A) != schema(C));
    try testing.expect(schema(A) != schema(D));
    try testing.expect(schema(Shape) != schema(Point));
}

test "format is a line a person can read" {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    const Req = union(enum) {
        open,
        key: struct { name: []const u8, ctrl: bool, mods: ?u8 = null },
        scroll: i32,
    };
    try format(Req, &w.writer, .open);
    try testing.expectEqualStrings("open", w.written());
    w.clearRetainingCapacity();
    try format(Req, &w.writer, .{ .key = .{ .name = "left", .ctrl = true } });
    try testing.expectEqualStrings("key name=\"left\" ctrl=true", w.written());
    w.clearRetainingCapacity();
    try format(Req, &w.writer, .{ .scroll = -3 });
    try testing.expectEqualStrings("scroll -3", w.written());
}

test "the typed protocol's own messages are types tcodec can carry" {
    // a compile-time check that nothing in the message vocabulary is outside what the codec supports
    const message = @import("message.zig");
    _ = schema(message.Message);
    _ = minSize(message.Message);
}
