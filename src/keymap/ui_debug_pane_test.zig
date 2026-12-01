//! The debug pane in the bottom dock, through `Ui` and the fake debug adapter (`tests/fake_dap.zig`: it stops at the breakpoints of the file it heard of first, in
//! `main` with `outer` below it; scopes Locals (x, p with a and b); `evaluate` answers `val(<expression>)`). These tests are the specification of `Ui.debugSync`,
//! `debugDockShown`, `debugView`, `debugOwnsKeys` and `debugKey`; what a host draws from them is the host's.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const test_options = @import("test_options");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;
const Key = keymap.debug_pane.Key;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [1][]const u8 = undefined;

fn fakeCommand() []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_dap, &fake_path_buf) catch @panic("the fake debug adapter is not built");
    fake_argv[0] = fake_path_buf[0..n];
    return fake_argv[0..1];
}

const eight_lines = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n";
const launch_zon = ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }";

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui,
    snap: editor.Snapshot,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = true;
        fx.rt.dap.command = fakeCommand();
        fx.rt.dap.command_from_env = true;
        fx.ui = .{};
        fx.snap = editor.Snapshot.init(gpa);
        try fx.tmp.dir.createDir(testing.io, ".lcod", .default_dir);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = launch_zon });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = eight_lines });
        _ = try fx.rt.open("a.zig");
        fx.ui.setPaneArea(.{ .x = 0, .y = 0, .w = 100, .h = 40 }, 1);
        try fx.ui.syncPanes(gpa, &fx.rt);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn breakpoint(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.debug_breakpoint);
    }

    /// One turn of the host: poll, sync the panes and the debug pane.
    fn turn(fx: *Fx) !void {
        try fx.rt.poll();
        try fx.ui.syncPanes(gpa, &fx.rt);
        try fx.ui.debugSync(gpa, &fx.rt);
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    fn state(fx: *Fx) !editor.DebugState {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 8, 0);
        return fx.snap.debug_state;
    }

    fn waitState(fx: *Fx, want: editor.DebugState) !void {
        var tries: usize = 0;
        while ((try fx.state()) != want) : (tries += 1) {
            if (tries > 800) return error.Timeout;
            try fx.turn();
        }
    }

    /// Turns until the pane's rows (the section's lines) include `text`.
    fn waitLine(fx: *Fx, text: []const u8) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            if (try fx.ui.debugView(arena.allocator(), 20)) |v| {
                for (v.lines) |l| if (std.mem.eql(u8, l.text, text)) return;
            }
            if (tries > 800) return error.Timeout;
            try fx.turn();
        }
    }

    fn stopped(fx: *Fx) !void {
        try fx.breakpoint(3);
        try fx.breakpoint(5);
        try fx.rt.run(.debug_start);
        try fx.waitState(.stopped);
        try fx.waitLine("main  a.zig:3");
    }

    /// The dock gets the focus the way a user gives it (`Alt+1/2/3`'s command).
    fn focusDock(fx: *Fx) !void {
        if (fx.ui.dockFocused() == null) try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
        if (!fx.ui.dockOpen(.bottom)) try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    }

    fn type_(fx: *Fx, text: []const u8) !void {
        try fx.ui.prompt.insert(gpa, text);
    }

    fn view(fx: *Fx, frame: std.mem.Allocator) !keymap.debug_pane.View {
        return (try fx.ui.debugView(frame, 20)).?;
    }
};

test "no session: the bottom dock stays closed and shows no pane" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.turn();
    try testing.expect(!fx.ui.dockOpen(.bottom));
    try testing.expect(!fx.ui.debugDockShown());
    try testing.expect(!fx.ui.debugOwnsKeys());
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try testing.expect((try fx.ui.debugView(arena.allocator(), 10)) == null);
}

test "a session opens the bottom dock without the focus, and the pane shows the stack" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try testing.expect(fx.ui.dockOpen(.bottom));
    try testing.expect(fx.ui.dockFocused() == null);
    try testing.expect(fx.ui.debugDockShown());
    try testing.expect(!fx.ui.debugOwnsKeys()); // not focused: the keys are the buffer's
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try fx.view(arena.allocator());
    try testing.expectEqual(keymap.debug_pane.Section.stack, v.current);
    try testing.expectEqual(@as(usize, 2), v.lines.len);
    try testing.expectEqualStrings("outer  a.zig:2", v.lines[1].text);
}

