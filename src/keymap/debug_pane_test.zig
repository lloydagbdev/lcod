//! The debug pane's model on hand-made panels (no adapter): what each section lists, the cursor, and the effects of keys. These tests are the specification
//! of `debug_pane.zig`.
const std = @import("std");
const editor = @import("editor");
const dp = @import("debug_pane.zig");

const testing = std.testing;
const Pane = dp.Pane;
const Panel = editor.DebugPanel;

const frames = [_]editor.DebugFrameRow{
    .{ .text = "main  a.zig:3", .selected = true },
    .{ .text = "outer  a.zig:2", .selected = false },
};
const vars = [_]editor.DebugVariableRow{
    .{ .kind = .scope, .depth = 0, .reference = 11, .name = "Locals", .value = "", .type_name = "", .expandable = true, .expanded = true, .loading = false },
    .{ .kind = .variable, .depth = 1, .reference = 0, .name = "x", .value = "5", .type_name = "i32", .expandable = false, .expanded = false, .loading = false },
    .{ .kind = .variable, .depth = 1, .reference = 21, .name = "p", .value = "{...}", .type_name = "Point", .expandable = true, .expanded = true, .loading = false },
    .{ .kind = .variable, .depth = 2, .reference = 0, .name = "a", .value = "1", .type_name = "", .expandable = false, .expanded = false, .loading = false },
    .{ .kind = .variable, .depth = 1, .reference = 22, .name = "q", .value = "{...}", .type_name = "", .expandable = true, .expanded = false, .loading = false },
    .{ .kind = .variable, .depth = 1, .reference = 23, .name = "r", .value = "", .type_name = "", .expandable = true, .expanded = true, .loading = true },
};
const watches = [_]editor.DebugWatchRow{
    .{ .expression = "x + 1", .value = "6", .type_name = "i32", .failed = false },
    .{ .expression = "bad", .value = "cannot evaluate", .type_name = "", .failed = true },
    .{ .expression = "later", .value = "", .type_name = "", .failed = false },
};
const console = [_]editor.DebugConsoleRow{
    .{ .input = true, .text = "x" },
    .{ .input = false, .text = "val(x)" },
};
const breakpoints = [_]editor.DebugBreakpointRow{
    .{ .text = "a.zig:3", .path = "/p/a.zig", .line = 3, .verified = true, .condition = "x > 3" },
    .{ .text = "a.zig:8", .path = "/p/a.zig", .line = 8, .verified = false },
};
const output = [_][]const u8{ "hello\n", "world\n" };

fn panel(stopped: bool) Panel {
    var p = Panel.init(testing.allocator);
    p.active = true;
    p.stopped = stopped;
    if (stopped) {
        p.frames = &frames;
        p.variables = &vars;
    }
    p.watches = &watches;
    p.breakpoints = &breakpoints;
    p.console = &console;
    p.output = &output;
    return p;
}

fn texts(frame: std.mem.Allocator, v: dp.View) ![]const []const u8 {
    const out = try frame.alloc([]const u8, v.lines.len);
    for (v.lines, 0..) |l, i| out[i] = l.text;
    return out;
}

fn expectRows(pane: *Pane, p: *const Panel, rows: usize, want: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), p, rows);
    const got = try texts(arena.allocator(), v);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "sections have labels, in tab order" {
    try testing.expectEqualStrings("Stack", dp.Section.stack.label());
    try testing.expectEqualStrings("Variables", dp.Section.variables.label());
    try testing.expectEqualStrings("Watch", dp.Section.watch.label());
    try testing.expectEqualStrings("Breakpoints", dp.Section.breakpoints.label());
    try testing.expectEqualStrings("Console", dp.Section.console.label());
    try testing.expectEqualStrings("Output", dp.Section.output.label());
}

test "the stack lists the frames; the selected one has its tone; the cursor starts on the first" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(dp.Section.stack, v.current);
    try testing.expectEqual(@as(usize, 2), v.lines.len);
    try testing.expectEqualStrings("main  a.zig:3", v.lines[0].text);
    try testing.expectEqual(dp.Tone.selected, v.lines[0].tone);
    try testing.expect(v.lines[0].cursor);
    try testing.expectEqual(dp.Tone.normal, v.lines[1].tone);
    try testing.expect(!v.lines[1].cursor);
}

