//! The agent pane's model (`agent_pane.zig`): the thread as wrapped lines above a status row and a prompt row, the prompt, scrolling, and what a key does.
//! These tests are the specification. A panel is built by hand here; nothing runs an agent.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const ap = keymap.agent_pane;

const testing = std.testing;

fn panel(rows: []const editor.AgentRow, running: bool) editor.AgentPanel {
    return .{ .configured = true, .running = running, .rows = rows };
}

fn texts(arena: std.mem.Allocator, v: ap.View) ![]const []const u8 {
    const out = try arena.alloc([]const u8, v.lines.len);
    for (v.lines, out) |l, *o| o.* = l.text;
    return out;
}

test "the footer is the last two rows and the thread area is padded above a short thread" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: ap.Pane = .{};
    p.insert("hello");
    const v = try p.view(arena.allocator(), panel(&.{.{ .kind = .agent, .text = "hi" }}, false), 20, 6);
    try testing.expectEqual(@as(usize, 6), v.lines.len);
    try testing.expectEqualStrings("", v.lines[0].text);
    try testing.expectEqualStrings("hi", v.lines[3].text); // the newest line sits just above the footer
    try testing.expectEqual(ap.Tone.agent, v.lines[3].tone);
    try testing.expectEqual(ap.Tone.status, v.lines[4].tone);
    try testing.expectEqualStrings("> hello", v.lines[5].text);
    try testing.expectEqual(ap.Tone.prompt, v.lines[5].tone);
    try testing.expectEqual(@as(usize, 7), v.caret_col); // after "> hello"
}

test "each kind of row has its prefix and tone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p: ap.Pane = .{};
    const rows = [_]editor.AgentRow{
        .{ .kind = .you, .text = "q" },
        .{ .kind = .thought, .text = "hm" },
        .{ .kind = .tool, .text = "Edit a.txt [failed]" },
        .{ .kind = .agent, .text = "a" },
        .{ .kind = .note, .text = "stopped: end_turn" },
    };
    const v = try p.view(arena.allocator(), panel(&rows, false), 40, 7);
    const t = try texts(arena.allocator(), v);
    try testing.expectEqualStrings("you: q", t[0]);
    try testing.expectEqualStrings("~ hm", t[1]);
    try testing.expectEqualStrings("* Edit a.txt [failed]", t[2]);
    try testing.expectEqualStrings("a", t[3]);
    try testing.expectEqualStrings("- stopped: end_turn", t[4]);
    try testing.expectEqual(ap.Tone.you, v.lines[0].tone);
    try testing.expectEqual(ap.Tone.thought, v.lines[1].tone);
    try testing.expectEqual(ap.Tone.tool, v.lines[2].tone);
    try testing.expectEqual(ap.Tone.note, v.lines[4].tone);
}

test "long text wraps at the last space that fits, a continuation is indented, a long word is cut" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p: ap.Pane = .{};
    const v = try p.view(arena.allocator(), panel(&.{.{ .kind = .agent, .text = "aaa bbb ccc ddd" }}, false), 8, 6);
    const t = try texts(arena.allocator(), v);
    try testing.expectEqualStrings("aaa bbb", t[1]);
    try testing.expectEqualStrings("  ccc", t[2]);
    try testing.expectEqualStrings("  ddd", t[3]);
    const w = try p.view(arena.allocator(), panel(&.{.{ .kind = .agent, .text = "abcdefghijkl" }}, false), 5, 6);
    const u = try texts(arena.allocator(), w);
    try testing.expectEqualStrings("abcde", u[0]);
    try testing.expectEqualStrings("  fgh", u[1]); // a continuation has two columns less
    try testing.expectEqualStrings("  ijk", u[2]);
    try testing.expectEqualStrings("  l", u[3]);
}

test "line breaks in a row are lines of their own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p: ap.Pane = .{};
    const v = try p.view(arena.allocator(), panel(&.{.{ .kind = .agent, .text = "one\ntwo" }}, false), 20, 5);
    const t = try texts(arena.allocator(), v);
    try testing.expectEqualStrings("one", t[1]);
    try testing.expectEqualStrings("two", t[2]);
}