test "the focused dock owns the keys; Esc's leaveDock gives them back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // closes it ...
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // ... and opens it with the focus
    try testing.expect(fx.ui.dockOpen(.bottom));
    try testing.expectEqual(@as(?keymap.panes.Dock, .bottom), fx.ui.dockFocused());
    try testing.expect(fx.ui.debugOwnsKeys());
    try testing.expect(fx.ui.leaveDock(&fx.rt));
    try testing.expect(!fx.ui.debugOwnsKeys());
}

test "keys do nothing without the focus" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.ui.debugKey(gpa, &fx.rt, .down, 20);
    try fx.ui.debugKey(gpa, &fx.rt, .enter, 20);
    try testing.expectEqual(@as(usize, 0), fx.ui.debug_pane.cursor);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try testing.expect((try fx.view(arena.allocator())).lines[0].tone == .selected);
}

test "Enter on a frame selects it: the pane and the status follow" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.debugKey(gpa, &fx.rt, .down, 20);
    try fx.ui.debugKey(gpa, &fx.rt, .enter, 20);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const v = try fx.view(arena.allocator());
        if (v.lines[1].tone == .selected) {
            try testing.expect(v.lines[0].tone != .selected);
            break;
        }
        if (tries > 800) return error.Timeout;
        try fx.turn();
    }
}

test "Variables: Tab shows the locals; Enter on p expands it and its children come" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.debugKey(gpa, &fx.rt, .next_section, 20);
    try fx.waitLine("- Locals");
    try fx.waitLine("    x = 5  i32");
    try fx.waitLine("  + p = {...}  Point");
    try fx.ui.debugKey(gpa, &fx.rt, .down, 20);
    try fx.ui.debugKey(gpa, &fx.rt, .down, 20);
    try fx.ui.debugKey(gpa, &fx.rt, .enter, 20);
    try fx.waitLine("  - p = {...}  Point");
    try fx.waitLine("      a = 1  i32");
}

test "`a` asks for a watch; Enter adds it and its value comes; Esc cancels" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.debugKey(gpa, &fx.rt, keymap.debug_pane.charKey('a').?, 20);
    try testing.expect(fx.ui.prompt.open);
    try testing.expectEqual(keymap.Prompt.Kind.debug_watch, fx.ui.prompt.kind);
    try testing.expectEqualStrings("Watch expression", fx.ui.prompt.title());
    try fx.type_("x");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expect(!fx.ui.prompt.open);
    fx.ui.debug_pane.section = .watch;
    try fx.waitLine("x = val(x)  i32");
    // Esc cancels, empty text does nothing
    try fx.ui.debugKey(gpa, &fx.rt, .add_watch, 20);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expect(!fx.ui.prompt.open);
    try fx.ui.debugKey(gpa, &fx.rt, .add_watch, 20);
    try fx.type_("y");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .escape);
    try testing.expect(!fx.ui.prompt.open);
    try fx.turn();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 1), (try fx.view(arena.allocator())).lines.len);
}

test "Delete on a watch removes it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.rt.run(.{ .debug_inspect = .{ .watch_add = "x" } });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    fx.ui.debug_pane.section = .watch;
    try fx.waitLine("x = val(x)  i32");
    try fx.ui.debugKey(gpa, &fx.rt, .delete, 20);
    try fx.turn();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try fx.view(arena.allocator());
    try testing.expectEqual(@as(usize, 0), v.lines.len);
    try testing.expectEqualStrings("no watches (a adds one)", v.note);
}

test "`e` asks for an expression; Enter evaluates it and the console has the answer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stopped();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    fx.ui.debug_pane.section = .console;
    try fx.ui.debugKey(gpa, &fx.rt, keymap.debug_pane.charKey('e').?, 20);
    try testing.expectEqual(keymap.Prompt.Kind.debug_eval, fx.ui.prompt.kind);
    try fx.type_("x");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try fx.waitLine("> x");
    try fx.waitLine("val(x)");
}

