//! The MCP server against a real editor runtime behind the real transport, in one process: the adapter's own client finds the editor through its info file, attaches, and the
//! tools answer from what the runtime holds, unsaved text included. The test thread plays the adapter; a thread plays the editor's loop.
const std = @import("std");
const editor = @import("editor");
const listen = @import("listen");
const server = @import("server.zig");
const client = @import("client.zig");

const testing = std.testing;

fn ring(_: ?*anyopaque) void {}

/// The editor's loop on its own thread, as the terminal editor's thread is: the runtime is only touched here once it runs.
const Loop = struct {
    t: *listen.Transport,
    hub: *listen.Hub,
    rt: *editor.Runtime,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(l: *Loop) !void {
        l.stop.store(false, .release);
        l.thread = try std.Thread.spawn(.{}, run, .{l});
    }

    fn halt(l: *Loop) void {
        l.stop.store(true, .release);
        if (l.thread) |th| th.join();
        l.thread = null;
    }

    fn run(l: *Loop) void {
        while (!l.stop.load(.acquire)) {
            l.t.serve(l.hub, l.rt);
            testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }
};

fn ask(arena: std.mem.Allocator, srv: *server.Server, line: []const u8) !std.json.Value {
    const out = (try srv.handle(line)).?;
    defer testing.allocator.free(out);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, out), .{});
}

fn call(arena: std.mem.Allocator, srv: *server.Server, name: []const u8, arguments: []const u8) !std.json.Value {
    const line = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, arguments });
    return (try ask(arena, srv, line)).object.get("result").?;
}

fn text(result: std.json.Value, at: usize) []const u8 {
    return result.object.get("content").?.array.items[at].object.get("text").?.string;
}

test "an agent reads the unsaved text of the editor of its project, is told who is attached, and is refused a secret; and it finds the editor again after a restart" {
    if (!listen.transport.supported) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "hello\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".env", .data = "SECRET=1\n" });

    var rt = try editor.Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.syn.enabled = false;
    _ = (try rt.open("a.txt")) orelse return error.NotOpened;
    try rt.run(.{ .insert = "UNSAVED " }); // typed, not saved: the file on disk still says "hello"
    _ = (try rt.open(".env")) orelse return error.NotOpened;
    var hub = listen.Hub.init(testing.allocator);
    defer hub.deinit();
    var t = try listen.Transport.start(testing.allocator, testing.io, root, root, .{ .call = ring });
    var loop: Loop = .{ .t = t, .hub = &hub, .rt = &rt };
    try loop.start();
    var running = true;
    defer if (running) {
        loop.halt();
        loop.t.stop(&hub);
    };

    // the adapter: the editor is found through its info file, from a directory inside the project
    const inside = try std.fmt.allocPrint(testing.allocator, "{s}/deeper/still", .{root});
    defer testing.allocator.free(inside);
    var live = try client.Live.init(testing.allocator, testing.io, .{ .cwd = inside, .runtime_dir = root });
    defer live.deinit();
    var srv: server.Server = .{ .gpa = testing.allocator, .backend = live.backend(), .version = "t" };
    _ = try ask(arena, &srv, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"clientInfo\":{\"name\":\"e2e-agent\"}}}");

    const listed = try call(arena, &srv, "list_buffers", "{}");
    try testing.expect(!listed.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(listed, 0), "\"path\":\"a.txt\"") != null);
    try testing.expect(std.mem.indexOf(u8, text(listed, 0), "\"dirty\":true") != null);

    const read = try call(arena, &srv, "read_buffer", "{\"path\":\"a.txt\"}");
    try testing.expect(!read.object.get("isError").?.bool);
    try testing.expectEqualStrings("UNSAVED hello\n", text(read, 1));
    try testing.expect(std.mem.indexOf(u8, text(read, 0), "\"text\"") == null);

    const who = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(std.mem.indexOf(u8, text(who, 0), "\"name\":\"e2e-agent\"") != null);
    try testing.expect(std.mem.indexOf(u8, text(who, 0), "\"kind\":\"agent\"") != null);

    // the buffer the user is in keeps secrets: the editor says no, and the tool says why
    const secret = try call(arena, &srv, "read_buffer", "{}");
    try testing.expect(secret.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(secret, 0), "denied") != null);
    try testing.expect(std.mem.indexOf(u8, text(secret, 0), "outside the project root") != null); // and says why, so the agent does not ask again

    // the editor restarts (a new socket, the same place): the next call finds it again
    loop.halt();
    t.stop(&hub);
    t = try listen.Transport.start(testing.allocator, testing.io, root, root, .{ .call = ring });
    loop.t = t;
    try loop.start();
    const again = try call(arena, &srv, "read_buffer", "{\"path\":\"a.txt\"}");
    try testing.expect(!again.object.get("isError").?.bool);
    try testing.expectEqualStrings("UNSAVED hello\n", text(again, 1));

    loop.halt();
    loop.t.stop(&hub);
    running = false;
    // with the editor gone there is nothing to ask, and the tool says how to start one
    const gone = try call(arena, &srv, "list_buffers", "{}");
    try testing.expect(gone.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(gone, 0), "fugon --listen") != null);
}

test "an editor that works in another project is not used" {
    if (!listen.transport.supported) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try editor.Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    var hub = listen.Hub.init(testing.allocator);
    defer hub.deinit();
    const t = try listen.Transport.start(testing.allocator, testing.io, root, root, .{ .call = ring });
    var loop: Loop = .{ .t = t, .hub = &hub, .rt = &rt };
    try loop.start();
    defer {
        loop.halt();
        t.stop(&hub);
    }
    var live = try client.Live.init(testing.allocator, testing.io, .{ .cwd = "/somewhere/else", .runtime_dir = root });
    defer live.deinit();
    var srv: server.Server = .{ .gpa = testing.allocator, .backend = live.backend(), .version = "t" };
    const r = try call(arena, &srv, "list_buffers", "{}");
    try testing.expect(r.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(r, 0), "/somewhere/else") != null);
    try testing.expect(std.mem.indexOf(u8, text(r, 0), root) != null); // it says which editors there are
}
