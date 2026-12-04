//! The agent thread through the runtime, against the fake agent (`tests/fake_acp.zig`; its header lists the scenarios). These tests are the
//! specification; the implementation is `runtime_agent.zig` (and `agent_panel.zig` for the rows). The slice is read-only: nothing the agent asks
//! changes a file.
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");
const runtime_agent = @import("runtime_agent.zig");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [2][]const u8 = undefined;

/// The command line that runs the fake agent on `scenario`.
fn fakeCommand(scenario: []const u8) []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_acp, &fake_path_buf) catch @panic("the fake agent is not built");
    fake_argv[0] = fake_path_buf[0..n];
    fake_argv[1] = scenario;
    return fake_argv[0..2];
}

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    arena: std.heap.ArenaAllocator,

    fn init(fx: *Fx, scenario: ?[]const u8) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        if (scenario) |s| fx.rt.agent.command = fakeCommand(s);
        fx.arena = .init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// The thread now (rows live in the fixture's arena, which is reset on each call).
    fn panel(fx: *Fx) !core.AgentPanel {
        _ = fx.arena.reset(.retain_capacity);
        return fx.rt.agentPanel(fx.arena.allocator());
    }

    /// Polls (the agent answers on its own time) until `pred` holds for the thread, at most about four seconds.
    fn until(fx: *Fx, comptime pred: fn (core.AgentPanel) bool) !core.AgentPanel {
        var tries: usize = 0;
        while (tries < 400) : (tries += 1) {
            try fx.rt.poll();
            const p = try fx.panel();
            if (pred(p)) return p;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }
};

fn find(p: core.AgentPanel, kind: core.AgentRowKind, needle: []const u8) bool {
    for (p.rows) |r| {
        if (r.kind == kind and std.mem.indexOf(u8, r.text, needle) != null) return true;
    }
    return false;
}

fn idle(p: core.AgentPanel) bool {
    return !p.running and p.rows.len > 1;
}

test "no agent configured: a plain editor, the actions do not apply, sending only says so" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.{ .agent_send = "hi" }));
    try testing.expect(!fx.rt.available(.agent_new_thread));
    try testing.expect(!fx.rt.available(.agent_cancel));
    try fx.rt.run(.{ .agent_send = "hi" }); // no error, no process
    try fx.rt.poll();
    const p = try fx.panel();
    try testing.expect(!p.configured);
    try testing.expect(!p.running);
    try testing.expectEqual(@as(usize, 0), p.rows.len);
    try testing.expect(std.mem.indexOf(u8, fx.rt.takeNote() orelse "", "LCOD_ACP") != null);
}

test "LCOD_ACP names the agent: its words are the command, a value with no words is no agent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var s: runtime_agent.State = .{};
    try runtime_agent.configure(&s, arena.allocator(), &env);
    try testing.expectEqual(@as(usize, 0), s.command.len);
    try env.put("LCOD_ACP", "opencode  acp\t--x");
    try runtime_agent.configure(&s, arena.allocator(), &env);
    try testing.expectEqual(@as(usize, 3), s.command.len);
    try testing.expectEqualStrings("opencode", s.command[0]);
    try testing.expectEqualStrings("--x", s.command[2]);
    try env.put("LCOD_ACP", "  ");
    try runtime_agent.configure(&s, arena.allocator(), &env);
    try testing.expectEqual(@as(usize, 0), s.command.len);
}

test "configured, nothing starts until the first message" {
    var fx: Fx = undefined;
    try fx.init("chat");
    defer fx.deinit();
    try testing.expect(fx.rt.available(.{ .agent_send = "hi" }));
    try testing.expect(!fx.rt.available(.agent_cancel)); // no turn
    try fx.rt.poll();
    try testing.expect(fx.rt.agent.client == null);
    const p = try fx.panel();
    try testing.expect(p.configured);
    try testing.expectEqual(@as(usize, 0), p.rows.len);
}

test "a message streams the agent's answer into the thread, chunks joined, and the turn ends" {
    var fx: Fx = undefined;
    try fx.init("chat");
    defer fx.deinit();
    const v0 = fx.rt.agentVersion();
    try fx.rt.run(.{ .agent_send = "hi" });
    try testing.expect(fx.rt.agentVersion() != v0); // the person's own row is in at once
    const p = try fx.until(idle);
    try testing.expect(find(p, .you, "hi"));
    try testing.expect(find(p, .thought, "thinking"));
    try testing.expect(find(p, .agent, "Hello world")); // "Hello " and "world" are one row
    try testing.expect(find(p, .note, "end_turn"));
    try testing.expect(fx.rt.agentVersion() > v0);
}

test "the version does not move while nothing happens" {
    var fx: Fx = undefined;
    try fx.init("chat");
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "hi" });
    _ = try fx.until(idle);
    const v = fx.rt.agentVersion();
    try fx.rt.poll();
    try fx.rt.poll();
    try testing.expectEqual(v, fx.rt.agentVersion());
}

