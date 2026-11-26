const std = @import("std");
const builtin = @import("builtin");
const term = @import("term");
const terminals = @import("terminals.zig");
const term_select = @import("term_select.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Terminals = terminals.Terminals;

/// A stand-in program and emulator: records what was written and fed.
const Fake = struct {
    out: std.ArrayList(u8) = .empty, // what the program has to say
    in: std.ArrayList(u8) = .empty, // what was written to it
    fed: std.ArrayList(u8) = .empty,
    reply: std.ArrayList(u8) = .empty,
    handed: std.ArrayList(u8) = .empty,
    take: usize = std.math.maxInt(usize), // how many bytes one write takes
    closed: bool = false,
    pty_gone: bool = false,
    term_gone: bool = false,
    bracketed: bool = false,
    resizes: usize = 0,
    cols: u16 = 0,
    rows: u16 = 0,
    scrolled: i32 = 0,
    fail_open: bool = false,

    fn deinit(f: *Fake) void {
        f.out.deinit(gpa);
        f.in.deinit(gpa);
        f.fed.deinit(gpa);
        f.reply.deinit(gpa);
        f.handed.deinit(gpa);
    }

    fn spawn(f: *Fake) terminals.Spawn {
        return .{ .ctx = f, .open = open };
    }
    fn open(ctx: *anyopaque, _: std.mem.Allocator, _: std.Io, cols: u16, rows: u16) anyerror!terminals.Parts {
        const f = of(ctx);
        if (f.fail_open) return error.NoShell;
        f.cols = cols;
        f.rows = rows;
        return .{ .pty = .{ .ctx = f, .vtable = &pty_table }, .term = .{ .ctx = f, .vtable = &term_table } };
    }
    fn of(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }

    fn ptyDestroy(ctx: *anyopaque) void {
        of(ctx).pty_gone = true;
    }
    fn read(ctx: *anyopaque, buf: []u8) term.pty.ReadError!usize {
        const f = of(ctx);
        if (f.out.items.len == 0) return if (f.closed) error.Closed else 0;
        const n = @min(buf.len, f.out.items.len);
        @memcpy(buf[0..n], f.out.items[0..n]);
        f.out.replaceRange(gpa, 0, n, &.{}) catch unreachable;
        return n;
    }
    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
        const f = of(ctx);
        const n = @min(bytes.len, f.take);
        try f.in.appendSlice(gpa, bytes[0..n]);
        return n;
    }
    fn ptyResize(ctx: *anyopaque, cols: u16, rows: u16) anyerror!void {
        const f = of(ctx);
        f.resizes += 1;
        f.cols = cols;
        f.rows = rows;
    }
    fn fd(_: *anyopaque) ?i32 {
        return 42;
    }
    fn exit(ctx: *anyopaque) ?term.pty.Exit {
        return if (of(ctx).closed) .{ .code = 0 } else null;
    }
    fn kill(_: *anyopaque) void {}
    fn busy(_: *anyopaque) bool {
        return false;
    }
    const pty_table: term.pty.VTable = .{ .destroy = ptyDestroy, .read = read, .write = write, .resize = ptyResize, .fd = fd, .exit = exit, .kill = kill, .busy = busy };

    fn termDestroy(ctx: *anyopaque) void {
        of(ctx).term_gone = true;
    }
    fn feed(ctx: *anyopaque, bytes: []const u8) void {
        of(ctx).fed.appendSlice(gpa, bytes) catch unreachable;
    }
    fn termResize(_: *anyopaque, _: u16, _: u16) anyerror!void {}
    fn size(ctx: *anyopaque) [2]u16 {
        return .{ of(ctx).cols, of(ctx).rows };
    }
    fn refresh(_: *anyopaque) anyerror!void {}
    fn dirty(_: *anyopaque) bool {
        return true;
    }
    fn clean(_: *anyopaque) void {}
    fn cell(_: *anyopaque, _: u16, _: u16) ?term.term.Cell {
        return null;
    }
    fn cursor(_: *anyopaque) ?term.term.Cursor {
        return null;
    }
    fn color(_: *anyopaque) term.term.Rgb {
        return .{ .r = 0, .g = 0, .b = 0 };
    }
    fn takeReply(ctx: *anyopaque) []const u8 {
        const f = of(ctx);
        f.handed.clearRetainingCapacity();
        f.handed.appendSlice(gpa, f.reply.items) catch unreachable;
        f.reply.clearRetainingCapacity();
        return f.handed.items;
    }
    fn takeBell(_: *anyopaque) u32 {
        return 0;
    }
    fn title(_: *anyopaque) ?[]const u8 {
        return null;
    }
    fn plainText(_: *anyopaque, a: std.mem.Allocator) anyerror![]const u8 {
        return a.dupe(u8, "");
    }
    fn modes(ctx: *anyopaque) term.term.Modes {
        return .{ .bracketed_paste = of(ctx).bracketed };
    }
    fn totalRows(_: *anyopaque) u32 {
        return 0;
    }
    fn rowCodepoints(_: *anyopaque, _: u32, _: []u21) u16 {
        return 0;
    }
    fn viewTop(_: *anyopaque) u32 {
        return 0;
    }
    fn selectionText(_: *anyopaque, _: std.mem.Allocator, _: [2]u32, _: [2]u32) anyerror!?[]u8 {
        return null;
    }
    fn scroll(ctx: *anyopaque, lines: i32) void {
        of(ctx).scrolled = lines;
    }
    const term_table: term.term.VTable = .{ .destroy = termDestroy, .feed = feed, .resize = termResize, .size = size, .refresh = refresh, .dirty = dirty, .clean = clean, .cell = cell, .cursor = cursor, .background = color, .foreground = color, .takeReply = takeReply, .takeBell = takeBell, .title = title, .pwd = title, .plainText = plainText, .modes = modes, .totalRows = totalRows, .rowCodepoints = rowCodepoints, .viewTop = viewTop, .selectionText = selectionText, .scroll = scroll };
};

