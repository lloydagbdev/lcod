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

test "an agent reads the unsaved text of the editor of its project, is told who is attached, and never sees a secret; and it finds the editor again after a restart" {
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

    // the buffer the user is in keeps secrets: it is not there for the agent, in the list, by name, or as "the buffer the user is in"
    try testing.expect(std.mem.indexOf(u8, text(listed, 0), ".env") == null);
    const secret = try call(arena, &srv, "read_buffer", "{}");
    try testing.expect(secret.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(secret, 0), "no buffer an agent can see") != null);
    const by_name = try call(arena, &srv, "read_buffer", "{\"path\":\".env\"}");
    try testing.expect(by_name.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(by_name, 0), "Open: a.txt") != null); // what is open, and nothing that is not shared
    try testing.expect(std.mem.indexOf(u8, text(by_name, 0), "SECRET") == null);
    const by_id = try call(arena, &srv, "read_buffer", "{\"buffer\":2}"); // the .env is the second buffer
    try testing.expect(by_id.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(by_id, 0), "no such buffer is open") != null);
    const selected = try call(arena, &srv, "get_selection", "{}");
    try testing.expect(selected.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(selected, 0), "not shared with agents") != null);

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

test "the editor is found by the roots the MCP client gives, not by where the server was started; an explicit --root is not overridden" {
    if (!listen.transport.supported) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try editor.Runtime.init(testing.allocator, testing.io, root, "scratch", "typed");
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

    // started in /tmp (as OpenCode starts servers): the working directory says nothing, the client's roots do
    var live = try client.Live.init(testing.allocator, testing.io, .{ .cwd = "/tmp", .runtime_dir = root });
    defer live.deinit();
    var srv: server.Server = .{ .gpa = testing.allocator, .backend = live.backend(), .version = "t" };
    const lost = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(lost.object.get("isError").?.bool); // no roots told yet: /tmp has no editor
    const roots = [_][]const u8{ "/not/a/project", root };
    live.backend().roots(live.backend().ctx, &roots);
    const found = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(!found.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(found, 0), root) != null);

    // a root with no editor is told as the place asked for
    var other = try client.Live.init(testing.allocator, testing.io, .{ .cwd = root, .runtime_dir = root });
    defer other.deinit();
    var srv2: server.Server = .{ .gpa = testing.allocator, .backend = other.backend(), .version = "t" };
    const elsewhere = [_][]const u8{"/not/a/project"};
    other.backend().roots(other.backend().ctx, &elsewhere);
    const none = try call(arena, &srv2, "get_workspace", "{}");
    try testing.expect(none.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(none, 0), "/not/a/project") != null);

    // `--root` on the command line is fixed: the client's roots do not replace it
    var fixed = try client.Live.init(testing.allocator, testing.io, .{ .cwd = root, .runtime_dir = root, .fixed = true });
    defer fixed.deinit();
    var srv3: server.Server = .{ .gpa = testing.allocator, .backend = fixed.backend(), .version = "t" };
    fixed.backend().roots(fixed.backend().ctx, &elsewhere);
    const kept = try call(arena, &srv3, "get_workspace", "{}");
    try testing.expect(!kept.object.get("isError").?.bool);
}

test "when the working directory and the roots say nothing, the agent can name its project, and the editor is found; a fixed --root is not overridden" {
    if (!listen.transport.supported) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try editor.Runtime.init(testing.allocator, testing.io, root, "scratch", "typed");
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
    var live = try client.Live.init(testing.allocator, testing.io, .{ .cwd = "/tmp", .runtime_dir = root });
    defer live.deinit();
    var srv: server.Server = .{ .gpa = testing.allocator, .backend = live.backend(), .version = "t" };

    // the error says which editors there are, which is what a model needs to try again
    const lost = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(lost.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(lost, 0), root) != null);
    try testing.expect(std.mem.indexOf(u8, text(lost, 0), "project") != null); // and how to say it

    const inside = try std.fmt.allocPrint(arena, "{{\"project\":\"{s}/src/deeper\"}}", .{root});
    const found = try call(arena, &srv, "get_workspace", inside);
    try testing.expect(!found.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(found, 0), root) != null);
    // the next call with no project keeps the editor it has
    const again = try call(arena, &srv, "list_buffers", "{}");
    try testing.expect(!again.object.get("isError").?.bool);
    // a project with no editor is an error that says so, and the old connection is not used for it
    const wrong = try call(arena, &srv, "list_buffers", "{\"project\":\"/not/a/project\"}");
    try testing.expect(wrong.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(wrong, 0), "/not/a/project") != null);

    var fixed = try client.Live.init(testing.allocator, testing.io, .{ .cwd = root, .runtime_dir = root, .fixed = true });
    defer fixed.deinit();
    var srv2: server.Server = .{ .gpa = testing.allocator, .backend = fixed.backend(), .version = "t" };
    const kept = try call(arena, &srv2, "get_workspace", "{\"project\":\"/not/a/project\"}");
    try testing.expect(!kept.object.get("isError").?.bool); // what the user fixed stands
}

test "an editor that has disconnected agents tells an agent so, once, and lets it in again when the user allows it" {
    if (!listen.transport.supported) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try editor.Runtime.init(testing.allocator, testing.io, root, "scratch", "typed");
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
    var live = try client.Live.init(testing.allocator, testing.io, .{ .cwd = root, .runtime_dir = root });
    defer live.deinit();
    var srv: server.Server = .{ .gpa = testing.allocator, .backend = live.backend(), .version = "t" };
    const first = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(!first.object.get("isError").?.bool);

    // the user disconnects the agents: the next call is told why, and so is every one after it, until the user allows them
    t.setPaused(true);
    loop.halt(); // the editor's thread is quiet while the transport is told (dropAll is the loop's own call)
    _ = t.dropAll(&hub);
    try loop.start();
    const refused = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(refused.object.get("isError").?.bool);
    try testing.expect(std.mem.indexOf(u8, text(refused, 0), "disconnected agents") != null);
    try testing.expect(std.mem.indexOf(u8, text(refused, 0), "Do not try again") != null);
    const again = try call(arena, &srv, "list_buffers", "{}");
    try testing.expect(again.object.get("isError").?.bool);

    t.setPaused(false);
    const back = try call(arena, &srv, "get_workspace", "{}");
    try testing.expect(!back.object.get("isError").?.bool);
}
