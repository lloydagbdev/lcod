//! `lcod --embed` driven as a value: a client sends protocol messages to the `Service` and reads the pictures back into a `protocol.screen.Screen`,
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
        try testing.expectEqualStrings("lcod", hello.ok.hello.tool);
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
    const bar = try c.row(8);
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
    const bar = 8;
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
    const bar = try c.row(4);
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

test "Ctrl+Q with nothing unsaved ends the service, and what comes after is neither applied nor answered" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "x\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    try testing.expect(!c.svc.done());
    try c.key(.q, .{ .ctrl = true }); // answered: the client gets its picture before the process ends
    try testing.expect(c.svc.done());
    c.out.clear();
    try c.svc.handle(protocol.own_channel, .{ .request = .{ .id = 99, .body = .{ .view = .{ .look = .{ .have = c.screen.seq }, .input = .{ .text = .{ .utf8 = "y" } } } } } }, &c.out);
    try testing.expectEqual(@as(usize, 0), c.out.bytes().len);
}

test "Ctrl+Q with unsaved text ends the service only when its question is answered with a quit" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "x\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    try c.text("y");
    try c.key(.q, .{ .ctrl = true });
    try testing.expect(!c.svc.done()); // asking
    try c.key(.escape, .{});
    try testing.expect(!c.svc.done()); // kept
    try c.key(.q, .{ .ctrl = true });
    try c.text("d");
    try testing.expect(c.svc.done()); // discarded
}

// ------------------------------------------------------------------ the core level (`embed_core.zig`)

/// A payload of `n` pairs is built by the caller: the map header, then the pairs.
fn mapOf(w: *mp.Writer, n: usize) !void {
    try w.map(n);
}

fn pairStr(w: *mp.Writer, key: []const u8, value: []const u8) !void {
    try w.str(key);
    try w.str(value);
}

fn pairUint(w: *mp.Writer, key: []const u8, value: u64) !void {
    try w.str(key);
    try w.uint(value);
}

/// Asks the core op `op` with `payload` and returns the bytes of the answer's payload (a copy owned by `arena`).
fn core(c: *Client, arena: std.mem.Allocator, op: []const u8, payload: []const u8) ![]const u8 {
    const r = try c.ask(arena, .{ .ext = .{ .op = op, .payload = payload } });
    try testing.expectEqualStrings(op, r.ok.ext.op);
    return r.ok.ext.payload;
}

const empty_map = "\x80";

/// The value of `key` in the answer map, read as a string, or null when the key is absent or nil.
fn answerStr(bytes: []const u8, key: []const u8) !?[]const u8 {
    var cur = mp.Cursor.init(bytes);
    const n = try cur.readMapLen();
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, key)) {
            if (try cur.peek() == .nil) return null;
            return try cur.readStr();
        }
        try cur.skip();
    }
    return error.NoKey;
}

fn answerUint(bytes: []const u8, key: []const u8) !u64 {
    var cur = mp.Cursor.init(bytes);
    const n = try cur.readMapLen();
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, key)) return try cur.readUint();
        try cur.skip();
    }
    return error.NoKey;
}

fn answerBool(bytes: []const u8, key: []const u8) !bool {
    var cur = mp.Cursor.init(bytes);
    const n = try cur.readMapLen();
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, key)) return try cur.readBool();
        try cur.skip();
    }
    return error.NoKey;
}

test "core: text says what the buffer holds, its path, whether it is changed, and the selections" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try core(&c, a, "text", empty_map);
    try testing.expectEqualStrings("fn f() void {}\n", (try answerStr(first, "text")).?);
    try testing.expect(std.mem.endsWith(u8, (try answerStr(first, "path")).?, "a.zig"));
    try testing.expect(!try answerBool(first, "dirty"));
    try testing.expectEqual(@as(u64, 0), try answerUint(first, "primary"));

    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairStr(&w, "text", "xy");
    _ = try core(&c, a, "insert", w.bytes());
    const after = try core(&c, a, "text", empty_map);
    try testing.expectEqualStrings("xyfn f() void {}\n", (try answerStr(after, "text")).?);
    try testing.expect(try answerBool(after, "dirty"));
}

