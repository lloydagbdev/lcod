//! The listener on a real unix socket in a temporary directory: a peer connects, speaks the protocol, and leaves; the directory is private; a stuck or hostile peer costs the
//! editor's thread nothing. The test thread plays the editor's loop (`serve`), a client thread plays the peer. Linux only: elsewhere `start` refuses and these tests pass over.
const std = @import("std");
const builtin = @import("builtin");
const editor = @import("editor");
const protocol = @import("protocol");
const support = @import("test_support.zig");
const hub_mod = @import("hub.zig");
const transport = @import("transport.zig");

const testing = std.testing;
const mp = protocol.msgpack;

fn ring(ctx: ?*anyopaque) void {
    const count: *std.atomic.Value(usize) = @ptrCast(@alignCast(ctx.?));
    _ = count.fetchAdd(1, .monotonic);
}

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    hub: hub_mod.Hub,
    rung: std.atomic.Value(usize),
    t: *transport.Transport,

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
        fx.rung = .init(0);
        fx.t = try transport.Transport.start(testing.allocator, testing.io, fx.root, fx.root, .{ .ctx = &fx.rung, .call = ring });
    }

    fn deinit(fx: *Fx) void {
        fx.t.stop(&fx.hub);
        fx.hub.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// The editor's loop until `done` (or five seconds, which is a failure).
    fn serveUntil(fx: *Fx, done: *const std.atomic.Value(bool)) !void {
        var waited: usize = 0;
        while (!done.load(.acquire)) : (waited += 1) {
            if (waited > 5000) return error.TimedOut;
            fx.t.serve(&fx.hub, &fx.rt);
            testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }

    /// The editor's loop until `check` is true.
    fn serveWhile(fx: *Fx, comptime check: fn (*Fx) bool) !void {
        var waited: usize = 0;
        while (!check(fx)) : (waited += 1) {
            if (waited > 5000) return error.TimedOut;
            fx.t.serve(&fx.hub, &fx.rt);
            testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }
};

/// A peer that writes some frames at once, then reads until it has `expect` replies (or the connection ends).
const Scripted = struct {
    path: []const u8,
    frames: []const u8,
    expect: usize,
    arena: std.heap.ArenaAllocator,
    replies: []support.Parsed = &.{},
    /// How the connection ended, if it did before the replies were all in.
    failure: ?[]const u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn init(path: []const u8, frames: []const u8, expect: usize) Scripted {
        return .{ .path = path, .frames = frames, .expect = expect, .arena = .init(testing.allocator) };
    }

    fn deinit(s: *Scripted) void {
        s.arena.deinit();
    }

    fn run(s: *Scripted) void {
        s.work() catch |e| {
            s.failure = @errorName(e);
        };
        s.done.store(true, .release);
    }

    fn work(s: *Scripted) !void {
        const address = try std.Io.net.UnixAddress.init(s.path);
        const stream = try address.connect(testing.io);
        defer stream.close(testing.io);
        if (s.frames.len > 0) {
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(testing.io, &wbuf);
            try w.interface.writeAll(s.frames);
            try w.interface.flush();
        }
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(testing.allocator);
        var chunk: [4096]u8 = undefined;
        while (s.replies.len < s.expect) {
            var data = [_][]u8{&chunk};
            const n = try stream.read(testing.io, &data);
            if (n == 0) return error.ConnectionEnded;
            try raw.appendSlice(testing.allocator, chunk[0..n]);
            // whole frames only: a partial one is read again with more
            s.replies = support.parseReplies(s.arena.allocator(), raw.items) catch |e| switch (e) {
                error.TruncatedFrame => continue,
                else => return e,
            };
        }
    }
};

fn script(w: *mp.Writer, steps: []const struct { []const u8, []const u8 }) !void {
    for (steps, 1..) |step, id| {
        if (step[0].len == 0) {
            try support.requestBytes(w, @intCast(id), null, .{});
        } else if (std.mem.eql(u8, step[1], "session")) {
            try support.requestBytes(w, @intCast(id), step[0], .{ .name = "peer", .kind = "agent" });
        } else {
            try support.requestBytes(w, @intCast(id), step[0], .{});
        }
    }
}

test "a peer connects, says hello and session, reads the buffers, and its session ends when it leaves" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try script(&w, &.{ .{ "", "" }, .{ "session", "session" }, .{ "buffers", "" }, .{ "workspace", "" } });
    var peer = Scripted.init(fx.t.socketPath(), w.bytes(), 4);
    defer peer.deinit();
    const th = try std.Thread.spawn(.{}, Scripted.run, .{&peer});
    try fx.serveUntil(&peer.done);
    th.join();
    try testing.expectEqual(@as(?[]const u8, null), peer.failure);
    try testing.expectEqual(@as(usize, 4), peer.replies.len);
    try testing.expect(peer.replies[0].kind == .hello);
    for (peer.replies[1..]) |r| try testing.expect(r.kind == .ext);
    try testing.expect(fx.rung.load(.monotonic) > 0); // the doorbell rang

    // the peer closed its end: the editor's loop sees it and the session is gone
    try fx.serveWhile(struct {
        fn gone(f: *Fx) bool {
            return f.hub.sessions.items.len == 0;
        }
    }.gone);
}

test "the directory and the socket are the user's alone, the info file says what is served, and stopping removes them" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    const dir = try std.fmt.allocPrint(testing.allocator, "{s}/fugon", .{fx.root});
    defer testing.allocator.free(dir);
    const sock = try testing.allocator.dupe(u8, fx.t.socketPath());
    defer testing.allocator.free(sock);
    const info = try std.fmt.allocPrint(testing.allocator, "{s}.info", .{sock[0 .. sock.len - ".sock".len]});
    defer testing.allocator.free(info);

    const cwd = std.Io.Dir.cwd();
    const dir_stat = try cwd.statFile(testing.io, dir, .{});
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(dir_stat.permissions.toMode() & 0o077)));
    const sock_stat = try cwd.statFile(testing.io, sock, .{});
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(sock_stat.permissions.toMode() & 0o077)));
    const info_stat = try cwd.statFile(testing.io, info, .{});
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(info_stat.permissions.toMode() & 0o077)));
    const text = try cwd.readFileAlloc(testing.io, info, testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    const want_root = try std.fmt.allocPrint(testing.allocator, "root={s}\n", .{fx.root});
    defer testing.allocator.free(want_root);
    try testing.expect(std.mem.indexOf(u8, text, want_root) != null);
    const want_socket = try std.fmt.allocPrint(testing.allocator, "socket={s}\n", .{sock});
    defer testing.allocator.free(want_socket);
    try testing.expect(std.mem.indexOf(u8, text, want_socket) != null);
    try testing.expect(std.mem.startsWith(u8, text, "pid="));

    fx.t.stop(&fx.hub);
    try testing.expectError(error.FileNotFound, cwd.statFile(testing.io, sock, .{}));
    try testing.expectError(error.FileNotFound, cwd.statFile(testing.io, info, .{}));
    // `deinit` stops again, so give it a transport to stop
    fx.t = try transport.Transport.start(testing.allocator, testing.io, fx.root, fx.root, .{ .ctx = &fx.rung, .call = ring });
    fx.deinit();
}