test "Enter on a frame selects it" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{};
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .down, 10));
    const e = pane.key(&p, .enter, 10);
    try testing.expectEqual(@as(usize, 1), e.run.select_frame);
}

test "the cursor stops at the first and the last row" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{};
    _ = pane.key(&p, .up, 10);
    try testing.expectEqual(@as(usize, 0), pane.cursor);
    _ = pane.key(&p, .down, 10);
    _ = pane.key(&p, .down, 10);
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(@as(usize, 1), pane.cursor);
    _ = pane.key(&p, .home, 10);
    try testing.expectEqual(@as(usize, 0), pane.cursor);
    _ = pane.key(&p, .end, 10);
    try testing.expectEqual(@as(usize, 1), pane.cursor);
}

test "Tab walks the sections and wraps; a section change puts the cursor at the top" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{};
    _ = pane.key(&p, .down, 10);
    _ = pane.key(&p, .next_section, 10);
    try testing.expectEqual(dp.Section.variables, pane.section);
    try testing.expectEqual(@as(usize, 0), pane.cursor);
    _ = pane.key(&p, .next_section, 10);
    try testing.expectEqual(dp.Section.watch, pane.section);
    _ = pane.key(&p, .next_section, 10);
    try testing.expectEqual(dp.Section.breakpoints, pane.section);
    _ = pane.key(&p, .next_section, 10);
    _ = pane.key(&p, .next_section, 10);
    try testing.expectEqual(dp.Section.output, pane.section);
    _ = pane.key(&p, .next_section, 10);
    try testing.expectEqual(dp.Section.stack, pane.section);
    _ = pane.key(&p, .prev_section, 10);
    try testing.expectEqual(dp.Section.output, pane.section);
}

test "variables: indentation, markers (collapsed, expanded, none), the type, loading" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .variables };
    try expectRows(&pane, &p, 10, &.{
        "- Locals",
        "    x = 5  i32",
        "  - p = {...}  Point",
        "      a = 1",
        "  + q = {...}",
        "  - r  (loading)",
    });
}

test "variables: Enter or Right opens a collapsed row, Enter or Left closes an open one, a leaf does nothing, Left on a closed row does nothing" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .variables };
    // x (a leaf)
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .enter, 10));
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .right, 10));
    // p (open) closes with Left
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(@as(i64, 21), pane.key(&p, .left, 10).run.toggle_variable);
    // q (closed) opens with Right and with Enter
    _ = pane.key(&p, .down, 10);
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(@as(i64, 22), pane.key(&p, .right, 10).run.toggle_variable);
    try testing.expectEqual(@as(i64, 22), pane.key(&p, .enter, 10).run.toggle_variable);
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .left, 10));
    // the scope header toggles like any row
    _ = pane.key(&p, .home, 10);
    try testing.expectEqual(@as(i64, 11), pane.key(&p, .enter, 10).run.toggle_variable);
}

test "watches: the value, the refusal, a watch not evaluated yet; Delete removes the one under the cursor; `a` asks for one" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .watch };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 3), v.lines.len);
    try testing.expectEqualStrings("x + 1 = 6  i32", v.lines[0].text);
    try testing.expectEqual(dp.Tone.normal, v.lines[0].tone);
    try testing.expectEqualStrings("bad = cannot evaluate", v.lines[1].text);
    try testing.expectEqual(dp.Tone.failed, v.lines[1].tone);
    try testing.expectEqualStrings("later", v.lines[2].text);
    try testing.expectEqual(dp.Tone.dim, v.lines[2].tone);
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(@as(usize, 1), pane.key(&p, .delete, 10).run.watch_remove);
    try testing.expectEqual(dp.Effect.ask_watch, pane.key(&p, .add_watch, 10));
    // `a` works from every section
    pane.section = .stack;
    try testing.expectEqual(dp.Effect.ask_watch, pane.key(&p, .add_watch, 10));
}

test "console: typed lines and answers; Enter and `e` ask for an expression" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .console };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 2), v.lines.len);
    try testing.expectEqualStrings("> x", v.lines[0].text);
    try testing.expectEqual(dp.Tone.input, v.lines[0].tone);
    try testing.expectEqualStrings("val(x)", v.lines[1].text);
    try testing.expectEqual(dp.Tone.normal, v.lines[1].tone);
    try testing.expectEqual(dp.Effect.ask_eval, pane.key(&p, .enter, 10));
    try testing.expectEqual(dp.Effect.ask_eval, pane.key(&p, .evaluate, 10));
    pane.section = .stack;
    try testing.expectEqual(dp.Effect.ask_eval, pane.key(&p, .evaluate, 10));
}

