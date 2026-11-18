//! The seam: one function to write a message, one to read it, and the framing around them. Above this file a
//! tool, a host or a presenter handles typed messages and never sees which codec carries them.
//!
//! A message travels as a **frame**: an 8-byte header, then the body (one message in the codec's form):
//!
//! ```
//! [ length: u32, big-endian ][ channel: u32, big-endian ][ body: `length` bytes ]
//! ```
//!
//! `length` counts the body only. `channel` says which conversation of the connection the frame belongs to (0
//! is the process on the other end; see `message.Channel`); it is below the codec, so the typed messages
//! never carry it. A body over `max_frame` (16 MiB) is refused: the connection should end, because the length
//! says nothing safe about where the next frame starts, and that is known as soon as the 4 length bytes are
//! there. The first message of a connection is `hello`, always in MessagePack and always on channel 0, and it
//! names the codec for everything after it.
//!
//! The codec is a union picked by a `switch`: no vtable, and a codec this machine cannot speak (`wire` on a
//! big-endian host) is an error value, not a hole.
const std = @import("std");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const msgpack_codec = @import("msgpack_codec.zig");
const wire = @import("wire.zig");

/// The largest body a frame may carry (16 MiB); a frame longer than this ends the connection.
pub const max_frame: u32 = 16 * 1024 * 1024;

/// The bytes before a frame's body: the length, then the channel.
pub const header_len = 8;

/// Everything `decode` can fail with: the MessagePack errors (`wire`'s are mapped onto them: a body that is
/// not a message of the codec is `Malformed`, a tag it does not know is `Unknown`), or a codec this machine
/// cannot speak.
pub const DecodeError = msgpack_codec.DecodeError || error{UnsupportedCodec};
/// Why a message could not be written: no codec, a body over `max_frame`, a thing the codec's layout cannot
/// say, or out of memory.
pub const EncodeError = error{ UnsupportedCodec, FrameTooLarge, Unrepresentable, OutOfMemory };

/// What a service answers a `hello` with: the first codec of `offered` (the host's, best first) that is also
/// one of `mine` and that this machine can speak, or null when there is none (the service answers
/// `unsupported`).
pub fn negotiate(offered: []const message.Codec, mine: []const message.Codec) ?message.Codec {
    return negotiateWith(offered, mine, wire.available);
}

/// `negotiate` with whether this machine can speak `wire` given (for the test that a host that cannot is not
/// offered it).
pub fn negotiateWith(
    offered: []const message.Codec,
    mine: []const message.Codec,
    can_wire: bool,
) ?message.Codec {
    for (offered) |o| {
        if (o == .wire and !can_wire) continue;
        for (mine) |m| if (m == o) return o;
    }
    return null;
}

/// Whether this machine can speak `codec`: `msgpack` always, `wire` on a little-endian host.
pub fn available(codec: message.Codec) bool {
    return switch (codec) {
        .msgpack => true,
        .wire => wire.available,
    };
}

/// Appends `m` to `w`, framed, on channel 0 (`message.own_channel`): what every tool that hosts no children
/// writes. On an error `w` is left as it was. `w.limit` bounds the whole buffer (every frame in it), not one
/// frame: a writer that is flushed and cleared per message never reaches it, and one that queues past it
/// refuses with `FrameTooLarge`.
pub fn encode(codec: message.Codec, w: *mp.Writer, m: message.Message) EncodeError!void {
    return encodeOn(codec, w, message.own_channel, m);
}

/// Like `encode`, on `channel`. A service host writes a child's messages with this.
pub fn encodeOn(
    codec: message.Codec,
    w: *mp.Writer,
    channel: message.Channel,
    m: message.Message,
) EncodeError!void {
    const start = w.buf.items.len;
    errdefer w.buf.shrinkRetainingCapacity(start);
    try w.buf.appendNTimes(w.gpa, 0, header_len); // the length and the channel, filled in below
    switch (codec) {
        .msgpack => msgpack_codec.write(w, m) catch |e| return if (e == error.TooLarge)
            error.FrameTooLarge
        else
            error.OutOfMemory,
        .wire => if (!wire.available)
            return error.UnsupportedCodec
        else
            wire.write(w, m) catch |e| return switch (e) {
                error.TooLarge => error.FrameTooLarge,
                error.Unrepresentable => error.Unrepresentable,
                error.OutOfMemory => error.OutOfMemory,
            },
    }
    const body_len = w.buf.items.len - start - header_len;
    if (body_len > max_frame) return error.FrameTooLarge;
    // The check above keeps `body_len` under 16 MiB, so it fits a u32.
    std.mem.writeInt(u32, w.buf.items[start..][0..4], @intCast(body_len), .big);
    std.mem.writeInt(u32, w.buf.items[start + 4 ..][0..4], channel, .big);
}

/// Reads one message from a frame's body (`next`'s `body`). Strings in the result borrow from `body`; the
/// arrays of a message (lines, runs, classes) come from `alloc`, which should be a bump allocator reset per
/// message.
pub fn decode(codec: message.Codec, body: []const u8, alloc: std.mem.Allocator) DecodeError!message.Message {
    return switch (codec) {
        .msgpack => msgpack_codec.read(body, alloc),
        .wire => if (!wire.available)
            error.UnsupportedCodec
        else
            wire.read(body, alloc) catch |e| switch (e) {
                error.BadMessage, error.BadValue => error.Malformed,
                error.UnknownTag => error.Unknown,
                error.OutOfMemory => error.OutOfMemory,
            },
    };
}

/// The id of a message whose body could not be read, so that a request can be answered with an error instead
/// of left waiting. Null when the bytes do not get as far as an id (or for an event, which has none).
pub fn peekId(codec: message.Codec, body: []const u8) ?message.Id {
    return switch (codec) {
        .msgpack => msgpack_codec.peekId(body),
        .wire => wire.peekId(body),
    };
}

/// What `next` found at the front of a buffer: a whole frame, a need for more bytes, or a length that ends
/// the connection.
pub const Next = union(enum) {
    /// A whole frame: its channel, its body, and how many bytes of the buffer it took (the header too).
    frame: struct { channel: message.Channel, body: []const u8, used: usize },
    /// Not all there yet: read more.
    need_more,
    /// The length says more than `max_frame`: end the connection.
    too_large,
};

/// Whether `buf` begins with one whole frame. Never reads past what is there, and never trusts the length
/// before checking it: a length over `max_frame` is `too_large` as soon as its 4 bytes are there, before the
/// channel or any body has arrived.
pub fn next(buf: []const u8) Next {
    if (buf.len < 4) return .need_more;
    const len = std.mem.readInt(u32, buf[0..4], .big);
    // Before the channel or any body has arrived: the length alone says the connection cannot be saved.
    if (len > max_frame) return .too_large;
    if (buf.len < header_len) return .need_more;
    const body_len: usize = len;
    if (buf.len - header_len < body_len) return .need_more;
    const channel = std.mem.readInt(u32, buf[4..8], .big);
    return .{ .frame = .{
        .channel = channel,
        .body = buf[header_len..][0..body_len],
        .used = header_len + body_len,
    } };
}