test "a directory that others may enter, or that is not a directory, is not used" {
    if (!transport.supported) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rung: std.atomic.Value(usize) = .init(0);
    const wake: transport.Wake = .{ .ctx = &rung, .call = ring };

    try tmp.dir.createDir(testing.io, "fugon", .fromMode(0o755));
    try tmp.dir.setFilePermissions(testing.io, "fugon", .fromMode(0o755), .{});
    try testing.expectError(error.UnsafeDirectory, transport.Transport.start(testing.allocator, testing.io, root, root, wake));
    try tmp.dir.setFilePermissions(testing.io, "fugon", .fromMode(0o770), .{});
    try testing.expectError(error.UnsafeDirectory, transport.Transport.start(testing.allocator, testing.io, root, root, wake));
    try tmp.dir.setFilePermissions(testing.io, "fugon", .fromMode(0o700), .{});
    var hub = hub_mod.Hub.init(testing.allocator);
    defer hub.deinit();
    const ok = try transport.Transport.start(testing.allocator, testing.io, root, root, wake); // the same directory, made private, is used
    ok.stop(&hub);

    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(testing.io, .{ .sub_path = "fugon", .data = "a file" });
    const other_root = try other.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(other_root);
    try testing.expectError(error.UnsafeDirectory, transport.Transport.start(testing.allocator, testing.io, other_root, other_root, wake));
}

