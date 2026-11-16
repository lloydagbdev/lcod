//! The program `zig build test-dap` debugs: small, with a function to step into and a loop to hit a breakpoint more than once. Keep the line of
//! `const sum` where `tests/dap_real.zig` finds it (it searches for the text, not a number).
const std = @import("std");

fn add(a: i32, b: i32) i32 {
    const sum = a + b;
    return sum;
}

pub fn main() void {
    var total: i32 = 0;
    for (0..3) |i| {
        total = add(total, @intCast(i));
    }
    std.debug.print("total {d}\n", .{total});
}
