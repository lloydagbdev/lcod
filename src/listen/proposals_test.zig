//! Proposals (`proposals.zig`, `ops_propose.zig`), driven as a peer would drive them and as the host does when the user decides, against a real runtime. These tests are the
//! specification; the design is `docs/design-listen-write.md`.
const std = @import("std");
const editor = @import("editor");
const protocol = @import("protocol");
const hub_mod = @import("hub.zig");
const ops = @import("ops.zig");
const proposals = @import("proposals.zig");
const support = @import("test_support.zig");

const testing = std.testing;
const mp = protocol.msgpack;
const Node = support.Node;
const decode = support.decode;
const pack = support.pack;

const Draft = [2][]const u8; // old, new

const Reply = struct {
    outcome: ops.Outcome,
    node: Node = .nil,
};

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    hub: hub_mod.Hub,
    arena: std.heap.ArenaAllocator,
    a: hub_mod.Peer = .{},
    b: hub_mod.Peer = .{},
    /// The newest event's number once the sessions have joined.
    base: u64 = 0,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try editor.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.syn.enabled = false;
        fx.hub = hub_mod.Hub.init(testing.allocator);
        fx.arena = .init(testing.allocator);
        fx.a = .{};
        fx.b = .{};
        fx.base = 0;
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.hub.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn open(fx: *Fx, name: []const u8, data: []const u8) !editor.BufferId {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return (try fx.rt.open(name)) orelse error.NotOpened;
    }

    fn callRaw(fx: *Fx, peer: *hub_mod.Peer, op: []const u8, bytes: []const u8) !Reply {
        var out: mp.Writer = .{ .gpa = testing.allocator };
        defer out.deinit();
        const outcome = try ops.answer(&fx.hub, peer, &fx.rt, testing.allocator, op, bytes, &out);
        if (outcome != .ok) return .{ .outcome = outcome };
        const kept = try fx.arena.allocator().dupe(u8, out.bytes());
        var cur = mp.Cursor.init(kept);
        const node = try decode(fx.arena.allocator(), &cur);
        try testing.expectEqual(@as(usize, 0), cur.remaining());
        return .{ .outcome = outcome, .node = node };
    }

    fn call(fx: *Fx, peer: *hub_mod.Peer, op: []const u8, args: anytype) !Reply {
        var payload: mp.Writer = .{ .gpa = testing.allocator };
        defer payload.deinit();
        try pack(&payload, args);
        return fx.callRaw(peer, op, payload.bytes());
    }

    fn ok(fx: *Fx, peer: *hub_mod.Peer, op: []const u8, args: anytype) !Node {
        const r = try fx.call(peer, op, args);
        try testing.expect(r.outcome == .ok);
        return r.node;
    }

    /// Attaches `peer` as a session of `kind`; its number.
    fn join(fx: *Fx, peer: *hub_mod.Peer, name: []const u8, kind: []const u8) !u32 {
        const n = try fx.ok(peer, "session", .{ .name = name, .kind = kind });
        fx.base = fx.hub.last_seq;
        return @intCast(try (try n.field("session")).num());
    }

    /// The payload of a `propose`: `{buffer, edits: [{old, new}...], summary?}`.
    fn proposeBytes(fx: *Fx, buffer: u32, drafts: []const Draft, summary: ?[]const u8) ![]u8 {
        var w: mp.Writer = .{ .gpa = testing.allocator };
        defer w.deinit();
        try w.map(if (summary != null) 3 else 2);
        try w.str("buffer");
        try w.uint(buffer);
        try w.str("edits");
        try w.array(drafts.len);
        for (drafts) |d| {
            try w.map(2);
            try w.str("old");
            try w.str(d[0]);
            try w.str("new");
            try w.str(d[1]);
        }
        if (summary) |s| {
            try w.str("summary");
            try w.str(s);
        }
        return fx.arena.allocator().dupe(u8, w.bytes());
    }

    fn propose(fx: *Fx, peer: *hub_mod.Peer, id: editor.BufferId, drafts: []const Draft, summary: ?[]const u8) !Reply {
        return fx.callRaw(peer, "propose", try fx.proposeBytes(@backingInt(id), drafts, summary));
    }

    /// A `propose` that must be accepted for review: its number.
    fn proposed(fx: *Fx, peer: *hub_mod.Peer, id: editor.BufferId, drafts: []const Draft) !u32 {
        const r = try fx.propose(peer, id, drafts, null);
        try testing.expect(r.outcome == .ok);
        try testing.expectEqualStrings("pending", try (try r.node.field("state")).text());
        try testing.expectEqual(@as(i64, @intCast(drafts.len)), try (try r.node.field("edits")).num());
        return @intCast(try (try r.node.field("proposal")).num());
    }

    fn text(fx: *Fx, id: editor.BufferId) ![]u8 {
        return (try fx.rt.readBytes(testing.allocator, id, 0, std.math.maxInt(usize))).?.text;
    }

    fn expectText(fx: *Fx, id: editor.BufferId, want: []const u8) !void {
        const got = try fx.text(id);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    fn anchorCount(fx: *Fx, id: editor.BufferId) !usize {
        const list = (try fx.rt.anchors(testing.allocator, id)).?;
        defer testing.allocator.free(list);
        return list.len;
    }

    /// The host's turn: observe (which syncs the proposals), then the runtime's events are cleared.
    fn turn(fx: *Fx) !void {
        try fx.hub.observe(&fx.rt);
        fx.rt.clearEvents();
    }

    /// The events `peer` is told of since `since`, as the `events` op answers them.
    fn events(fx: *Fx, peer: *hub_mod.Peer, since: u64) ![]Node {
        return try (try (try fx.ok(peer, "events", .{ .since = since })).field("events")).list();
    }

    /// How many events of `kind` are in `list`.
    fn count(list: []const Node, kind: []const u8) !usize {
        var n: usize = 0;
        for (list) |e| {
            if (std.mem.eql(u8, try (try e.field("kind")).text(), kind)) n += 1;
        }
        return n;
    }

    fn stateOf(fx: *Fx, id: u32) !proposals.State {
        return proposals.find(&fx.hub, id).?.state;
    }
};

