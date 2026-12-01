//! The editor's debugging against the real `lldb-dap`, to know the fake adapter and the real one agree. Run it with `zig build test-dap`; it is
//! not part of `zig build test` because it needs `lldb-dap` installed and takes seconds. It skips itself when the adapter cannot be started.
//! The program is `tests/debuggee.zig`, built with debug info by the build.
const std = @import("std");
const editor = @import("editor");
const options = @import("options");

const testing = std.testing;

fn pollUntil(rt: *editor.Runtime, snap: *editor.Snapshot, want: editor.DebugState) !void {
    var tries: usize = 0;
    while (tries < 1500) : (tries += 1) { // up to 15 seconds
        try rt.poll();
        _ = try rt.snapshot(snap, 20, 0);
        if (snap.debug_state == want) return;
        if (std.mem.startsWith(u8, snap.debug_message, "debug adapter not found")) return error.SkipZigTest;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    std.debug.print("waited for {s}; the debugger is {s}: {s}\n", .{ @tagName(want), @tagName(snap.debug_state), snap.debug_message });
    return error.Timeout;
}

/// Polls until the program is stopped with the execution mark on a row after `line` (0-based), and returns that row. A step goes to the next
/// line the debug info has code for, which in a Debug build is not always the next line of the source (`return` is attributed to the closing brace).
fn pollUntilStoppedAfter(rt: *editor.Runtime, snap: *editor.Snapshot, line: usize) !usize {
    var tries: usize = 0;
    while (tries < 1500) : (tries += 1) {
        try rt.poll();
        _ = try rt.snapshot(snap, 20, 0);
        if (snap.debug_state == .stopped) {
            for (snap.rows()) |r| {
                if (r.execution and r.line > line) return r.line;
            }
        }
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    std.debug.print("waited for a stop after row {d}; the debugger is {s}: {s}\n", .{ line, @tagName(snap.debug_state), snap.debug_message });
    return error.Timeout;
}

/// Polls until the program is stopped with the execution mark on the row `line` (0-based). A step or a continue passes through running too fast to wait for.
fn pollUntilStoppedAt(rt: *editor.Runtime, snap: *editor.Snapshot, line: usize) !void {
    var tries: usize = 0;
    while (tries < 1500) : (tries += 1) {
        try rt.poll();
        _ = try rt.snapshot(snap, 20, 0);
        if (snap.debug_state == .stopped) {
            for (snap.rows()) |r| {
                if (r.execution and r.line == line) return;
            }
        }
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    std.debug.print("waited for a stop at row {d}; the debugger is {s}: {s}\n", .{ line, @tagName(snap.debug_state), snap.debug_message });
    return error.Timeout;
}

test "lldb-dap: a breakpoint, a stop at its line, a step, a second stop, and the program running to its end" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDir(testing.io, ".lcod", .default_dir);
    // absolute paths: the program is started and the source opened from other directories than the build's
    var program_buf: [std.fs.max_path_bytes]u8 = undefined;
    const program = program_buf[0..try std.Io.Dir.cwd().realPathFile(testing.io, options.debuggee, &program_buf)];
    var source_buf: [std.fs.max_path_bytes]u8 = undefined;
    const source = source_buf[0..try std.Io.Dir.cwd().realPathFile(testing.io, options.debuggee_source, &source_buf)];
    const launch = try std.fmt.allocPrint(gpa, ".{{ .configurations = .{{ .{{ .name = \"debuggee\", .program = \"{s}\" }} }} }}", .{program});
    defer gpa.free(launch);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = launch });

    var rt = try editor.Runtime.init(gpa, testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.dap.enabled = true; // the default command is `lldb-dap`
    rt.lsp.enabled = false;
    _ = try rt.open(source) orelse return error.CannotOpenTheSource;

    // the breakpoint goes on the line of `const sum`
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 20, 0);
    var sum_line: usize = 0;
    for (snap.rows()) |r| {
        if (std.mem.indexOf(u8, r.text, "const sum") != null) sum_line = r.line;
    }
    try testing.expect(sum_line > 0);
    try rt.run(.{ .move = .{ .to_line_cell = .{ .line = sum_line, .cell = 0 } } });
    try rt.run(.debug_breakpoint);
    try rt.run(.debug_start);

    try pollUntil(&rt, &snap, .stopped);
    try testing.expect(std.mem.indexOf(u8, snap.debug_message, "breakpoint") != null);
    var on_line: ?usize = null;
    for (snap.rows()) |r| {
        if (r.execution) on_line = r.line;
    }
    try testing.expectEqual(@as(?usize, sum_line), on_line); // the marked row is the breakpoint's

    try rt.run(.debug_next); // on to the next line with code, still in `add`
    const stepped_to = try pollUntilStoppedAfter(&rt, &snap, sum_line);
    try testing.expect(stepped_to <= sum_line + 3);
    try testing.expect(std.mem.indexOf(u8, snap.debug_message, "step") != null);
    try testing.expect(std.mem.indexOf(u8, snap.debug_message, "add") != null);

    try rt.run(.debug_continue); // the loop comes round again: the same breakpoint
    try pollUntilStoppedAt(&rt, &snap, sum_line);

    // take the breakpoint away while stopped: it reaches the adapter, and the program runs to its end
    try rt.run(.{ .move = .{ .to_line_cell = .{ .line = sum_line, .cell = 0 } } });
    try rt.run(.debug_breakpoint);
    try rt.run(.debug_continue);
    try pollUntil(&rt, &snap, .off);
    try testing.expect(std.mem.indexOf(u8, snap.debug_message, "exited with code 0") != null);
}

