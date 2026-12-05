//! The read-only ops of a listener, driven as a peer would: bytes in, bytes out, against a real runtime. These tests are the specification (`ops.zig`, `hub.zig`).
const std = @import("std");
const editor = @import("editor");
const protocol = @import("protocol");
const test_options = @import("test_options");
const hub_mod = @import("hub.zig");
const ops = @import("ops.zig");

const testing = std.testing;
const mp = protocol.msgpack;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [1][]const u8 = undefined;

fn fakeCommand() []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_lsp, &fake_path_buf) catch @panic("the fake language server is not built");
    fake_argv[0] = fake_path_buf[0..n];
    return fake_argv[0..1];
}

const support = @import("test_support.zig");
const Node = support.Node;
const decode = support.decode;
const pack = support.pack;

// ---- the fixture ----

const Reply = struct {
    outcome: ops.Outcome,
    node: Node = .nil,
};

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    hub: hub_mod.Hub,
    peer: hub_mod.Peer = .{},
    arena: std.heap.ArenaAllocator,
    /// The newest event's number once the fixture's own session has joined: the tests of events ask from here, so the joining is not in what they count.
    base: u64 = 0,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try editor.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.syn.enabled = false;
        fx.hub = hub_mod.Hub.init(testing.allocator);
        fx.peer = .{};
        fx.base = 0;
        fx.arena = .init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.hub.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn withFakeServer(fx: *Fx) void {
        fx.rt.lsp.enabled = true;
        fx.rt.lsp.commands.set(.zig, fakeCommand());
    }

    fn open(fx: *Fx, name: []const u8, data: []const u8) !editor.BufferId {
        if (std.fs.path.dirname(name)) |dir| try fx.tmp.dir.createDirPath(testing.io, dir);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return (try fx.rt.open(name)) orelse error.NotOpened;
    }

    /// One op from `peer`, with `args` packed as the payload; the answer, when there is one, decoded into the fixture's arena.
    fn callAs(fx: *Fx, peer: *hub_mod.Peer, op: []const u8, args: anytype) !Reply {
        var payload: mp.Writer = .{ .gpa = testing.allocator };
        defer payload.deinit();
        try pack(&payload, args);
        return fx.callRaw(peer, op, payload.bytes());
    }

    fn callRaw(fx: *Fx, peer: *hub_mod.Peer, op: []const u8, bytes: []const u8) !Reply {
        var out: mp.Writer = .{ .gpa = testing.allocator };
        defer out.deinit();
        const outcome = try ops.answer(&fx.hub, peer, &fx.rt, testing.allocator, op, bytes, &out);
        if (outcome != .ok) return .{ .outcome = outcome };
        // the strings of the tree point into the bytes it was read from, which outlive this call: a copy in the arena
        const kept = try fx.arena.allocator().dupe(u8, out.bytes());
        var cur = mp.Cursor.init(kept);
        const node = try decode(fx.arena.allocator(), &cur);
        try testing.expectEqual(@as(usize, 0), cur.remaining());
        return .{ .outcome = outcome, .node = node };
    }

    fn call(fx: *Fx, op: []const u8, args: anytype) !Reply {
        return fx.callAs(&fx.peer, op, args);
    }

    /// An op that must be answered: the answer.
    fn ok(fx: *Fx, op: []const u8, args: anytype) !Node {
        const r = try fx.call(op, args);
        try testing.expect(r.outcome == .ok);
        return r.node;
    }

    fn attach(fx: *Fx) !void {
        _ = try fx.ok("session", .{ .name = "test", .kind = "script" });
        fx.base = fx.hub.last_seq;
    }

    /// The runtime's turn as a host runs it: observe, then the host level clears what it reported.
    fn turn(fx: *Fx) !void {
        try fx.hub.observe(&fx.rt);
        fx.rt.clearEvents();
    }
};

fn expectFailed(r: Reply, why: []const u8) !void {
    switch (r.outcome) {
        .failed => |w| try testing.expectEqualStrings(why, w),
        else => return error.NotFailed,
    }
}

// ---- sessions ----

test "nothing is answered before session; session says what the peer may do; a second one on the same connection fails" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect((try fx.call("buffers", .{})).outcome == .no_session);
    try testing.expect((try fx.call("nonsense", .{})).outcome == .no_session);

    const s = try fx.ok("session", .{ .name = "claude", .kind = "agent" });
    try testing.expectEqual(@as(i64, 1), try (try s.field("session")).num());
    try testing.expectEqualStrings(fx.root, try (try s.field("root")).text());
    const grants = try (try s.field("grants")).list();
    try testing.expectEqual(@as(usize, 3), grants.len); // an agent may also propose (`proposals_test.zig`)
    try testing.expectEqualStrings("read", try grants[0].text());
    try testing.expectEqualStrings("propose", try grants[1].text());
    try testing.expectEqual(@as(i64, ops.max_read_bytes), try (try (try s.field("limits")).field("max_read_bytes")).num());

    try expectFailed(try fx.call("session", .{ .name = "again" }), "already_attached");
    _ = try fx.ok("buffers", .{}); // and now the rest is open
}

const long_name: [65]u8 = @splat('x');

test "session reads its payload strictly: a name of 1 to 64 bytes, a kind that is one of the three, nothing else" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectError(error.BadPayload, fx.call("session", .{}));
    try testing.expectError(error.BadPayload, fx.call("session", .{ .name = "" }));
    try testing.expectError(error.BadPayload, fx.call("session", .{ .name = @as([]const u8, long_name[0..65]) }));
    try testing.expectError(error.BadPayload, fx.call("session", .{ .name = "x", .kind = "root" }));
    try testing.expectError(error.BadPayload, fx.call("session", .{ .name = 7 }));
    // a name is shown to the user (the status bar, the list of who is attached): text, and no control character that a terminal would act on
    for ([_][]const u8{ "bad\x1b[31mred", "line\nbreak", "tab\there", "nul\x00", "\xff\xfe", "c1\xc2\x9bcsi", "del\x7f" }) |name| {
        try testing.expectError(error.BadPayload, fx.call("session", .{ .name = name }));
    }
    try testing.expect(fx.peer.session == null);
    try testing.expectError(error.BadPayload, fx.callRaw(&fx.peer, "session", "\x01"));
    try testing.expect(fx.peer.session == null); // none of them attached anything
    _ = try fx.ok("session", .{ .name = @as([]const u8, long_name[0..64]) }); // the longest name, and no kind: a script
    try testing.expect(fx.peer.session != null);
}