/// A text of `n` tokens `k000 k001 ...` joined by spaces: each token is in it exactly once.
fn tokens(a: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |i| try out.print(a, "k{d:0>3} ", .{i});
    return out.toOwnedSlice(a);
}

fn token(a: std.mem.Allocator, i: usize) ![]u8 {
    return std.fmt.allocPrint(a, "k{d:0>3}", .{i});
}

// ---- grants ----

test "an agent is granted propose besides read, a script or a ui only read, and the ops of proposing are denied to those" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var c: hub_mod.Peer = .{};
    var d: hub_mod.Peer = .{};
    try testing.expect((try fx.call(&fx.a, "propose", .{})).outcome == .no_session); // nothing before session

    const agent = try fx.ok(&fx.a, "session", .{ .name = "claude", .kind = "agent" });
    const g = try (try agent.field("grants")).list();
    try testing.expectEqual(@as(usize, 3), g.len);
    try testing.expectEqualStrings("read", try g[0].text());
    try testing.expectEqualStrings("propose", try g[1].text());

    const script = try fx.ok(&fx.b, "session", .{ .name = "fmt", .kind = "script" });
    try testing.expectEqual(@as(usize, 1), (try (try script.field("grants")).list()).len);
    _ = try fx.ok(&c, "session", .{ .name = "view", .kind = "ui" });
    _ = try fx.ok(&d, "session", .{ .name = "default" }); // no kind: a script
    for ([_]*hub_mod.Peer{ &fx.b, &c, &d }) |p| {
        for ([_][]const u8{ "propose", "proposals", "withdraw" }) |op| {
            try testing.expect((try fx.call(p, op, .{ .buffer = 1 })).outcome == .denied);
        }
    }
}

// ---- propose ----