test "a socket path too long for a unix socket is refused, not cut" {
    if (!transport.supported) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [100]u8 = undefined;
    @memset(&name, 'd');
    try tmp.dir.createDir(testing.io, &name, .default_dir);
    const long = try tmp.dir.realPathFileAlloc(testing.io, &name, testing.allocator);
    defer testing.allocator.free(long);
    var rung: std.atomic.Value(usize) = .init(0);
    try testing.expectError(error.NameTooLong, transport.Transport.start(testing.allocator, testing.io, long, "/", .{ .ctx = &rung, .call = ring }));
}

test "a peer that has sent half a frame costs the editor's loop nothing, and the others are served" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the stuck one: a header that promises a body, and no body
    var half: [8]u8 = undefined;
    std.mem.writeInt(u32, half[0..4], 100, .big);
    std.mem.writeInt(u32, half[4..8], 0, .big);
    var stuck = Scripted.init(fx.t.socketPath(), half[0..6], 1);
    defer stuck.deinit();
    const stuck_thread = try std.Thread.spawn(.{}, Scripted.run, .{&stuck});

    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try script(&w, &.{ .{ "", "" }, .{ "session", "session" }, .{ "buffers", "" } });
    var peer = Scripted.init(fx.t.socketPath(), w.bytes(), 3);
    defer peer.deinit();
    const th = try std.Thread.spawn(.{}, Scripted.run, .{&peer});
    var turns: usize = 0;
    while (!peer.done.load(.acquire)) : (turns += 1) {
        if (turns > 5000) return error.TimedOut;
        const before = std.Io.Clock.awake.now(testing.io).nanoseconds;
        fx.t.serve(&fx.hub, &fx.rt);
        // no turn of the loop waited on the stuck peer
        try testing.expect(std.Io.Clock.awake.now(testing.io).nanoseconds - before < 500 * std.time.ns_per_ms);
        testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    th.join();
    try testing.expectEqual(@as(?[]const u8, null), peer.failure);
    try testing.expectEqual(@as(usize, 3), peer.replies.len);

    // ending the editor ends the stuck connection
    fx.t.stop(&fx.hub);
    stuck_thread.join();
    try testing.expect(stuck.failure != null);
    fx.t = try transport.Transport.start(testing.allocator, testing.io, fx.root, fx.root, .{ .ctx = &fx.rung, .call = ring });
}

test "bytes that are not the protocol end that connection and no other" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var junk: [64]u8 = undefined;
    @memset(&junk, 0xff); // a length of 4 GiB: more than the protocol allows
    var bad = Scripted.init(fx.t.socketPath(), &junk, 1);
    defer bad.deinit();
    const bad_thread = try std.Thread.spawn(.{}, Scripted.run, .{&bad});
    try fx.serveUntil(&bad.done);
    bad_thread.join();
    try testing.expect(bad.failure != null); // the connection ended with no reply

    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try script(&w, &.{ .{ "", "" }, .{ "session", "session" } });
    var good = Scripted.init(fx.t.socketPath(), w.bytes(), 2);
    defer good.deinit();
    const good_thread = try std.Thread.spawn(.{}, Scripted.run, .{&good});
    try fx.serveUntil(&good.done);
    good_thread.join();
    try testing.expectEqual(@as(?[]const u8, null), good.failure);
}

test "only so many connections at once: the next is closed on arrival" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const address = try std.Io.net.UnixAddress.init(fx.t.socketPath());
    var held: [transport.max_connections]std.Io.net.Stream = undefined;
    for (&held) |*s| s.* = try address.connect(testing.io);
    defer for (held) |s| s.close(testing.io);
    // the accept thread takes them in order; the one past the limit is closed by it, and a read says so
    const extra = try address.connect(testing.io);
    defer extra.close(testing.io);
    var chunk: [16]u8 = undefined;
    var data = [_][]u8{&chunk};
    const n = extra.read(testing.io, &data) catch 0;
    try testing.expectEqual(@as(usize, 0), n);
}