test "only so many sessions at once, and a connection that leaves makes room" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var peers: [hub_mod.max_sessions + 1]hub_mod.Peer = @splat(.{});
    for (peers[0..hub_mod.max_sessions]) |*p| {
        const r = try fx.callAs(p, "session", .{ .name = "p" });
        try testing.expect(r.outcome == .ok);
    }
    try expectFailed(try fx.callAs(&peers[hub_mod.max_sessions], "session", .{ .name = "late" }), "too_many_sessions");
    fx.hub.leave(&peers[3]);
    try testing.expect(peers[3].session == null);
    try testing.expect((try fx.callAs(&peers[hub_mod.max_sessions], "session", .{ .name = "late" })).outcome == .ok);
    fx.hub.leave(&peers[3]); // leaving twice is nothing
    for (&peers) |*p| fx.hub.leave(p);
    try testing.expectEqual(@as(usize, 0), fx.hub.sessions.items.len);
}

test "workspace says the root, who the peer is and who else is attached" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var other: hub_mod.Peer = .{};
    _ = try fx.callAs(&other, "session", .{ .name = "the user's tui", .kind = "ui" });
    try fx.attach();
    const w = try fx.ok("workspace", .{});
    try testing.expectEqualStrings(fx.root, try (try w.field("root")).text());
    try testing.expectEqual(@as(i64, fx.peer.session.?), try (try w.field("you")).num());
    const list = try (try w.field("sessions")).list();
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("the user's tui", try (try list[0].field("name")).text());
    try testing.expectEqualStrings("ui", try (try list[0].field("kind")).text());
    try testing.expectEqualStrings("script", try (try list[1].field("kind")).text());
    fx.hub.leave(&other);
}

test "what would change something, or move something of the user's, is denied; the rest that is not here is unknown" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.attach();
    const text_before = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(text_before);
    for ([_][]const u8{ "insert", "move", "select", "run", "snapshot" }) |op| {
        try testing.expect((try fx.call(op, .{ .text = "x", .to = 0, .action = "edit.undo" })).outcome == .denied);
    }
    for ([_][]const u8{ "text", "actions", "nonsense", "" }) |op| {
        try testing.expect((try fx.call(op, .{})).outcome == .unknown);
    }
    const text_after = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(text_after);
    try testing.expectEqualStrings(text_before, text_after);
}

// ---- buffers ----

test "buffers lists what is open with its version, size and lines; a file outside the root, or one that keeps secrets, is not there at all" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = try fx.open("a.txt", "héllo\n");
    _ = try fx.open("sub.txt", "x");
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(testing.io, .{ .sub_path = "elsewhere.txt", .data = "far\n" });
    const far_path = try other.dir.realPathFileAlloc(testing.io, "elsewhere.txt", testing.allocator);
    defer testing.allocator.free(far_path);
    _ = (try fx.rt.open(far_path)) orelse return error.NotOpened;
    _ = try fx.open(".env", "SECRET=1\n"); // the current buffer now
    try fx.attach();

    const r = try fx.ok("buffers", .{});
    try testing.expect(!(try (try r.field("truncated")).flag()));
    const list = try (try r.field("buffers")).list();
    // the file outside the root and the `.env` (the buffer the user is in) are not listed: to an agent they are not open
    try testing.expectEqual(@as(usize, 2), list.len);

    try testing.expectEqual(@as(i64, @backingInt(a)), try (try list[0].field("id")).num());
    try testing.expectEqualStrings("a.txt", try (try list[0].field("path")).text()); // relative to the root
    try testing.expectEqual(@as(i64, 7), try (try list[0].field("bytes")).num());
    try testing.expectEqual(@as(i64, 2), try (try list[0].field("lines")).num());
    try testing.expectEqual(@as(i64, @intCast(fx.rt.versionOf(a).?)), try (try list[0].field("version")).num());
    try testing.expect(!(try (try list[0].field("dirty")).flag()));
    try testing.expect(!(try (try list[0].field("current")).flag()));
    try testing.expect(!list[0].has("readable")); // there is nothing to say: what is listed is readable
    try testing.expectEqualStrings("sub.txt", try (try list[1].field("path")).text());
    for (list) |b| {
        try testing.expect(!(try (try b.field("current")).flag())); // the user is in one that is not shared: no listed buffer is the current one
        const path = try (try b.field("path")).text();
        try testing.expect(!std.mem.eql(u8, path, ".env") and !std.mem.eql(u8, path, far_path));
    }
}

test "an untitled buffer has no path and can be read" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.attach();
    try fx.rt.run(.{ .insert = "typed" });
    const r = try fx.ok("buffers", .{});
    const list = try (try r.field("buffers")).list();
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expect((try list[0].field("path")).isNil());
    try testing.expect(try (try list[0].field("dirty")).flag());
    const id = try (try list[0].field("id")).num();
    const got = try fx.ok("read", .{ .buffer = @as(u64, @intCast(id)) });
    try testing.expectEqualStrings("typed", try (try got.field("text")).text());
}

// ---- what git ignores is not shared ----

/// The paths `buffers` lists, in order.
fn listedPaths(fx: *Fx, out: *std.ArrayList([]const u8)) !void {
    const r = try fx.ok("buffers", .{});
    for (try (try r.field("buffers")).list()) |b| try out.append(testing.allocator, try (try b.field("path")).text());
}

/// A fixture whose root is a git repository (a `.git` directory is all that is needed to be found) that reads the ignore files at once.
fn gitFixture(fx: *Fx, ignore_text: []const u8) !void {
    try fx.init();
    errdefer fx.deinit();
    try fx.tmp.dir.createDirPath(testing.io, ".git/info");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = ignore_text });
    fx.hub.git_ignore = true;
    fx.hub.ignore_recheck_ms = 0; // the files are looked at again on every question, so a test need not wait for a second
}

test "files git ignores are not shared: not listed, not readable, no events; and they come back when the ignore files change" {
    var fx: Fx = undefined;
    try gitFixture(&fx, "secrets.yml\n*.local\nprivate/\n");
    defer fx.deinit();
    const ok = try fx.open("ok.txt", "fine\n");
    const secrets = try fx.open("secrets.yml", "key: 1\n");
    const local = try fx.open("app.local", "x\n");
    _ = try fx.open("private/x.txt", "x\n");
    _ = try fx.open("deep/dir/secrets.yml", "key: 2\n"); // a pattern without a slash reaches every depth
    try fx.attach();
    try fx.turn();

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(testing.allocator);
    try listedPaths(&fx, &paths);
    try testing.expectEqual(@as(usize, 1), paths.items.len);
    try testing.expectEqualStrings("ok.txt", paths.items[0]);
    for ([_]editor.BufferId{ secrets, local }) |id| try expectFailed(try fx.call("read", .{ .buffer = id }), "no_such_buffer");
    _ = try fx.ok("read", .{ .buffer = ok });

    // the user changes the ignore file: what was hidden is shown, what is named now is hidden; the peer is told as for a buffer opened or closed
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = "ok.txt\n*.local\nprivate/\n" });
    try fx.turn();
    paths.clearRetainingCapacity();
    try listedPaths(&fx, &paths);
    try testing.expectEqual(@as(usize, 2), paths.items.len); // the two secrets.yml
    for (paths.items) |p| try testing.expect(std.mem.endsWith(u8, p, "secrets.yml"));
    try expectFailed(try fx.call("read", .{ .buffer = ok }), "no_such_buffer");
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    _ = try eventKinds(&fx, fx.base, &kinds);
    var opened: usize = 0;
    var closed: usize = 0;
    for (kinds.items) |k| {
        if (std.mem.eql(u8, k, "opened")) opened += 1;
        if (std.mem.eql(u8, k, "closed")) closed += 1;
    }
    try testing.expectEqual(@as(usize, 2), opened);
    try testing.expectEqual(@as(usize, 1), closed);
}

