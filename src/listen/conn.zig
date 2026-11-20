//! One connection's protocol, as a value: bytes in, reply bytes out, no socket and no thread. The transport (`transport.zig`) moves bytes between a socket and a `Connection`
//! on the editor's thread; tests feed it bytes directly, as `src/tui/embed_test.zig` does a service.
//!
//! What it speaks: `hello` first (the protocol version is checked and the codec named, as `embed.Service` does), then `ext` requests, each handed to `ops.answer` with the
//! connection's `Peer`. Every other request is `unsupported`. It never blocks and never writes anywhere but its own output buffer.
const std = @import("std");
const editor = @import("editor");
const protocol = @import("protocol");
const hub_mod = @import("hub.zig");
const ops = @import("ops.zig");

const mp = protocol.msgpack;

/// The largest frame a peer may send, header included. Requests are small (an op's name and a map of a few keys), so this is generous; a frame over it ends the connection
/// (`Reader` says `frame_over_buffer`) instead of being buffered.
pub const max_request_frame: usize = 64 * 1024;

/// The most reply bytes a connection may have waiting to be written. A peer that asks and does not read is cut off here, rather than made to cost the editor memory without
/// end: an answer is at most a few MiB (`ops.max_read_bytes`), so this holds a few of them.
pub const max_output_bytes: usize = 8 * 1024 * 1024;