test "a second message goes to the same agent and the thread keeps both" {
    var fx: Fx = undefined;
    try fx.init("chat");
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "first" });
    _ = try fx.until(idle);
    try fx.rt.run(.{ .agent_send = "second" });
    const p = try fx.until(struct {
        fn f(q: core.AgentPanel) bool {
            return !q.running and q.rows.len > 8;
        }
    }.f);
    try testing.expect(find(p, .you, "first"));
    try testing.expect(find(p, .you, "second"));
}

test "an edit the agent proposes is refused, shown as a tool line, and changes no file" {
    var fx: Fx = undefined;
    try fx.init("edit");
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try fx.rt.run(.{ .agent_send = "change it" });
    const p = try fx.until(idle);
    try testing.expect(find(p, .tool, "Edit a.txt"));
    try testing.expect(find(p, .tool, "failed")); // the one row of the call carries its last status
    var tools: usize = 0;
    for (p.rows) |r| tools += @intFromBool(r.kind == .note and std.mem.indexOf(u8, r.text, "refused") != null);
    try testing.expect(tools >= 1); // a note says a request was refused
    var buf: [8]u8 = undefined;
    const got = try fx.tmp.dir.readFile(testing.io, "a.txt", &buf);
    try testing.expectEqualStrings("a", got);
}

test "cancel ends a turn that does not end by itself" {
    var fx: Fx = undefined;
    try fx.init("slow");
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "wait" });
    const waiting = try fx.until(struct {
        fn f(q: core.AgentPanel) bool {
            return find(q, .agent, "waiting");
        }
    }.f);
    try testing.expect(waiting.running);
    try testing.expect(fx.rt.available(.agent_cancel));
    try fx.rt.run(.agent_cancel);
    const p = try fx.until(struct {
        fn f(q: core.AgentPanel) bool {
            return !q.running;
        }
    }.f);
    try testing.expect(find(p, .note, "cancelled"));
    try testing.expect(!fx.rt.available(.agent_cancel));
}

test "an agent that dies mid-turn: the thread says so, the turn ends, and a new message starts another agent" {
    var fx: Fx = undefined;
    try fx.init("die");
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "x" });
    const p = try fx.until(struct {
        fn f(q: core.AgentPanel) bool {
            return !q.running and find(q, .note, "ended");
        }
    }.f);
    try testing.expect(!p.running);
    try testing.expect(fx.rt.agent.client == null);
    try fx.rt.run(.{ .agent_send = "again" }); // starts a new process (which dies the same way)
    const q = try fx.until(struct {
        fn f(r: core.AgentPanel) bool {
            return !r.running and find(r, .you, "again") and find(r, .note, "ended");
        }
    }.f);
    try testing.expect(find(q, .you, "x"));
}

test "a program that cannot be started is a note, not an error" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    var argv = [_][]const u8{"/nonexistent/lcod-no-such-agent"};
    fx.rt.agent.command = &argv;
    try fx.rt.run(.{ .agent_send = "hi" });
    try fx.rt.poll();
    const p = try fx.panel();
    try testing.expect(!p.running);
    try testing.expect(fx.rt.agent.client == null);
    try testing.expect(p.rows.len >= 1); // a note row says why
}

test "new thread drops the rows and the process" {
    var fx: Fx = undefined;
    try fx.init("chat");
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "hi" });
    _ = try fx.until(idle);
    const v = fx.rt.agentVersion();
    try fx.rt.run(.agent_new_thread);
    try testing.expect(fx.rt.agent.client == null);
    try testing.expect(fx.rt.agentVersion() != v);
    const p = try fx.panel();
    try testing.expectEqual(@as(usize, 0), p.rows.len);
    try testing.expect(p.configured);
}

test "the agent's pipes are among the descriptors a host sleeps on" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init("slow");
    defer fx.deinit();
    var fds: [Runtime.max_watch_fds]i32 = undefined;
    const before = fx.rt.watchFds(&fds);
    try fx.rt.run(.{ .agent_send = "wait" });
    try testing.expect(fx.rt.watchFds(&fds) > before);
    try testing.expect(fx.rt.idleWake() >= 0); // answers without looking at the agent's state in a way that panics
}