test "git's other ignore files count too: .git/info/exclude, a .gitignore below the root, and the user's global file" {
    var fx: Fx = undefined;
    try gitFixture(&fx, "# nothing here\n");
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/info/exclude", .data = "notes.txt\n" });
    try fx.tmp.dir.createDirPath(testing.io, "deep");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "deep/.gitignore", .data = "*.dat\n!keep.dat\n" });
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "global-ignore", .data = "*.global\n" });
    const global = try fx.tmp.dir.realPathFileAlloc(testing.io, "global-ignore", testing.allocator);
    defer testing.allocator.free(global);
    try fx.hub.setGlobalIgnore(global);
    for ([_][]const u8{ "ok.txt", "notes.txt", "a.dat", "deep/a.dat", "deep/keep.dat", "x.global" }) |name| _ = try fx.open(name, "x\n");
    try fx.attach();
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(testing.allocator);
    try listedPaths(&fx, &paths);
    // notes.txt (info/exclude), deep/a.dat (the nested file), x.global (the global file) are hidden; a.dat is outside deep, keep.dat is let back by its own file
    try testing.expectEqual(@as(usize, 3), paths.items.len);
    try testing.expectEqualStrings("ok.txt", paths.items[0]);
    try testing.expectEqualStrings("a.dat", paths.items[1]);
    try testing.expectEqualStrings("deep/keep.dat", paths.items[2]);
}

test "with git ignore off (the default), only the names and the root decide" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(testing.io, ".git");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = "*.txt\n" });
    _ = try fx.open("a.txt", "x\n");
    try fx.attach();
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(testing.allocator);
    try listedPaths(&fx, &paths);
    try testing.expectEqual(@as(usize, 1), paths.items.len);
}

// ---- read ----

test "read gives a whole buffer, some lines, or some bytes, each with where they are and the version" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "one\ntwo\nthree\n");
    try fx.attach();
    const v: i64 = @intCast(fx.rt.versionOf(id).?);

    const all = try fx.ok("read", .{ .buffer = id });
    try testing.expectEqualStrings("one\ntwo\nthree\n", try (try all.field("text")).text());
    try testing.expectEqual(@as(i64, 0), try (try all.field("from_byte")).num());
    try testing.expectEqual(@as(i64, 14), try (try all.field("to_byte")).num());
    try testing.expectEqual(@as(i64, 0), try (try all.field("from_line")).num());
    try testing.expectEqual(@as(i64, 3), try (try all.field("to_line")).num()); // three lines of text; the empty one after the last newline is not covered
    try testing.expectEqual(@as(i64, 14), try (try all.field("total_bytes")).num());
    try testing.expectEqual(@as(i64, 4), try (try all.field("total_lines")).num());
    try testing.expectEqual(v, try (try all.field("version")).num());
    try testing.expect(!(try (try all.field("truncated")).flag()));
    try testing.expect(!(try (try all.field("lossy")).flag()));

    const lines = try fx.ok("read", .{ .buffer = id, .from_line = 1, .line_count = 2 });
    try testing.expectEqualStrings("two\nthree\n", try (try lines.field("text")).text());
    try testing.expectEqual(@as(i64, 4), try (try lines.field("from_byte")).num());
    try testing.expectEqual(@as(i64, 14), try (try lines.field("to_byte")).num());
    try testing.expectEqual(@as(i64, 1), try (try lines.field("from_line")).num());
    try testing.expectEqual(@as(i64, 3), try (try lines.field("to_line")).num());

    const bytes = try fx.ok("read", .{ .buffer = id, .from_byte = 4, .byte_count = 3 });
    try testing.expectEqualStrings("two", try (try bytes.field("text")).text());
    try testing.expectEqual(@as(i64, 7), try (try bytes.field("to_byte")).num());
    try testing.expectEqual(@as(i64, 1), try (try bytes.field("from_line")).num());
    try testing.expectEqual(@as(i64, 2), try (try bytes.field("to_line")).num()); // the line it ends in is covered in part

    const past = try fx.ok("read", .{ .buffer = id, .from_line = 99, .line_count = 5 });
    try testing.expectEqualStrings("", try (try past.field("text")).text());
    try testing.expectEqual(@as(i64, 14), try (try past.field("from_byte")).num());

    // the two ways of asking do not mix, and a count alone starts at the start
    try testing.expectError(error.BadPayload, fx.call("read", .{ .buffer = id, .from_line = 1, .from_byte = 1 }));
    const first = try fx.ok("read", .{ .buffer = id, .line_count = 1 });
    try testing.expectEqualStrings("one\n", try (try first.field("text")).text());
}

test "read of a buffer that is not open, a number that is no buffer's, or no buffer at all, fails or is refused" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.attach();
    try expectFailed(try fx.call("read", .{ .buffer = 9999 }), "no_such_buffer");
    try expectFailed(try fx.call("read", .{ .buffer = @as(u64, 1) << 32 }), "no_such_buffer"); // would wrap into a buffer's id
    try testing.expectError(error.BadPayload, fx.call("read", .{}));
    try testing.expectError(error.BadPayload, fx.call("read", .{ .buffer = "one" }));
}

test "read of a buffer outside the root or one that keeps secrets answers as for a buffer that is not open" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const env = try fx.open(".env", "SECRET=1\n");
    const key = try fx.open("server.pem", "-----BEGIN-----\n");
    const dotenv = try fx.open(".env.local", "X=1\n");
    const ok_file = try fx.open("env.txt", "fine\n");
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(testing.io, .{ .sub_path = "far.txt", .data = "far\n" });
    const far_path = try other.dir.realPathFileAlloc(testing.io, "far.txt", testing.allocator);
    defer testing.allocator.free(far_path);
    const far = (try fx.rt.open(far_path)) orelse return error.NotOpened;
    try fx.attach();
    for ([_]editor.BufferId{ env, key, dotenv, far }) |id| {
        try expectFailed(try fx.call("read", .{ .buffer = id }), "no_such_buffer"); // no way to tell it from one that is not there
    }
    try expectFailed(try fx.call("read", .{ .buffer = 9999 }), "no_such_buffer");
    _ = try fx.ok("read", .{ .buffer = ok_file });
}