test "core: move and select set the carets, clamped to the text" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairUint(&w, "to", 4);
    _ = try core(&c, a, "move", w.bytes());
    var typed: mp.Writer = .{ .gpa = testing.allocator };
    defer typed.deinit();
    try mapOf(&typed, 1);
    try pairStr(&typed, "text", "Z");
    _ = try core(&c, a, "insert", typed.bytes());
    const t = try core(&c, a, "text", empty_map);
    try testing.expectEqualStrings("fn fZ() void {}\n", (try answerStr(t, "text")).?);

    w.clear();
    try mapOf(&w, 2);
    try pairUint(&w, "anchor", 3);
    try pairUint(&w, "head", 1000);
    _ = try core(&c, a, "select", w.bytes());
    const sel = try core(&c, a, "text", empty_map);
    var cur = mp.Cursor.init(sel);
    const n = try cur.readMapLen();
    var found = false;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "selections")) {
            try testing.expectEqual(@as(usize, 1), try cur.readArrayLen());
            try testing.expectEqual(@as(usize, 2), try cur.readArrayLen());
            try testing.expectEqual(@as(u64, 3), try cur.readUint());
            try testing.expectEqual(@as(u64, 16), try cur.readUint()); // the text is 16 bytes since the insert: clamped
            found = true;
        } else try cur.skip();
    }
    try testing.expect(found);
}

test "core: actions lists the catalog, and run runs one by its id as the palette does" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try core(&c, a, "actions", empty_map);
    var cur = mp.Cursor.init(list);
    const n = try cur.readMapLen();
    var seen_undo = false;
    var count: usize = 0;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (!std.mem.eql(u8, k, "actions")) {
            try cur.skip();
            continue;
        }
        count = try cur.readArrayLen();
        for (0..count) |_| {
            const m = try cur.readMapLen();
            var id: []const u8 = "";
            var label: []const u8 = "";
            for (0..m) |_| {
                const key = try cur.readStr();
                if (std.mem.eql(u8, key, "id")) id = try cur.readStr() else if (std.mem.eql(u8, key, "label")) label = try cur.readStr() else try cur.skip();
            }
            if (std.mem.eql(u8, id, "history.undo")) {
                seen_undo = true;
                try testing.expectEqualStrings("Undo", label);
            }
        }
    }
    try testing.expect(count > 50);
    try testing.expect(seen_undo);

    // type, then undo through `run`
    var typed: mp.Writer = .{ .gpa = testing.allocator };
    defer typed.deinit();
    try mapOf(&typed, 1);
    try pairStr(&typed, "text", "q");
    _ = try core(&c, a, "insert", typed.bytes());
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairStr(&w, "action", "history.undo");
    const ran = try core(&c, a, "run", w.bytes());
    try testing.expect(try answerBool(ran, "ran"));
    const t = try core(&c, a, "text", empty_map);
    try testing.expectEqualStrings("fn f() void {}\n", (try answerStr(t, "text")).?);

    // an id that is not in the catalog is a bad request
    w.clear();
    try mapOf(&w, 1);
    try pairStr(&w, "action", "no.such.thing");
    const bad = try c.ask(a, .{ .ext = .{ .op = "run", .payload = w.bytes() } });
    try testing.expectEqual(protocol.ErrorCode.bad_request, bad.err.code);
}

test "core: snapshot gives the rows and their marks: the pair next to the caret" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\nconst x = 1;\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairUint(&w, "to", 4);
    _ = try core(&c, a, "move", w.bytes());
    w.clear();
    try mapOf(&w, 1);
    try pairUint(&w, "rows", 10);
    const snap = try core(&c, a, "snapshot", w.bytes());
    try testing.expectEqual(@as(u64, 3), try answerUint(snap, "total_lines")); // two lines and the empty one after the last newline, as the editor counts them
    var cur = mp.Cursor.init(snap);
    const n = try cur.readMapLen();
    var pair_marks: usize = 0;
    var rows: usize = 0;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (!std.mem.eql(u8, k, "rows")) {
            try cur.skip();
            continue;
        }
        rows = try cur.readArrayLen();
        for (0..rows) |_| {
            const m = try cur.readMapLen();
            var line: u64 = 99;
            var text: []const u8 = "";
            for (0..m) |_| {
                const key = try cur.readStr();
                if (std.mem.eql(u8, key, "line")) {
                    line = try cur.readUint();
                } else if (std.mem.eql(u8, key, "text")) {
                    text = try cur.readStr();
                } else if (std.mem.eql(u8, key, "marks")) {
                    const marks = try cur.readArrayLen();
                    for (0..marks) |_| {
                        try testing.expectEqual(@as(usize, 3), try cur.readArrayLen());
                        const start = try cur.readUint();
                        _ = try cur.readUint();
                        const kind = try cur.readStr();
                        if (line == 0 and std.mem.eql(u8, kind, "pair")) {
                            try testing.expect(start == 4 or start == 5);
                            pair_marks += 1;
                        }
                    }
                } else try cur.skip();
            }
            if (line == 0) try testing.expectEqualStrings("fn f() void {}", text);
        }
    }
    try testing.expectEqual(@as(usize, 3), rows);
    try testing.expectEqual(@as(usize, 2), pair_marks);
}