test "stopping with peers connected returns promptly and the peers see the connection end" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try script(&w, &.{ .{ "", "" }, .{ "session", "session" } });
    // expects more replies than it will get: it is waiting when the editor ends
    var peer = Scripted.init(fx.t.socketPath(), w.bytes(), 5);
    defer peer.deinit();
    const th = try std.Thread.spawn(.{}, Scripted.run, .{&peer});
    var turns: usize = 0;
    while (fx.hub.sessions.items.len < 1 and turns < 3000) : (turns += 1) {
        fx.t.serve(&fx.hub, &fx.rt);
        testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    const began = std.Io.Clock.awake.now(testing.io).nanoseconds;
    fx.t.stop(&fx.hub);
    const took = std.Io.Clock.awake.now(testing.io).nanoseconds - began;
    th.join();
    try testing.expect(took < 3 * std.time.ns_per_s);
    try testing.expect(peer.failure != null);
    try testing.expectEqual(@as(usize, 0), fx.hub.sessions.items.len);
    fx.t = try transport.Transport.start(testing.allocator, testing.io, fx.root, fx.root, .{ .ctx = &fx.rung, .call = ring });
    fx.deinit();
}

/// One peer that asks `count` times, after the hello and the session, for `op` with `args`.
fn flood(w: *mp.Writer, count: usize, op: []const u8, args: anytype) !void {
    try support.requestBytes(w, 1, null, .{});
    try support.requestBytes(w, 2, "session", .{ .name = "flood", .kind = "script" });
    for (0..count) |i| try support.requestBytes(w, @intCast(3 + i), op, args);
}

test "a flood from every connection costs a turn of the editor's loop a bounded amount of work, and everyone is still answered" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const per_peer = 150;
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try flood(&w, per_peer, "buffers", .{});
    var peers: [transport.max_connections]Scripted = undefined;
    var threads: [transport.max_connections]std.Thread = undefined;
    for (&peers) |*p| p.* = Scripted.init(fx.t.socketPath(), w.bytes(), per_peer + 2);
    defer for (&peers) |*p| p.deinit();
    for (&peers, &threads) |*p, *th| th.* = try std.Thread.spawn(.{}, Scripted.run, .{p});

    var turns: usize = 0;
    var most_requests: usize = 0;
    var longest_ns: i96 = 0;
    while (true) : (turns += 1) {
        if (turns > 20_000) return error.TimedOut;
        var all_done = true;
        for (&peers) |*p| {
            if (!p.done.load(.acquire)) all_done = false;
        }
        if (all_done) break;
        const began = std.Io.Clock.awake.now(testing.io).nanoseconds;
        fx.t.serve(&fx.hub, &fx.rt);
        longest_ns = @max(longest_ns, std.Io.Clock.awake.now(testing.io).nanoseconds - began);
        most_requests = @max(most_requests, fx.t.last_turn_requests);
        testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    for (&threads) |*th| th.join();
    // no turn did more than its budget, and none was long: a keystroke waits for at most that
    try testing.expect(most_requests <= transport.max_requests_per_turn);
    try testing.expect(most_requests > 0);
    try testing.expect(longest_ns < 200 * std.time.ns_per_ms);
    // and nobody was starved: every peer got every answer
    for (&peers) |*p| {
        try testing.expectEqual(@as(?[]const u8, null), p.failure);
        try testing.expectEqual(@as(usize, per_peer + 2), p.replies.len);
    }
    try testing.expectEqual(@as(u64, transport.max_connections * (per_peer + 2)), fx.t.served_total);
}

test "answers that carry a lot of text are paid for in bytes, so a few of them fill a turn" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const text = try testing.allocator.alloc(u8, 3 * 1024 * 1024);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = text });
    const id = (try fx.rt.open("big.txt")) orelse return error.NotOpened;
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try flood(&w, 8, "read", .{ .buffer = id }); // eight answers of a megabyte each
    var peer = Scripted.init(fx.t.socketPath(), w.bytes(), 10);
    defer peer.deinit();
    const th = try std.Thread.spawn(.{}, Scripted.run, .{&peer});
    var turns_with_work: usize = 0;
    var most_bytes: usize = 0;
    var spins: usize = 0;
    while (!peer.done.load(.acquire)) : (spins += 1) {
        if (spins > 20_000) return error.TimedOut;
        fx.t.serve(&fx.hub, &fx.rt);
        if (fx.t.last_turn_requests > 0) turns_with_work += 1;
        most_bytes = @max(most_bytes, fx.t.last_turn_bytes);
        testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    th.join();
    try testing.expectEqual(@as(?[]const u8, null), peer.failure);
    try testing.expectEqual(@as(usize, 10), peer.replies.len);
    // a turn stops taking requests once it has produced the budget: at most one answer more than that
    try testing.expect(most_bytes <= transport.max_answer_bytes_per_turn + 2 * 1024 * 1024);
    try testing.expect(turns_with_work >= 4); // eight megabytes did not go in one or two turns
}