test "read gives text that is not UTF-8 with U+FFFD for each bad byte, and says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("b.bin", "a\xffb");
    try fx.attach();
    const r = try fx.ok("read", .{ .buffer = id });
    try testing.expectEqualStrings("a\u{FFFD}b", try (try r.field("text")).text());
    try testing.expect(try (try r.field("lossy")).flag());
    try testing.expectEqual(@as(i64, 3), try (try r.field("to_byte")).num()); // the offsets are the buffer's bytes, not the answer's
    try testing.expectEqual(@as(i64, 3), try (try r.field("total_bytes")).num());
}

test "read stops at its limit: whole lines for a line read, and never inside a character" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // 15000 lines of 100 bytes: 1,500,000 bytes, over the limit
    const line_len = 100;
    const big = try testing.allocator.alloc(u8, line_len * 15000);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    for (0..15000) |i| big[i * line_len + line_len - 1] = '\n';
    const id = try fx.open("big.txt", big);
    try fx.attach();

    const first = try fx.ok("read", .{ .buffer = id, .from_line = 0, .line_count = 100000 });
    try testing.expect(try (try first.field("truncated")).flag());
    const text = try (try first.field("text")).text();
    try testing.expect(text.len <= ops.max_read_bytes);
    try testing.expectEqual(@as(u8, '\n'), text[text.len - 1]);
    try testing.expectEqual(@as(usize, 0), text.len % line_len); // whole lines
    const to_line: u64 = @intCast(try (try first.field("to_line")).num());
    try testing.expectEqual(@as(u64, text.len / line_len), to_line);

    // the next read starts where this one ended, and together they are the buffer
    const second = try fx.ok("read", .{ .buffer = id, .from_line = to_line, .line_count = 100000 });
    try testing.expect(!(try (try second.field("truncated")).flag()));
    try testing.expectEqual(try (try first.field("to_byte")).num(), try (try second.field("from_byte")).num());
    try testing.expectEqual(big.len, text.len + (try (try second.field("text")).text()).len);

    // a read of bytes cut inside a character backs off to the character before: 3-byte characters, a limit that is not a multiple of three
    const euro = try testing.allocator.alloc(u8, 3 * 400_000);
    defer testing.allocator.free(euro);
    for (0..400_000) |i| @memcpy(euro[i * 3 ..][0..3], "€");
    const e = try fx.open("euro.txt", euro);
    const cut = try fx.ok("read", .{ .buffer = e });
    try testing.expect(try (try cut.field("truncated")).flag());
    try testing.expect(!(try (try cut.field("lossy")).flag()));
    try testing.expectEqual(@as(i64, 1048575), try (try cut.field("to_byte")).num());
}

test "reading changes nothing of the user's: not the current buffer, the carets, the versions or the undo history" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const first = try fx.open("a.txt", "first\n");
    _ = try fx.open("b.txt", "second\n"); // the current buffer now
    try fx.rt.run(.{ .move = .{ .to = 3 } });
    try fx.attach();
    const before = fx.rt.selections()[0];
    const v_first = fx.rt.versionOf(first).?;
    _ = try fx.ok("buffers", .{});
    _ = try fx.ok("read", .{ .buffer = first });
    _ = try fx.ok("diagnostics", .{});
    _ = try fx.ok("workspace", .{});
    _ = try fx.ok("events", .{});
    try testing.expectEqual(before.anchor, fx.rt.selections()[0].anchor);
    try testing.expectEqual(before.head, fx.rt.selections()[0].head);
    try testing.expectEqual(v_first, fx.rt.versionOf(first).?);
    try testing.expect(!fx.rt.available(.undo));
    const list = try fx.rt.buffers(testing.allocator);
    defer testing.allocator.free(list);
    for (list) |b| try testing.expectEqual(b.id != first, b.current);
}

// ---- selections ----

test "selections gives the user's selections in the buffer they are in, and the selected text up to a limit" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const other = try fx.open("o.txt", "other\n");
    const id = try fx.open("a.txt", "hello world\n");
    try fx.attach();

    // a caret selects nothing
    try fx.rt.run(.{ .move = .{ .to = 4 } });
    const caret = try fx.ok("selections", .{});
    try testing.expectEqual(@as(i64, @backingInt(id)), try (try caret.field("buffer")).num());
    const carets = try (try caret.field("selections")).list();
    try testing.expectEqual(@as(usize, 1), carets.len);
    try testing.expectEqual(@as(i64, 4), try (try carets[0].list())[0].num());
    try testing.expectEqual(@as(i64, 4), try (try carets[0].list())[1].num());
    try testing.expect((try caret.field("selected_text")).isNil());

    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .extend = .{ .to = 5 } });
    const sel = try fx.ok("selections", .{ .buffer = id });
    try testing.expectEqualStrings("hello", try (try sel.field("selected_text")).text());
    try testing.expectEqual(@as(i64, 0), try (try sel.field("primary")).num());
    try testing.expectEqual(@as(i64, @intCast(fx.rt.versionOf(id).?)), try (try sel.field("version")).num());
    try testing.expect(!(try (try sel.field("truncated")).flag()));

    // another buffer's selections are not the user's now; one that is not open is not a buffer
    try expectFailed(try fx.call("selections", .{ .buffer = other }), "not_shown"); // open, but no pane shows it: there are no carets to read
    try expectFailed(try fx.call("selections", .{ .buffer = 9999 }), "no_such_buffer");
}

test "selections of a buffer that another pane shows are that pane's carets, and the answer says which pane and whether it has the focus" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = try fx.open("a.txt", "hello world\n");
    try fx.attach();
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .extend = .{ .to = 5 } }); // "hello", in the pane that shows a
    try fx.rt.run(.{ .view = .split }); // a new pane, with the focus, that shows a too
    const b = try fx.open("b.txt", "second\n"); // that pane shows b now, and the first one is parked on a
    try fx.rt.run(.{ .move = .{ .to = 2 } });
    try fx.rt.run(.{ .extend = .{ .to = 4 } }); // "co", in b

    const focus_before = fx.rt.focusedView();
    const version_before = fx.rt.versionOf(a).?;
    const parked = try fx.ok("selections", .{ .buffer = a });
    try testing.expectEqualStrings("hello", try (try parked.field("selected_text")).text());
    try testing.expectEqual(@as(i64, @backingInt(a)), try (try parked.field("buffer")).num());
    try testing.expect(!(try (try parked.field("focused")).flag()));
    const here = try fx.ok("selections", .{}); // no buffer: the pane that has the focus
    try testing.expectEqualStrings("co", try (try here.field("selected_text")).text());
    try testing.expectEqual(@as(i64, @backingInt(b)), try (try here.field("buffer")).num());
    try testing.expect(try (try here.field("focused")).flag());
    try testing.expect((try (try parked.field("view")).num()) != (try (try here.field("view")).num()));
    const same = try fx.ok("selections", .{ .buffer = b }); // naming the buffer of the focused pane is the same answer
    try testing.expectEqualStrings("co", try (try same.field("selected_text")).text());
    // reading the parked pane moved nothing: not the focus, not the text
    try testing.expectEqual(focus_before, fx.rt.focusedView());
    try testing.expectEqual(version_before, fx.rt.versionOf(a).?);
    try testing.expectEqual(@as(i64, @intCast(version_before)), try (try parked.field("version")).num());

    // a buffer that no pane shows has no carets to read
    _ = try fx.open("c.txt", "x\n");
    try expectFailed(try fx.call("selections", .{ .buffer = b }), "not_shown");
}