test "a proposal is kept for the user: the text, the carets, the version and the undo stack of the buffer do not change, and its range is anchored" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\nsecond line\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const v0 = fx.rt.versionOf(id).?;

    const r = try fx.propose(&fx.a, id, &.{.{ "world", "there" }}, "rename the greeting");
    try testing.expect(r.outcome == .ok);
    try testing.expectEqual(@as(i64, 1), try (try r.node.field("proposal")).num());
    try testing.expectEqualStrings("pending", try (try r.node.field("state")).text());
    try testing.expectEqual(@as(i64, 1), try (try r.node.field("edits")).num());

    try fx.expectText(id, "hello world\nsecond line\n");
    try testing.expectEqual(v0, fx.rt.versionOf(id).?);
    try testing.expectEqual(@as(?editor.Author, null), fx.rt.undoAuthor(id));
    try testing.expect(!fx.rt.ws.bufferOf(id).?.isDirty());
    try testing.expectEqual(@as(usize, 1), proposals.pendingCount(&fx.hub));
    const list = (try fx.rt.anchors(testing.allocator, id)).?;
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqual(@as(usize, 6), list[0].start);
    try testing.expectEqual(@as(usize, 11), list[0].end);
    const p = proposals.find(&fx.hub, 1).?;
    try testing.expectEqualStrings("claude", p.name);
    try testing.expectEqualStrings("rename the greeting", p.summary);
    try testing.expectEqualStrings("world", p.edits[0].old);
    try testing.expectEqualStrings("there", p.edits[0].new);
}

test "replacements may be given in any order, and touching ones are not overlapping" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    const s = try fx.join(&fx.a, "claude", "agent");
    const n = try fx.proposed(&fx.a, id, &.{ .{ "world", "W" }, .{ "hello", "H" }, .{ " ", "_" } });
    try proposals.accept(&fx.hub, &fx.rt, n);
    try fx.expectText(id, "H_W\n");
    try testing.expectEqual(@as(?editor.Author, s), fx.rt.undoAuthor(id));
}

fn expectFailed(r: Reply, why: []const u8) !void {
    switch (r.outcome) {
        .failed => |w| try testing.expectEqualStrings(why, w),
        else => return error.NotFailed,
    }
}

test "a proposal that cannot be made says why, keeps nothing, and does not use up a number" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "aaa bbb aaa\nhello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "zzz", "x" }}, null), "not_found");
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "aaa", "x" }}, null), "ambiguous"); // twice
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "aa", "x" }}, null), "ambiguous"); // overlapping occurrences count
    try expectFailed(try fx.propose(&fx.a, id, &.{ .{ "hello wor", "x" }, .{ "o world", "y" } }, null), "overlap");
    try expectFailed(try fx.propose(&fx.a, id, &.{ .{ "world", "x" }, .{ "world", "y" } }, null), "overlap"); // the same text twice
    try expectFailed(try fx.propose(&fx.a, id, &.{}, null), "empty");
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "", "x" }}, null), "empty");
    try expectFailed(try fx.propose(&fx.a, id, &.{ .{ "hello", "x" }, .{ "nope", "y" } }, null), "not_found"); // one bad edit spoils all
    const long: [201]u8 = @splat('s');
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "hello", "x" }}, &long), "too_big"); // a summary of 201 bytes

    try testing.expectEqual(@as(usize, 0), proposals.pendingCount(&fx.hub));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));
    try testing.expectEqual(@as(u32, 1), try fx.proposed(&fx.a, id, &.{.{ "hello", "x" }})); // still the first number
}

test "a proposal over the size limits is too big: too many replacements, too many bytes, a buffer too large to search" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const id = try fx.open("a.txt", try tokens(a, 70));
    _ = try fx.join(&fx.a, "claude", "agent");

    var many: std.ArrayList(Draft) = .empty;
    for (0..proposals.max_edits + 1) |i| try many.append(a, .{ try token(a, i), "x" });
    try expectFailed(try fx.propose(&fx.a, id, many.items, null), "too_big");
    _ = many.pop();
    try testing.expectEqual(@as(u32, 1), try fx.proposed(&fx.a, id, many.items)); // 64 is allowed

    const big = try a.alloc(u8, proposals.max_proposal_bytes + 1);
    @memset(big, 'x');
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "k069", big }}, null), "too_big");

    const huge = try fx.open("huge.txt", try a.alloc(u8, proposals.max_search_bytes + 1));
    try expectFailed(try fx.propose(&fx.a, huge, &.{.{ "x", "y" }}, null), "too_big");
}

