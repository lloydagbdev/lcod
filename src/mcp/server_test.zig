//! The MCP server driven as a client would: JSON lines in, JSON lines out, with a fake editor behind it. These tests are the specification of `server.zig`.
const std = @import("std");
const protocol = @import("protocol");
const server_mod = @import("server.zig");

const testing = std.testing;
const mp = protocol.msgpack;

/// A fake editor: canned answers by op, and a record of what was asked.
const Fake = struct {
    gpa: std.mem.Allocator,
    buffers: []u8,
    read: []u8,
    diagnostics: []u8,
    /// When set, every call fails with this as its reason.
    broken: ?[]const u8 = null,
    calls: std.ArrayList([]u8) = .empty, // "op" then the payload, alternating
    client_name: ?[]u8 = null,
    /// What the server told the backend its roots are (each time), and what the hook is to answer.
    roots_told: std.ArrayList([]u8) = .empty,
    roots_asked: usize = 0,
    roots_answer: []const []const u8 = &.{},
    roots_fail: bool = false,
    /// The `project` argument each tool call carried (null when it had none), newest last.
    projects: std.ArrayList(?[]u8) = .empty,

    fn deinit(f: *Fake) void {
        f.gpa.free(f.buffers);
        f.gpa.free(f.read);
        f.gpa.free(f.diagnostics);
        for (f.calls.items) |c| f.gpa.free(c);
        f.calls.deinit(f.gpa);
        if (f.client_name) |n| f.gpa.free(n);
        for (f.roots_told.items) |r| f.gpa.free(r);
        f.roots_told.deinit(f.gpa);
        for (f.projects.items) |p| if (p) |x| f.gpa.free(x);
        f.projects.deinit(f.gpa);
    }

    fn setProject(ctx: *anyopaque, project: ?[]const u8) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const copy: ?[]u8 = if (project) |p| (f.gpa.dupe(u8, p) catch null) else null;
        f.projects.append(f.gpa, copy) catch {};
    }

    fn rootsHook(f: *Fake) server_mod.RootsHook {
        return .{ .ctx = f, .ask = askRoots };
    }

    fn askRoots(ctx: *anyopaque, gpa: std.mem.Allocator) anyerror![][]u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.roots_asked += 1;
        if (f.roots_fail) return error.NoAnswer;
        const out = try gpa.alloc([]u8, f.roots_answer.len);
        for (f.roots_answer, out) |r, *o| o.* = try gpa.dupe(u8, r);
        return out;
    }

    fn setRoots(ctx: *anyopaque, paths: []const []const u8) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        for (f.roots_told.items) |r| f.gpa.free(r);
        f.roots_told.clearRetainingCapacity();
        for (paths) |p| f.roots_told.append(f.gpa, f.gpa.dupe(u8, p) catch return) catch return;
    }

    fn backend(f: *Fake) server_mod.Backend {
        return .{ .ctx = f, .call = call, .why = why, .client = client, .roots = setRoots, .project = setProject };
    }

    fn call(ctx: *anyopaque, gpa: std.mem.Allocator, op: []const u8, payload: []const u8) anyerror![]u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        try f.calls.append(f.gpa, try f.gpa.dupe(u8, op));
        try f.calls.append(f.gpa, try f.gpa.dupe(u8, payload));
        if (f.broken != null) return error.Broken;
        const canned = if (std.mem.eql(u8, op, "buffers")) f.buffers else if (std.mem.eql(u8, op, "read")) f.read else if (std.mem.eql(u8, op, "diagnostics")) f.diagnostics else "\x80";
        return gpa.dupe(u8, canned);
    }

    fn why(ctx: *anyopaque) []const u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        return f.broken orelse "";
    }

    fn client(ctx: *anyopaque, name: []const u8) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.client_name) |n| f.gpa.free(n);
        f.client_name = f.gpa.dupe(u8, name) catch null;
    }

    fn opsCalled(f: *const Fake, out: *std.ArrayList([]const u8)) !void {
        var i: usize = 0;
        while (i < f.calls.items.len) : (i += 2) try out.append(testing.allocator, f.calls.items[i]);
    }
};