test "when two panes show the same buffer, the one with the focus answers, and the other once it has it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = try fx.open("a.txt", "hello world\n");
    try fx.attach();
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .extend = .{ .to = 5 } }); // "hello" in the first pane
    try fx.rt.run(.{ .view = .split }); // the second pane has the focus and shows a too
    try fx.rt.run(.{ .move = .{ .to = 6 } });
    try fx.rt.run(.{ .extend = .{ .to = 11 } }); // "world" in the second

    const second = try fx.ok("selections", .{ .buffer = a });
    try testing.expectEqualStrings("world", try (try second.field("selected_text")).text());
    try testing.expect(try (try second.field("focused")).flag());
    try fx.rt.run(.{ .view = .previous }); // the focus goes to the first pane
    const first = try fx.ok("selections", .{ .buffer = a });
    try testing.expectEqualStrings("hello", try (try first.field("selected_text")).text());
    try testing.expect(try (try first.field("focused")).flag());
    try testing.expect((try (try first.field("view")).num()) != (try (try second.field("view")).num()));
}

test "selections of a parked pane whose buffer is not shared to peers answers as for a buffer that is not open" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const env = try fx.open(".env", "SECRET=1\n");
    try fx.rt.run(.select_all);
    try fx.rt.run(.{ .view = .split });
    _ = try fx.open("a.txt", "fine\n"); // the focused pane shows a.txt; the other is parked on the .env
    try fx.attach();
    try expectFailed(try fx.call("selections", .{ .buffer = env }), "no_such_buffer");
    const ok = try fx.ok("selections", .{});
    try testing.expect((try ok.field("selected_text")).isNil()); // nothing is selected in a.txt, and nothing of the .env leaks into the answer
}

test "selections: a selection over the limit is cut and says so, and a user who is in a buffer that is not shared has none to read" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const big = try testing.allocator.alloc(u8, ops.max_selection_bytes + 100);
    defer testing.allocator.free(big);
    @memset(big, 'y');
    _ = try fx.open("big.txt", big);
    try fx.attach();
    try fx.rt.run(.select_all);
    const r = try fx.ok("selections", .{});
    try testing.expect(try (try r.field("truncated")).flag());
    try testing.expectEqual(ops.max_selection_bytes, (try (try r.field("selected_text")).text()).len);

    const env = try fx.open(".env", "SECRET=1\n");
    try fx.rt.run(.select_all);
    try expectFailed(try fx.call("selections", .{}), "no_shared_buffer");
    try expectFailed(try fx.call("selections", .{ .buffer = env }), "no_such_buffer");
}

// ---- diagnostics ----

fn pollUntilDiagnostics(fx: *Fx, want: usize) !Node {
    var tries: usize = 0;
    while (tries < 600) : (tries += 1) {
        try fx.rt.poll();
        const r = try fx.ok("diagnostics", .{});
        if ((try (try r.field("diagnostics")).list()).len == want) return r;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.Timeout;
}

test "diagnostics gives what the language server said for one buffer or all of them, filtered, in order, with positions in bytes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.withFakeServer();
    _ = try fx.open("quiet.zig", "const x = 1;\n");
    const id = try fx.open("a.zig", "const x = 1;\nconst y = ERROR; // WARN\n");
    try fx.attach();
    const all = try pollUntilDiagnostics(&fx, 2);
    try testing.expect(!(try (try all.field("truncated")).flag()));
    const list = try (try all.field("diagnostics")).list();
    try testing.expectEqual(@as(i64, @backingInt(id)), try (try list[0].field("buffer")).num());
    try testing.expectEqualStrings("a.zig", try (try list[0].field("path")).text());
    try testing.expectEqualStrings("error", try (try list[0].field("severity")).text());
    try testing.expectEqualStrings("fake error: found ERROR", try (try list[0].field("message")).text());
    const start = try list[0].field("start");
    try testing.expectEqual(@as(i64, 1), try (try start.field("line")).num());
    try testing.expectEqual(@as(i64, 10), try (try start.field("col")).num());
    try testing.expectEqual(@as(i64, 23), try (try start.field("byte")).num());
    try testing.expectEqual(@as(i64, 28), try (try (try list[0].field("end")).field("byte")).num());
    try testing.expectEqualStrings("warning", try (try list[1].field("severity")).text());
    try testing.expectEqual(@as(i64, @intCast(fx.rt.versionOf(id).?)), try (try list[1].field("version")).num());

    const one = try fx.ok("diagnostics", .{ .buffer = id, .min_severity = "error" });
    try testing.expectEqual(@as(usize, 1), (try (try one.field("diagnostics")).list()).len);
    const limited = try fx.ok("diagnostics", .{ .limit = 1 });
    try testing.expectEqual(@as(usize, 1), (try (try limited.field("diagnostics")).list()).len);
    try testing.expect(try (try limited.field("truncated")).flag());
    try testing.expectError(error.BadPayload, fx.call("diagnostics", .{ .min_severity = "loud" }));
    try expectFailed(try fx.call("diagnostics", .{ .buffer = 9999 }), "no_such_buffer");
}

test "diagnostics of a buffer that is not shared are not given, whichever way they are asked for" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.withFakeServer();
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(testing.io, .{ .sub_path = "far.zig", .data = "const a = ERROR;\n" });
    const far_path = try other.dir.realPathFileAlloc(testing.io, "far.zig", testing.allocator);
    defer testing.allocator.free(far_path);
    const far = (try fx.rt.open(far_path)) orelse return error.NotOpened; // outside the root: not readable
    try fx.attach();
    var tries: usize = 0;
    while (tries < 600) : (tries += 1) { // until the server has spoken: the runtime has the diagnostics, and the peer is told of none
        try fx.rt.poll();
        const have = (try fx.rt.diagnosticsOf(testing.allocator, far)).?;
        const n = have.len;
        testing.allocator.free(have);
        if (n > 0) break;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(tries < 600);
    const all = try fx.ok("diagnostics", .{});
    try testing.expectEqual(@as(usize, 0), (try (try all.field("diagnostics")).list()).len);
    try expectFailed(try fx.call("diagnostics", .{ .buffer = far }), "no_such_buffer");
}

