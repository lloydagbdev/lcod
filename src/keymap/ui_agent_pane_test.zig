//! The agent pane in the left dock, through `Ui` and a runtime with no agent configured (the thread itself is the core's: `runtime_agent_test.zig`). These tests
//! are the specification of `Ui.agentSync`, `agentDockShown`, `agentView`, `agentOwnsKeys`, `agentText`, `agentKey` and `agentEscape`.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.ui = .{};
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn turn(fx: *Fx) !void {
        try fx.rt.poll();
        try fx.ui.syncPanes(gpa, &fx.rt);
        try fx.ui.agentSync(gpa, &fx.rt);
    }

    fn open(fx: *Fx) !void {
        try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_pane });
        try fx.turn();
    }
};

test "a closed dock shows and keeps nothing, and owns no keys" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.turn();
    try testing.expect(!fx.ui.agentDockShown());
    try testing.expect(!fx.ui.agentOwnsKeys());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expect((try fx.ui.agentView(arena.allocator(), 30, 10)) == null);
    fx.ui.agentText("typed"); // ignored: no pane has the keys
    try testing.expectEqualStrings("", fx.ui.agent_pane.prompt());
}

test "the agent_pane action opens the left dock with the focus, and again closes it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    try testing.expect(fx.ui.agentDockShown());
    try testing.expect(fx.ui.agentOwnsKeys());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = (try fx.ui.agentView(arena.allocator(), 30, 8)).?;
    try testing.expectEqual(@as(usize, 8), v.lines.len);
    try testing.expect(std.mem.indexOf(u8, v.lines[6].text, "LCOD_ACP") != null); // no agent is configured: the status row says so
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_pane });
    try fx.turn();
    try testing.expect(!fx.ui.agentDockShown());
}

test "typed text reaches the prompt, enter sends it to the runtime, and the prompt empties" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    fx.ui.agentText("hello");
    try testing.expectEqualStrings("hello", fx.ui.agent_pane.prompt());
    try fx.ui.agentKey(gpa, &fx.rt, .enter, 30, 8);
    try testing.expectEqualStrings("", fx.ui.agent_pane.prompt());
    // with no agent the runtime only says so
    try testing.expect(std.mem.indexOf(u8, fx.rt.takeNote() orelse "", "LCOD_ACP") != null);
}

test "escape is the pane's only while a turn runs" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    try testing.expect(!(try fx.ui.agentEscape(&fx.rt))); // idle: the host gives the focus back
}

test "closing the dock drops the prompt" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    fx.ui.agentText("half typed");
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_pane });
    try fx.turn();
    try testing.expectEqualStrings("", fx.ui.agent_pane.prompt());
}

test "the agent menu is on i: open, cancel, new thread" {
    const root = keymap.root;
    var found = false;
    for (root) |e| {
        if (e.key != 'i') continue;
        found = true;
        const menu = switch (e.node) {
            .menu => |m| m,
            else => return error.TestUnexpectedResult,
        };
        var keys: [16]u8 = undefined;
        for (menu, 0..) |m, i| keys[i] = m.key;
        try testing.expectEqualStrings("ocnvyxdrs", keys[0..menu.len]); // open, cancel, new thread; then proposals: review, accept, reject; then the listener's: disconnect, resume, stop
    }
    try testing.expect(found);
}

test "while the agent asks, y a and n answer it (in either case) and are not typed; nothing else is taken; with no question they are typed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    try testing.expect(!(try fx.ui.agentAnswerKey(&fx.rt, "y"))); // nothing is asked: it is the person's text
    // a question as the runtime would put it in the panel
    fx.ui.agent_shown = .{ .configured = true, .asking = "allow Edit a.txt? y yes, a always, n no" };
    try testing.expect(!(try fx.ui.agentAnswerKey(&fx.rt, "x"))); // not an answer
    try testing.expect(!(try fx.ui.agentAnswerKey(&fx.rt, "yes"))); // more than one character: text
    try testing.expect(try fx.ui.agentAnswerKey(&fx.rt, "y"));
    try testing.expect(try fx.ui.agentAnswerKey(&fx.rt, "A"));
    try testing.expect(try fx.ui.agentAnswerKey(&fx.rt, "N"));
    // the status row says what is asked
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const view = (try fx.ui.agentView(arena.allocator(), 60, 8)).?;
    try testing.expectEqualStrings("allow Edit a.txt? y yes, a always, n no", view.lines[view.lines.len - 2].text);
}
