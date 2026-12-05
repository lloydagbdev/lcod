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
    try testing.expect(!(try fx.ui.agentEscape(testing.allocator, &fx.rt))); // idle: the host gives the focus back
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
        try testing.expectEqualStrings("ocnmavyxdrs", keys[0..menu.len]); // open, cancel, new thread; then proposals: review, accept, reject; then the listener's: disconnect, resume, stop
    }
    try testing.expect(found);
}

test "while the agent asks, y a and n answer it (in either case) and are not typed; nothing else is taken; with no question they are typed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    try testing.expect(!(try fx.ui.agentAnswerKey(testing.allocator, &fx.rt, "y"))); // nothing is asked: it is the person's text
    // a question as the runtime would put it in the panel
    fx.ui.agent_shown = .{ .configured = true, .asking = "allow Edit a.txt? y yes, a always, n no" };
    try testing.expect(!(try fx.ui.agentAnswerKey(testing.allocator, &fx.rt, "x"))); // not an answer
    try testing.expect(!(try fx.ui.agentAnswerKey(testing.allocator, &fx.rt, "yes"))); // more than one character: text
    try testing.expect(try fx.ui.agentAnswerKey(testing.allocator, &fx.rt, "y"));
    try testing.expect(try fx.ui.agentAnswerKey(testing.allocator, &fx.rt, "A"));
    try testing.expect(try fx.ui.agentAnswerKey(testing.allocator, &fx.rt, "N"));
    // the status row says what is asked
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const view = (try fx.ui.agentView(arena.allocator(), 60, 8)).?;
    try testing.expectEqualStrings("allow Edit a.txt? y yes, a always, n no", view.lines[view.lines.len - 2].text);
}

/// A listener with one proposal waiting, which records what was decided.
const Waiting = struct {
    decided: ?keymap.Review = null,
    decided_id: u32 = 0,

    fn control(w: *Waiting) keymap.ListenControl {
        return .{ .ctx = w, .status = status, .drop = drop, .allow = allow, .stop = stop, .review = review, .diff = diff };
    }
    fn status(_: *anyopaque, _: []u8) keymap.status.Listener {
        return .{ .listening = true };
    }
    fn drop(_: *anyopaque) usize {
        return 0;
    }
    fn allow(_: *anyopaque) void {}
    fn stop(_: *anyopaque) void {}
    fn review(ctx: *anyopaque, _: *editor.Runtime, what: keymap.Review, id: u32, _: []u8) []const u8 {
        const w: *Waiting = @ptrCast(@alignCast(ctx));
        w.decided = what;
        w.decided_id = id;
        return "decided";
    }
    fn diff(_: *anyopaque, _: *editor.Runtime, a: std.mem.Allocator) ?keymap.Diff {
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(a, "@ #7 opencode: rename\n@@ edit 1 of 1\n") catch return null;
        for (0..30) |i| text.print(a, "{c}line {d}\n", .{ @as(u8, if (i % 2 == 0) '-' else '+'), i }) catch return null;
        return .{ .id = 7, .text = text.toOwnedSlice(a) catch return null };
    }
};

test "the review shows a proposal's diff in the pane, scrolls, and y or x decides it by its id" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var w: Waiting = .{};
    fx.ui.listen = w.control();
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .proposal_show }); // the dock opens by itself
    try fx.turn();
    try testing.expect(fx.ui.agentOwnsKeys());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var view = (try fx.ui.agentView(a, 40, 10)).?;
    try testing.expectEqual(@as(usize, 10), view.lines.len);
    try testing.expectEqual(keymap.agent_pane.Tone.header, view.lines[0].tone);
    try testing.expectEqualStrings("-line 0", view.lines[2].text);
    try testing.expectEqual(keymap.agent_pane.Tone.removed, view.lines[2].tone);
    try testing.expectEqual(keymap.agent_pane.Tone.added, view.lines[3].tone);
    try testing.expectEqualStrings("proposal #7", view.lines[8].text);
    try testing.expectEqual(@as(usize, 40), view.caret_col); // no prompt: no caret
    // typing goes nowhere, the page keys scroll
    fx.ui.agentText("hello");
    try testing.expectEqualStrings("", fx.ui.agent_pane.prompt());
    try fx.ui.agentKey(gpa, &fx.rt, .page_down, 40, 10);
    view = (try fx.ui.agentView(a, 40, 10)).?;
    try testing.expectEqualStrings("+line 5", view.lines[0].text); // a page is the diff area less one row: 7 (the header takes two)
    try fx.ui.agentKey(gpa, &fx.rt, .end, 40, 10);
    view = (try fx.ui.agentView(a, 40, 10)).?;
    try testing.expectEqualStrings("+line 29", view.lines[6].text);
    // Esc closes the review first; the thread is back
    try testing.expect(try fx.ui.agentEscape(gpa, &fx.rt));
    try testing.expect(fx.ui.review_text == null);
    try testing.expect(!(try fx.ui.agentEscape(gpa, &fx.rt)));
    // opened again: another letter is swallowed, y accepts proposal 7 and closes
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .proposal_show });
    try testing.expect(try fx.ui.agentAnswerKey(gpa, &fx.rt, "q"));
    try testing.expect(w.decided == null);
    try testing.expect(try fx.ui.agentAnswerKey(gpa, &fx.rt, "y"));
    try testing.expectEqual(@as(?keymap.Review, .accept), w.decided);
    try testing.expectEqual(@as(u32, 7), w.decided_id);
    try testing.expect(fx.ui.review_text == null);
    try testing.expectEqualStrings("decided", fx.ui.message.items);
    // and x rejects
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .proposal_show });
    try testing.expect(try fx.ui.agentAnswerKey(gpa, &fx.rt, "x"));
    try testing.expectEqual(@as(?keymap.Review, .reject), w.decided);
}