test "a malformed payload is refused as a payload, and keeps nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const b: u32 = @backingInt(id);
    const bad = [_][]const u8{
        "\x80", // no buffer, no edits
        "\x81\xa6buffer\x00", // no edits
        "\x81\xa5edits\x90", // no buffer
        "\x82\xa6buffer\x00\xa5edits\x01", // edits is not an array
        "\x82\xa6buffer\x00\xa5edits\x91\x01", // an edit that is not a map
        "\x82\xa6buffer\x00\xa5edits\x91\x80", // an edit with no old and no new
        "\x82\xa6buffer\x00\xa5edits\x91\x81\xa3old\xa1h", // an edit with no new
        "\x82\xa6buffer\x00\xa5edits\x91\x82\xa3old\x01\xa3new\xa1x", // old is a number
        "\x01", // not a map
        "",
    };
    for (bad) |bytes| {
        try testing.expectError(error.BadPayload, fx.callRaw(&fx.a, "propose", bytes));
    }
    _ = b;
    try testing.expectEqual(@as(usize, 0), proposals.pendingCount(&fx.hub));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));
}

test "a buffer that is not open, or not shared, is no_such_buffer; an untitled buffer is shared" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const scratch = fx.rt.ws.currentId();
    _ = try fx.rt.run(.{ .insert = "notes here" });
    const secret = try fx.open(".env", "KEY=value\n");
    const outside = fx.rt.ws.currentId();
    _ = outside;
    _ = try fx.join(&fx.a, "claude", "agent");
    try expectFailed(try fx.propose(&fx.a, secret, &.{.{ "value", "x" }}, null), "no_such_buffer");
    try expectFailed(try fx.propose(&fx.a, @fromBackingInt(@as(u32, 9999)), &.{.{ "value", "x" }}, null), "no_such_buffer");
    try testing.expectEqual(@as(u32, 1), try fx.proposed(&fx.a, scratch, &.{.{ "notes", "ideas" }}));
    try fx.expectText(secret, "KEY=value\n");
}

test "the caps on what is pending: per session, in all, and in bytes; a withdrawn one makes room" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const id = try fx.open("a.txt", try tokens(a, 40));
    _ = try fx.join(&fx.a, "one", "agent");
    // per session
    for (0..proposals.max_pending_per_session) |i| _ = try fx.proposed(&fx.a, id, &.{.{ try token(a, i), "x" }});
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "k039", "x" }}, null), "too_many");
    // in all: three more sessions fill it, the next is turned away although it has none of its own
    var others: [4]hub_mod.Peer = @splat(.{});
    for (&others, 0..) |*p, s| {
        _ = try fx.ok(p, "session", .{ .name = "more", .kind = "agent" });
        if (s == 3) break;
        for (0..proposals.max_pending_per_session) |i| _ = try fx.proposed(p, id, &.{.{ try token(a, 8 + s * 8 + i), "x" }});
    }
    try testing.expectEqual(proposals.max_pending, proposals.pendingCount(&fx.hub));
    try expectFailed(try fx.propose(&others[3], id, &.{.{ "k039", "x" }}, null), "too_many");
    // a withdrawn one makes room
    _ = try fx.ok(&fx.a, "withdraw", .{ .proposal = 1 });
    try testing.expectEqual(@as(u32, 33), try fx.proposed(&others[3], id, &.{.{ "k039", "x" }}));
}

test "the cap on the bytes that are pending" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const id = try fx.open("a.txt", try tokens(a, 10));
    _ = try fx.join(&fx.a, "one", "agent");
    const chunk = try a.alloc(u8, 200 * 1024);
    @memset(chunk, 'x');
    var n: usize = 0;
    while (n < 5) : (n += 1) _ = try fx.proposed(&fx.a, id, &.{.{ try token(a, n), chunk }}); // 5 x 200 KiB: under 1 MiB
    try expectFailed(try fx.propose(&fx.a, id, &.{.{ "k005", chunk }}, null), "too_many");
    try testing.expectEqual(@as(u32, 6), try fx.proposed(&fx.a, id, &.{.{ "k005", "small" }})); // a small one still fits
}

