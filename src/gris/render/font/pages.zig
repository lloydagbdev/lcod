//! The page bookkeeping of the glyph atlas, pure so it is tested without a GPU.
//!
//! The atlas is a few fixed-size pages, each packed by `Packer`. A glyph lives
//! on one page, named by (page, generation). When every page is full the
//! least recently used one that was not drawn from this frame is emptied and
//! its generation bumped, which makes every glyph that pointed into it stale at
//! once, with nothing to walk: a cache just compares generations before using a
//! rect. Nothing used by the frame being drawn is ever evicted (its quads may
//! still be waiting in the batch), so a frame needing more than `max_pages`
//! pages of fresh glyphs gets blanks for the overflow, never garbage.
const std = @import("std");
const packer = @import("packer.zig");

/// A packed rectangle in atlas pixels.
pub const Rect = packer.Rect;
/// The hard upper bound on atlas pages.
pub const max_pages_cap = 8;

/// A page nobody drew from for this many frames is given back (page 0 stays).
pub const idle_frames: u32 = 600;

/// Where a glyph was placed: page, generation, rectangle and whether the page is new.
pub const Placement = struct {
    page: u8,
    gen: u32,
    rect: Rect,
    /// The page is new or was emptied: the caller must give it a clean texture.
    fresh: bool,
};

const Page = struct {
    pack: packer.Packer = undefined,
    gen: u32 = 0,
    last_used: u32 = 0,
    allocated: bool = false,
};

/// The atlas page table: opens, recycles and tracks generations.
pub const Pages = struct {
    page_size: u16,
    max_pages: u8,
    pages: [max_pages_cap]Page = @splat(.{}),
    count: u8 = 0,
    /// The page glyphs are being packed into (the most recently opened).
    cur: u8 = 0,
    frame: u32 = 0,
    next_gen: u32 = 1,

    pub fn init(page_size: u16, max_pages: u8) Pages {
        return .{ .page_size = page_size, .max_pages = @min(max_pages, max_pages_cap) };
    }

    /// Starts a frame; returns a bit set of the pages given back (their textures
    /// can be freed).
    pub fn beginFrame(self: *Pages) u8 {
        self.frame += 1;
        var released: u8 = 0;
        if (self.count > 1) {
            for (1..max_pages_cap) |i| {
                const p = &self.pages[i];
                if (p.allocated and self.frame - p.last_used > idle_frames) {
                    p.allocated = false;
                    p.gen = 0; // nothing matches a released page
                    self.count -= 1;
                    released |= @as(u8, 1) << @intCast(i);
                    if (self.cur == i) self.cur = 0;
                }
            }
        }
        return released;
    }

    pub fn valid(self: *const Pages, page: u8, gen: u32) bool {
        return page < max_pages_cap and self.pages[page].allocated and self.pages[page].gen == gen;
    }

    /// Records that this frame draws from the page (so it is not evicted).
    pub fn touch(self: *Pages, page: u8) void {
        self.pages[page].last_used = self.frame;
    }

    fn open(self: *Pages, i: usize) void {
        self.pages[i] = .{
            .pack = packer.Packer.init(self.page_size, self.page_size),
            .gen = self.next_gen,
            .last_used = self.frame,
            .allocated = true,
        };
        self.next_gen +%= 1;
        if (self.next_gen == 0) self.next_gen = 1;
    }

    /// Room for a w x h rectangle (the gutter included), or null when it is bigger
    /// than a page or every page is full and busy this frame.
    pub fn place(self: *Pages, w: u16, h: u16) ?Placement {
        if (w > self.page_size or h > self.page_size) return null;
        // The current page first, then the rest.
        if (self.count > 0) {
            var k: usize = 0;
            while (k < max_pages_cap) : (k += 1) {
                const i = (@as(usize, self.cur) + k) % max_pages_cap;
                const p = &self.pages[i];
                if (!p.allocated) continue;
                if (p.pack.add(w, h)) |r| {
                    p.last_used = self.frame;
                    return .{ .page = @intCast(i), .gen = p.gen, .rect = r, .fresh = false };
                }
            }
        }
        // A new page.
        if (self.count < self.max_pages) {
            for (0..max_pages_cap) |i| {
                if (self.pages[i].allocated) continue;
                self.open(i);
                self.count += 1;
                self.cur = @intCast(i);
                const r = self.pages[i].pack.add(w, h) orelse return null;
                return .{ .page = @intCast(i), .gen = self.pages[i].gen, .rect = r, .fresh = true };
            }
        }
        // Empty the least recently used page, if the frame is not using it.
        var best: ?usize = null;
        for (0..max_pages_cap) |i| {
            const p = &self.pages[i];
            if (!p.allocated or p.last_used >= self.frame) continue;
            if (best == null or p.last_used < self.pages[best.?].last_used) best = i;
        }
        const i = best orelse return null;
        self.open(i);
        self.cur = @intCast(i);
        const r = self.pages[i].pack.add(w, h) orelse return null;
        return .{ .page = @intCast(i), .gen = self.pages[i].gen, .rect = r, .fresh = true };
    }
};

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

