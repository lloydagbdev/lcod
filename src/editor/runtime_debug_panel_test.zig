//! The debug pane's data through the runtime, against the fake adapter (`tests/fake_dap.zig`: it stops at the breakpoints of the file it heard of first; its stack is
//! the current line in `main` and `outer` at line 2; threads `main` and `worker`; scopes `Locals` (x, and p with a and b) and `Registers` (expensive; rax); `evaluate`
//! answers `val(<expression>)` and refuses `bad`). These tests are the specification; the data is `debug_panel.zig`, the code in `runtime_dap.zig`.
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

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
    rt: Runtime,
    snap: core.Snapshot,
    panel: core.DebugPanel,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = true;
        fx.rt.dap.command = fakeCommand();
        fx.rt.dap.command_from_env = true;
        fx.snap = core.Snapshot.init(testing.allocator);
        fx.panel = core.DebugPanel.init(testing.allocator);
        try fx.tmp.dir.createDir(testing.io, ".lcod", .default_dir);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = launch_zon });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = eight_lines });
        _ = try fx.rt.open("a.zig");
    }

    fn deinit(fx: *Fx) void {
        fx.panel.deinit();
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn breakpoint(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.debug_breakpoint);
    }

    fn inspect(fx: *Fx, what: core.DebugInspect) !void {
        try fx.rt.run(.{ .debug_inspect = what });
    }

    fn pump(fx: *Fx) !void {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    fn state(fx: *Fx) !core.DebugState {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 8, 0);
        return fx.snap.debug_state;
    }

    fn waitState(fx: *Fx, want: core.DebugState) !void {
        var tries: usize = 0;
        while ((try fx.state()) != want) : (tries += 1) {
            if (tries > 800) return error.Timeout;
            try fx.pump();
        }
    }

    fn fill(fx: *Fx) !void {
        fx.panel.reset();
        try fx.rt.fillDebugPanel(&fx.panel);
    }

    /// Polls and refills until `check` holds of the panel.
    fn waitPanel(fx: *Fx, check: *const fn (*const core.DebugPanel) bool) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            try fx.fill();
            if (check(&fx.panel)) return;
            if (tries > 800) return error.Timeout;
            try fx.pump();
        }
    }

    /// Breakpoints on lines 3 and 5, the pane switched on, started, and stopped at line 3 with the variables of the first frame in.
    fn stoppedAtThree(fx: *Fx) !void {
        try fx.breakpoint(3);
        try fx.breakpoint(5);
        try fx.inspect(.{ .panel = true });
        try fx.rt.run(.debug_start);
        try fx.waitState(.stopped);
        try fx.waitPanel(hasLocals);
    }
};

fn hasLocals(p: *const core.DebugPanel) bool {
    for (p.variables) |v| if (v.kind == .variable and std.mem.eql(u8, v.name, "x")) return true;
    return false;
}

fn hasFrames(p: *const core.DebugPanel) bool {
    return p.frames.len > 0;
}

fn variableNamed(p: *const core.DebugPanel, name: []const u8) ?core.DebugVariableRow {
    for (p.variables) |v| if (std.mem.eql(u8, v.name, name)) return v;
    return null;
}

test "with no session the panel is empty and inactive, and the switch is always allowed but the rest needs a stop" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.fill();
    try testing.expect(!fx.panel.active and !fx.panel.stopped);
    try testing.expectEqual(@as(usize, 0), fx.panel.frames.len + fx.panel.variables.len + fx.panel.watches.len + fx.panel.console.len);
    try testing.expect(fx.rt.available(.{ .debug_inspect = .{ .panel = true } }));
    try testing.expect(!fx.rt.available(.{ .debug_inspect = .{ .select_frame = 0 } }));
    try testing.expect(!fx.rt.available(.{ .debug_inspect = .{ .eval = "x" } }));
    const v = fx.rt.debugPanelVersion();
    try fx.pump();
    try testing.expectEqual(v, fx.rt.debugPanelVersion()); // nothing happened
}