// ---- listing and withdrawing ----

test "proposals lists the session's own, oldest first, with what it said; another session's are not there" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\nsecond line\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    _ = try fx.join(&fx.b, "other", "agent");
    fx.hub.now_ms = 5000;
    _ = try fx.propose(&fx.a, id, &.{.{ "hello", "HI" }}, "first");
    _ = try fx.propose(&fx.b, id, &.{.{ "second", "2nd" }}, "mine");
    fx.hub.now_ms = 7000;
    _ = try fx.propose(&fx.a, id, &.{ .{ "world", "W" }, .{ "line", "L" } }, null);

    const mine = try (try (try fx.ok(&fx.a, "proposals", .{})).field("proposals")).list();
    try testing.expectEqual(@as(usize, 2), mine.len);
    try testing.expectEqual(@as(i64, 1), try (try mine[0].field("proposal")).num());
    try testing.expectEqual(@as(i64, @backingInt(id)), try (try mine[0].field("buffer")).num());
    try testing.expectEqualStrings("pending", try (try mine[0].field("state")).text());
    try testing.expectEqualStrings("first", try (try mine[0].field("summary")).text());
    try testing.expectEqual(@as(i64, 1), try (try mine[0].field("edits")).num());
    try testing.expectEqual(@as(i64, 5000), try (try mine[0].field("created")).num());
    try testing.expectEqual(@as(i64, 3), try (try mine[1].field("proposal")).num());
    try testing.expectEqual(@as(i64, 2), try (try mine[1].field("edits")).num());
    try testing.expectEqualStrings("", try (try mine[1].field("summary")).text());
    try testing.expectEqual(@as(i64, 7000), try (try mine[1].field("created")).num());

    const theirs = try (try (try fx.ok(&fx.b, "proposals", .{})).field("proposals")).list();
    try testing.expectEqual(@as(usize, 1), theirs.len);
    try testing.expectEqual(@as(i64, 2), try (try theirs[0].field("proposal")).num());

    try proposals.reject(&fx.hub, &fx.rt, 1);
    const decided = try (try (try fx.ok(&fx.a, "proposals", .{ .state = "rejected" })).field("proposals")).list();
    try testing.expectEqual(@as(usize, 1), decided.len);
    const pending = try (try (try fx.ok(&fx.a, "proposals", .{ .state = "pending" })).field("proposals")).list();
    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(i64, 3), try (try pending[0].field("proposal")).num());
    try testing.expectError(error.BadPayload, fx.call(&fx.a, "proposals", .{ .state = "bogus" }));
}

test "withdraw takes a pending proposal back, its anchors go with it, and no other session can touch it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    _ = try fx.join(&fx.b, "other", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "W" }});
    try expectFailed(try fx.call(&fx.b, "withdraw", .{ .proposal = n }), "not_found"); // not b's: as if it did not exist
    try expectFailed(try fx.call(&fx.a, "withdraw", .{ .proposal = 99 }), "not_found");
    try testing.expectError(error.BadPayload, fx.call(&fx.a, "withdraw", .{}));
    try testing.expectEqual(proposals.State.pending, try fx.stateOf(n));

    _ = try fx.ok(&fx.a, "withdraw", .{ .proposal = n });
    try testing.expectEqual(proposals.State.withdrawn, try fx.stateOf(n));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));
    try testing.expectEqual(@as(usize, 0), proposals.pendingCount(&fx.hub));
    try expectFailed(try fx.call(&fx.a, "withdraw", .{ .proposal = n }), "not_pending");
    try testing.expectError(error.NotPending, proposals.accept(&fx.hub, &fx.rt, n));
    try fx.expectText(id, "hello world\n");

    const m = try fx.proposed(&fx.a, id, &.{.{ "world", "W" }});
    try proposals.accept(&fx.hub, &fx.rt, m);
    try expectFailed(try fx.call(&fx.a, "withdraw", .{ .proposal = m }), "not_pending"); // too late
}

// ---- accepting and rejecting (the host, after the user chose) ----