test "the status row says what is going on" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p: ap.Pane = .{};
    const none = try p.view(arena.allocator(), .{ .configured = false }, 40, 4);
    try testing.expect(std.mem.indexOf(u8, none.lines[2].text, "LCOD_ACP") != null);
    const busy = try p.view(arena.allocator(), panel(&.{}, true), 40, 4);
    try testing.expect(std.mem.indexOf(u8, busy.lines[2].text, "working") != null);
    const idle = try p.view(arena.allocator(), panel(&.{}, false), 40, 4);
    try testing.expectEqualStrings("", idle.lines[2].text);
}

test "the prompt takes text, turns line breaks into spaces, and backspace takes a whole character" {
    var p: ap.Pane = .{};
    p.insert("a\nb\tc");
    try testing.expectEqualStrings("a b c", p.prompt());
    p.insert("é");
    try testing.expectEqualStrings("a b cé", p.prompt());
    _ = p.key(.backspace, panel(&.{}, false), 20, 6);
    try testing.expectEqualStrings("a b c", p.prompt());
    _ = p.key(.clear, panel(&.{}, false), 20, 6);
    try testing.expectEqualStrings("", p.prompt());
    _ = p.key(.backspace, panel(&.{}, false), 20, 6); // nothing to take: no harm
}

test "the prompt keeps at most max_prompt_bytes, never splitting a character" {
    var p: ap.Pane = .{};
    var chunk: [2000]u8 = undefined;
    for (0..1000) |i| @memcpy(chunk[i * 2 ..][0..2], "\xc3\xa9");
    for (0..10) |_| p.insert(&chunk);
    try testing.expect(p.prompt().len <= ap.max_prompt_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(p.prompt()));
}

test "a long prompt scrolls sideways so the caret stays in view" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: ap.Pane = .{};
    p.insert("abcdefghijklmnopqrstuvwxyz");
    const v = try p.view(arena.allocator(), panel(&.{}, false), 10, 4);
    const last = v.lines[3].text;
    try testing.expect(std.mem.endsWith(u8, last, "xyz"));
    try testing.expect(v.caret_col < 10);
}

test "enter sends the prompt and empties it; with nothing to send, or while a turn runs, it does nothing" {
    var p: ap.Pane = .{};
    try testing.expectEqual(ap.Effect.none, p.key(.enter, panel(&.{}, false), 20, 6));
    p.insert("do it");
    try testing.expectEqual(ap.Effect.none, p.key(.enter, panel(&.{}, true), 20, 6));
    try testing.expectEqualStrings("do it", p.prompt()); // kept
    switch (p.key(.enter, panel(&.{}, false), 20, 6)) {
        .send => |text| try testing.expectEqualStrings("do it", text),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqualStrings("", p.prompt());
}

test "cancel is an effect only while a turn runs" {
    var p: ap.Pane = .{};
    try testing.expectEqual(ap.Effect.none, p.key(.cancel, panel(&.{}, false), 20, 6));
    try testing.expectEqual(ap.Effect.cancel, p.key(.cancel, panel(&.{}, true), 20, 6));
}

test "paging scrolls the thread up and end follows the newest line again; never above the first line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var rows: [20]editor.AgentRow = undefined;
    for (&rows, 0..) |*r, i| r.* = .{ .kind = .agent, .text = std.fmt.allocPrint(arena.allocator(), "line {d}", .{i}) catch unreachable };
    const pn = panel(&rows, false);
    var p: ap.Pane = .{};
    const newest = try p.view(arena.allocator(), pn, 30, 7); // thread area: 5 rows
    try testing.expectEqualStrings("line 19", newest.lines[4].text);
    _ = p.key(.page_up, pn, 30, 7); // by 4
    const up = try p.view(arena.allocator(), pn, 30, 7);
    try testing.expectEqualStrings("line 15", up.lines[4].text);
    for (0..10) |_| _ = p.key(.page_up, pn, 30, 7);
    const top = try p.view(arena.allocator(), pn, 30, 7);
    try testing.expectEqualStrings("line 0", top.lines[0].text);
    _ = p.key(.page_down, pn, 30, 7);
    _ = p.key(.end, pn, 30, 7);
    const back = try p.view(arena.allocator(), pn, 30, 7);
    try testing.expectEqualStrings("line 19", back.lines[4].text);
}

test "a window too small for the footer gets only what fits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p: ap.Pane = .{};
    const v = try p.view(arena.allocator(), panel(&.{.{ .kind = .agent, .text = "x" }}, false), 10, 1);
    try testing.expect(v.lines.len <= 1);
    const z = try p.view(arena.allocator(), panel(&.{}, false), 0, 0);
    try testing.expectEqual(@as(usize, 0), z.lines.len);
}