test "the pane off: a stop asks nothing beyond its top frame; switched on while stopped, the inspection starts" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped);
    for (0..30) |_| try fx.pump();
    try fx.fill();
    try testing.expect(fx.panel.active and fx.panel.stopped);
    try testing.expectEqual(@as(usize, 0), fx.panel.frames.len);
    try fx.inspect(.{ .panel = true });
    try fx.waitPanel(hasLocals);
    try testing.expectEqual(@as(usize, 2), fx.panel.frames.len);
}

test "the call stack: innermost first, the first selected; the threads with the stopped one selected" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    try testing.expectEqual(@as(usize, 2), fx.panel.frames.len);
    try testing.expectEqualStrings("main  a.zig:3", fx.panel.frames[0].text);
    try testing.expectEqualStrings("outer  a.zig:2", fx.panel.frames[1].text);
    try testing.expect(fx.panel.frames[0].selected and !fx.panel.frames[1].selected);
    try testing.expect(!fx.panel.frames_truncated);
    try testing.expectEqual(@as(usize, 2), fx.panel.threads.len);
    try testing.expectEqualStrings("main (1)", fx.panel.threads[0].text);
    try testing.expect(fx.panel.threads[0].selected and !fx.panel.threads[1].selected);
}

test "the variables: Locals is open, Registers is closed until toggled, a variable with children can be opened and closed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    const locals = variableNamed(&fx.panel, "Locals").?;
    try testing.expectEqual(core.DebugVariableRow.Kind.scope, locals.kind);
    try testing.expect(locals.expanded and locals.expandable);
    try testing.expectEqual(@as(i64, 11), locals.reference);
    const x = variableNamed(&fx.panel, "x").?;
    try testing.expectEqual(@as(u8, 1), x.depth);
    try testing.expectEqualStrings("5", x.value);
    try testing.expectEqualStrings("i32", x.type_name);
    try testing.expect(!x.expandable);
    const p = variableNamed(&fx.panel, "p").?;
    try testing.expect(p.expandable and !p.expanded);
    try testing.expectEqual(@as(i64, 21), p.reference);
    try testing.expect(variableNamed(&fx.panel, "a") == null);
    const registers = variableNamed(&fx.panel, "Registers").?;
    try testing.expect(registers.expandable and !registers.expanded);
    try testing.expect(variableNamed(&fx.panel, "rax") == null);

    const v = fx.rt.debugPanelVersion();
    try fx.inspect(.{ .toggle_variable = 21 });
    try testing.expect(fx.rt.debugPanelVersion() != v);
    const Wait = struct {
        fn a(pn: *const core.DebugPanel) bool {
            return variableNamed(pn, "b") != null;
        }
    };
    try fx.waitPanel(Wait.a);
    try testing.expectEqual(@as(u8, 2), variableNamed(&fx.panel, "a").?.depth);
    try testing.expect(variableNamed(&fx.panel, "p").?.expanded);
    try fx.inspect(.{ .toggle_variable = 21 });
    try fx.fill();
    try testing.expect(variableNamed(&fx.panel, "a") == null);
    try fx.inspect(.{ .toggle_variable = 21 }); // open again: known, no wait
    try fx.fill();
    try testing.expect(variableNamed(&fx.panel, "a") != null);
    try fx.inspect(.{ .toggle_variable = 12 });
    const Rax = struct {
        fn has(pn: *const core.DebugPanel) bool {
            return variableNamed(pn, "rax") != null;
        }
    };
    try fx.waitPanel(Rax.has);
    try fx.inspect(.{ .toggle_variable = 11 }); // close Locals
    try fx.fill();
    try testing.expect(variableNamed(&fx.panel, "x") == null);
    try testing.expect(!variableNamed(&fx.panel, "Locals").?.expanded);
}