test "accept applies every edit as one change by the proposer, tells the proposer and nobody else, and leaves no anchor" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    const sa = try fx.join(&fx.a, "claude", "agent");
    _ = try fx.join(&fx.b, "other", "agent");
    const n = try fx.proposed(&fx.a, id, &.{ .{ "hello", "HI" }, .{ "world", "there" } });
    const v0 = fx.rt.versionOf(id).?;

    try proposals.accept(&fx.hub, &fx.rt, n);

    try fx.expectText(id, "HI there\n");
    try testing.expectEqual(v0 + 1, fx.rt.versionOf(id).?);
    try testing.expectEqual(@as(?editor.Author, sa), fx.rt.undoAuthor(id));
    try testing.expectEqual(proposals.State.accepted, try fx.stateOf(n));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));
    try testing.expectEqual(@as(usize, 0), proposals.pendingCount(&fx.hub));

    const mine = try fx.events(&fx.a, fx.base);
    try testing.expectEqual(@as(usize, 1), try Fx.count(mine, "proposal_accepted"));
    for (mine) |e| {
        if (!std.mem.eql(u8, try (try e.field("kind")).text(), "proposal_accepted")) continue;
        try testing.expectEqual(@as(i64, n), try (try e.field("proposal")).num());
        try testing.expectEqual(@as(i64, @backingInt(id)), try (try e.field("buffer")).num());
        try testing.expectEqual(@as(i64, @intCast(fx.rt.versionOf(id).?)), try (try e.field("version")).num());
    }
    const theirs = try fx.events(&fx.b, fx.base);
    try testing.expectEqual(@as(usize, 0), try Fx.count(theirs, "proposal_accepted")); // not told to another session

    try fx.rt.run(.undo); // one step takes it all back
    try fx.expectText(id, "hello world\n");
}

test "the user's typing between the proposal and the accept moves the ranges: it still applies, where the text is now" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = ">> " });
    try fx.turn();
    try testing.expectEqual(proposals.State.pending, try fx.stateOf(n));

    // a second proposal made after the typing, on text the first does not touch
    const m = try fx.proposed(&fx.a, id, &.{.{ "hello", "HI" }});
    try proposals.accept(&fx.hub, &fx.rt, n);
    try proposals.accept(&fx.hub, &fx.rt, m);
    try fx.expectText(id, ">> HI there\n");
}

test "typing inside the text a proposal names, or replacing it, makes it conflicted: the proposer is told once, and accept applies nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\nsecond line\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    const m = try fx.proposed(&fx.a, id, &.{.{ "second", "2nd" }});

    try fx.rt.run(.{ .move = .{ .to = 8 } });
    try fx.rt.run(.{ .insert = "Z" }); // "woZrld": inside n's text
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.{ .extend = .{ .to_line_col = .{ .line = 1, .col = 6 } } });
    try fx.rt.run(.{ .insert = "third" }); // replaces all of m's text
    try fx.turn();
    try fx.turn(); // a second turn does not tell it again
    try testing.expectEqual(proposals.State.conflicted, try fx.stateOf(n));
    try testing.expectEqual(proposals.State.conflicted, try fx.stateOf(m));
    try testing.expectEqual(@as(usize, 2), try Fx.count(try fx.events(&fx.a, fx.base), "proposal_conflicted"));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));

    try testing.expectError(error.NotPending, proposals.accept(&fx.hub, &fx.rt, n));
    try fx.expectText(id, "hello woZrld\nthird line\n");
    const listed = try (try (try fx.ok(&fx.a, "proposals", .{ .state = "conflicted" })).field("proposals")).list();
    try testing.expectEqual(@as(usize, 2), listed.len);
}

test "accept compares the text itself: a change the anchors missed is Conflicted and applies nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const n = try fx.proposed(&fx.a, id, &.{ .{ "hello", "HI" }, .{ "world", "there" } });
    // an edit by another peer that changes the text inside one range without the host having had a turn since
    try fx.rt.applyEdits(id, &.{.{ .start = 7, .end = 8, .text = "0" }}, 500);
    const v = fx.rt.versionOf(id).?;
    try testing.expectError(error.Conflicted, proposals.accept(&fx.hub, &fx.rt, n));
    try fx.expectText(id, "hello w0rld\n"); // not even the "hello" edit, which was fine
    try testing.expectEqual(v, fx.rt.versionOf(id).?);
    try testing.expectEqual(proposals.State.conflicted, try fx.stateOf(n));
    try testing.expectEqual(@as(usize, 1), try Fx.count(try fx.events(&fx.a, fx.base), "proposal_conflicted"));
}