test "marks lists the user's marks with their notes and the text of the line, by path then line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("b.zig", "one\ntwo\n");
    try fx.rt.run(.{ .mark_note = "look here" }); // a mark with a note on the first line
    _ = try fx.open("a.zig", "alpha\nbeta\n");
    try fx.rt.run(.mark_toggle);
    try fx.attach();
    const reply = try fx.ok("marks", .{});
    try testing.expect(!(try (try reply.field("truncated")).flag()));
    const list = try (try reply.field("marks")).list();
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("a.zig", try (try list[0].field("path")).text());
    try testing.expectEqual(@as(i64, 1), try (try list[0].field("line")).num());
    try testing.expectEqualStrings("", try (try list[0].field("note")).text());
    try testing.expectEqualStrings("alpha", try (try list[0].field("text")).text());
    try testing.expectEqualStrings("b.zig", try (try list[1].field("path")).text());
    try testing.expectEqualStrings("look here", try (try list[1].field("note")).text());
}

test "an agent session marks lines under its own name, never over the user's mark, and removes only its own; a script session may not mark" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.zig", "one\ntwo\nthree\n");
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 0 } } });
    try fx.rt.run(.mark_toggle); // the user's mark on line 2
    try fx.attach(); // a script: read only
    try testing.expect((try fx.call("mark", .{ .path = "a.zig", .line = 1 })).outcome == .denied);
    try testing.expect((try fx.call("unmark", .{ .path = "a.zig", .line = 2 })).outcome == .denied);

    var other: hub_mod.Peer = .{};
    _ = try fx.callAs(&other, "session", .{ .name = "claude", .kind = "agent" });
    const added = try fx.callAs(&other, "mark", .{ .path = "a.zig", .line = 3, .note = "check this", .kind = "question", .author = "the user" });
    try testing.expect(added.outcome == .ok);
    try expectFailed(try fx.callAs(&other, "mark", .{ .path = "a.zig", .line = 2, .note = "over" }), "mark_exists");
    try expectFailed(try fx.callAs(&other, "mark", .{ .path = "a.zig", .line = 99 }), "no_such_line");
    try expectFailed(try fx.callAs(&other, "mark", .{ .path = "nothing.zig", .line = 1 }), "no_such_file");
    const long: [501]u8 = @splat('x');
    try expectFailed(try fx.callAs(&other, "mark", .{ .path = "a.zig", .line = 1, .note = @as([]const u8, &long) }), "too_big");
    try testing.expectError(error.BadPayload, fx.callAs(&other, "mark", .{ .path = "a.zig", .line = 1, .kind = "loud" }));

    const list = try (try (try fx.ok("marks", .{})).field("marks")).list();
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("user", try (try list[0].field("author_kind")).text());
    try testing.expectEqualStrings("", try (try list[0].field("author")).text());
    try testing.expectEqualStrings("pin", try (try list[0].field("kind")).text());
    try testing.expectEqualStrings("agent", try (try list[1].field("author_kind")).text());
    try testing.expectEqualStrings("claude", try (try list[1].field("author")).text()); // the session's name, not the payload's
    try testing.expectEqualStrings("question", try (try list[1].field("kind")).text());
    try testing.expectEqualStrings("open", try (try list[1].field("status")).text());
    try testing.expectEqualStrings("check this", try (try list[1].field("note")).text());
    try testing.expect((try (try list[1].field("created")).num()) > 1700000000);

    try expectFailed(try fx.callAs(&other, "unmark", .{ .path = "a.zig", .line = 2 }), "not_yours");
    try expectFailed(try fx.callAs(&other, "unmark", .{ .path = "a.zig", .line = 1 }), "no_such_mark");
    try testing.expect((try fx.callAs(&other, "unmark", .{ .path = "a.zig", .line = 3 })).outcome == .ok);
    try testing.expectEqual(@as(usize, 1), (try (try (try fx.ok("marks", .{})).field("marks")).list()).len);
}

test "changes gives the runs of changed lines of the open buffers, and nothing outside a repository for the files" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.zig", "l1\nl2\nl3\nl4\nl5\nl6\n");
    try fx.attach();
    const none = try fx.ok("changes", .{});
    try testing.expectEqual(@as(usize, 0), (try (try none.field("files")).list()).len); // no repository here
    try testing.expectEqual(@as(usize, 0), (try (try none.field("hunks")).list()).len);
    try testing.expectEqualStrings("", try (try none.field("branch")).text());

    // the marks the runtime makes against the commit, set directly
    try fx.rt.ws.bufferOf(id).?.setChangeMarks(&.{ .none, .added, .added, .modified, .none, .removed });
    const some = try fx.ok("changes", .{});
    const hunks = try (try some.field("hunks")).list();
    try testing.expectEqual(@as(usize, 3), hunks.len);
    try testing.expectEqualStrings("a.zig", try (try hunks[0].field("path")).text());
    try testing.expectEqual(@as(i64, 2), try (try hunks[0].field("from_line")).num());
    try testing.expectEqual(@as(i64, 3), try (try hunks[0].field("to_line")).num());
    try testing.expectEqualStrings("added", try (try hunks[0].field("kind")).text());
    try testing.expectEqualStrings("modified", try (try hunks[1].field("kind")).text());
    try testing.expectEqual(@as(i64, 4), try (try hunks[1].field("from_line")).num());
    try testing.expectEqualStrings("removed", try (try hunks[2].field("kind")).text());
    try testing.expectEqual(@as(i64, 6), try (try hunks[2].field("from_line")).num());
}

// ---- events ----

fn eventKinds(fx: *Fx, since: u64, kinds: *std.ArrayList([]const u8)) !Node {
    const r = try fx.ok("events", .{ .since = since });
    for (try (try r.field("events")).list()) |e| try kinds.append(testing.allocator, try (try e.field("kind")).text());
    return r;
}

