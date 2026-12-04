//! One connection's protocol as a value: frames in at any boundary, replies out. These tests are the specification of `conn.zig`.
const std = @import("std");
const editor = @import("editor");
const protocol = @import("protocol");
const support = @import("test_support.zig");
const hub_mod = @import("hub.zig");
const conn_mod = @import("conn.zig");

const testing = std.testing;
const mp = protocol.msgpack;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    hub: hub_mod.Hub,
    conn: *conn_mod.Connection,
    arena: std.heap.ArenaAllocator,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try editor.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.syn.enabled = false;
        fx.hub = hub_mod.Hub.init(testing.allocator);
        errdefer fx.hub.deinit();
        fx.conn = try conn_mod.Connection.create(testing.allocator);
        fx.arena = .init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.conn.destroy(&fx.hub);
        fx.hub.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// The replies the connection has written since the last call.
    fn replies(fx: *Fx) ![]support.Parsed {
        const got = try support.parseReplies(fx.arena.allocator(), fx.conn.output());
        fx.conn.written(fx.conn.output().len);
        return got;
    }

    fn send(fx: *Fx, id: protocol.Id, op: ?[]const u8, args: anytype) !void {
        var w: mp.Writer = .{ .gpa = testing.allocator };
        defer w.deinit();
        try support.requestBytes(&w, id, op, args);
        fx.conn.feed(&fx.hub, &fx.rt, w.bytes());
    }

    fn answerOf(fx: *Fx, r: support.Parsed) !support.Node {
        var cur = mp.Cursor.init(r.payload);
        return support.decode(fx.arena.allocator(), &cur);
    }
};

test "nothing is answered before hello; hello names the codec; then ops are answered by id" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();

    try fx.send(1, "session", .{ .name = "t" });
    var got = try fx.replies();
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(@as(protocol.Id, 1), got[0].id);
    try testing.expectEqual(protocol.ErrorCode.bad_request, got[0].code);
    try testing.expect(!fx.conn.closed);
    try testing.expect(fx.conn.peer.session == null);

    try fx.send(2, null, .{});
    got = try fx.replies();
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(@as(protocol.Id, 2), got[0].id);
    try testing.expect(got[0].kind == .hello);
    try testing.expectEqual(protocol.Codec.msgpack, got[0].codec);

    try fx.send(3, "session", .{ .name = "claude", .kind = "agent" });
    got = try fx.replies();
    try testing.expect(got[0].kind == .ext);
    const session = try fx.answerOf(got[0]);
    try testing.expectEqual(@as(i64, 1), try (try session.field("session")).num());
    try testing.expect(fx.conn.peer.session != null);

    try fx.send(4, "buffers", .{});
    got = try fx.replies();
    try testing.expectEqual(@as(protocol.Id, 4), got[0].id);
    const buffers = try fx.answerOf(got[0]);
    try testing.expectEqual(@as(usize, 1), (try (try buffers.field("buffers")).list()).len);
}

test "a second hello, an op's refusals and its failures each answer with their own error code" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.send(1, null, .{});
    _ = try fx.replies();

    try fx.send(2, null, .{});
    var got = try fx.replies();
    try testing.expectEqual(protocol.ErrorCode.bad_request, got[0].code);

    // no session yet
    try fx.send(3, "buffers", .{});
    got = try fx.replies();
    try testing.expectEqual(protocol.ErrorCode.bad_request, got[0].code);
    try testing.expectEqualStrings("no_session", got[0].text);

    try fx.send(4, "session", .{ .name = "t" });
    _ = try fx.replies();

    try fx.send(5, "insert", .{ .text = "x" }); // denied
    got = try fx.replies();
    try testing.expectEqual(protocol.ErrorCode.denied, got[0].code);

    try fx.send(6, "nonsense", .{});
    got = try fx.replies();
    try testing.expectEqual(protocol.ErrorCode.unsupported, got[0].code);

    try fx.send(7, "read", .{ .buffer = 9999 }); // failed, with the word as text
    got = try fx.replies();
    try testing.expectEqual(protocol.ErrorCode.failed, got[0].code);
    try testing.expectEqualStrings("no_such_buffer", got[0].text);

    try fx.send(8, "read", .{}); // a payload that does not read
    got = try fx.replies();
    try testing.expectEqual(protocol.ErrorCode.bad_request, got[0].code);
    try testing.expect(!fx.conn.closed); // none of these end the connection
}

test "a request that is not hello or an ext op is unsupported, and an ext with no payload is an empty map" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.send(1, null, .{});
    _ = try fx.replies();
    try fx.send(2, "session", .{ .name = "t" });
    _ = try fx.replies();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try protocol.codec.encode(.msgpack, &w, .{ .request = .{ .id = 3, .body = .open } });
    try protocol.codec.encode(.msgpack, &w, .{ .request = .{ .id = 4, .body = .{ .ext = .{ .op = "workspace" } } } });
    fx.conn.feed(&fx.hub, &fx.rt, w.bytes());
    const got = try fx.replies();
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(protocol.ErrorCode.unsupported, got[0].code);
    try testing.expect(got[1].kind == .ext);
}