fn fake() !Fake {
    const gpa = testing.allocator;
    var w: mp.Writer = .{ .gpa = gpa };
    defer w.deinit();
    try w.map(2);
    try w.str("buffers");
    try w.array(2);
    try w.map(3);
    try w.str("id");
    try w.uint(4);
    try w.str("path");
    try w.str("a.txt");
    try w.str("current");
    try w.boolean(false);
    try w.map(3);
    try w.str("id");
    try w.uint(9);
    try w.str("path");
    try w.str("src/b.zig");
    try w.str("current");
    try w.boolean(true);
    try w.str("truncated");
    try w.boolean(false);
    const buffers = try gpa.dupe(u8, w.bytes());
    errdefer gpa.free(buffers);

    w.clear();
    try w.map(3);
    try w.str("version");
    try w.uint(7);
    try w.str("text");
    try w.str("const x = 1;\n\"quoted\"\n");
    try w.str("truncated");
    try w.boolean(false);
    const read = try gpa.dupe(u8, w.bytes());
    errdefer gpa.free(read);

    w.clear();
    try w.map(2);
    try w.str("diagnostics");
    try w.array(0);
    try w.str("truncated");
    try w.boolean(false);
    const diagnostics = try gpa.dupe(u8, w.bytes());
    return .{ .gpa = gpa, .buffers = buffers, .read = read, .diagnostics = diagnostics };
}

const Fx = struct {
    fake: Fake,
    server: server_mod.Server,
    arena: std.heap.ArenaAllocator,

    fn init(fx: *Fx) !void {
        fx.fake = try fake();
        fx.server = .{ .gpa = testing.allocator, .backend = fx.fake.backend(), .version = "9.9.9" };
        fx.server.roots_hook = fx.fake.rootsHook();
        fx.arena = .init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.fake.deinit();
    }

    /// One line in, the answer parsed (null when none is owed). Valid until the fixture ends.
    fn ask(fx: *Fx, line: []const u8) !?std.json.Value {
        const out = (try fx.server.handle(line)) orelse return null;
        defer testing.allocator.free(out);
        // an answer is one line of JSON
        try testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);
        const kept = try fx.arena.allocator().dupe(u8, out);
        return try std.json.parseFromSliceLeaky(std.json.Value, fx.arena.allocator(), kept, .{});
    }

    fn callTool(fx: *Fx, name: []const u8, arguments: []const u8) !std.json.Value {
        const line = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, arguments });
        defer testing.allocator.free(line);
        return (try fx.ask(line)).?;
    }
};

fn field(v: std.json.Value, key: []const u8) !std.json.Value {
    return v.object.get(key) orelse error.MissingField;
}

fn textOf(result: std.json.Value, at: usize) ![]const u8 {
    return (try field((try field(result, "content")).array.items[at], "text")).string;
}

test "initialize answers the client's protocol version when it is known, the newest when not, and takes the client's name" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const known = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"clientInfo\":{\"name\":\"claude-code\",\"version\":\"1\"},\"capabilities\":{}}}")).?;
    const result = try field(known, "result");
    try testing.expectEqualStrings("2024-11-05", (try field(result, "protocolVersion")).string);
    try testing.expectEqualStrings("lcod", (try field(try field(result, "serverInfo"), "name")).string);
    try testing.expectEqualStrings("9.9.9", (try field(try field(result, "serverInfo"), "version")).string);
    try testing.expect((try field(result, "capabilities")).object.get("tools") != null);
    try testing.expectEqual(@as(i64, 1), (try field(known, "id")).integer);
    try testing.expectEqualStrings("claude-code", fx.fake.client_name.?);

    const unknown = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"1999-01-01\"}}")).?;
    try testing.expectEqualStrings("2025-06-18", (try field(try field(unknown, "result"), "protocolVersion")).string);
    try testing.expectEqualStrings("abc", (try field(unknown, "id")).string); // a string id comes back as a string

    // no params at all is still an initialize
    const bare = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"initialize\"}")).?;
    try testing.expect(bare.object.get("result") != null);
}