fn hasOutput(rt: *editor.Runtime, panel: *editor.DebugPanel, want: []const u8) !bool {
    panel.reset();
    try rt.fillDebugPanel(panel);
    for (panel.output) |piece| if (std.mem.indexOf(u8, piece, want) != null) return true;
    return false;
}

test "lldb-dap: lines typed in the editor reach a running program, and its answers are its output" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDir(testing.io, ".lcod", .default_dir);
    var program_buf: [std.fs.max_path_bytes]u8 = undefined;
    const program = program_buf[0..try std.Io.Dir.cwd().realPathFile(testing.io, options.debuggee, &program_buf)];
    const launch = try std.fmt.allocPrint(gpa, ".{{ .configurations = .{{ .{{ .program = \"{s}\", .args = .{{ \"--read\" }}, .input = true }} }} }}", .{program});
    defer gpa.free(launch);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = launch });

    var rt = try editor.Runtime.init(gpa, testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.dap.enabled = true;
    rt.lsp.enabled = false;
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    var panel = editor.DebugPanel.init(gpa);
    defer panel.deinit();
    try rt.run(.debug_start);
    try pollUntil(&rt, &snap, .running);

    // two lines, each answered before the next: the program stays alive between them
    for ([_][]const u8{ "one", "two" }) |line| {
        try rt.run(.{ .debug_inspect = .{ .program_input = line } });
        var answer_buf: [16]u8 = undefined;
        const answer = try std.fmt.bufPrint(&answer_buf, "got {s}", .{line});
        var tries: usize = 0;
        while (!try hasOutput(&rt, &panel, answer)) : (tries += 1) {
            if (tries > 1500) return error.Timeout;
            try rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
    try rt.run(.{ .debug_inspect = .{ .program_input = "/quit" } });
    try pollUntil(&rt, &snap, .off);
    try testing.expect(std.mem.indexOf(u8, snap.debug_message, "exited with code 0") != null);
}

test "lldb-dap: a Zig program that Io wakes with SIGIO runs on without stopping" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDir(testing.io, ".lcod", .default_dir);
    var program_buf: [std.fs.max_path_bytes]u8 = undefined;
    const program = program_buf[0..try std.Io.Dir.cwd().realPathFile(testing.io, options.debuggee, &program_buf)];
    const launch = try std.fmt.allocPrint(gpa, ".{{ .configurations = .{{ .{{ .language = \"zig\", .program = \"{s}\", .args = .{{ \"--io\" }} }} }} }}", .{program});
    defer gpa.free(launch);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".lcod/launch.zon", .data = launch });

    var rt = try editor.Runtime.init(gpa, testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.dap.enabled = true;
    rt.lsp.enabled = false;
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    try rt.run(.debug_start);
    var tries: usize = 0;
    while (tries < 1500) : (tries += 1) { // the state is never `stopped`: no breakpoint was set
        try rt.poll();
        _ = try rt.snapshot(&snap, 20, 0);
        try testing.expect(snap.debug_state != .stopped);
        if (snap.debug_state == .off and std.mem.indexOf(u8, snap.debug_message, "exited with code 0") != null) return;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.Timeout;
}