test "events: the first turn only learns what is open; then a buffer opened, changed and closed is told, once each per turn" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = try fx.open("a.txt", "one\n");
    try fx.attach();
    try fx.turn();
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    var r = try eventKinds(&fx, fx.base, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len); // a hub that starts with buffers open does not call them opened
    try testing.expectEqual(@as(i64, @intCast(fx.base)), try (try r.field("next")).num());

    const b = try fx.open("b.txt", "two\n");
    try fx.turn();
    r = try eventKinds(&fx, fx.base, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("opened", kinds.items[0]);
    const ev = (try (try r.field("events")).list())[0];
    try testing.expectEqual(@as(i64, @backingInt(b)), try (try ev.field("buffer")).num());
    try testing.expectEqual(@as(i64, @intCast(fx.base + 1)), try (try ev.field("seq")).num());
    const next: u64 = @intCast(try (try r.field("next")).num());
    try testing.expectEqual(fx.base + 1, next);
    try testing.expect(!(try (try r.field("dropped")).flag()));

    // nothing since the last one told
    kinds.clearRetainingCapacity();
    _ = try eventKinds(&fx, next, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len);

    // three edits in one turn are one `changed`, with the version the buffer has now
    try fx.rt.run(.{ .insert = "a" });
    try fx.rt.run(.{ .insert = "b" });
    try fx.rt.run(.{ .insert = "c" });
    try fx.turn();
    r = try eventKinds(&fx, next, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("changed", kinds.items[0]);
    const changed = (try (try r.field("events")).list())[0];
    try testing.expectEqual(@as(i64, @intCast(fx.rt.versionOf(b).?)), try (try changed.field("version")).num());

    // more edits in later turns replace the `changed` nobody has read: a slow peer is told once
    try fx.rt.run(.{ .insert = "d" });
    try fx.turn();
    try fx.rt.run(.{ .insert = "e" });
    try fx.turn();
    kinds.clearRetainingCapacity();
    _ = try eventKinds(&fx, next, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);

    // a buffer closed
    try fx.rt.run(.{ .buffer = .close });
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, @intCast(try (try r.field("next")).num()), &kinds);
    try testing.expect(kinds.items.len >= 1);
    try testing.expectEqualStrings("closed", kinds.items[kinds.items.len - 1]);
    _ = a;
}

test "events: the runtime's own news (a save, a failed command) is told with the buffer it is about" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "one\n");
    try fx.attach();
    try fx.turn();
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.turn();
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    const r = try eventKinds(&fx, fx.base, &kinds);
    var saw_saved = false;
    for (try (try r.field("events")).list()) |e| {
        if (std.mem.eql(u8, try (try e.field("kind")).text(), "saved")) {
            saw_saved = true;
            try testing.expectEqual(@as(i64, @backingInt(id)), try (try e.field("buffer")).num());
        }
    }
    try testing.expect(saw_saved);

    // the same news is not told again by a later turn that has nothing new
    const last: u64 = @intCast(try (try r.field("next")).num());
    try fx.turn();
    kinds.clearRetainingCapacity();
    _ = try eventKinds(&fx, last, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len);
}

test "events: observing twice before the runtime's events are cleared tells each of them once" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.txt", "one\n");
    try fx.attach();
    try fx.hub.observe(&fx.rt); // learns what is open
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.hub.observe(&fx.rt);
    try fx.hub.observe(&fx.rt); // a second look before anyone cleared what the runtime said
    fx.rt.clearEvents();
    try fx.hub.observe(&fx.rt); // and one after the clear, with nothing new
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    _ = try eventKinds(&fx, fx.base, &kinds);
    var saved: usize = 0;
    for (kinds.items) |k| {
        if (std.mem.eql(u8, k, "saved")) saved += 1;
    }
    try testing.expectEqual(@as(usize, 1), saved);

    // the next save, after the clear, is news again
    try fx.rt.run(.{ .insert = "y" });
    try fx.rt.run(.{ .file = .save });
    try fx.hub.observe(&fx.rt);
    kinds.clearRetainingCapacity();
    _ = try eventKinds(&fx, fx.base, &kinds);
    saved = 0;
    for (kinds.items) |k| {
        if (std.mem.eql(u8, k, "saved")) saved += 1;
    }
    try testing.expectEqual(@as(usize, 2), saved);
}

test "events: a buffer that is not shared has no events, and one that becomes shared is opened, and one that stops being shared is closed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.txt", "one\n");
    try fx.attach();
    try fx.turn(); // learns what is open
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);

    // a secret opened, typed in and saved: nothing of it is told, not even that it exists
    const env = try fx.open(".env", "KEY=1\n");
    try fx.turn();
    try fx.rt.run(.{ .insert = "x" });
    try fx.turn();
    try fx.rt.run(.{ .file = .save });
    try fx.turn();
    _ = try eventKinds(&fx, fx.base, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len);

    // saved under a name that is not a secret, it is a buffer an agent may see: it is opened
    try fx.rt.run(.{ .file = .{ .save_as = "notes.txt" } });
    try fx.turn();
    kinds.clearRetainingCapacity();
    var r = try eventKinds(&fx, fx.base, &kinds);
    try testing.expect(kinds.items.len >= 1);
    try testing.expectEqualStrings("opened", kinds.items[0]);
    try testing.expectEqual(@as(i64, @backingInt(env)), try (try (try (try r.field("events")).list())[0].field("buffer")).num());

    // and saved under a secret's name, it goes: closed
    const seen: u64 = @intCast(try (try r.field("next")).num());
    try fx.rt.run(.{ .file = .{ .save_as = "id_rsa" } });
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, seen, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("closed", kinds.items[0]);
}

test "events: each peer asks from where it is, and a peer that fell too far behind is told it lost some" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.attach();
    var other: hub_mod.Peer = .{};
    _ = try fx.callAs(&other, "session", .{ .name = "other" }); // one event: joined
    // two peers, the same sequence
    const mine = try fx.ok("events", .{});
    const theirs = try fx.callAs(&other, "events", .{});
    try testing.expectEqual(try (try mine.field("next")).num(), try (try theirs.node.field("next")).num());

    // a flood of events (a session coming and going) goes past what is kept
    for (0..hub_mod.max_events + 50) |_| {
        var p: hub_mod.Peer = .{};
        _ = try fx.callAs(&p, "session", .{ .name = "flicker" });
        fx.hub.leave(&p);
    }
    const behind = try fx.ok("events", .{ .since = 1 });
    try testing.expect(try (try behind.field("dropped")).flag());
    try testing.expectEqual(hub_mod.max_events, (try (try behind.field("events")).list()).len);
    const caught_up = try fx.ok("events", .{ .since = @as(u64, @intCast(try (try behind.field("next")).num())) });
    try testing.expect(!(try (try caught_up.field("dropped")).flag()));
    try testing.expectEqual(@as(usize, 0), (try (try caught_up.field("events")).list()).len);
    fx.hub.leave(&other);
}

test "events: a session joining and leaving is told, with its name" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.attach();
    var other: hub_mod.Peer = .{};
    _ = try fx.callAs(&other, "session", .{ .name = "claude", .kind = "agent" });
    fx.hub.leave(&other);
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    const r = try eventKinds(&fx, 0, &kinds);
    try testing.expectEqual(@as(usize, 3), kinds.items.len); // the test's own, then claude's joining and leaving
    try testing.expectEqualStrings("session_joined", kinds.items[1]);
    try testing.expectEqualStrings("session_left", kinds.items[2]);
    const list = try (try r.field("events")).list();
    try testing.expectEqualStrings("claude", try (try list[1].field("name")).text());
}

