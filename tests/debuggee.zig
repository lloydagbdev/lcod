//! The program `zig build test-dap` debugs: small, with a function to step into and a loop to hit a breakpoint more than once. Keep the line of
//! `const sum` where `tests/dap_real.zig` finds it (it searches for the text, not a number).
const std = @import("std");

fn add(a: i32, b: i32) i32 {
    const sum = a + b;
    return sum;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "--read")) return echo(init.io);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--io")) return interrupted(init.io);
    var total: i32 = 0;
    for (0..3) |i| {
        total = add(total, @intCast(i));
    }
    std.debug.print("total {d}\n", .{total});
}

/// Answers each line of its input until `/quit`.
fn echo(io: std.Io) !void {
    var buffer: [256]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &buffer);
    while (try in.interface.takeDelimiter('\n')) |line| {
        if (std.mem.eql(u8, line, "/quit")) break;
        std.debug.print("got {s}\n", .{line});
    }
}

fn nap(io: std.Io) void {
    io.sleep(.fromSeconds(30), .awake) catch {};
}

/// Cancels a task that is blocked in a system call. `std.Io` wakes it with SIGIO, which lldb stops on unless it is told to pass it.
fn interrupted(io: std.Io) !void {
    var task = try io.concurrent(nap, .{io});
    io.sleep(.fromMilliseconds(200), .awake) catch {};
    task.cancel(io);
    std.debug.print("done\n", .{});
}