test "what an agent may read: the open buffer's unsaved text, else the file, and only inside the root" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "in.txt", .data = "on disk" });
    try fx.tmp.dir.createDirPath(testing.io, "sub");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/b.txt", .data = "b" });
    const a = fx.arena.allocator();
    const abs = try std.fs.path.join(a, &.{ fx.root, "in.txt" });
    try testing.expectEqualStrings("on disk", runtime_agent.readText(&fx.rt, a, abs).?);
    _ = try fx.rt.open("in.txt");
    try fx.rt.run(.{ .insert = "unsaved " });
    const got = runtime_agent.readText(&fx.rt, a, abs).?;
    try testing.expect(std.mem.indexOf(u8, got, "unsaved") != null);
    try testing.expectEqualStrings("b", runtime_agent.readText(&fx.rt, a, "sub/b.txt").?); // relative to the root
    const sneaky = try std.fs.path.join(a, &.{ fx.root, "sub", "..", "..", "etc", "passwd" });
    try testing.expect(runtime_agent.readText(&fx.rt, a, sneaky) == null);
    try testing.expect(runtime_agent.readText(&fx.rt, a, "/etc/passwd") == null);
    try testing.expect(runtime_agent.readText(&fx.rt, a, "../outside.txt") == null);
    try testing.expect(runtime_agent.readText(&fx.rt, a, "missing.txt") == null);
}

test "a read of a file outside the root is answered with nothing, and the agent goes on" {
    var fx: Fx = undefined;
    try fx.init("read"); // the fake asks for /work/in.txt, which is outside this root
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "read" });
    const p = try fx.until(idle);
    try testing.expect(find(p, .agent, "read: none"));
}

test "the catalog has the agent actions that need no argument" {
    const actions = @import("actions.zig");
    try testing.expect(actions.byId("agent.new_thread") != null);
    try testing.expect(actions.byId("agent.cancel") != null);
}

test "cancel before the agent is ready drops the waiting prompt and ends the turn" {
    var fx: Fx = undefined;
    try fx.init("chat");
    defer fx.deinit();
    try fx.rt.run(.{ .agent_send = "hi" }); // the session is still opening: the prompt waits
    try testing.expect(fx.rt.available(.agent_cancel));
    try fx.rt.run(.agent_cancel);
    const p = try fx.panel();
    try testing.expect(!p.running);
    try testing.expect(find(p, .note, "cancelled"));
    try testing.expect(!fx.rt.available(.agent_cancel));
    // and nothing is sent later: the agent never says "Hello world" into this thread
    var tries: usize = 0;
    while (tries < 30) : (tries += 1) {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(!find(try fx.panel(), .agent, "Hello"));
}

test "the context lists the buffers with their flags, the caret and the selection" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "bee" });
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("b.txt");
    _ = try fx.rt.open("a.txt"); // a.txt is current again
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 2 } } });
    try fx.rt.run(.{ .insert = "X" }); // a.txt is now unsaved
    const a = fx.arena.allocator();
    const text = try runtime_agent.contextText(&fx.rt, a);
    try testing.expect(std.mem.indexOf(u8, text, "Workspace root: ") != null);
    try testing.expect(std.mem.indexOf(u8, text, fx.root) != null);
    try testing.expect(std.mem.indexOf(u8, text, "Open buffers:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- a.txt (current, unsaved)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- b.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Caret: a.txt line 2, column 4") != null); // after "twoX"
    try testing.expect(std.mem.indexOf(u8, text, "Selection") == null);
    try testing.expect(std.mem.indexOf(u8, text, "fs/read_text_file") != null);
    // a selection is carried
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 2, .cell = 0 } } });
    try fx.rt.run(.{ .extend = .line_end });
    const with = try runtime_agent.contextText(&fx.rt, a);
    try testing.expect(std.mem.indexOf(u8, with, "Selection (5 bytes):\nthree") != null);
}

test "a long selection is cut, and many buffers are not all listed" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    const a = fx.arena.allocator();
    const big = try a.alloc(u8, runtime_agent.max_context_selection_bytes * 2);
    @memset(big, 'z');
    try fx.rt.run(.{ .insert = big });
    try fx.rt.run(.select_all);
    const text = try runtime_agent.contextText(&fx.rt, a);
    try testing.expect(text.len < runtime_agent.max_context_selection_bytes + 1500);
    try testing.expect(std.mem.indexOf(u8, text, "[cut]") != null);
    var i: usize = 0;
    while (i < runtime_agent.max_context_buffers + 5) : (i += 1) {
        const name = try std.fmt.allocPrint(a, "f{d}.txt", .{i});
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "x" });
        _ = try fx.rt.open(name);
    }
    const many = try runtime_agent.contextText(&fx.rt, a);
    try testing.expect(std.mem.indexOf(u8, many, "and 6 more") != null); // the scratch buffer and the 55 files: 56, 50 listed
}

test "a message carries the context before the person's text, and the thread shows only the text" {
    var fx: Fx = undefined;
    try fx.init("echo");
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one" });
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .agent_send = "what is open?" });
    const p = try fx.until(idle);
    try testing.expect(find(p, .you, "what is open?"));
    try testing.expect(!find(p, .you, "Editor context")); // the person's row is only what they typed
    // the fake joins the prompt's text blocks with a bar: context first, then the question
    try testing.expect(find(p, .agent, "Editor context (lcod)"));
    try testing.expect(find(p, .agent, "- a.txt (current)"));
    try testing.expect(find(p, .agent, "|what is open?"));
}