test "dropAll closes every connection and ends their sessions, and the peers see it; they can connect again" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try script(&w, &.{ .{ "", "" }, .{ "session", "session" } });
    // two peers that attach and then wait for more than they will get
    var a = Scripted.init(fx.t.socketPath(), w.bytes(), 5);
    defer a.deinit();
    var b = Scripted.init(fx.t.socketPath(), w.bytes(), 5);
    defer b.deinit();
    const ta = try std.Thread.spawn(.{}, Scripted.run, .{&a});
    const tb = try std.Thread.spawn(.{}, Scripted.run, .{&b});
    try fx.serveWhile(struct {
        fn both(f: *Fx) bool {
            return f.hub.sessions.items.len == 2;
        }
    }.both);
    try testing.expectEqual(@as(usize, 2), fx.t.dropAll(&fx.hub));
    try testing.expectEqual(@as(usize, 0), fx.hub.sessions.items.len);
    ta.join();
    tb.join();
    try testing.expect(a.failure != null and b.failure != null); // both saw the connection end
    try testing.expectEqual(@as(usize, 0), fx.t.dropAll(&fx.hub)); // nobody is left to drop

    // it still listens: a new peer attaches
    var again = Scripted.init(fx.t.socketPath(), w.bytes(), 2);
    defer again.deinit();
    const tc = try std.Thread.spawn(.{}, Scripted.run, .{&again});
    try fx.serveUntil(&again.done);
    tc.join();
    try testing.expectEqual(@as(?[]const u8, null), again.failure);
}

test "while paused a new connection is told why and closed, and nobody is let in; resuming lets them in again" {
    if (!transport.supported) return;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try script(&w, &.{ .{ "", "" }, .{ "session", "session" } });

    // one peer is in; the editor pauses and drops everyone
    var inside = Scripted.init(fx.t.socketPath(), w.bytes(), 5);
    defer inside.deinit();
    const t_inside = try std.Thread.spawn(.{}, Scripted.run, .{&inside});
    try fx.serveWhile(struct {
        fn one(f: *Fx) bool {
            return f.hub.sessions.items.len == 1;
        }
    }.one);
    fx.t.setPaused(true);
    try testing.expect(fx.t.isPaused());
    try testing.expectEqual(@as(usize, 1), fx.t.dropAll(&fx.hub));
    t_inside.join();

    // a new peer is told the reason (to its hello), and is not a session
    var late = Scripted.init(fx.t.socketPath(), w.bytes(), 1);
    defer late.deinit();
    const t_late = try std.Thread.spawn(.{}, Scripted.run, .{&late});
    try fx.serveUntil(&late.done);
    t_late.join();
    try testing.expectEqual(@as(?[]const u8, null), late.failure);
    try testing.expectEqual(@as(usize, 1), late.replies.len);
    try testing.expect(late.replies[0].kind == .err);
    try testing.expectEqual(protocol.ErrorCode.denied, late.replies[0].code);
    try testing.expect(std.mem.indexOf(u8, late.replies[0].text, "paused") != null);
    try testing.expectEqual(@as(usize, 0), fx.hub.sessions.items.len);

    // allowed again: the same peer attaches
    fx.t.setPaused(false);
    var back = Scripted.init(fx.t.socketPath(), w.bytes(), 2);
    defer back.deinit();
    const t_back = try std.Thread.spawn(.{}, Scripted.run, .{&back});
    try fx.serveUntil(&back.done);
    t_back.join();
    try testing.expectEqual(@as(?[]const u8, null), back.failure);
    try testing.expect(back.replies[1].kind == .ext);
}