test "two proposals for the same text: the second is conflicted once the first is accepted; for different text both apply" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    _ = try fx.join(&fx.b, "other", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    const m = try fx.proposed(&fx.b, id, &.{.{ "world", "earth" }});
    const k = try fx.proposed(&fx.b, id, &.{.{ "hello", "HI" }});
    try proposals.accept(&fx.hub, &fx.rt, n);
    try testing.expectEqual(proposals.State.conflicted, try fx.stateOf(m));
    try testing.expectEqual(@as(usize, 1), try Fx.count(try fx.events(&fx.b, fx.base), "proposal_conflicted"));
    try testing.expectEqual(proposals.State.pending, try fx.stateOf(k));
    try testing.expectError(error.NotPending, proposals.accept(&fx.hub, &fx.rt, m));
    try proposals.accept(&fx.hub, &fx.rt, k);
    try fx.expectText(id, "HI there\n");
}

test "reject drops a proposal: nothing changes, the proposer is told, the anchors go" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    const v = fx.rt.versionOf(id).?;
    try proposals.reject(&fx.hub, &fx.rt, n);
    try testing.expectEqual(proposals.State.rejected, try fx.stateOf(n));
    try fx.expectText(id, "hello world\n");
    try testing.expectEqual(v, fx.rt.versionOf(id).?);
    try testing.expectEqual(@as(?editor.Author, null), fx.rt.undoAuthor(id));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));
    try testing.expectEqual(@as(usize, 1), try Fx.count(try fx.events(&fx.a, fx.base), "proposal_rejected"));
    try testing.expectError(error.NotPending, proposals.reject(&fx.hub, &fx.rt, n));
    try testing.expectError(error.NotPending, proposals.reject(&fx.hub, &fx.rt, 99));
    try testing.expectError(error.NotPending, proposals.accept(&fx.hub, &fx.rt, 99));
}

// ---- time, sessions and buffers going away ----

test "a proposal expires after its time: the proposer is told, the anchors go, accept refuses" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    fx.hub.now_ms = 1000;
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    fx.hub.now_ms = 1000 + proposals.ttl_ms - 1;
    try fx.turn();
    try testing.expectEqual(proposals.State.pending, try fx.stateOf(n));
    fx.hub.now_ms = 1000 + proposals.ttl_ms + 1;
    try fx.turn();
    try testing.expectEqual(proposals.State.expired, try fx.stateOf(n));
    try testing.expectEqual(@as(usize, 0), try fx.anchorCount(id));
    try testing.expectEqual(@as(usize, 1), try Fx.count(try fx.events(&fx.a, fx.base), "proposal_expired"));
    try testing.expectError(error.NotPending, proposals.accept(&fx.hub, &fx.rt, n));
    try fx.turn();
    try testing.expectEqual(@as(usize, 1), try Fx.count(try fx.events(&fx.a, fx.base), "proposal_expired")); // once
}

test "when a session leaves its pending proposals are withdrawn, quietly, and the others' stay" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    _ = try fx.join(&fx.b, "other", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    const m = try fx.proposed(&fx.b, id, &.{.{ "hello", "HI" }});
    const before = fx.hub.last_seq;
    fx.hub.leave(&fx.a);
    try fx.turn();
    try testing.expectEqual(proposals.State.withdrawn, try fx.stateOf(n));
    try testing.expectEqual(proposals.State.pending, try fx.stateOf(m));
    try testing.expectEqual(@as(usize, 1), try fx.anchorCount(id)); // only m's
    try testing.expectEqual(@as(usize, 1), proposals.pendingCount(&fx.hub));
    try testing.expectEqual(@as(usize, 0), try Fx.count(try fx.events(&fx.b, before), "proposal_conflicted"));
}

