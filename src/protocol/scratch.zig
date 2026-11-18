//! The memory a decoder builds a message in: an arena with a ceiling, reset per message.
//!
//! A decoded message allocates its arrays (lines, runs, classes) from the allocator it is given, and what the
//! bytes say decides how much that is: a frame of 16 MiB of empty arrays is a quarter of a gigabyte of rows
//! and runs. A host or a tool that decodes what a peer sent gives the decoder a `Scratch`, and a message that
//! wants more than `limit` is `OutOfMemory` (a message that could not be read) instead of the process's
//! memory. The arena grows as a message needs, and `reset` keeps a little for the next one, so a steady
//! stream of ordinary frames allocates nothing once warm.
//!
//! A `Scratch` must not move while an allocator taken from it is in use.
const std = @import("std");

/// A bounded arena a decoder builds one message in: `reset` after each message, and do not let it move while
/// an allocator taken from it is in use.
pub const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    /// The most a message may hold at once, in bytes.
    limit: usize,
    used: usize = 0,

    /// Room for any frame a peer is allowed to send that is not hostile: a full grid of single-character
    /// runs, many times over.
    pub const default_limit: usize = 64 * 1024 * 1024;
    /// What `reset` keeps for the next message.
    const kept: usize = 1024 * 1024;

    /// A scratch whose messages may use at most `limit` bytes, drawn from `gpa` as they need them.
    pub fn init(gpa: std.mem.Allocator, limit: usize) Scratch {
        return .{ .arena = .init(gpa), .limit = limit };
    }

    /// Frees the arena and everything allocated from it.
    pub fn deinit(self: *Scratch) void {
        self.arena.deinit();
    }

    /// Ends the message: everything allocated from `allocator()` is gone.
    pub fn reset(self: *Scratch) void {
        _ = self.arena.reset(.{ .retain_with_limit = kept });
        self.used = 0;
    }

    /// An allocator that draws from the arena and fails with out of memory past `limit`; its allocations last
    /// until `reset` or `deinit`, and it must not outlive this scratch or move with it.
    pub fn allocator(self: *Scratch) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = std.mem.Allocator.noFree,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Scratch = @ptrCast(@alignCast(ctx));
        if (len > self.limit - self.used) return null;
        const p = self.arena.allocator().rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used += len;
        return p;
    }
};

test "a message may use up to the limit, and no more" {
    var s: Scratch = .init(std.testing.allocator, 1000);
    defer s.deinit();
    const a = s.allocator();
    const x = try a.alloc(u8, 600);
    try std.testing.expectEqual(@as(usize, 600), x.len);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 401));
    _ = try a.alloc(u8, 400);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 1));
}

test "reset gives the whole limit back" {
    var s: Scratch = .init(std.testing.allocator, 1000);
    defer s.deinit();
    for (0..5) |_| {
        _ = try s.allocator().alloc(u64, 100);
        try std.testing.expectError(error.OutOfMemory, s.allocator().alloc(u64, 100));
        s.reset();
    }
}