test "notifications get no answer, ping gets an empty result, a blank line is nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect((try fx.ask("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);
    try testing.expect((try fx.ask("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}")) == null);
    try testing.expect((try fx.ask("")) == null);
    try testing.expect((try fx.ask("  \r\n")) == null);
    const pong = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ping\"}")).?;
    try testing.expectEqual(@as(usize, 0), (try field(pong, "result")).object.count());
    try testing.expect((try fx.ask("{\"jsonrpc\":\"2.0\",\"method\":\"unheard-of\"}")) == null); // an unknown notification is ignored
}

test "tools/list names every tool with a description and a JSON schema of its arguments" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const listed = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    const items = (try field(try field(listed, "result"), "tools")).array.items;
    try testing.expectEqual(server_mod.tools.len, items.len);
    for (items, 0..) |t, i| {
        try testing.expectEqualStrings(server_mod.tools[i].name, (try field(t, "name")).string);
        try testing.expect((try field(t, "description")).string.len > 20);
        const schema = try field(t, "inputSchema");
        try testing.expectEqualStrings("object", (try field(schema, "type")).string);
        _ = try field(schema, "properties");
        for (items[0..i]) |before| try testing.expect(!std.mem.eql(u8, (try field(before, "name")).string, (try field(t, "name")).string));
    }
}

test "a tool call asks the editor for its op and answers with the answer as JSON text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const r = try field(try fx.callTool("list_buffers", "{}"), "result");
    try testing.expect(!(try field(r, "isError")).bool);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, fx.arena.allocator(), try textOf(r, 0), .{});
    const buffers = (try field(body, "buffers")).array.items;
    try testing.expectEqual(@as(usize, 2), buffers.len);
    try testing.expectEqualStrings("src/b.zig", (try field(buffers[1], "path")).string);
    try testing.expectEqual(@as(usize, 2), fx.fake.calls.items.len);
    try testing.expectEqualStrings("buffers", fx.fake.calls.items[0]);
    try testing.expectEqualStrings("\x80", fx.fake.calls.items[1]); // an empty map
}

test "read_buffer by path finds the buffer's id, and gives the file's text as text, apart from the facts about it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const r = try field(try fx.callTool("read_buffer", "{\"path\":\"./a.txt\",\"from_line\":2,\"line_count\":5}"), "result");
    try testing.expect(!(try field(r, "isError")).bool);
    try testing.expectEqual(@as(usize, 2), (try field(r, "content")).array.items.len);
    const facts = try std.json.parseFromSliceLeaky(std.json.Value, fx.arena.allocator(), try textOf(r, 0), .{});
    try testing.expectEqual(@as(i64, 7), (try field(facts, "version")).integer);
    try testing.expect(facts.object.get("text") == null); // the text is not in the facts
    try testing.expectEqualStrings("const x = 1;\n\"quoted\"\n", try textOf(r, 1)); // and it is not escaped

    // what was asked of the editor: its buffers, then `read` of buffer 4 with the range
    var ops: std.ArrayList([]const u8) = .empty;
    defer ops.deinit(testing.allocator);
    try fx.fake.opsCalled(&ops);
    try testing.expectEqual(@as(usize, 2), ops.items.len);
    try testing.expectEqualStrings("read", ops.items[1]);
    var cur = mp.Cursor.init(fx.fake.calls.items[3]);
    try testing.expectEqual(@as(usize, 3), try cur.readMapLen());
    try testing.expectEqualStrings("buffer", try cur.readStr());
    try testing.expectEqual(@as(u64, 4), try cur.readUint());
    try testing.expectEqualStrings("from_line", try cur.readStr());
    try testing.expectEqual(@as(u64, 2), try cur.readUint());
    try testing.expectEqualStrings("line_count", try cur.readStr());
    try testing.expectEqual(@as(u64, 5), try cur.readUint());
}