test "frames in pieces of any size, and several in one piece, are the same as whole ones" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try support.requestBytes(&w, 1, null, .{});
    try support.requestBytes(&w, 2, "session", .{ .name = "t" });
    try support.requestBytes(&w, 3, "buffers", .{});
    try support.requestBytes(&w, 4, "workspace", .{});
    const all = try testing.allocator.dupe(u8, w.bytes());
    defer testing.allocator.free(all);

    for ([_]usize{ 1, 2, 3, 7, 64, all.len }) |piece| {
        var other: Fx = undefined;
        try other.init();
        defer other.deinit();
        var at: usize = 0;
        while (at < all.len) : (at += piece) other.conn.feed(&other.hub, &other.rt, all[at..@min(at + piece, all.len)]);
        const got = try other.replies();
        try testing.expectEqual(@as(usize, 4), got.len);
        for (got, 1..) |r, id| try testing.expectEqual(@as(protocol.Id, @intCast(id)), r.id);
        try testing.expect(got[3].kind == .ext);
        try testing.expect(!other.conn.closed);
    }
}

test "a frame too large to be a request ends the connection, and so does one announcing more than the protocol allows" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], conn_mod.max_request_frame, .big); // a body that cannot fit the reader's storage with its header
    std.mem.writeInt(u32, head[4..8], 0, .big);
    fx.conn.feed(&fx.hub, &fx.rt, &head);
    try testing.expect(fx.conn.closed);

    var big: Fx = undefined;
    try big.init();
    defer big.deinit();
    std.mem.writeInt(u32, head[0..4], 0xffff_ffff, .big);
    big.conn.feed(&big.hub, &big.rt, &head);
    try testing.expect(big.conn.closed);
}

test "a peer that asks and does not read is cut off when its replies pile up" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.send(1, null, .{});
    try fx.send(2, "session", .{ .name = "t" });
    fx.conn.written(fx.conn.output().len);
    // each `read` of a large buffer answers a megabyte; never reading them is what the cap is for
    const big = try testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = big });
    const id = (try fx.rt.open("big.txt")) orelse return error.NotOpened;
    var asked: usize = 0;
    while (!fx.conn.closed and asked < 64) : (asked += 1) try fx.send(@intCast(10 + asked), "read", .{ .buffer = id });
    try testing.expect(fx.conn.closed);
    try testing.expect(asked < 64);
    try testing.expect(fx.conn.output().len <= conn_mod.max_output_bytes + 2 * 1024 * 1024); // the cap holds to within one answer
}

test "a connection that ends takes its session with it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.send(1, null, .{});
    try fx.send(2, "session", .{ .name = "t" });
    try testing.expectEqual(@as(usize, 1), fx.hub.sessions.items.len);
    fx.hub.leave(&fx.conn.peer); // what `destroy` does, and the transport does when the socket closes
    try testing.expectEqual(@as(usize, 0), fx.hub.sessions.items.len);
}

test "any bytes in: random and damaged frames never panic, and the connection ends or goes on" {
    var prng = std.Random.DefaultPrng.init(0xc0ffee); // replay a failure by keeping this seed
    const rand = prng.random();
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var buf: [256]u8 = undefined;
    for (0..2000) |_| {
        const n = rand.uintLessThan(usize, buf.len + 1);
        rand.bytes(buf[0..n]);
        fx.conn.feed(&fx.hub, &fx.rt, buf[0..n]);
        fx.conn.written(fx.conn.output().len);
        if (fx.conn.closed) { // a new connection: the old one is over
            fx.conn.destroy(&fx.hub);
            fx.conn = try conn_mod.Connection.create(testing.allocator);
        }
    }
}

test "step answers one request at a time, so the loop that owns the editor can spend a budget on a connection" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try support.requestBytes(&w, 1, null, .{});
    try support.requestBytes(&w, 2, "session", .{ .name = "t" });
    for (3..8) |id| try support.requestBytes(&w, @intCast(id), "buffers", .{});
    try testing.expectEqual(w.bytes().len, fx.conn.accept(w.bytes())); // everything fits, and nothing is answered yet
    try testing.expectEqual(@as(usize, 0), fx.conn.output().len);

    var served: usize = 0;
    var bytes: usize = 0;
    while (true) {
        switch (fx.conn.step(&fx.hub, &fx.rt)) {
            .served => |n| {
                served += 1;
                bytes += n;
                try testing.expectEqual(bytes, fx.conn.output().len); // exactly the replies so far, and the count says how much this one added
            },
            .none => break,
            .closed => return error.Closed,
        }
    }
    try testing.expectEqual(@as(usize, 7), served);
    const got = try fx.replies();
    try testing.expectEqual(@as(usize, 7), got.len);

    // a frame that cannot be carried ends the connection through `step` too
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], conn_mod.max_request_frame, .big);
    std.mem.writeInt(u32, head[4..8], 0, .big);
    _ = fx.conn.accept(&head);
    try testing.expect(fx.conn.step(&fx.hub, &fx.rt) == .closed);
    try testing.expect(fx.conn.closed);
}

test "accept takes what fits and says how much, and what is left is the caller's to offer again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const big = try testing.allocator.alloc(u8, conn_mod.max_request_frame * 2);
    defer testing.allocator.free(big);
    @memset(big, 0);
    // zeros are not a frame (a length of 0 and channel 0 is an empty body): what matters here is how much was taken
    const took = fx.conn.accept(big);
    try testing.expect(took > 0 and took <= conn_mod.max_request_frame);
    try testing.expect(took < big.len);
}

test "a connection that is refused answers its first request with the reason, denied, and ends" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.conn.refusing = "paused: the user has disconnected agents";
    try fx.send(1, null, .{}); // the hello is where an adapter first finds out
    const got = try fx.replies();
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(protocol.ErrorCode.denied, got[0].code);
    try testing.expectEqualStrings("paused: the user has disconnected agents", got[0].text);
    try testing.expect(fx.conn.closed);
    try testing.expect(fx.conn.peer.session == null); // it never became a session
}
