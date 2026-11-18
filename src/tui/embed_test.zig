//! `fugon --embed` driven as a value: a client sends protocol messages to the `Service` and reads the pictures back into a `protocol.screen.Screen`,
//! as a host would. No process, no terminal. These tests are the specification of `embed.zig`.
const std = @import("std");
const protocol = @import("protocol");
const embed = @import("embed.zig");

const testing = std.testing;
const mp = protocol.msgpack;

const File = struct { name: []const u8, data: []const u8 };

/// The width of the gutter (three digits, a mark and a space): the text of line one starts at this column.
const gutter = 5;

const Client = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    svc: *embed.Service,
    out: mp.Writer,
    screen: protocol.screen.Screen,
    id: protocol.Id = 0,

    fn start(c: *Client, files: []const File) !void {
        c.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer c.tmp.cleanup();
        c.root = try c.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(c.root);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(testing.allocator);
        for (files) |f| {
            try c.tmp.dir.writeFile(testing.io, .{ .sub_path = f.name, .data = f.data });
            try names.append(testing.allocator, f.name);
        }
        c.svc = try embed.Service.create(testing.allocator, testing.io, c.root, names.items);
        errdefer c.svc.destroy();
        c.out = .{ .gpa = testing.allocator };
        c.screen = .init(testing.allocator);
        c.id = 0;
    }

    fn deinit(c: *Client) void {
        c.screen.deinit();
        c.out.deinit();
        c.svc.destroy();
        testing.allocator.free(c.root);
        c.tmp.cleanup();
    }

    /// Sends `body` as the next request and returns what the service answered (decoded into `arena`).
    fn ask(c: *Client, arena: std.mem.Allocator, req: protocol.Body) !protocol.Result {
        c.id += 1;
        c.out.clear();
        try c.svc.handle(protocol.own_channel, .{ .request = .{ .id = c.id, .body = req } }, &c.out);
        const f = switch (protocol.codec.next(c.out.bytes())) {
            .frame => |f| f,
            else => return error.BadFrame,
        };
        const m = try protocol.codec.decode(c.svc.codec, f.body, arena);
        try testing.expectEqual(c.id, m.reply.id);
        return m.reply.result;
    }

    fn apply(c: *Client, result: protocol.Result) !void {
        const pic = result.ok.picture.picture;
        try testing.expectEqual(protocol.screen.Applied.ok, try c.screen.apply(pic));
    }

    /// hello, open, and attach at `rows` by `cols`: the first picture is whole.
    fn attach(c: *Client, rows: u16, cols: u16) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const hello = try c.ask(arena.allocator(), .{ .hello = .{ .codecs = &.{.msgpack} } });
        try testing.expectEqualStrings("fugon", hello.ok.hello.tool);
        try testing.expect(hello.ok.hello.caps.grid);
        _ = try c.ask(arena.allocator(), .open);
        const first = try c.ask(arena.allocator(), .{ .attach = .{ .surface = 0, .rows = rows, .cols = cols } });
        try testing.expect(first.ok.picture.picture == .whole);
        try c.apply(first);
    }

    /// One input, and the picture it caused (a patch against what the client holds, applied).
    fn send(c: *Client, in: ?protocol.Input) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const r = try c.ask(arena.allocator(), .{ .view = .{ .look = .{ .have = c.screen.seq }, .input = in } });
        try c.apply(r);
    }

    fn key(c: *Client, k: protocol.Key, mods: protocol.Mods) !void {
        try c.send(.{ .key = .{ .key = k, .mods = mods } });
    }

    fn text(c: *Client, s: []const u8) !void {
        try c.send(.{ .text = .{ .utf8 = s } });
    }

    /// The text of picture row `i`, trailing blanks cut.
    fn row(c: *Client, i: usize) ![]u8 {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(testing.allocator);
        if (i < c.screen.rowCount()) try c.screen.rowText(i, &line, testing.allocator);
        while (line.items.len > 0 and line.items[line.items.len - 1] == ' ') _ = line.pop();
        return line.toOwnedSlice(testing.allocator);
    }

    /// The text of row `i` after the gutter, trailing blanks cut.
    fn body(c: *Client, i: usize) ![]u8 {
        const whole = try c.row(i);
        defer testing.allocator.free(whole);
        return testing.allocator.dupe(u8, if (whole.len > gutter) whole[gutter..] else "");
    }

    fn expectBody(c: *Client, i: usize, want: []const u8) !void {
        const got = try c.body(i);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    /// Whether some row has `needle` in it.
    fn onScreen(c: *Client, needle: []const u8) !bool {
        for (0..c.screen.rowCount()) |i| {
            const r = try c.row(i);
            defer testing.allocator.free(r);
            if (std.mem.indexOf(u8, r, needle) != null) return true;
        }
        return false;
    }

    /// The look of the first run on row `i` whose text is exactly `text`.
    fn lookOf(c: *Client, i: usize, text_: []const u8) !?protocol.ClassDef.Look {
        for (0..c.screen.runCount(i)) |j| {
            const r = c.screen.run(i, j);
            if (std.mem.eql(u8, r.text, text_)) return c.screen.classLook(r.class) orelse .{};
        }
        return null;
    }

    fn cursorAt(c: *Client, row_: u16, offset: u32) !void {
        const cur = c.screen.cursor orelse return error.NoCursor;
        try testing.expectEqual(row_, cur.row);
        try testing.expectEqual(offset, cur.offset);
    }
};