test "reviewLines wraps long lines under their own tone and keeps blank ones" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const lines = try keymap.agent_pane.reviewLines(arena.allocator(), "+abcdefghij\n\n context", 6);
    try testing.expectEqual(@as(usize, 6), lines.len);
    try testing.expectEqualStrings("+abcde", lines[0].text);
    try testing.expectEqualStrings("  fghi", lines[1].text);
    try testing.expectEqualStrings("  j", lines[2].text);
    try testing.expectEqual(keymap.agent_pane.Tone.added, lines[2].tone);
    try testing.expectEqualStrings("", lines[3].text);
    try testing.expectEqualStrings(" conte", lines[4].text);
}

test "Alt+K i a lists the running agent and the presets and Enter on one makes it the agent; Alt+K i m asks for a model id when none is listed, else lists them" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the agents: no current one, so presets then the free row
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_program });
    try testing.expect(fx.ui.finder.open);
    try testing.expectEqual(Ui.agent_presets.len + 1, fx.ui.finder.count());
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter); // the first: opencode acp
    try testing.expect(!fx.ui.finder.open);
    try testing.expectEqualStrings("opencode", fx.rt.agent.command[0]);
    // now it is the current one, listed first
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_program });
    try testing.expectEqualStrings("current", fx.ui.finder.at(0).?.detail);
    fx.ui.hideFinder(gpa);
    // models: the agent cannot start here (no such program), so there is no list to wait for: the prompt opens, and Enter asks for the id
    fx.rt.agent.command = &.{"/nonexistent/lcod-test-agent"};
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_model });
    try testing.expect(fx.ui.prompt.open);
    try fx.ui.prompt.insert(gpa, "p/cheap");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expectEqualStrings("p/cheap", fx.rt.agent.model);
    // listed: a picker with the current one chosen, and the free row last
    fx.rt.agent.models = try gpa.dupe(u8, "a/one\tOne\nb/two\tTwo\n");
    fx.rt.agent.current_model = try gpa.dupe(u8, "b/two");
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .agent_model });
    try testing.expect(fx.ui.finder.open);
    try testing.expectEqual(@as(usize, 3), fx.ui.finder.count());
    try testing.expectEqual(@as(usize, 1), fx.ui.finder.selected);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expectEqualStrings("b/two", fx.rt.agent.model);
}

test "Alt+K i m while the agent starts waits, and the list opens by itself when the models are in; typing a model is kept for an agent that lists none" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.ui.models_wait = true; // as `showAgentModels` leaves it while the session opens
    try fx.turn();
    try testing.expect(!fx.ui.finder.open); // `idle` here: nothing runs, the wait ends with a message
    try testing.expect(!fx.ui.models_wait);
    fx.ui.models_wait = true;
    fx.rt.agent.models = try gpa.dupe(u8, "a/one\tOne\n");
    try fx.turn();
    try testing.expect(fx.ui.finder.open);
    try testing.expect(!fx.ui.models_wait);
    try testing.expectEqual(@as(usize, 2), fx.ui.finder.count()); // the model and the free row
}

test "a question about a change shows its diff in the pane; the page keys scroll it, y answers it and the thread is back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    fx.ui.agent_shown = .{ .configured = true, .running = true, .asking = "allow edit: a.txt? y yes, a always, n no", .ask_diff = "@ a.txt\n@@ line 1\n-old\n+new\n" };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const view = (try fx.ui.agentView(arena.allocator(), 50, 8)).?;
    try testing.expectEqual(keymap.agent_pane.Tone.removed, view.lines[2].tone);
    try testing.expectEqualStrings("-old", view.lines[2].text);
    try testing.expectEqualStrings("allow edit: a.txt? y yes, a always, n no", view.lines[6].text);
    try fx.ui.agentKey(gpa, &fx.rt, .page_down, 50, 8); // scrolls the diff, types nothing
    try testing.expectEqualStrings("", fx.ui.agent_pane.prompt());
    fx.ui.agent_shown.?.asking = "";
    const back = (try fx.ui.agentView(arena.allocator(), 50, 8)).?;
    try testing.expectEqual(keymap.agent_pane.Tone.prompt, back.lines[7].tone);
}

test "the marks list names the agent that made a mark and its kind" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .paste = "one\ntwo\nthree\n" });
    _ = try fx.rt.addMark("a.txt", 3, "mine", .{});
    _ = try fx.rt.addMark("a.txt", 2, "check", .{ .author_kind = .agent, .author = "opencode", .kind = .todo });
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .marks_list });
    try testing.expect(fx.ui.finder.open);
    var seen_agent = false;
    var seen_plain = false;
    for (0..fx.ui.finder.count()) |i| {
        const label = fx.ui.finder.at(i).?.label;
        if (std.mem.indexOf(u8, label, "[agent opencode, todo]") != null) seen_agent = true else seen_plain = true;
    }
    try testing.expect(seen_agent and seen_plain);
}