test "read_buffer by id needs no listing, and with no argument reads the buffer the user is in" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("read_buffer", "{\"buffer\":4}");
    try testing.expectEqual(@as(usize, 2), fx.fake.calls.items.len); // just the read
    try testing.expectEqualStrings("read", fx.fake.calls.items[0]);

    _ = try fx.callTool("read_buffer", "{}");
    try testing.expectEqualStrings("buffers", fx.fake.calls.items[2]);
    var cur = mp.Cursor.init(fx.fake.calls.items[5]);
    try testing.expectEqual(@as(usize, 1), try cur.readMapLen());
    try testing.expectEqualStrings("buffer", try cur.readStr());
    try testing.expectEqual(@as(u64, 9), try cur.readUint()); // the current one
}

test "a path that is not open says what is, and asks the editor nothing more" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const r = try field(try fx.callTool("read_buffer", "{\"path\":\"nope.txt\"}"), "result");
    try testing.expect((try field(r, "isError")).bool);
    const message = try textOf(r, 0);
    try testing.expect(std.mem.indexOf(u8, message, "nope.txt") != null);
    try testing.expect(std.mem.indexOf(u8, message, "a.txt, src/b.zig") != null);
    try testing.expectEqual(@as(usize, 2), fx.fake.calls.items.len); // only the listing
}

test "get_diagnostics passes its filters on, with a buffer by path, and refuses a severity that is not one" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("get_diagnostics", "{}");
    try testing.expectEqualStrings("\x80", fx.fake.calls.items[1]); // all buffers, no filter

    _ = try fx.callTool("get_diagnostics", "{\"path\":\"src/b.zig\",\"min_severity\":\"warning\",\"limit\":3}");
    var cur = mp.Cursor.init(fx.fake.calls.items[5]);
    try testing.expectEqual(@as(usize, 3), try cur.readMapLen());
    try testing.expectEqualStrings("buffer", try cur.readStr());
    try testing.expectEqual(@as(u64, 9), try cur.readUint());
    try testing.expectEqualStrings("min_severity", try cur.readStr());
    try testing.expectEqualStrings("warning", try cur.readStr());
    try testing.expectEqualStrings("limit", try cur.readStr());
    try testing.expectEqual(@as(u64, 3), try cur.readUint());

    const before = fx.fake.calls.items.len;
    const r = try field(try fx.callTool("get_diagnostics", "{\"min_severity\":\"loud\"}"), "result");
    try testing.expect((try field(r, "isError")).bool);
    try testing.expectEqual(before, fx.fake.calls.items.len);
}

test "get_events passes since on, and get_selection and get_workspace take nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("get_events", "{\"since\":12}");
    var cur = mp.Cursor.init(fx.fake.calls.items[1]);
    try testing.expectEqual(@as(usize, 1), try cur.readMapLen());
    try testing.expectEqualStrings("since", try cur.readStr());
    try testing.expectEqual(@as(u64, 12), try cur.readUint());
    _ = try fx.callTool("get_selection", "{}");
    try testing.expectEqualStrings("selections", fx.fake.calls.items[2]);
    _ = try fx.callTool("get_marks", "{}");
    try testing.expectEqualStrings("marks", fx.fake.calls.items[4]);
    _ = try fx.callTool("get_changes", "{}");
    try testing.expectEqualStrings("changes", fx.fake.calls.items[6]);
    _ = try fx.callTool("get_workspace", "{}");
    try testing.expectEqualStrings("workspace", fx.fake.calls.items[8]);
}

test "an editor that cannot be reached is a tool error with the reason, not a protocol error" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.broken = "no running lcod editor for /work. Start one with: lcod --listen file";
    const r = try fx.callTool("list_buffers", "{}");
    try testing.expect(r.object.get("error") == null);
    const result = try field(r, "result");
    try testing.expect((try field(result, "isError")).bool);
    try testing.expectEqualStrings("no running lcod editor for /work. Start one with: lcod --listen file", try textOf(result, 0));
}

