//! A per-font memo of what text measuring asks again and again: a codepoint's
//! glyph index and advance. Measuring a line (`measureText`, `fitBytes`,
//! `wrapLine`, the painter's loops) would call the font library for every
//! character each time; with the memo each codepoint is looked up once per font.
//! Pure, so it is tested without a font.
const std = @import("std");

/// A cached codepoint result: glyph index, advance and fallback slot.
pub const Entry = struct {
    /// 0: the font has no glyph for the codepoint.
    glyph: u16,
    advance: f32,
    /// Which font of the chain owns the glyph: 0 the font itself, n its
    /// n-th fallback.
    slot: u8 = 0,
};

/// A per-font memo of codepoint lookups used by text measuring.
pub const Memo = struct {
    /// ASCII has a table (no hashing); `have` marks the filled slots.
    ascii: [128]Entry = undefined,
    have: [128]bool = @splat(false),
    map: std.AutoHashMapUnmanaged(u21, Entry) = .empty,

    pub fn deinit(self: *Memo, alloc: std.mem.Allocator) void {
        self.map.deinit(alloc);
    }

    /// Forgets everything (a fallback was added: "missing" may now be found).
    pub fn reset(self: *Memo) void {
        self.map.clearRetainingCapacity();
        self.have = @splat(false);
    }

    /// The entry for `cp`; `lookup(ctx, cp)` runs only the first time.
    pub fn get(
        self: *Memo,
        alloc: std.mem.Allocator,
        cp: u21,
        ctx: anytype,
        comptime lookup: fn (@TypeOf(ctx), u21) Entry,
    ) Entry {
        if (cp < 128) {
            if (!self.have[cp]) {
                self.ascii[cp] = lookup(ctx, cp);
                self.have[cp] = true;
            }
            return self.ascii[cp];
        }
        if (self.map.get(cp)) |e| return e;
        const e = lookup(ctx, cp);
        // Out of memory only means it is looked up again next time.
        self.map.put(alloc, cp, e) catch {};
        return e;
    }
};

test "each codepoint is looked up once" {
    const Ctx = struct {
        calls: u32 = 0,
        fn look(self: *@This(), cp: u21) Entry {
            self.calls += 1;
            return .{ .glyph = @intCast(cp % 1000), .advance = @floatFromInt(cp % 7) };
        }
    };
    var ctx = Ctx{};
    var m = Memo{};
    defer m.deinit(std.testing.allocator);
    for (0..3) |_| {
        _ = m.get(std.testing.allocator, 'a', &ctx, Ctx.look);
        _ = m.get(std.testing.allocator, 'b', &ctx, Ctx.look);
        _ = m.get(std.testing.allocator, 0x4e2d, &ctx, Ctx.look); // beyond ASCII: the map
    }
    try std.testing.expectEqual(@as(u32, 3), ctx.calls);
    const e = m.get(std.testing.allocator, 0x4e2d, &ctx, Ctx.look);
    try std.testing.expectEqual(@as(u16, 0x4e2d % 1000), e.glyph);
    try std.testing.expectEqual(@as(u32, 3), ctx.calls);
}

test "a missing glyph (index 0) is remembered too" {
    const Ctx = struct {
        calls: u32 = 0,
        fn look(self: *@This(), cp: u21) Entry {
            _ = cp;
            self.calls += 1;
            return .{ .glyph = 0, .advance = 0 };
        }
    };
    var ctx = Ctx{};
    var m = Memo{};
    defer m.deinit(std.testing.allocator);
    _ = m.get(std.testing.allocator, 0x1F600, &ctx, Ctx.look);
    _ = m.get(std.testing.allocator, 0x1F600, &ctx, Ctx.look);
    try std.testing.expectEqual(@as(u32, 1), ctx.calls);
}

test "reset forgets entries" {
    const Ctx = struct {
        calls: u32 = 0,
        fn look(self: *@This(), cp: u21) Entry {
            self.calls += 1;
            return .{ .glyph = @intCast(cp), .advance = 1 };
        }
    };
    var ctx = Ctx{};
    var m = Memo{};
    defer m.deinit(std.testing.allocator);
    _ = m.get(std.testing.allocator, 'a', &ctx, Ctx.look);
    _ = m.get(std.testing.allocator, 0x4e2d, &ctx, Ctx.look);
    m.reset();
    _ = m.get(std.testing.allocator, 'a', &ctx, Ctx.look);
    _ = m.get(std.testing.allocator, 0x4e2d, &ctx, Ctx.look);
    try std.testing.expectEqual(@as(u32, 4), ctx.calls);
}
