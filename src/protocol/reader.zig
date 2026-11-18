//! The frame reader for a service's (or a host's) side of a connection: bytes in, typed messages out, in a
//! buffer of fixed size the caller gives. Every service has this loop; this one is written once. It does not
//! read: the caller reads from wherever it likes (a pipe, a socket, a test) into `spare`, says how much with
//! `filled`, and asks for messages with `next` (or `drain`). It owns no thread, no clock and no memory.
//!
//! ```
//! var storage: [64 * 1024]u8 = undefined;
//! var reader: Reader = .init(&storage);
//! while (true) {
//!     const n = try stdin.readSliceShort(reader.spare());   // wait for bytes: the service's own loop
//!     if (n == 0) break;                                    // the peer closed
//!     reader.filled(n);
//!     if (reader.drain(&scratch, &handler)) |end| break;
//!     // `handler.message(channel, msg)`, `handler.unreadable(channel, id, err)`
//! }
//! ```
//!
//! **What ends a stream and what does not.** A frame whose body does not read (an unknown op, a field of the
//! wrong type) is `unreadable`: the frame's length is known, so the stream carries on after it, and the
//! service answers it with `bad_request` if it has an `id`. A frame longer than `codec.max_frame`, or longer
//! than the buffer can ever hold, says nothing safe about where the next frame starts: the stream `end`s, and
//! the service should close the connection (`frame_too_large` takes every child with it,
//! `docs/design/services.md` of the reference branch, section 4.3).
//!
//! **Lifetimes.** A message returned by `next` borrows the reader's buffer and `scratch`: it is valid until
//! the next call of `next`, `spare` or `filled`. Copy what must outlive that.
//!
//! **The codec.** A connection starts in MessagePack (`hello` always is); set `codec` to what `hello` named,
//! for every frame after it.
const std = @import("std");
const codec_mod = @import("codec.zig");
const message = @import("message.zig");

/// Why a stream cannot carry on.
pub const End = enum {
    /// A frame announced a body over `codec.max_frame`.
    frame_too_large,
    /// A frame announced a body that fits `codec.max_frame` but not the reader's buffer: it could never be
    /// read whole. Give the reader more storage (it bounds the largest frame a service takes) or close the
    /// connection.
    frame_over_buffer,
};

/// What `next` found.
pub const Item = union(enum) {
    /// A message, on `channel`.
    message: struct { channel: message.Channel, msg: message.Message },
    /// A frame whose body did not read. `id` is the request's, if the bytes got that far, so that it can be
    /// answered.
    unreadable: struct { channel: message.Channel, id: ?message.Id, err: codec_mod.DecodeError },
    /// Not a whole frame yet: read more into `spare`.
    need_more,
    /// The stream cannot carry on (and will keep saying so: what announced it is still the first thing held).
    end: End,
};