test "what is not MCP is a JSON-RPC error with the right code, and the id comes back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const code = struct {
        fn of(v: std.json.Value) !i64 {
            return (try field(try field(v, "error"), "code")).integer;
        }
    }.of;
    try testing.expectEqual(@as(i64, -32700), try code((try fx.ask("{not json")).?));
    try testing.expect((try field((try fx.ask("{not json")).?, "id")) == .null);
    try testing.expectEqual(@as(i64, -32600), try code((try fx.ask("[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]")).?));
    try testing.expectEqual(@as(i64, -32600), try code((try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":1}")).?)); // an id and no method
    const missing = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"nonsense\"}")).?;
    try testing.expectEqual(@as(i64, -32601), try code(missing));
    try testing.expectEqual(@as(i64, 8), (try field(missing, "id")).integer);
    try testing.expectEqual(@as(i64, -32602), try code(try fx.callTool("no_such_tool", "{}")));
    try testing.expectEqual(@as(i64, -32602), try code(try fx.callTool("read_buffer", "{\"buffer\":\"four\"}")));
    try testing.expectEqual(@as(i64, -32602), try code(try fx.callTool("read_buffer", "{\"from_line\":-1}")));
    try testing.expectEqual(@as(i64, -32602), try code((try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}")).?));
    try testing.expectEqual(@as(i64, -32602), try code((try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{}}")).?));
    // none of these reached the editor
    try testing.expectEqual(@as(usize, 0), fx.fake.calls.items.len);
}

test "any bytes in: random lines never panic, and what comes back is one line of JSON" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var prng = std.Random.DefaultPrng.init(0x3a11);
    const rand = prng.random();
    const pieces = [_][]const u8{ "{", "}", "\"id\":", "1", "\"method\":", "\"tools/call\"", "\"params\":", "{\"name\":\"read_buffer\"", ",\"arguments\":", "{\"buffer\":", "4", "\"x\"", "[", "]", ",", ":", "null", "true", "\"jsonrpc\":\"2.0\"" };
    for (0..3000) |_| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        const n = rand.uintLessThan(usize, 14);
        for (0..n) |_| try line.appendSlice(testing.allocator, pieces[rand.uintLessThan(usize, pieces.len)]);
        if (try fx.server.handle(line.items)) |out| {
            defer testing.allocator.free(out);
            try testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);
            var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
            parsed.deinit();
        }
    }
}

test "a client that offers roots is asked for them once, before the first tool runs, and again when they change" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.roots_answer = &.{ "/work/proj", "/work/other" };
    _ = try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"roots\":{}},\"clientInfo\":{\"name\":\"opencode\"}}}");
    try testing.expectEqual(@as(usize, 0), fx.fake.roots_asked); // not at initialize: the client answers requests only once it is initialized
    _ = try fx.callTool("get_workspace", "{}");
    try testing.expectEqual(@as(usize, 1), fx.fake.roots_asked);
    try testing.expectEqual(@as(usize, 2), fx.fake.roots_told.items.len);
    try testing.expectEqualStrings("/work/proj", fx.fake.roots_told.items[0]);
    // the backend knew the roots when it was first asked for the editor (the told roots are in before the call)
    try testing.expectEqualStrings("workspace", fx.fake.calls.items[0]);
    _ = try fx.callTool("list_buffers", "{}");
    try testing.expectEqual(@as(usize, 1), fx.fake.roots_asked); // cached

    fx.fake.roots_answer = &.{"/work/moved"};
    try testing.expect((try fx.ask("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/roots/list_changed\"}")) == null);
    _ = try fx.callTool("list_buffers", "{}");
    try testing.expectEqual(@as(usize, 2), fx.fake.roots_asked);
    try testing.expectEqual(@as(usize, 1), fx.fake.roots_told.items.len);
    try testing.expectEqualStrings("/work/moved", fx.fake.roots_told.items[0]);
}

test "a client that does not offer roots is never asked, and one that cannot answer does not stop the tools" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.roots_answer = &.{"/work/proj"};
    _ = try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"plain\"}}}");
    _ = try fx.callTool("get_workspace", "{}");
    try testing.expectEqual(@as(usize, 0), fx.fake.roots_asked);
    try testing.expectEqual(@as(usize, 0), fx.fake.roots_told.items.len);

    var other: Fx = undefined;
    try other.init();
    defer other.deinit();
    other.fake.roots_fail = true; // the client declared roots and did not answer
    _ = try other.ask("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{\"roots\":{}}}}");
    const r = try field(try other.callTool("list_buffers", "{}"), "result");
    try testing.expect(!(try field(r, "isError")).bool); // the tool still asked the editor
    try testing.expectEqual(@as(usize, 1), other.fake.roots_asked);
    _ = try other.callTool("list_buffers", "{}");
    try testing.expectEqual(@as(usize, 1), other.fake.roots_asked); // and does not ask again for every call
}