test "a variable the user opened is closed again at the next stop" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    try fx.inspect(.{ .toggle_variable = 21 });
    const Wait = struct {
        fn b(pn: *const core.DebugPanel) bool {
            return variableNamed(pn, "b") != null;
        }
    };
    try fx.waitPanel(Wait.b);
    try fx.rt.run(.debug_continue);
    try fx.waitState(.running);
    try fx.fill();
    try testing.expectEqual(@as(usize, 0), fx.panel.frames.len); // what a stop learned is gone when the program goes on
    try fx.waitState(.stopped);
    try fx.waitPanel(hasLocals);
    try testing.expect(!variableNamed(&fx.panel, "p").?.expanded);
}

test "selecting a frame moves the execution mark and the caret to it and marks it selected; a frame that is not there says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    try testing.expectEqual(@as(?usize, 3), fx.rt.ws.current().executionLine());
    try fx.inspect(.{ .select_frame = 1 });
    var tries: usize = 0;
    while (fx.rt.ws.current().executionLine() != 2) : (tries += 1) {
        if (tries > 800) return error.Timeout;
        try fx.pump();
    }
    try fx.waitPanel(hasLocals); // the scopes of the other frame, asked again
    try testing.expect(!fx.panel.frames[0].selected and fx.panel.frames[1].selected);
    try fx.inspect(.{ .select_frame = 7 });
    fx.snap.version = 0;
    _ = try fx.rt.snapshot(&fx.snap, 8, 0);
    try testing.expect(std.mem.indexOf(u8, fx.snap.debug_message, "frame") != null);
    try testing.expect(fx.panel.frames[1].selected);
}

test "selecting a thread marks it, and the stepping goes on from there" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    try fx.inspect(.{ .select_thread = 2 });
    const Wait = struct {
        fn second(pn: *const core.DebugPanel) bool {
            return pn.threads.len == 2 and pn.threads[1].selected and pn.frames.len > 0;
        }
    };
    try fx.waitPanel(Wait.second);
    try fx.rt.run(.debug_next);
    try fx.waitState(.running);
    try fx.waitState(.stopped);
}

test "watches: added, evaluated at the stop, a refusal is shown as one, removed; blank and repeated ones say why; they survive going on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.inspect(.{ .watch_add = "x + 1" }); // before any session: kept for the stop
    try fx.stoppedAtThree();
    const Evaluated = struct {
        fn has(pn: *const core.DebugPanel) bool {
            return pn.watches.len == 1 and pn.watches[0].value.len > 0;
        }
    };
    try fx.waitPanel(Evaluated.has);
    try testing.expectEqualStrings("val(x + 1)", fx.panel.watches[0].value);
    try testing.expectEqualStrings("i32", fx.panel.watches[0].type_name);
    try fx.inspect(.{ .watch_add = "bad" });
    const Two = struct {
        fn has(pn: *const core.DebugPanel) bool {
            return pn.watches.len == 2 and pn.watches[1].value.len > 0;
        }
    };
    try fx.waitPanel(Two.has);
    try testing.expect(fx.panel.watches[1].failed);
    try testing.expectEqualStrings("cannot evaluate", fx.panel.watches[1].value);
    try fx.inspect(.{ .watch_add = "x + 1" }); // the same one: no second row
    try fx.inspect(.{ .watch_add = "   " });
    try fx.fill();
    try testing.expectEqual(@as(usize, 2), fx.panel.watches.len);
    try fx.rt.run(.debug_continue);
    try fx.waitState(.running);
    try fx.fill();
    try testing.expectEqual(@as(usize, 2), fx.panel.watches.len); // they stay
    try testing.expectEqualStrings("", fx.panel.watches[0].value); // their values do not
    try fx.waitState(.stopped);
    try fx.waitPanel(Evaluated2);
    try fx.inspect(.{ .watch_remove = 0 });
    try fx.fill();
    try testing.expectEqual(@as(usize, 1), fx.panel.watches.len);
    try testing.expectEqualStrings("bad", fx.panel.watches[0].expression);
}

