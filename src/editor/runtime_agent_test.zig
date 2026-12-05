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

test "the context is one line: the root, and either the tools that exist or how to read unsaved text; no buffers, caret or selection are pushed" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.select_all);
    const a = fx.arena.allocator();
    const plain = try runtime_agent.contextText(&fx.rt, a);
    try testing.expect(std.mem.indexOf(u8, plain, fx.root) != null);
    try testing.expect(std.mem.indexOf(u8, plain, "fs/read_text_file") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "a.txt") == null); // what is open is not pushed
    try testing.expect(std.mem.indexOf(u8, plain, "Selection") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "\n"));

    fx.rt.agent.tools_command = "/opt/lcod/lcod-mcp";
    const tools = try runtime_agent.contextText(&fx.rt, a);
    try testing.expect(std.mem.indexOf(u8, tools, "get_selection") != null);
    try testing.expect(std.mem.indexOf(u8, tools, "fs/read_text_file") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tools, "\n"));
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
    try testing.expect(find(p, .agent, "Workspace root:"));
    try testing.expect(find(p, .agent, "|what is open?"));
}

fn asked(q: core.AgentPanel) bool {
    return q.asking.len > 0;
}

test "with LCOD_ACP_PERMISSIONS=ask the agent's request waits for the person, who allows it or refuses it" {
    var fx: Fx = undefined;
    try fx.init("edit");
    defer fx.deinit();
    fx.rt.agent.ask = true;
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try testing.expect(!fx.rt.available(.{ .agent_answer = .allow })); // nothing is asked yet
    try fx.rt.run(.{ .agent_send = "change it" });
    const q = try fx.until(asked);
    try testing.expect(q.running); // the turn waits for the answer
    try testing.expect(std.mem.indexOf(u8, q.asking, "Edit a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, q.asking, "y yes") != null);
    try testing.expect(find(q, .note, "asks: Edit a.txt"));
    try testing.expect(fx.rt.available(.{ .agent_answer = .deny }));

    try fx.rt.run(.{ .agent_answer = .allow }); // the fake then tries to write, which lcod still refuses: the permission is the agent's, the write seam is lcod's
    const p = try fx.until(idle);
    try testing.expect(find(p, .note, "allowed: Edit a.txt"));
    try testing.expectEqualStrings("", p.asking);
    try testing.expect(!fx.rt.available(.{ .agent_answer = .allow }));
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("a", try fx.tmp.dir.readFile(testing.io, "a.txt", &buf));
}

test "a refused question ends the call, and cancelling a turn drops the questions" {
    var fx: Fx = undefined;
    try fx.init("edit");
    defer fx.deinit();
    fx.rt.agent.ask = true;
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try fx.rt.run(.{ .agent_send = "change it" });
    _ = try fx.until(asked);
    try fx.rt.run(.{ .agent_answer = .deny });
    const p = try fx.until(idle);
    try testing.expect(find(p, .note, "refused: Edit a.txt"));
    try testing.expect(find(p, .tool, "failed"));

    // a second turn, cancelled while it asks
    try fx.rt.run(.{ .agent_send = "again" });
    _ = try fx.until(asked);
    try fx.rt.run(.agent_cancel);
    const c = try fx.until(idle);
    try testing.expectEqualStrings("", c.asking);
    try testing.expect(!fx.rt.available(.{ .agent_answer = .allow }));
}

test "an agent and a model chosen at run time: the command line becomes the agent, the model waits for the session, an empty one says so, the models the agent listed are read back" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    const rt = &fx.rt;
    // no agent yet: a model cannot be asked for
    try rt.run(.{ .agent_set_model = "x/y" });
    try testing.expect(std.mem.indexOf(u8, rt.note, "no agent") != null);
    try rt.run(.{ .agent_set_command = "   " });
    try testing.expectEqual(@as(usize, 0), rt.agent.command.len);
    try testing.expect(std.mem.indexOf(u8, rt.note, "no agent command") != null);
    try rt.run(.{ .agent_set_command = "opencode  acp\n" });
    try testing.expectEqual(@as(usize, 2), rt.agent.command.len);
    try testing.expectEqualStrings("opencode", rt.agent.command[0]);
    try testing.expectEqualStrings("acp", rt.agent.command[1]);
    const line = try rt.agentCommandLine(fx.arena.allocator());
    try testing.expectEqualStrings("opencode acp", line);
    try rt.run(.{ .agent_set_model = " provider/cheap " });
    try testing.expectEqualStrings("provider/cheap", rt.agent.model);
    // another agent: the model was the first one's name
    try rt.run(.{ .agent_set_command = "other --acp" });
    try testing.expectEqualStrings("", rt.agent.model);
    try testing.expectEqualStrings("other", rt.agent.command[0]);
    // the models the session offered
    rt.agent.models = try testing.allocator.dupe(u8, "a/one\tOne\nb/two\t\n");
    rt.agent.current_model = try testing.allocator.dupe(u8, "b/two");
    const list = try rt.agentModels(fx.arena.allocator());
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("One", list[0].name);
    try testing.expect(!list[0].current);
    try testing.expect(list[1].current);
}

test "the agent and model chosen are kept next to the settings file and come back, unless the environment named them" {
    var fx: Fx = undefined;
    try fx.init(null);
    defer fx.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("LCOD_CONFIG", try std.fs.path.join(fx.arena.allocator(), &.{ fx.root, "cfg", "settings.zon" }));
    const first = try fx.rt.loadSettings(&env);
    if (first) |p| testing.allocator.free(p);
    try testing.expect(fx.rt.agent.choice_path != null);
    try fx.rt.run(.{ .agent_set_command = "opencode acp" });
    try fx.rt.run(.{ .agent_set_model = "p/cheap" });

    // a new runtime on the same settings file
    var other = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    defer other.deinit();
    const again = try other.loadSettings(&env);
    if (again) |p| testing.allocator.free(p);
    try testing.expectEqual(@as(usize, 2), other.agent.command.len);
    try testing.expectEqualStrings("opencode", other.agent.command[0]);
    try testing.expectEqualStrings("p/cheap", other.agent.model);

    // the environment's own choice stays
    var third = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    defer third.deinit();
    try env.put("LCOD_ACP", "mine --acp");
    try env.put("LCOD_ACP_MODEL", "m/env");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try third.configureServers(arena.allocator(), &env);
    const last = try third.loadSettings(&env);
    if (last) |p| testing.allocator.free(p);
    try testing.expectEqualStrings("mine", third.agent.command[0]);
    try testing.expectEqualStrings("m/env", third.agent.model);
}

test "agent_connect opens a session without a message, and the models it offered are listed, the current one marked" {
    var fx: Fx = undefined;
    try fx.init("models");
    defer fx.deinit();
    try testing.expectEqual(core.AgentModelState.idle, fx.rt.agentModelState());
    try fx.rt.run(.agent_connect);
    try testing.expectEqual(core.AgentModelState.loading, fx.rt.agentModelState());
    var tries: usize = 0;
    while (fx.rt.agentModelState() == .loading and tries < 500) : (tries += 1) {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(core.AgentModelState.listed, fx.rt.agentModelState());
    const list = try fx.rt.agentModels(fx.arena.allocator());
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("fake/a", list[0].id);
    try testing.expectEqualStrings("B", list[1].name);
    try testing.expect(list[0].current);
    // nothing was sent: no turn is on
    const p = try fx.panel();
    try testing.expect(!p.running);
    // a different agent has other models: they are forgotten with it
    try fx.rt.run(.{ .agent_set_command = "other --acp" });
    try testing.expectEqual(core.AgentModelState.idle, fx.rt.agentModelState());
}

test "a permission question about an edit shows only what differs, with a little context; a command shows its text; a call with nothing to show has no diff" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = [_]@import("acp").session.Diff{.{ .path = @constCast("a.txt"), .old_text = @constCast("1\n2\n3\n4\n5\n6\n7\n8"), .new_text = @constCast("1\n2\n3\n4\nFIVE\n6\n7\n8") }};
    var call: @import("acp").session.ToolCall = .{ .id = @constCast("c"), .title = @constCast("Edit a.txt"), .kind = .edit, .status = .pending, .diffs = &d, .text = @constCast("") };
    const text = try runtime_agent.askDiffText(a, call);
    try testing.expectEqualStrings("@ a.txt\n@@ line 2\n 2\n 3\n 4\n-5\n+FIVE\n 6\n 7\n 8\n", text);
    // a new file
    d[0].old_text = null;
    d[0].new_text = @constCast("x\ny");
    const fresh = try runtime_agent.askDiffText(a, call);
    try testing.expect(std.mem.indexOf(u8, fresh, "(new file)") != null);
    try testing.expect(std.mem.indexOf(u8, fresh, "+x\n+y\n") != null);
    // a command: its title and text
    call.diffs = &.{};
    call.kind = .execute;
    call.title = @constCast("Run ls");
    call.text = @constCast("ls -la\nrm x");
    try testing.expectEqualStrings("@ Run ls\n ls -la\n rm x\n", try runtime_agent.askDiffText(a, call));
    call.text = @constCast("");
    try testing.expectEqualStrings("", try runtime_agent.askDiffText(a, call));
    // a command from rawInput: the title, then the command as `$` lines (a second line continues with `>`), then any text
    call.command = @constCast("rm -rf build\n&& ls");
    try testing.expectEqualStrings("@ Run ls\n$ rm -rf build\n> && ls\n", try runtime_agent.askDiffText(a, call));
    call.text = @constCast("clean up");
    try testing.expectEqualStrings("@ Run ls\n$ rm -rf build\n> && ls\n clean up\n", try runtime_agent.askDiffText(a, call));
}