test "a revert of the buffer, and a buffer that is closed, conflict what was proposed for it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    try fx.rt.run(.{ .file = .revert }); // the text is read again: nothing is anchored any more
    try fx.turn();
    try testing.expectEqual(proposals.State.conflicted, try fx.stateOf(n));

    const other = try fx.open("b.txt", "one two\n");
    const m = try fx.proposed(&fx.a, other, &.{.{ "two", "2" }});
    try fx.rt.run(.{ .buffer = .close });
    try fx.turn();
    try testing.expectEqual(proposals.State.conflicted, try fx.stateOf(m));
    try testing.expectError(error.NotPending, proposals.accept(&fx.hub, &fx.rt, m));
}

test "decided proposals are kept for questions, up to a limit, the oldest forgotten first" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    const total = proposals.max_finished + 6;
    for (0..total) |_| {
        const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
        try proposals.reject(&fx.hub, &fx.rt, n);
    }
    try fx.turn();
    try testing.expectEqual(@as(usize, proposals.max_finished), fx.hub.proposals.items.items.len);
    try testing.expect(proposals.find(&fx.hub, 1) == null);
    try testing.expect(proposals.find(&fx.hub, @intCast(total)) != null);
    // a pending one is never forgotten for this
    const keep = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    try fx.turn();
    try testing.expect(proposals.find(&fx.hub, keep) != null);
}

test "events of a proposal go to its proposer only, and carry its number" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    _ = try fx.join(&fx.b, "other", "script"); // even a session that may not propose can read events, and does not see these
    const n = try fx.proposed(&fx.a, id, &.{.{ "world", "there" }});
    try proposals.reject(&fx.hub, &fx.rt, n);
    const mine = try fx.events(&fx.a, fx.base);
    try testing.expectEqual(@as(usize, 1), try Fx.count(mine, "proposal_rejected"));
    for (mine) |e| {
        if (std.mem.eql(u8, try (try e.field("kind")).text(), "proposal_rejected")) try testing.expectEqual(@as(i64, n), try (try e.field("proposal")).num());
    }
    const theirs = try fx.events(&fx.b, fx.base);
    try testing.expectEqual(@as(usize, 0), try Fx.count(theirs, "proposal_rejected"));
    // the sequence itself is not hidden: `next` is the same for both, so nobody can tell from the numbers that an event was left out
    const a_next = try (try (try fx.ok(&fx.a, "events", .{ .since = fx.base })).field("next")).num();
    const b_next = try (try (try fx.ok(&fx.b, "events", .{ .since = fx.base })).field("next")).num();
    try testing.expectEqual(a_next, b_next);
}

// ---- any bytes ----

test "whatever a peer sends to the proposal ops, nothing panics and nothing leaks" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\nsecond line\n");
    _ = try fx.join(&fx.a, "claude", "agent");
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    const valid = try fx.proposeBytes(@backingInt(id), &.{ .{ "hello", "HI" }, .{ "line", "L" } }, "x");
    var buf: [256]u8 = undefined;
    for (0..600) |i| {
        // random bytes, and a valid payload with some bytes changed or cut
        var bytes: []u8 = undefined;
        if (i % 2 == 0) {
            const n = r.uintLessThan(usize, buf.len);
            r.bytes(buf[0..n]);
            bytes = buf[0..n];
        } else {
            @memcpy(buf[0..valid.len], valid);
            for (0..1 + r.uintLessThan(usize, 3)) |_| buf[r.uintLessThan(usize, valid.len)] = r.int(u8);
            bytes = buf[0..r.uintLessThan(usize, valid.len + 1)];
        }
        for ([_][]const u8{ "propose", "proposals", "withdraw" }) |op| {
            _ = fx.callRaw(&fx.a, op, bytes) catch {};
        }
        if (i % 50 == 0) try fx.turn();
    }
    // whatever it left pending is within the caps, and the editor's text is untouched
    try testing.expect(proposals.pendingCount(&fx.hub) <= proposals.max_pending_per_session);
    try fx.expectText(id, "hello world\nsecond line\n");
}