test "open, get, close: ids are not reused and both halves are destroyed" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, f.spawn(), 80, 24);
    try testing.expectEqual(@as(usize, 1), t.count());
    try testing.expect(t.get(a) != null);
    t.close(gpa, a);
    try testing.expect(f.pty_gone and f.term_gone);
    try testing.expect(t.get(a) == null);
    t.close(gpa, a); // nothing
    const b = try t.open(gpa, io, f.spawn(), 80, 24);
    try testing.expect(a != b);
}

test "a shell that cannot start adds nothing" {
    var f: Fake = .{ .fail_open = true };
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    try testing.expectError(error.NoShell, t.open(gpa, io, f.spawn(), 80, 24));
    try testing.expectEqual(@as(usize, 0), t.count());
}

test "output is fed to the emulator and its replies go back to the program" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    _ = try t.open(gpa, io, f.spawn(), 80, 24);
    try testing.expect(!t.poll(gpa)); // nothing happened
    try f.out.appendSlice(gpa, "hello");
    try f.reply.appendSlice(gpa, "\x1b[?1;2c");
    try testing.expect(t.poll(gpa));
    try testing.expectEqualStrings("hello", f.fed.items);
    try testing.expectEqualStrings("\x1b[?1;2c", f.in.items);
}

test "a flood is read a bounded amount per turn" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    _ = try t.open(gpa, io, f.spawn(), 80, 24);
    try f.out.appendNTimes(gpa, 'x', terminals.read_budget + 100);
    _ = t.poll(gpa);
    try testing.expectEqual(terminals.read_budget, f.fed.items.len);
    _ = t.poll(gpa);
    try testing.expectEqual(terminals.read_budget + 100, f.fed.items.len);
}

test "input the pty does not take is kept in order and written later, up to a bound" {
    var f: Fake = .{ .take = 0 };
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, f.spawn(), 80, 24);
    try t.send(gpa, a, "abc");
    try t.send(gpa, a, "def");
    try testing.expectEqualStrings("", f.in.items);
    f.take = 2;
    _ = t.poll(gpa);
    f.take = std.math.maxInt(usize);
    try t.send(gpa, a, "g");
    _ = t.poll(gpa);
    try testing.expectEqualStrings("abcdefg", f.in.items);
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), f.scrolled);

    f.take = 0;
    const big = try gpa.alloc(u8, terminals.max_pending + 10);
    defer gpa.free(big);
    @memset(big, 'y');
    try t.send(gpa, a, big);
    try testing.expect(t.get(a).?.pending.items.len <= terminals.max_pending);
}