test "attach answers with the whole screen: the text after a gutter of line numbers, and a status bar on the last row" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\nconst x = 1;\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    try c.expectBody(0, "fn f() void {}");
    try c.expectBody(1, "const x = 1;");
    const first = try c.row(0);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("   1 fn f() void {}", first);
    const bar = try c.row(9);
    defer testing.allocator.free(bar);
    try testing.expect(std.mem.indexOf(u8, bar, "a.zig") != null);
    try c.cursorAt(0, gutter);
}

test "typing goes through the editor, and the answer is a patch" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    const before = c.screen.seq;
    try c.text("x");
    try testing.expect(c.screen.seq > before);
    try c.expectBody(0, "xfn f() void {}");
    try c.cursorAt(0, gutter + 1);
}

test "the caret next to a bracket marks the pair: bold and underlined, as in the terminal" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    for (0..4) |_| try c.key(.right, .{});
    const look = (try c.lookOf(0, "()")) orelse return error.NoMarkedRun;
    try testing.expect(look.bold);
    try testing.expectEqual(protocol.ClassDef.Underline.single, look.underline);
    // away from the pair there is no mark
    try c.key(.end, .{});
    try testing.expectEqual(@as(?protocol.ClassDef.Look, null), try c.lookOf(0, "()"));
}

test "a chord opens the which-key list; escape closes it" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(24, 80);
    try testing.expect(!try c.onScreen("code"));
    try c.key(.k, .{ .alt = true });
    try testing.expect(try c.onScreen("code"));
    try c.key(.c, .{});
    try testing.expect(try c.onScreen("select"));
    try c.key(.escape, .{});
    try testing.expect(!try c.onScreen("select"));
}

test "Enter between braces opens the block, indented from the tree" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    try c.key(.end, .{});
    try c.key(.left, .{});
    try c.key(.enter, .{});
    try c.expectBody(0, "fn f() void {");
    try c.expectBody(2, "}");
    try c.cursorAt(1, gutter + 4);
}

test "typing a closer on a blank line goes back to where its block opened" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {\n    if (x) {\n        foo();\n        " }});
    defer c.deinit();
    try c.attach(10, 40);
    try c.key(.end, .{ .ctrl = true });
    try c.text("}");
    try c.expectBody(3, "    }");
    try c.cursorAt(3, gutter + 5);
}

test "what the client says about its terminal changes the chrome: reverse video until it is told, tinted after" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    const bar = 9;
    var reverse_before = false;
    for (0..c.screen.runCount(bar)) |j| {
        const look = c.screen.classLook(c.screen.run(bar, j).class) orelse continue;
        if (look.reverse) reverse_before = true;
    }
    try testing.expect(reverse_before);

    var payload: mp.Writer = .{ .gpa = testing.allocator };
    defer payload.deinit();
    try payload.map(2);
    try payload.str("fg");
    try payload.uint(0x657b83);
    try payload.str("bg");
    try payload.uint(0xfdf6e3);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try c.ask(arena.allocator(), .{ .ext = .{ .op = "terminal", .payload = payload.bytes() } });
    try testing.expectEqualStrings("terminal", r.ok.ext.op);
    try c.send(null);

    var reverse_after = false;
    var tinted = false;
    for (0..c.screen.runCount(bar)) |j| {
        const look = c.screen.classLook(c.screen.run(bar, j).class) orelse continue;
        if (look.reverse) reverse_after = true;
        if (look.bg != null) tinted = true;
    }
    try testing.expect(!reverse_after);
    try testing.expect(tinted);
}

test "a view can resize the screen" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try c.ask(arena.allocator(), .{ .view = .{ .look = .{ .rows = 6, .cols = 30, .have = c.screen.seq } } });
    try c.apply(r);
    const bar = try c.row(5);
    defer testing.allocator.free(bar);
    try testing.expect(std.mem.indexOf(u8, bar, "a.zig") != null);
    try testing.expect(c.screen.rowCount() <= 6);
}

test "a view before attach, an unknown op and an unreadable request are answered with errors, and close with done" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "x\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try c.ask(a, .{ .hello = .{ .codecs = &.{.msgpack} } });
    const early = try c.ask(a, .{ .view = .{} });
    try testing.expectEqual(protocol.ErrorCode.bad_request, early.err.code);
    const unknown = try c.ask(a, .{ .ext = .{ .op = "nope" } });
    try testing.expectEqual(protocol.ErrorCode.unsupported, unknown.err.code);
    const children = try c.ask(a, .children);
    try testing.expectEqual(protocol.ErrorCode.unsupported, children.err.code);
    const closed = try c.ask(a, .close);
    try testing.expect(closed.ok == .done);

    c.out.clear();
    try c.svc.unreadable(protocol.own_channel, 77, error.Malformed, &c.out);
    const f = switch (protocol.codec.next(c.out.bytes())) {
        .frame => |f| f,
        else => return error.BadFrame,
    };
    const m = try protocol.codec.decode(c.svc.codec, f.body, a);
    try testing.expectEqual(@as(protocol.Id, 77), m.reply.id);
    try testing.expectEqual(protocol.ErrorCode.bad_request, m.reply.result.err.code);
}

test "an idle tick says nothing and asks for no wake" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "x\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    c.out.clear();
    try testing.expectEqual(@as(?u32, null), try c.svc.tick(1000, &c.out));
    try testing.expectEqual(@as(usize, 0), c.out.bytes().len);
    try testing.expectEqual(@as(?u32, null), c.svc.nextWake());
}