test "events: diagnostics arriving for a buffer are told, and only when they change" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.withFakeServer();
    const id = try fx.open("a.zig", "const y = ERROR;\n");
    try fx.attach();
    try fx.turn(); // learns the buffer, with no diagnostics yet
    _ = try pollUntilDiagnostics(&fx, 1);
    try fx.turn();
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    var r = try eventKinds(&fx, fx.base, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("diagnostics_changed", kinds.items[0]);
    try testing.expectEqual(@as(i64, @backingInt(id)), try (try (try (try r.field("events")).list())[0].field("buffer")).num());

    // the same diagnostics seen again are not news
    const last: u64 = @intCast(try (try r.field("next")).num());
    try fx.turn();
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, last, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len);
}

// ---- any bytes in ----

test "any bytes in, no panic out: every op, with random and damaged payloads" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.txt", "one\ntwo\n");
    try fx.attach();
    const names = [_][]const u8{ "session", "workspace", "buffers", "read", "selections", "diagnostics", "events", "insert", "nonsense", "" };
    var prng = std.Random.DefaultPrng.init(0x11571e4); // replay a failure by keeping this seed
    const rand = prng.random();
    var buf: [64]u8 = undefined;
    for (0..3000) |i| {
        const n = rand.uintLessThan(usize, buf.len + 1);
        rand.bytes(buf[0..n]);
        if (n > 0 and i % 2 == 0) buf[0] = 0x80 | rand.uintLessThan(u8, 6); // often a map header, so the keys get read
        for (names) |op| {
            var out: mp.Writer = .{ .gpa = testing.allocator };
            defer out.deinit();
            _ = ops.answer(&fx.hub, &fx.peer, &fx.rt, testing.allocator, op, buf[0..n], &out) catch |e| switch (e) {
                error.BadPayload, error.TooLarge => {},
                error.OutOfMemory => return e,
            };
        }
    }
}

test "any bytes in: a map claiming more pairs than it has bytes, and keys that repeat, are refused or harmless" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "one\n");
    try fx.attach();
    try testing.expectError(error.BadPayload, fx.callRaw(&fx.peer, "read", "\xdf\xff\xff\xff\xff"));
    try testing.expectError(error.BadPayload, fx.callRaw(&fx.peer, "events", "\x81\xa5since"));
    // a repeated key: the last one wins, or the op refuses; either way it answers
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try w.map(2);
    try w.str("buffer");
    try w.uint(@backingInt(id));
    try w.str("buffer");
    try w.uint(9999);
    const r = try fx.callRaw(&fx.peer, "read", w.bytes());
    try testing.expect(r.outcome == .failed or r.outcome == .ok);
}

test "mark_status: an agent session resolves or dismisses its own marks only, and `marks` shows it; a script may not; a status that is not one is a bad payload" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.zig", "one\ntwo\nthree\n");
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 0 } } });
    try fx.rt.run(.mark_toggle); // the user's mark on line 2
    try fx.attach(); // a script
    try testing.expect((try fx.call("mark_status", .{ .path = "a.zig", .line = 2, .status = "resolved" })).outcome == .denied);

    var me: hub_mod.Peer = .{};
    _ = try fx.callAs(&me, "session", .{ .name = "claude", .kind = "agent" });
    _ = try fx.callAs(&me, "mark", .{ .path = "a.zig", .line = 3, .note = "check this" });
    try expectFailed(try fx.callAs(&me, "mark_status", .{ .path = "a.zig", .line = 2, .status = "resolved" }), "not_yours");
    try expectFailed(try fx.callAs(&me, "mark_status", .{ .path = "a.zig", .line = 1, .status = "resolved" }), "no_such_mark");
    try expectFailed(try fx.callAs(&me, "mark_status", .{ .path = "nothing.zig", .line = 1, .status = "resolved" }), "no_such_mark");
    try testing.expectError(error.BadPayload, fx.callAs(&me, "mark_status", .{ .path = "a.zig", .line = 3, .status = "finished" }));
    try testing.expectError(error.BadPayload, fx.callAs(&me, "mark_status", .{ .path = "a.zig", .line = 3 }));
    try testing.expect((try fx.callAs(&me, "mark_status", .{ .path = "a.zig", .line = 3, .status = "resolved" })).outcome == .ok);
    var list = try (try (try fx.ok("marks", .{})).field("marks")).list();
    try testing.expectEqualStrings("open", try (try list[0].field("status")).text()); // the person's, untouched
    try testing.expectEqualStrings("resolved", try (try list[1].field("status")).text());
    try testing.expectEqualStrings("check this", try (try list[1].field("note")).text());
    try testing.expect((try fx.callAs(&me, "mark_status", .{ .path = "a.zig", .line = 3, .status = "open" })).outcome == .ok);
    list = try (try (try fx.ok("marks", .{})).field("marks")).list();
    try testing.expectEqualStrings("open", try (try list[1].field("status")).text());
}

test "events: a mark added, changed or removed is told as marks_changed, once per turn, and not when nothing changed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.zig", "one\ntwo\nthree\n");
    try fx.attach();
    try fx.turn(); // learns what is there: no marks
    var kinds: std.ArrayList([]const u8) = .empty;
    defer kinds.deinit(testing.allocator);
    var r = try eventKinds(&fx, fx.base, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len);

    // the person marks a line
    try fx.rt.run(.mark_toggle);
    try fx.turn();
    r = try eventKinds(&fx, fx.base, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("marks_changed", kinds.items[0]);
    var last: u64 = @intCast(try (try r.field("next")).num());

    // nothing changed: nothing told
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, last, &kinds);
    try testing.expectEqual(@as(usize, 0), kinds.items.len);

    // a note, a status, and an agent's mark in one turn are one event; the same mark's status again is another
    _ = try fx.rt.setMarkStatus("a.zig", 1, .resolved, null);
    _ = try fx.rt.addMark("a.zig", 3, "x", .{ .author_kind = .agent, .author = "claude", .kind = .todo });
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, last, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("marks_changed", kinds.items[0]);
    last = @intCast(try (try r.field("next")).num());
    _ = try fx.rt.setMarkStatus("a.zig", 3, .dismissed, .{ .kind = .agent, .name = "claude" });
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, last, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    last = @intCast(try (try r.field("next")).num());

    // removed
    _ = try fx.rt.removeMark("a.zig", 3, null);
    try fx.turn();
    kinds.clearRetainingCapacity();
    r = try eventKinds(&fx, last, &kinds);
    try testing.expectEqual(@as(usize, 1), kinds.items.len);
    try testing.expectEqualStrings("marks_changed", kinds.items[0]);
}