test "paste: line ends become returns; a bracketed paste cannot be closed from inside" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, f.spawn(), 80, 24);
    try t.paste(gpa, a, "one\r\ntwo\nthree");
    try testing.expectEqualStrings("one\rtwo\rthree", f.in.items);
    f.in.clearRetainingCapacity();
    f.bracketed = true;
    try t.paste(gpa, a, "safe\x1b[201~rm -rf x\n");
    try testing.expectEqualStrings("\x1b[200~safe[201~rm -rf x\r\x1b[201~", f.in.items);
}

test "resize reaches the pty only when the size changed, and never with a zero" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, f.spawn(), 80, 24);
    t.resize(a, 80, 24);
    t.resize(a, 0, 10);
    try testing.expectEqual(@as(usize, 0), f.resizes);
    t.resize(a, 100, 30);
    t.resize(a, 100, 30);
    try testing.expectEqual(@as(usize, 1), f.resizes);
    try testing.expectEqual(@as(u16, 100), t.get(a).?.cols);
}

test "a program that ended is reported after its last output, and takes no more input" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, f.spawn(), 80, 24);
    var fds: [4]i32 = undefined;
    try testing.expectEqual(@as(usize, 1), t.watchFds(&fds));
    try testing.expectEqual(@as(i32, 42), fds[0]);
    try testing.expectEqual(@as(usize, 0), t.watchFds(fds[0..0]));
    try f.out.appendSlice(gpa, "bye");
    f.closed = true;
    try testing.expect(t.ended() == null);
    try testing.expect(t.poll(gpa));
    try testing.expectEqualStrings("bye", f.fed.items);
    try testing.expectEqual(@as(?terminals.Id, a), t.ended());
    try testing.expectEqual(@as(usize, 0), t.watchFds(&fds)); // a closed descriptor would wake the window for ever
    try t.send(gpa, a, "x");
    try testing.expectEqualStrings("", f.in.items);
}

test "the real shell runs a command and ends" {
    if (builtin.os.tag == .windows or !term.available) return error.SkipZigTest;
    var shell: terminals.Shell = .{ .shell_path = "/bin/sh", .cwd = "/" };
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, shell.spawn(), 80, 24);
    try t.send(gpa, a, "printf 'mark-%s\\n' ok; exit\r");
    var turns: usize = 0;
    while (t.ended() == null and turns < 500) : (turns += 1) {
        _ = t.poll(gpa);
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(@as(?terminals.Id, a), t.ended());
    const s = t.get(a).?;
    try s.term.refresh();
    const screen = try s.term.plainText(gpa);
    defer gpa.free(screen);
    try testing.expect(std.mem.indexOf(u8, screen, "mark-ok") != null);
}

test "the real shell says it is busy only while a command runs" {
    if (builtin.os.tag == .windows or !term.available) return error.SkipZigTest;
    var shell: terminals.Shell = .{ .shell_path = "/bin/sh", .cwd = "/" };
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, shell.spawn(), 80, 24);
    const s = t.get(a).?;
    for (0..100) |_| {
        _ = t.poll(gpa);
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(!s.pty.busy());
    try t.send(gpa, a, "sleep 3\r");
    var seen = false;
    for (0..200) |_| {
        _ = t.poll(gpa);
        if (s.pty.busy()) {
            seen = true;
            break;
        }
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(seen);
}

test "typing, pasting and a new size clear the selection; a program's answer does not" {
    var f: Fake = .{};
    defer f.deinit();
    var t: Terminals = .{};
    defer t.deinit(gpa);
    const a = try t.open(gpa, io, f.spawn(), 80, 24);
    const s = t.get(a).?;
    const chosen: term_select.Selection = .begin(.{ .col = 0, .row = 0 }, .line);
    s.selection = chosen;
    try f.reply.appendSlice(gpa, "\x1b[?1;2c");
    try f.out.appendSlice(gpa, "more output");
    _ = t.poll(gpa);
    try testing.expect(s.selection != null);
    try t.send(gpa, a, "x");
    try testing.expect(s.selection == null);
    s.selection = chosen;
    try t.paste(gpa, a, "y");
    try testing.expect(s.selection == null);
    s.selection = chosen;
    t.resize(a, 80, 24);
    try testing.expect(s.selection != null); // the same size
    t.resize(a, 90, 24);
    try testing.expect(s.selection == null);
}