/// A buffered frame reader: bytes in, typed messages out, with the caller owning the buffer.
pub const Reader = struct {
    buf: []u8,
    /// The bytes held are `buf[start..end]`.
    start: usize = 0,
    end: usize = 0,
    /// The size of the frame `next` returned last: dropped when the caller asks again, so what it borrows
    /// stays valid until then.
    taken: usize = 0,
    /// What the frames are written in; `hello` names it.
    codec: message.Codec = .msgpack,

    /// A reader over `storage`, which it does not own. The largest frame it can take, header included, is
    /// `storage.len`.
    pub fn init(storage: []u8) Reader {
        return .{ .buf = storage };
    }

    /// Where to read the next bytes into. Moves what is held to the front first, so a call invalidates what
    /// `next` last returned. Empty when the buffer holds a frame it cannot finish (see
    /// `End.frame_over_buffer`).
    pub fn spare(self: *Reader) []u8 {
        self.drop();
        if (self.start > 0) {
            std.mem.copyForwards(u8, self.buf[0 .. self.end - self.start], self.buf[self.start..self.end]);
            self.end -= self.start;
            self.start = 0;
        }
        return self.buf[self.end..];
    }

    /// `n` bytes were read into the front of `spare`'s result. More than there was room for is a bug of the
    /// caller's.
    pub fn filled(self: *Reader, n: usize) void {
        std.debug.assert(n <= self.buf.len - self.end);
        self.end += n;
    }

    fn drop(self: *Reader) void {
        self.start += self.taken;
        self.taken = 0;
        if (self.start == self.end) {
            self.start = 0;
            self.end = 0;
        }
    }

    /// The next message, if a whole frame is held. `scratch` is where the arrays of a message are built (a
    /// bump allocator, reset by the caller per message); a message that does not fit it is `unreadable` with
    /// `error.OutOfMemory`.
    pub fn next(self: *Reader, scratch: std.mem.Allocator) Item {
        self.drop();
        const held = self.buf[self.start..self.end];
        switch (codec_mod.next(held)) {
            .too_large => {
                return .{ .end = .frame_too_large };
            },
            .need_more => {
                // the length is known once 4 bytes are here: a frame that will not fit is not waited for
                if (held.len >= 4) {
                    const body_len: usize = std.mem.readInt(u32, held[0..4], .big);
                    if (codec_mod.header_len + body_len > self.buf.len) {
                        return .{ .end = .frame_over_buffer };
                    }
                }
                return .need_more;
            },
            .frame => |f| {
                self.taken = f.used;
                const msg = codec_mod.decode(self.codec, f.body, scratch) catch |e| {
                    return .{ .unreadable = .{
                        .channel = f.channel,
                        .id = codec_mod.peekId(self.codec, f.body),
                        .err = e,
                    } };
                };
                return .{ .message = .{ .channel = f.channel, .msg = msg } };
            },
        }
    }

    /// Hands every whole frame held to `handler`, then returns: null when it needs more bytes, or why the
    /// stream ended. `handler` has `message(channel, msg)` and `unreadable(channel, id, err)`, and may set
    /// `reader.codec` (after `hello`). `scratch` is the bytes a message's arrays are built in, reset for
    /// each.
    pub fn drain(self: *Reader, scratch: []u8, handler: anytype) ?End {
        var fba: std.heap.FixedBufferAllocator = .init(scratch);
        while (true) {
            fba.reset();
            switch (self.next(fba.allocator())) {
                .message => |m| handler.message(m.channel, m.msg),
                .unreadable => |u| handler.unreadable(u.channel, u.id, u.err),
                .need_more => return null,
                .end => |e| return e,
            }
        }
    }
};

// ---- tests ---------------------------------------------------------------------------------------

const testing = std.testing;
const mp = @import("msgpack.zig");

/// The bytes of `msgs`, each framed on its channel.
fn frames(w: *mp.Writer, msgs: []const struct { u32, message.Message }) ![]const u8 {
    w.clear();
    for (msgs) |m| try codec_mod.encodeOn(.msgpack, w, m[0], m[1]);
    return w.bytes();
}

const hello_msg: message.Message = .{ .request = .{ .id = 1, .body = .{ .hello = .{ .client = "test" } } } };
const open_msg: message.Message = .{ .request = .{ .id = 2, .body = .open } };

const Msg = message.Message;
const MsgId = message.Id;

/// What a handler saw.
const Log = struct {
    n_messages: usize = 0,
    n_unreadable: usize = 0,
    last_channel: u32 = 0,
    last_id: ?MsgId = null,
    last_err: ?codec_mod.DecodeError = null,

    pub fn message(self: *Log, channel: u32, _: Msg) void {
        self.n_messages += 1;
        self.last_channel = channel;
    }
    pub fn unreadable(self: *Log, channel: u32, id: ?MsgId, err: codec_mod.DecodeError) void {
        self.n_unreadable += 1;
        self.last_channel = channel;
        self.last_id = id;
        self.last_err = err;
    }
};