test "every tool takes a project, the directory the editor works in, and passes it on with the call; none given is passed as none" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the schema of each tool says so
    const listed = (try fx.ask("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    for ((try field(try field(listed, "result"), "tools")).array.items) |tool| {
        const props = try field(try field(tool, "inputSchema"), "properties");
        try testing.expectEqualStrings("string", (try field(try field(props, "project"), "type")).string);
    }
    _ = try fx.callTool("list_buffers", "{\"project\":\"/work/proj\"}");
    _ = try fx.callTool("read_buffer", "{\"path\":\"a.txt\"}");
    try testing.expectEqual(@as(usize, 2), fx.fake.projects.items.len);
    try testing.expectEqualStrings("/work/proj", fx.fake.projects.items[0].?);
    try testing.expect(fx.fake.projects.items[1] == null);
    // a project that is not a string is a wrong argument
    const bad = try fx.callTool("list_buffers", "{\"project\":4}");
    try testing.expectEqual(@as(i64, -32602), (try field(try field(bad, "error"), "code")).integer);
}

test "get_selection takes a buffer by path or id, and with none asks for the pane that has the focus" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("get_selection", "{}");
    try testing.expectEqualStrings("selections", fx.fake.calls.items[0]);
    try testing.expectEqualStrings("\x80", fx.fake.calls.items[1]); // no buffer named: the editor's own pane
    _ = try fx.callTool("get_selection", "{\"path\":\"a.txt\"}");
    try testing.expectEqualStrings("buffers", fx.fake.calls.items[2]); // the path is resolved to an id first
    var cur = mp.Cursor.init(fx.fake.calls.items[5]);
    try testing.expectEqual(@as(usize, 1), try cur.readMapLen());
    try testing.expectEqualStrings("buffer", try cur.readStr());
    try testing.expectEqual(@as(u64, 4), try cur.readUint());
    _ = try fx.callTool("get_selection", "{\"buffer\":9}");
    var cur2 = mp.Cursor.init(fx.fake.calls.items[7]);
    try testing.expectEqual(@as(usize, 1), try cur2.readMapLen());
    try testing.expectEqualStrings("buffer", try cur2.readStr());
    try testing.expectEqual(@as(u64, 9), try cur2.readUint());
    const missing = try field(try fx.callTool("get_selection", "{\"path\":\"nope.txt\"}"), "result");
    try testing.expect((try field(missing, "isError")).bool);
}

test "propose_edit sends the buffer, the edits and the summary; list_proposals and withdraw_proposal pass their arguments on; missing ones are told" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("propose_edit", "{\"buffer\":4,\"summary\":\"rename\",\"edits\":[{\"old\":\"foo\",\"new\":\"bar\"},{\"old\":\"x\",\"new\":\"y\"}]}");
    try testing.expectEqualStrings("propose", fx.fake.calls.items[0]);
    var cur = mp.Cursor.init(fx.fake.calls.items[1]);
    try testing.expectEqual(@as(usize, 3), try cur.readMapLen());
    try testing.expectEqualStrings("buffer", try cur.readStr());
    try testing.expectEqual(@as(u64, 4), try cur.readUint());
    try testing.expectEqualStrings("edits", try cur.readStr());
    try testing.expectEqual(@as(usize, 2), try cur.readArrayLen());
    try testing.expectEqual(@as(usize, 2), try cur.readMapLen());
    try testing.expectEqualStrings("old", try cur.readStr());
    try testing.expectEqualStrings("foo", try cur.readStr());
    try testing.expectEqualStrings("new", try cur.readStr());
    try testing.expectEqualStrings("bar", try cur.readStr());

    const before = fx.fake.calls.items.len;
    const missing = try field(try fx.callTool("propose_edit", "{\"buffer\":4}"), "result");
    try testing.expect((try field(missing, "isError")).bool);
    try testing.expectEqual(before, fx.fake.calls.items.len); // nothing was asked of the editor

    _ = try fx.callTool("list_proposals", "{\"state\":\"pending\"}");
    _ = try fx.callTool("withdraw_proposal", "{\"proposal\":9}");
    const gone = try field(try fx.callTool("withdraw_proposal", "{}"), "result");
    try testing.expect((try field(gone, "isError")).bool);
}