test "output: the program's text, split into lines, nothing to do on a key" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .output };
    try expectRows(&pane, &p, 10, &.{ "hello", "world" });
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .enter, 10));
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .delete, 10));
}

test "not stopped: stack and variables say so; watches and the console still show" {
    var p = panel(false);
    defer p.deinit();
    var pane: Pane = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 0), v.lines.len);
    try testing.expectEqualStrings("not stopped", v.note);
    pane.section = .variables;
    v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqualStrings("not stopped", v.note);
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .enter, 10));
    pane.section = .watch;
    v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 3), v.lines.len);
}

test "not debugging: every section has the note, no row, and keys do nothing but move between sections and ask for watches" {
    var p = Panel.init(testing.allocator);
    defer p.deinit();
    var pane: Pane = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (@typeInfo(dp.Section).@"enum".field_names) |name| {
        pane.section = @field(dp.Section, name);
        const v = try pane.view(arena.allocator(), &p, 10);
        try testing.expectEqual(@as(usize, 0), v.lines.len);
        try testing.expect(v.note.len > 0);
        try testing.expectEqual(dp.Effect.none, pane.key(&p, .enter, 10));
    }
    try testing.expectEqualStrings("not debugging", (try pane.view(arena.allocator(), &p, 10)).note);
}

test "an empty section has its own note" {
    var p = panel(true);
    defer p.deinit();
    p.watches = &.{};
    p.console = &.{};
    p.output = &.{};
    var pane: Pane = .{ .section = .watch };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("no watches (a adds one)", (try pane.view(arena.allocator(), &p, 10)).note);
    pane.section = .console;
    try testing.expectEqualStrings("nothing yet (e evaluates)", (try pane.view(arena.allocator(), &p, 10)).note);
    pane.section = .output;
    try testing.expectEqualStrings("no output", (try pane.view(arena.allocator(), &p, 10)).note);
}

test "scroll: the view starts so that the cursor is shown; page keys move by the rows" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .variables };
    // six rows, room for three
    _ = pane.key(&p, .end, 3);
    try testing.expectEqual(@as(usize, 5), pane.cursor);
    try expectRows(&pane, &p, 3, &.{ "      a = 1", "  + q = {...}", "  - r  (loading)" });
    _ = pane.key(&p, .home, 3);
    try expectRows(&pane, &p, 3, &.{ "- Locals", "    x = 5  i32", "  - p = {...}  Point" });
    _ = pane.key(&p, .page_down, 3);
    try testing.expectEqual(@as(usize, 3), pane.cursor);
    _ = pane.key(&p, .page_up, 3);
    try testing.expectEqual(@as(usize, 0), pane.cursor);
}

test "the cursor is clamped when the section shrinks under it" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .watch, .cursor = 2 };
    p.watches = p.watches[0..1];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 1), v.lines.len);
    try testing.expect(v.lines[0].cursor);
    try testing.expectEqual(@as(usize, 0), pane.key(&p, .delete, 10).run.watch_remove);
}

test "breakpoints: a filled mark for a placed one, a hollow one (dim) for one the adapter could not place; Enter goes to it, Delete removes it" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .breakpoints };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 2), v.lines.len);
    try testing.expectEqualStrings("\u{25c6} a.zig:3  if x > 3", v.lines[0].text);
    try testing.expectEqual(dp.Tone.normal, v.lines[0].tone);
    try testing.expectEqualStrings("\u{25cb} a.zig:8", v.lines[1].text);
    try testing.expectEqual(dp.Tone.dim, v.lines[1].tone);
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(@as(usize, 1), pane.key(&p, .enter, 10).run.goto_breakpoint);
    try testing.expectEqual(@as(usize, 1), pane.key(&p, .delete, 10).run.remove_breakpoint);
}