/// Feeds `bytes` to the reader in pieces of `piece`, as a pipe would give them, draining after each.
fn feed(r: *Reader, bytes: []const u8, piece: usize, log: *Log) ?End {
    var scratch: [4096]u8 = undefined;
    var at: usize = 0;
    while (at < bytes.len) {
        const room = r.spare();
        const n = @min(@min(piece, room.len), bytes.len - at);
        if (n == 0) return r.drain(&scratch, log); // no room: the reader says why
        @memcpy(room[0..n], bytes[at..][0..n]);
        r.filled(n);
        at += n;
        if (r.drain(&scratch, log)) |end| return end;
    }
    return null;
}

test "whole messages, in any size of piece, down to one byte at a time, come out once each and in order" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const bytes = try frames(&w, &.{ .{ 0, hello_msg }, .{ 3, open_msg }, .{ 0, open_msg } });
    for ([_]usize{ 1, 2, 7, 8, 9, 13, 64, 4096 }) |piece| {
        var storage: [256]u8 = undefined;
        var r: Reader = .init(&storage);
        var log: Log = .{};
        try testing.expectEqual(@as(?End, null), feed(&r, bytes, piece, &log));
        try testing.expectEqual(@as(usize, 3), log.n_messages);
        try testing.expectEqual(@as(usize, 0), log.n_unreadable);
        try testing.expectEqual(@as(u32, 0), log.last_channel); // the last one was on channel 0
    }
}

test "a message is on the channel its frame says" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const bytes = try frames(&w, &.{.{ 7, open_msg }});
    var storage: [64]u8 = undefined;
    var r: Reader = .init(&storage);
    @memcpy(r.spare()[0..bytes.len], bytes);
    r.filled(bytes.len);
    var scratch: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const item = r.next(fba.allocator());
    try testing.expectEqual(@as(u32, 7), item.message.channel);
    try testing.expect(item.message.msg.request.body == .open);
    try testing.expect(r.next(fba.allocator()) == .need_more);
}

test "a frame that does not read is unreadable, and the stream carries on after it" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    // {id:9, op:"teleport"}, then an open
    var body: mp.Writer = .{ .gpa = testing.allocator };
    defer body.deinit();
    try body.map(2);
    try body.str("id");
    try body.uint(9);
    try body.str("op");
    try body.str("teleport");
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(body.bytes().len), .big);
    std.mem.writeInt(u32, head[4..8], 4, .big);
    try bytes.appendSlice(testing.allocator, &head);
    try bytes.appendSlice(testing.allocator, body.bytes());
    try bytes.appendSlice(testing.allocator, try frames(&w, &.{.{ 0, open_msg }}));

    var storage: [256]u8 = undefined;
    var r: Reader = .init(&storage);
    var log: Log = .{};
    try testing.expectEqual(@as(?End, null), feed(&r, bytes.items, 5, &log));
    try testing.expectEqual(@as(usize, 1), log.n_unreadable);
    try testing.expectEqual(@as(usize, 1), log.n_messages); // the open after it
    // the unreadable one was the first: check its details by reading again
    var r2: Reader = .init(&storage);
    @memcpy(r2.spare()[0..bytes.items.len], bytes.items);
    r2.filled(bytes.items.len);
    var scratch: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const first = r2.next(fba.allocator());
    try testing.expectEqual(@as(u32, 4), first.unreadable.channel);
    try testing.expectEqual(@as(?message.Id, 9), first.unreadable.id);
    try testing.expectEqual(error.Unknown, first.unreadable.err);
}

test "a frame over the protocol's cap ends the stream at once, before its body, and keeps saying so" {
    var storage: [64]u8 = undefined;
    var r: Reader = .init(&storage);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, codec_mod.max_frame + 1, .big);
    @memcpy(r.spare()[0..4], &head);
    r.filled(4);
    var scratch: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try testing.expectEqual(End.frame_too_large, r.next(fba.allocator()).end);
    try testing.expectEqual(End.frame_too_large, r.next(fba.allocator()).end);
}