test "the first placement opens page 0, fresh once" {
    var p = Pages.init(64, 3);
    const a = p.place(10, 10).?;
    try testing.expectEqual(@as(u8, 0), a.page);
    try testing.expect(a.fresh);
    const b = p.place(10, 10).?;
    try testing.expectEqual(@as(u8, 0), b.page);
    try testing.expect(!b.fresh);
    try testing.expectEqual(a.gen, b.gen);
    try testing.expect(p.valid(a.page, a.gen));
}

test "a full page opens the next, and both stay valid" {
    var p = Pages.init(32, 3);
    const first = p.place(32, 32).?; // fills page 0
    const second = p.place(8, 8).?;
    try testing.expectEqual(@as(u8, 1), second.page);
    try testing.expect(second.fresh);
    try testing.expect(p.valid(first.page, first.gen));
    try testing.expect(p.valid(second.page, second.gen));
    try testing.expect(first.gen != second.gen);
}

test "when all pages are full and busy this frame, the overflow is refused" {
    var p = Pages.init(16, 2);
    _ = p.beginFrame();
    _ = p.place(16, 16).?;
    _ = p.place(16, 16).?;
    try testing.expect(p.place(4, 4) == null); // both pages used this frame: nothing may be evicted
}

test "next frame the least recently used page is emptied and its glyphs go stale" {
    var p = Pages.init(16, 2);
    _ = p.beginFrame(); // frame 1
    const a = p.place(16, 16).?; // page 0
    _ = p.beginFrame(); // frame 2
    const b = p.place(16, 16).?; // page 1
    _ = p.beginFrame(); // frame 3: page 0 is older
    p.touch(b.page);
    const c = p.place(8, 8).?;
    try testing.expectEqual(a.page, c.page); // reused the oldest
    try testing.expect(c.fresh);
    try testing.expect(!p.valid(a.page, a.gen)); // what pointed into it is stale
    try testing.expect(p.valid(c.page, c.gen));
    try testing.expect(p.valid(b.page, b.gen)); // the other page is untouched
}

test "a page the frame has drawn from is not evicted, even if it is the oldest" {
    var p = Pages.init(16, 2);
    _ = p.beginFrame();
    const a = p.place(16, 16).?;
    _ = p.beginFrame();
    const b = p.place(16, 16).?;
    _ = p.beginFrame();
    p.touch(a.page); // drawn this frame: busy
    p.touch(b.page);
    try testing.expect(p.place(4, 4) == null);
}

test "an idle extra page is given back after a long quiet time; page 0 never" {
    var p = Pages.init(16, 3);
    _ = p.beginFrame();
    const a = p.place(16, 16).?;
    const b = p.place(16, 16).?; // page 1
    try testing.expectEqual(@as(u8, 1), b.page);
    var released: u8 = 0;
    var i: u32 = 0;
    while (i < idle_frames + 2) : (i += 1) {
        p.touch(a.page); // page 0 stays in use
        released |= p.beginFrame();
    }
    try testing.expectEqual(@as(u8, 0b10), released);
    try testing.expect(!p.valid(b.page, b.gen));
    try testing.expect(p.valid(a.page, a.gen));
    // and room can be made again
    _ = p.beginFrame();
    try testing.expect(p.place(16, 16) != null);
}

test "too big for a page is refused, and placements stay inside and apart" {
    var p = Pages.init(64, 4);
    try testing.expect(p.place(65, 4) == null);
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    var placed: std.ArrayList(Placement) = .empty;
    defer placed.deinit(testing.allocator);
    for (0..200) |n| {
        if (n % 40 == 0) _ = p.beginFrame();
        const w = r.intRangeAtMost(u16, 2, 30);
        const h = r.intRangeAtMost(u16, 2, 30);
        if (p.place(w, h)) |pl| {
            try testing.expect(pl.rect.x + pl.rect.w <= 64 and pl.rect.y + pl.rect.h <= 64);
            // against every still valid earlier placement on the same page
            for (placed.items) |o| {
                if (o.page != pl.page or !p.valid(o.page, o.gen) or o.gen != pl.gen) continue;
                const apart = pl.rect.x >= o.rect.x + o.rect.w or o.rect.x >= pl.rect.x + pl.rect.w or
                    pl.rect.y >= o.rect.y + o.rect.h or o.rect.y >= pl.rect.y + pl.rect.h;
                try testing.expect(apart);
            }
            try placed.append(testing.allocator, pl);
        }
    }
    try testing.expect(placed.items.len > 20);
}