test "add_mark and remove_mark send the path, the line and the note and kind; a kind that is not one, and a missing argument, are told" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("add_mark", "{\"path\":\"src/a.zig\",\"line\":7,\"note\":\"why\",\"kind\":\"todo\"}");
    try testing.expectEqualStrings("mark", fx.fake.calls.items[0]);
    var cur = mp.Cursor.init(fx.fake.calls.items[1]);
    try testing.expectEqual(@as(usize, 4), try cur.readMapLen());
    try testing.expectEqualStrings("path", try cur.readStr());
    try testing.expectEqualStrings("src/a.zig", try cur.readStr());
    try testing.expectEqualStrings("line", try cur.readStr());
    try testing.expectEqual(@as(u64, 7), try cur.readUint());
    try testing.expectEqualStrings("note", try cur.readStr());
    try testing.expectEqualStrings("why", try cur.readStr());
    try testing.expectEqualStrings("kind", try cur.readStr());
    try testing.expectEqualStrings("todo", try cur.readStr());

    _ = try fx.callTool("remove_mark", "{\"path\":\"src/a.zig\",\"line\":7,\"note\":\"ignored\"}");
    try testing.expectEqualStrings("unmark", fx.fake.calls.items[2]);
    var rm = mp.Cursor.init(fx.fake.calls.items[3]);
    try testing.expectEqual(@as(usize, 2), try rm.readMapLen());

    const before = fx.fake.calls.items.len;
    const bad = try field(try fx.callTool("add_mark", "{\"path\":\"a\",\"line\":1,\"kind\":\"loud\"}"), "result");
    try testing.expect((try field(bad, "isError")).bool);
    const none = try field(try fx.callTool("add_mark", "{\"path\":\"a\"}"), "result");
    try testing.expect((try field(none, "isError")).bool);
    try testing.expectEqual(before, fx.fake.calls.items.len);
}

test "set_mark_status sends the path, the line and the status; a status that is not one, and a missing argument, are told" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.callTool("set_mark_status", "{\"path\":\"src/a.zig\",\"line\":7,\"status\":\"resolved\",\"note\":\"ignored\"}");
    try testing.expectEqualStrings("mark_status", fx.fake.calls.items[0]);
    var cur = mp.Cursor.init(fx.fake.calls.items[1]);
    try testing.expectEqual(@as(usize, 3), try cur.readMapLen());
    try testing.expectEqualStrings("path", try cur.readStr());
    try testing.expectEqualStrings("src/a.zig", try cur.readStr());
    try testing.expectEqualStrings("line", try cur.readStr());
    try testing.expectEqual(@as(u64, 7), try cur.readUint());
    try testing.expectEqualStrings("status", try cur.readStr());
    try testing.expectEqualStrings("resolved", try cur.readStr());

    const before = fx.fake.calls.items.len;
    const bad = try field(try fx.callTool("set_mark_status", "{\"path\":\"a\",\"line\":1,\"status\":\"finished\"}"), "result");
    try testing.expect((try field(bad, "isError")).bool);
    const no_status = try field(try fx.callTool("set_mark_status", "{\"path\":\"a\",\"line\":1}"), "result");
    try testing.expect((try field(no_status, "isError")).bool);
    const no_line = try field(try fx.callTool("set_mark_status", "{\"path\":\"a\",\"status\":\"open\"}"), "result");
    try testing.expect((try field(no_line, "isError")).bool);
    try testing.expectEqual(before, fx.fake.calls.items.len);
}