test "a frame that is allowed but cannot fit the buffer ends the stream instead of waiting for ever" {
    var storage: [32]u8 = undefined;
    var r: Reader = .init(&storage);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, 100, .big); // a 100-byte body in a 32-byte buffer
    @memcpy(r.spare()[0..4], &head);
    r.filled(4);
    var scratch: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try testing.expectEqual(End.frame_over_buffer, r.next(fba.allocator()).end);
    // a frame that exactly fits is not refused
    var exact: Reader = .init(storage[0..32]);
    std.mem.writeInt(u32, &head, 24, .big); // 8 + 24 = 32
    @memcpy(exact.spare()[0..4], &head);
    exact.filled(4);
    try testing.expect(exact.next(fba.allocator()) == .need_more);
}

test "the buffer is reused: a stream far longer than it goes through" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const one = try frames(&w, &.{.{ 0, open_msg }});
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    for (0..500) |_| try all.appendSlice(testing.allocator, one);
    var storage: [64]u8 = undefined; // room for two or three frames: it must compact
    var r: Reader = .init(&storage);
    var log: Log = .{};
    try testing.expectEqual(@as(?End, null), feed(&r, all.items, 11, &log));
    try testing.expectEqual(@as(usize, 500), log.n_messages);
}

test "what a message borrows stays valid until the next call" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const bytes = try frames(&w, &.{ .{ 0, hello_msg }, .{ 0, open_msg } });
    var storage: [128]u8 = undefined;
    var r: Reader = .init(&storage);
    @memcpy(r.spare()[0..bytes.len], bytes);
    r.filled(bytes.len);
    var scratch: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const first = r.next(fba.allocator());
    try testing.expectEqualStrings("test", first.message.msg.request.body.hello.client);
    const second = r.next(fba.allocator()); // the first frame is dropped now
    try testing.expect(second.message.msg.request.body == .open);
}

test "the codec set after hello is the one the next frames are read in" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const bytes = try frames(&w, &.{.{ 0, open_msg }});
    var storage: [64]u8 = undefined;
    var r: Reader = .init(&storage);
    r.codec = .wire; // the bytes are MessagePack: not a message of this codec
    @memcpy(r.spare()[0..bytes.len], bytes);
    r.filled(bytes.len);
    var scratch: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try testing.expectEqual(error.Malformed, r.next(fba.allocator()).unreadable.err);
    // and wire bytes are read as wire once the codec says so
    w.clear();
    try codec_mod.encodeOn(.wire, &w, 2, open_msg);
    var other: Reader = .init(&storage);
    other.codec = .wire;
    @memcpy(other.spare()[0..w.bytes().len], w.bytes());
    other.filled(w.bytes().len);
    const item = other.next(fba.allocator());
    try testing.expectEqual(@as(u32, 2), item.message.channel);
    try testing.expect(item.message.msg.request.body == .open);
}

test "random bytes in any pieces never panic, and the reader stays inside its buffer" {
    var prng = std.Random.DefaultPrng.init(0xf00d);
    const rnd = prng.random();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const good = try frames(&w, &.{ .{ 0, hello_msg }, .{ 1, open_msg } });
    for (0..300) |_| {
        var storage: [96]u8 = undefined;
        var r: Reader = .init(&storage);
        var log: Log = .{};
        var junk: [200]u8 = undefined;
        rnd.bytes(&junk);
        // sometimes a good stream with a few bytes damaged, sometimes pure noise
        const bytes: []u8 = if (rnd.boolean()) blk: {
            @memcpy(junk[0..good.len], good);
            for (0..3) |_| junk[rnd.uintLessThan(usize, good.len)] = rnd.int(u8);
            break :blk junk[0..good.len];
        } else junk[0..rnd.uintLessThan(usize, junk.len)];
        _ = feed(&r, bytes, 1 + rnd.uintLessThan(usize, 20), &log);
    }
}