fn Evaluated2(pn: *const core.DebugPanel) bool {
    return pn.watches.len == 2 and pn.watches[0].value.len > 0;
}

test "the debug console keeps what was typed and the answers, and needs a stop" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    try fx.inspect(.{ .eval = "p" });
    const Answered = struct {
        fn has(pn: *const core.DebugPanel) bool {
            return pn.console.len >= 2;
        }
    };
    try fx.waitPanel(Answered.has);
    try testing.expect(fx.panel.console[0].input);
    try testing.expectEqualStrings("p", fx.panel.console[0].text);
    try testing.expect(!fx.panel.console[1].input);
    try testing.expectEqualStrings("val(p)", fx.panel.console[1].text);
    try fx.inspect(.{ .eval = "bad" });
    const Refused = struct {
        fn has(pn: *const core.DebugPanel) bool {
            return pn.console.len >= 4;
        }
    };
    try fx.waitPanel(Refused.has);
    try testing.expectEqualStrings("cannot evaluate", fx.panel.console[3].text);
    try fx.rt.run(.debug_continue);
    try fx.waitState(.running);
    try testing.expect(!fx.rt.available(.{ .debug_inspect = .{ .eval = "p" } }));
    try fx.fill();
    try testing.expectEqual(@as(usize, 4), fx.panel.console.len); // the console is not a stop's
}

test "the version moves when the panel's rows change and stays when nothing happened" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const v0 = fx.rt.debugPanelVersion();
    try fx.stoppedAtThree();
    const v1 = fx.rt.debugPanelVersion();
    try testing.expect(v1 != v0);
    for (0..20) |_| try fx.pump();
    try testing.expectEqual(v1, fx.rt.debugPanelVersion());
    try fx.inspect(.{ .watch_add = "q" });
    try testing.expect(fx.rt.debugPanelVersion() != v1);
}

test "switching the pane off stops the inspection at the next stop, and the end of the session empties the panel" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.stoppedAtThree();
    try fx.inspect(.{ .panel = false });
    try fx.rt.run(.debug_continue);
    try fx.waitState(.running);
    try fx.waitState(.stopped);
    for (0..30) |_| try fx.pump();
    try fx.fill();
    try testing.expectEqual(@as(usize, 0), fx.panel.frames.len);
    try fx.rt.run(.debug_stop);
    try fx.fill();
    try testing.expect(!fx.panel.active);
    try testing.expectEqual(@as(usize, 0), fx.panel.variables.len);
}

test "program input: a line reaches the pipe, is echoed to the output, and the pipe goes with the session" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = ".{ .configurations = .{ .{ .program = \"p\", .input = true } } }" });
    try fx.stoppedAtThree();
    try testing.expect(fx.panel.takes_input);

    const path = try testing.allocator.dupe(u8, fx.rt.dap.input.?.path());
    defer testing.allocator.free(path);
    const reader = try std.Io.Dir.cwd().openFile(testing.io, path, .{});
    defer reader.close(testing.io);
    try fx.inspect(.{ .program_input = "hello there" });
    var buf: [64]u8 = undefined;
    const n = try reader.readStreaming(testing.io, &.{&buf});
    try testing.expectEqualStrings("hello there\n", buf[0..n]);
    try fx.fill();
    try testing.expectEqualStrings("hello there\n", fx.panel.output[fx.panel.output.len - 1]);

    try fx.rt.run(.debug_stop);
    try testing.expect(fx.rt.dap.input == null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, path, .{}));
}

test "program input: refused, with a reason, without a session or without .input" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.inspect(.{ .program_input = "x" });
    try testing.expectEqualStrings("not debugging", fx.rt.dap.message);
    try fx.stoppedAtThree();
    try testing.expect(!fx.panel.takes_input);
    try fx.inspect(.{ .program_input = "x" });
    try testing.expect(std.mem.startsWith(u8, fx.rt.dap.message, "no program input"));
}
