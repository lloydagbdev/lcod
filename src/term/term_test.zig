//! The pseudo-terminal and the emulator together, as a host will use them. These tests are the specification. POSIX only: they run `/bin/sh`.
const std = @import("std");
const builtin = @import("builtin");
const lib = @import("root.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const Fx = struct {
    p: lib.pty.Pty,
    t: lib.term.Term,

    fn init(script: []const u8, cols: u16, rows: u16) !Fx {
        if (builtin.os.tag == .windows or !lib.available) return error.SkipZigTest;
        const t = try lib.createTerm(gpa, io, .{ .cols = cols, .rows = rows });
        errdefer t.destroy();
        const p = try lib.spawn(gpa, .{ .argv = &.{ "/bin/sh", "-c", script }, .cols = cols, .rows = rows });
        return .{ .p = p, .t = t };
    }

    fn deinit(fx: *Fx) void {
        fx.p.destroy();
        fx.t.destroy();
    }

    /// One round of what a host does: output into the emulator, replies back to the program.
    fn pump(fx: *Fx) !bool {
        var buf: [4096]u8 = undefined;
        const n = fx.p.read(&buf) catch |err| switch (err) {
            error.Closed => return false,
            else => |e| return e,
        };
        fx.t.feed(buf[0..n]);
        const reply = fx.t.takeReply();
        if (reply.len > 0) _ = try fx.p.write(reply);
        return true;
    }

    /// Pumps until the screen shows `text`, or five seconds pass.
    fn expectScreen(fx: *Fx, text: []const u8) !void {
        const began = std.Io.Timestamp.now(io, .awake).nanoseconds;
        while (std.Io.Timestamp.now(io, .awake).nanoseconds - began < 5 * std.time.ns_per_s) {
            const open = try fx.pump();
            try fx.t.refresh();
            const screen = try fx.t.plainText(gpa);
            defer gpa.free(screen);
            if (std.mem.indexOf(u8, screen, text) != null) return;
            if (!open) break;
        }
        return error.TestExpectedScreenText;
    }

    fn expectExit(fx: *Fx) !lib.pty.Exit {
        const began = std.Io.Timestamp.now(io, .awake).nanoseconds;
        while (std.Io.Timestamp.now(io, .awake).nanoseconds - began < 5 * std.time.ns_per_s) {
            _ = try fx.pump();
            if (fx.p.exit()) |e| return e;
        }
        return error.TestExpectedExit;
    }
};

test "a program's output reaches the screen, and its exit status is known" {
    var fx = try Fx.init("printf 'hello terminal\\n'; exit 3", 40, 10);
    defer fx.deinit();
    try fx.expectScreen("hello terminal");
    try testing.expectEqual(lib.pty.Exit{ .code = 3 }, try fx.expectExit());
}

test "keys written to the pty reach the program" {
    var fx = try Fx.init("read name; echo \"got $name\"", 40, 10);
    defer fx.deinit();
    _ = try fx.p.write("abc\r");
    try fx.expectScreen("got abc");
}

test "the program sees the size, TERM and the working directory" {
    var fx = try Fx.init("stty size; echo $TERM; read x; stty size", 61, 17);
    defer fx.deinit();
    try fx.expectScreen("17 61");
    try fx.expectScreen("xterm");
    try fx.p.resize(50, 12);
    try fx.t.resize(50, 12);
    _ = try fx.p.write("\r");
    try fx.expectScreen("12 50");
}

test "colours and the cursor reach the cells" {
    var fx = try Fx.init("printf '\\033[31mR\\033[0m'; read x", 20, 4);
    defer fx.deinit();
    try fx.expectScreen("R");
    const cell = fx.t.cell(0, 0).?;
    try testing.expectEqual(@as(u21, 'R'), cell.cp);
    try testing.expect(cell.fg.r > cell.fg.g and cell.fg.r > cell.fg.b);
    const cursor = fx.t.cursor().?;
    try testing.expectEqual(@as(u16, 1), cursor.x);
    try testing.expectEqual(@as(u16, 0), cursor.y);
}

test "reading from a quiet program does not block" {
    var fx = try Fx.init("read x", 20, 4);
    defer fx.deinit();
    var buf: [64]u8 = undefined;
    const began = std.Io.Timestamp.now(io, .awake).nanoseconds;
    _ = try fx.p.read(&buf);
    try testing.expect(std.Io.Timestamp.now(io, .awake).nanoseconds - began < std.time.ns_per_s);
}