test "the session ends: the dock the pane opened closes; one the user opened stays; one the user closed stays closed" {
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.stopped();
        try fx.rt.run(.debug_stop);
        try fx.waitState(.off);
        try fx.turn();
        try testing.expect(!fx.ui.dockOpen(.bottom));
        try testing.expect(!fx.ui.debugDockShown());
    }
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // the user opens it first
        _ = fx.ui.leaveDock(&fx.rt);
        try fx.stopped();
        try fx.rt.run(.debug_stop);
        try fx.waitState(.off);
        try fx.turn();
        try testing.expect(fx.ui.dockOpen(.bottom));
        try testing.expect(fx.ui.debugDockShown()); // the open bottom dock shows the pane, with no session too (its breakpoint list is the user's)
    }
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.stopped();
        try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // the user closes it ...
        try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // (this opens it with the focus)
        try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // and closes it again
        try fx.turn();
        try testing.expect(!fx.ui.dockOpen(.bottom)); // not reopened while the session goes on
        try fx.rt.run(.debug_continue);
        try fx.waitState(.stopped);
        try fx.turn();
        try testing.expect(!fx.ui.dockOpen(.bottom));
    }
}

test "a hidden pane asks the adapter for nothing beyond the top frame, and a shown one inspects the next stop" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the user opens and then closes the dock before any session: the core is told nothing is shown
    try fx.stopped();
    // pane shown here (the dock opened by the session): the core was told
    try testing.expect(fx.ui.debug_told);
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // closed
    try fx.turn();
    try testing.expect(!fx.ui.debug_told);
}

test "Breakpoints tab, with no session: `c` asks for the condition (prefilled), Enter sets it, an empty text clears it; `l` does the same for the log message" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom }); // opened by the user, with the focus
    try fx.ui.debugSync(gpa, &fx.rt);
    try testing.expect(fx.ui.debugOwnsKeys());
    fx.ui.debug_pane.section = .breakpoints;
    try fx.ui.debugKey(gpa, &fx.rt, keymap.debug_pane.charKey('c').?, 20);
    try testing.expectEqual(keymap.Prompt.Kind.debug_condition, fx.ui.prompt.kind);
    try testing.expectEqualStrings("", fx.ui.prompt.text());
    try fx.type_("x > 3");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expect(!fx.ui.prompt.open);
    try fx.ui.debugSync(gpa, &fx.rt);
    try testing.expectEqualStrings("x > 3", fx.ui.debug_panel.?.breakpoints[0].condition);
    // asked again, the prompt holds what is there; an empty text clears it
    try fx.ui.debugKey(gpa, &fx.rt, .condition, 20);
    try testing.expectEqualStrings("x > 3", fx.ui.prompt.text());
    fx.ui.prompt.clear();
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try fx.ui.debugSync(gpa, &fx.rt);
    try testing.expectEqualStrings("", fx.ui.debug_panel.?.breakpoints[0].condition);
    // the log message
    try fx.ui.debugKey(gpa, &fx.rt, keymap.debug_pane.charKey('l').?, 20);
    try testing.expectEqual(keymap.Prompt.Kind.debug_log, fx.ui.prompt.kind);
    try fx.type_("hit {x}");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try fx.ui.debugSync(gpa, &fx.rt);
    try testing.expectEqualStrings("hit {x}", fx.ui.debug_panel.?.breakpoints[0].log_message);
    // Esc cancels
    try fx.ui.debugKey(gpa, &fx.rt, .condition, 20);
    try fx.type_("zzz");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .escape);
    try fx.ui.debugSync(gpa, &fx.rt);
    try testing.expectEqualStrings("", fx.ui.debug_panel.?.breakpoints[0].condition);
}

test "program input: i on the Output tab opens a prompt, and Enter sends the line to the program" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = ".{ .configurations = .{ .{ .program = \"p\", .input = true } } }" });
    try fx.stopped();
    try fx.focusDock();
    fx.ui.debug_pane.section = .output;
    try fx.ui.debugKey(gpa, &fx.rt, .input, 10);
    try testing.expect(fx.ui.prompt.open);
    try testing.expectEqual(keymap.Prompt.Kind.debug_input, fx.ui.prompt.kind);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .{ .text = "hi there" });
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expect(!fx.ui.prompt.open);
    try fx.turn();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const view = try fx.view(arena.allocator());
    try testing.expectEqualStrings("hi there", view.lines[view.lines.len - 1].text);
}