pub const Connection = struct {
    gpa: std.mem.Allocator,
    storage: []u8,
    reader: protocol.reader.Reader,
    peer: hub_mod.Peer = .{},
    codec: protocol.Codec = .msgpack,
    said_hello: bool = false,
    /// The connection is turned away (the user has disconnected agents and refuses new ones): every request, the hello first, is answered `denied` with this as its text, and the
    /// connection ends. An adapter that reads the text can tell its agent why.
    refusing: ?[]const u8 = null,
    /// The connection must end: what was queued is still written, then the socket is closed.
    closed: bool = false,
    out: mp.Writer,

    pub fn create(gpa: std.mem.Allocator) std.mem.Allocator.Error!*Connection {
        const c = try gpa.create(Connection);
        errdefer gpa.destroy(c);
        const storage = try gpa.alloc(u8, max_request_frame);
        c.* = .{ .gpa = gpa, .storage = storage, .reader = .init(storage), .out = .{ .gpa = gpa } };
        return c;
    }

    /// Ends the connection's session (the others are told it left) and frees it.
    pub fn destroy(c: *Connection, hub: *hub_mod.Hub) void {
        hub.leave(&c.peer);
        c.out.deinit();
        c.gpa.free(c.storage);
        c.gpa.destroy(c);
    }

    /// What `step` did.
    pub const Step = union(enum) {
        /// Nothing whole is held: offer more bytes.
        none,
        /// One request was answered; the reply bytes it added to the output.
        served: usize,
        /// The connection cannot go on (a frame that cannot be carried, or too many replies waiting); what is queued is still to be written.
        closed,
    };

    /// Takes as many of the bytes a peer sent as fit, and says how many (the rest is the caller's to offer again). Answers nothing: that is `step`.
    pub fn accept(c: *Connection, bytes: []const u8) usize {
        if (c.closed or bytes.len == 0) return 0;
        const room = c.reader.spare();
        const n = @min(room.len, bytes.len);
        if (n > 0) {
            @memcpy(room[0..n], bytes[0..n]);
            c.reader.filled(n);
        }
        return n;
    }

    /// Answers one request, if a whole one is held, into the output. The loop that owns the editor calls it as often as its budget allows (`transport.zig`): a connection
    /// that sends faster than that waits, and the others are not made to.
    pub fn step(c: *Connection, hub: *hub_mod.Hub, rt: *editor.Runtime) Step {
        if (c.closed) return .closed;
        // the arrays of a request are built here: a request is a name and a small map, so this is plenty, and a message that does not fit is `unreadable`
        var scratch: [16 * 1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        var handler: Handler = .{ .c = c, .hub = hub, .rt = rt };
        const before = c.out.bytes().len;
        switch (c.reader.next(fba.allocator())) {
            .message => |m| handler.message(m.channel, m.msg),
            .unreadable => |u| handler.unreadable(u.channel, u.id, u.err),
            .need_more => return .none,
            .end => {
                c.closed = true;
                return .closed;
            },
        }
        if (handler.failed or c.out.bytes().len > max_output_bytes) c.closed = true;
        if (c.closed) return .closed;
        return .{ .served = c.out.bytes().len - before };
    }

    /// Takes the bytes a peer sent, in any pieces, and answers every request they complete into the output: `accept` and `step` until nothing is left. For a caller with no
    /// budget to keep (the tests). A frame that cannot be carried or an output past `max_output_bytes` sets `closed`.
    pub fn feed(c: *Connection, hub: *hub_mod.Hub, rt: *editor.Runtime, bytes: []const u8) void {
        var rest = bytes;
        while (!c.closed) {
            const n = c.accept(rest);
            rest = rest[n..];
            var progressed = n > 0;
            while (true) switch (c.step(hub, rt)) {
                .served => progressed = true,
                .none => break,
                .closed => return,
            };
            if (rest.len == 0) return;
            if (!progressed) { // the storage is full of something that is not a frame, and nothing was taken
                c.closed = true;
                return;
            }
        }
    }

    /// The reply bytes waiting to be written.
    pub fn output(c: *const Connection) []const u8 {
        return c.out.bytes();
    }

    /// The first `n` bytes of the output were written.
    pub fn written(c: *Connection, n: usize) void {
        const len = c.out.buf.items.len;
        if (n >= len) {
            c.out.clear();
            return;
        }
        std.mem.copyForwards(u8, c.out.buf.items[0 .. len - n], c.out.buf.items[n..]);
        c.out.shrink(len - n);
    }

    fn reply(c: *Connection, id: protocol.Id, result: protocol.Result) !void {
        try protocol.codec.encodeOn(c.codec, &c.out, protocol.own_channel, .{ .reply = .{ .id = id, .result = result } });
    }

    fn fail(c: *Connection, id: protocol.Id, code: protocol.ErrorCode, text: []const u8) !void {
        try c.reply(id, .{ .err = .{ .code = code, .text = text } });
    }

    fn request(c: *Connection, hub: *hub_mod.Hub, rt: *editor.Runtime, req: protocol.Request) !void {
        if (c.refusing) |why| {
            c.closed = true;
            return c.fail(req.id, .denied, why);
        }
        switch (req.body) {
            .hello => |h| {
                if (c.said_hello) return c.fail(req.id, .bad_request, "hello_again");
                if (!protocol.speaks(h.proto)) return c.fail(req.id, .unsupported, "proto");
                c.codec = protocol.codec.negotiate(h.codecs, &.{.msgpack}) orelse .msgpack;
                c.said_hello = true;
                // what a tool offers (a picture, children, files) is nothing of this: it offers ops, which `ext` carries
                try c.reply(req.id, .{ .ok = .{ .hello = .{ .tool = "fugon", .codec = c.codec } } });
            },
            .ext => |ext| {
                if (!c.said_hello) return c.fail(req.id, .bad_request, "hello_first");
                try c.op(hub, rt, req.id, ext);
            },
            else => {
                if (!c.said_hello) return c.fail(req.id, .bad_request, "hello_first");
                try c.fail(req.id, .unsupported, "");
            },
        }
    }

    fn op(c: *Connection, hub: *hub_mod.Hub, rt: *editor.Runtime, id: protocol.Id, e: protocol.Ext) !void {
        var result: mp.Writer = .{ .gpa = c.gpa };
        defer result.deinit();
        // no payload is an empty map: `nil` stands for "none" in the protocol, and an op with nothing to say is asked with `{}`
        const payload: []const u8 = if (e.payload.len == 0) "\x80" else e.payload;
        const outcome = ops.answer(hub, &c.peer, rt, c.gpa, e.op, payload, &result) catch |err| switch (err) {
            error.BadPayload => return c.fail(id, .bad_request, ""),
            error.TooLarge => return c.fail(id, .failed, "too_big"),
            error.OutOfMemory => return error.OutOfMemory,
        };
        switch (outcome) {
            .ok => c.reply(id, .{ .ok = .{ .ext = .{ .op = e.op, .payload = result.bytes() } } }) catch |err| switch (err) {
                // the payload fits, but the reply that frames it does not
                error.FrameTooLarge => return c.fail(id, .failed, "too_big"),
                else => |other| return other,
            },
            .unknown => try c.fail(id, .unsupported, ""),
            .no_session => try c.fail(id, .bad_request, "no_session"),
            .denied => try c.fail(id, .denied, ""),
            .failed => |why| try c.fail(id, .failed, why),
        }
    }
};

/// What `Reader.drain` hands each message to.
const Handler = struct {
    c: *Connection,
    hub: *hub_mod.Hub,
    rt: *editor.Runtime,
    /// Out of memory, or a reply that cannot be written: the connection ends.
    failed: bool = false,

    pub fn message(h: *Handler, channel: protocol.Channel, m: protocol.Message) void {
        // a peer speaks on channel 0, the only one this service has; a frame on another is not for it
        if (channel != protocol.own_channel) return;
        switch (m) {
            .request => |req| h.c.request(h.hub, h.rt, req) catch {
                h.failed = true;
            },
            .reply, .event => {},
        }
        h.c.reader.codec = h.c.codec; // what `hello` named is what the next frames are in
    }

    pub fn unreadable(h: *Handler, channel: protocol.Channel, id: ?protocol.Id, _: protocol.codec.DecodeError) void {
        if (channel != protocol.own_channel) return;
        const rid = id orelse return; // no id: there is nothing to answer
        h.c.fail(rid, .bad_request, "") catch {
            h.failed = true;
        };
    }
};