test "breakpoints are the user's list: they show, and the keys work, with no session at all" {
    var p = Panel.init(testing.allocator);
    defer p.deinit();
    p.breakpoints = &breakpoints;
    var pane: Pane = .{ .section = .breakpoints };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try pane.view(arena.allocator(), &p, 10);
    try testing.expectEqual(@as(usize, 2), v.lines.len);
    try testing.expectEqual(@as(usize, 0), pane.key(&p, .enter, 10).run.goto_breakpoint);
    try testing.expectEqual(@as(usize, 0), pane.key(&p, .delete, 10).run.remove_breakpoint);
    // the other sections still say "not debugging"
    pane.section = .watch;
    try testing.expectEqualStrings("not debugging", (try pane.view(arena.allocator(), &p, 10)).note);
}

test "no breakpoints: the note says how to set one" {
    var p = panel(true);
    defer p.deinit();
    p.breakpoints = &.{};
    var pane: Pane = .{ .section = .breakpoints };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("no breakpoints (F9 toggles one)", (try pane.view(arena.allocator(), &p, 10)).note);
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .enter, 10));
}

test "breakpoints: `c` asks for the condition and `l` for the log message of the row under the cursor, only in this section" {
    var p = panel(true);
    defer p.deinit();
    var pane: Pane = .{ .section = .breakpoints };
    try testing.expectEqual(@as(usize, 0), pane.key(&p, .condition, 10).ask_condition);
    _ = pane.key(&p, .down, 10);
    try testing.expectEqual(@as(usize, 1), pane.key(&p, .condition, 10).ask_condition);
    try testing.expectEqual(@as(usize, 1), pane.key(&p, .log_message, 10).ask_log);
    // no breakpoints, or another section: nothing
    pane.section = .watch;
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .condition, 10));
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .log_message, 10));
    pane.section = .breakpoints;
    p.breakpoints = &.{};
    try testing.expectEqual(dp.Effect.none, pane.key(&p, .condition, 10));
}

test "breakpoints: a conditional one shows its condition, a logpoint its message, and the kind of mark" {
    var p = panel(true);
    defer p.deinit();
    const bps = [_]editor.DebugBreakpointRow{
        .{ .text = "a.zig:3", .path = "/p/a.zig", .line = 3, .verified = true, .condition = "x > 3" },
        .{ .text = "a.zig:5", .path = "/p/a.zig", .line = 5, .verified = true, .log_message = "hit {x}" },
        .{ .text = "a.zig:8", .path = "/p/a.zig", .line = 8, .verified = true, .condition = "y", .log_message = "both" },
        .{ .text = "a.zig:9", .path = "/p/a.zig", .line = 9, .verified = false, .condition = "z" },
    };
    p.breakpoints = &bps;
    var pane: Pane = .{ .section = .breakpoints };
    try expectRows(&pane, &p, 10, &.{
        "\u{25c6} a.zig:3  if x > 3",
        "\u{25c7} a.zig:5  log hit {x}",
        "\u{25c7} a.zig:8  if y  log both",
        "\u{25cb} a.zig:9  if z",
    });
}

test "the letters: `c` is the condition and `l` the log message" {
    try testing.expectEqual(@as(?dp.Key, .condition), dp.charKey('c'));
    try testing.expectEqual(@as(?dp.Key, .log_message), dp.charKey('l'));
    try testing.expectEqual(@as(?dp.Key, .add_watch), dp.charKey('a'));
    try testing.expectEqual(@as(?dp.Key, null), dp.charKey('x'));
}

test "output: i and Enter ask for a line of input only when the program takes one, and the view then follows the end" {
    var p: editor.DebugPanel = .init(std.testing.allocator);
    defer p.deinit();
    p.active = true;
    const lines = [_][]const u8{ "a\n", "b\n", "c\n" };
    p.output = &lines;
    var pane: Pane = .{ .section = .output };
    try std.testing.expect(pane.key(&p, .input, 2) == .none);
    try std.testing.expect(pane.key(&p, .enter, 2) == .none);
    p.takes_input = true;
    try std.testing.expect(pane.key(&p, .enter, 2) == .ask_input);
    try std.testing.expect(pane.key(&p, .input, 2) == .ask_input);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const view = try pane.view(arena.allocator(), &p, 2);
    try std.testing.expectEqualStrings("c", view.lines[1].text);
    _ = pane.key(&p, .up, 2);
    try std.testing.expectEqualStrings("b", (try pane.view(arena.allocator(), &p, 2)).lines[0].text);
    try std.testing.expectEqual(dp.Key.input, dp.charKey('i').?);
    p.output = &.{};
    try std.testing.expectEqualStrings("no output (i types a line)", (try pane.view(arena.allocator(), &p, 2)).note);
}