test "core and host levels are one editor: a core insert shows in the next picture" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairStr(&w, "text", "// ");
    _ = try core(&c, a, "insert", w.bytes());
    try c.send(null);
    try c.expectBody(0, "// fn f() void {}");
}

test "core: a payload that is not the map the op reads is a bad request, and an op nobody knows is unsupported" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "x\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "insert", "move", "select", "run" }) |op| {
        const none = try c.ask(a, .{ .ext = .{ .op = op, .payload = empty_map } });
        try testing.expectEqual(protocol.ErrorCode.bad_request, none.err.code);
        const junk = try c.ask(a, .{ .ext = .{ .op = op, .payload = "\x01" } });
        try testing.expectEqual(protocol.ErrorCode.bad_request, junk.err.code);
    }
    const unknown = try c.ask(a, .{ .ext = .{ .op = "nothing", .payload = empty_map } });
    try testing.expectEqual(protocol.ErrorCode.unsupported, unknown.err.code);
    // a key an op does not know is skipped
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 2);
    try pairStr(&w, "text", "k");
    try pairStr(&w, "later", "version");
    _ = try core(&c, a, "insert", w.bytes());
}

// ---- the gaps the documentation named ----

fn expectErr(r: protocol.Result, code: protocol.ErrorCode, text_has: []const u8) !void {
    switch (r) {
        .err => |e| {
            try testing.expectEqual(code, e.code);
            try testing.expect(std.mem.indexOf(u8, e.text, text_has) != null);
        },
        .ok => return error.ExpectedError,
    }
}

/// What `events` answered: the events as "kind" or "kind:op:reason" strings, in order (owned by `out`'s allocator), and `dropped`.
const Events = struct { items: std.ArrayList([]const u8) = .empty, dropped: u64 = 0 };

fn readEvents(a: std.mem.Allocator, bytes: []const u8) !Events {
    var ev: Events = .{};
    var cur = mp.Cursor.init(bytes);
    const n = try cur.readMapLen();
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "dropped")) {
            ev.dropped = try cur.readUint();
        } else if (std.mem.eql(u8, k, "events")) {
            const count = try cur.readArrayLen();
            for (0..count) |_| {
                var kind: []const u8 = "";
                var op: []const u8 = "";
                var reason: []const u8 = "";
                var has_id = false;
                const fields = try cur.readMapLen();
                for (0..fields) |_| {
                    const fk = try cur.readStr();
                    if (std.mem.eql(u8, fk, "kind")) {
                        kind = try cur.readStr();
                    } else if (std.mem.eql(u8, fk, "op")) {
                        op = try cur.readStr();
                    } else if (std.mem.eql(u8, fk, "reason")) {
                        reason = try cur.readStr();
                    } else if (std.mem.eql(u8, fk, "id")) {
                        _ = try cur.readUint();
                        has_id = true;
                    } else try cur.skip();
                }
                try testing.expect(has_id); // every event names its buffer
                try ev.items.append(a, if (op.len == 0) kind else try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ kind, op, reason }));
            }
        } else try cur.skip();
    }
    return ev;
}

fn insertText(c: *Client, a: std.mem.Allocator, s: []const u8) !void {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairStr(&w, "text", s);
    _ = try core(c, a, "insert", w.bytes());
}

fn runAction(c: *Client, a: std.mem.Allocator, id: []const u8) !void {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    try mapOf(&w, 1);
    try pairStr(&w, "action", id);
    _ = try core(c, a, "run", w.bytes());
}

test "core: events says what the editor reported since it was last asked: a save, and a save that could not be made" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const none = try readEvents(a, try core(&c, a, "events", empty_map));
    try testing.expectEqual(@as(usize, 0), none.items.items.len);
    try testing.expectEqual(@as(u64, 0), none.dropped);

    try insertText(&c, a, "x");
    try runAction(&c, a, "file.save");
    const saved = try readEvents(a, try core(&c, a, "events", empty_map));
    try testing.expectEqual(@as(usize, 1), saved.items.items.len);
    try testing.expectEqualStrings("saved", saved.items.items[0]);
    const again = try readEvents(a, try core(&c, a, "events", empty_map)); // taken once
    try testing.expectEqual(@as(usize, 0), again.items.items.len);

    // the file changes on disk under an unsaved edit: the save is refused, and the event says why
    try c.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "changed elsewhere\n" });
    try insertText(&c, a, "y");
    try runAction(&c, a, "file.save");
    const failed = try readEvents(a, try core(&c, a, "events", empty_map));
    try testing.expectEqual(@as(usize, 1), failed.items.items.len);
    try testing.expectEqualStrings("failed:save:changed_on_disk", failed.items.items[0]);
}

test "core: events are what a host level turn reported too, and a client that never asks loses the oldest ones, counted" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "x\n" }});
    defer c.deinit();
    try c.attach(10, 40);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limit = embed.Service.max_events;
    for (0..limit + 44) |_| {
        try insertText(&c, a, "z");
        try runAction(&c, a, "file.save");
        try c.send(null); // a host level turn: it reports (and clears) the runtime's events for the status line, which must not lose them for the client
    }
    const ev = try readEvents(a, try core(&c, a, "events", empty_map));
    try testing.expectEqual(limit, ev.items.items.len);
    try testing.expectEqual(@as(u64, 44), ev.dropped);
    const after = try readEvents(a, try core(&c, a, "events", empty_map));
    try testing.expectEqual(@as(usize, 0), after.items.items.len);
    try testing.expectEqual(@as(u64, 0), after.dropped); // `dropped` counts since the last answer
}

test "core: a text too big for one frame is an error reply, and the editor goes on" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.txt", .data = "" }});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chunk = try testing.allocator.alloc(u8, 9 * 1024 * 1024);
    defer testing.allocator.free(chunk);
    @memset(chunk, 'a');
    try insertText(&c, a, chunk);
    try insertText(&c, a, chunk); // 18 MiB in the buffer, over the frame limit of 16 MiB
    const r = try c.ask(a, .{ .ext = .{ .op = "text", .payload = empty_map } });
    try expectErr(r, .failed, "too big");
    // the editor still answers: a smaller question, and a picture
    const snap = try core(&c, a, "snapshot", empty_map);
    try testing.expect(snap.len > 0);
    try c.attach(10, 40);
}

test "NO_COLOR: the chrome stays plain reverse video even when the client says what its terminal looks like" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.zig", .data = "fn f() void {}\n" }});
    defer c.deinit();
    c.svc.setNoColor(true);
    try c.attach(10, 40);
    const bar = 8;

    var payload: mp.Writer = .{ .gpa = testing.allocator };
    defer payload.deinit();
    try payload.map(2);
    try payload.str("fg");
    try payload.uint(0x657b83);
    try payload.str("bg");
    try payload.uint(0xfdf6e3);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try c.ask(arena.allocator(), .{ .ext = .{ .op = "terminal", .payload = payload.bytes() } });
    try c.send(null);

    var reverse = false;
    var tinted = false;
    for (0..c.screen.runCount(bar)) |j| {
        const look = c.screen.classLook(c.screen.run(bar, j).class) orelse continue;
        if (look.reverse) reverse = true;
        if (look.bg != null) tinted = true;
    }
    try testing.expect(reverse);
    try testing.expect(!tinted);
    try c.send(.{ .text = .{ .utf8 = "x" } }); // typing still works
    try c.expectBody(0, "xfn f() void {}");
}

test "a click puts the caret under it, and the wheel scrolls without moving it" {
    var c: Client = undefined;
    try c.start(&.{.{ .name = "a.txt", .data = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n" }});
    defer c.deinit();
    try c.attach(6, 40); // five text rows and the status bar
    try c.send(.{ .click = .{ .row = 2, .col = @intCast(gutter + 3), .offset = @intCast(gutter + 3), .button = .left } });
    try c.cursorAt(2, @intCast(gutter + 3)); // the end of "three"
    try c.send(.{ .scroll = 3 });
    try c.expectBody(0, "four"); // a wheel step is three lines
    try c.send(.{ .scroll = -10 });
    try c.expectBody(0, "one");
}
