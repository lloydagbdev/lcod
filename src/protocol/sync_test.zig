//! The sender and the screen together, through the codec: whatever the presenter shows, the host ends up
//! holding the same picture, whether the host asked with what it holds, with nothing, or with a frame it has
//! since lost.
const std = @import("std");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const frame = @import("frame.zig");
const draft = @import("draft.zig");
const codec = @import("codec.zig");
const Sender = @import("sender.zig").Sender;
const Screen = @import("screen.zig").Screen;

const gpa = std.testing.allocator;

/// The text of every row of the screen, as the presenter would have drawn it (class names after each run's
/// text in `[]`).
fn screenRows(s: *const Screen, out: *std.ArrayList(u8)) !void {
    for (0..s.rowCount()) |i| {
        for (0..s.runCount(i)) |j| {
            const r = s.run(i, j);
            try out.print(gpa, "{s}[{s}]", .{ r.text, s.className(r.class) });
            if (r.col) |c| try out.print(gpa, "@{d}", .{c});
        }
        try out.append(gpa, '\n');
    }
}

fn draftRows(f: draft.Frame, out: *std.ArrayList(u8)) !void {
    var count = f.lines.len;
    while (count > 0) : (count -= 1) {
        var blank = true;
        for (f.lines[count - 1]) |r| blank = blank and r.text.len == 0;
        if (!blank) break;
    }
    for (f.lines[0..count]) |row| {
        for (row) |r| {
            try out.print(gpa, "{s}[{s}]", .{ r.text, r.class });
            if (r.col) |c| try out.print(gpa, "@{d}", .{c});
        }
        try out.append(gpa, '\n');
    }
}

/// The three ways a picture reaches a host's screen: MessagePack, decoded into a typed picture; `wire`,
/// decoded into a typed picture; and `wire`, validated and applied in place with no typed picture in between.
/// All three must leave the screen the same.
const Path = enum { msgpack, wire_typed, wire_view };

/// One picture across the seam: encoded, framed, cut, read back by `path`, applied.
fn acrossBy(
    path: Path,
    w: *mp.Writer,
    scratch: *std.heap.FixedBufferAllocator,
    p: frame.Picture,
    screen: *Screen,
) !@import("screen.zig").Applied {
    w.clear();
    const codec_kind: message.Codec = if (path == .msgpack) .msgpack else .wire;
    try codec.encode(codec_kind, w, .{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .picture = .{ .picture = p } } },
    } });
    scratch.reset();
    const f = codec.next(w.bytes()).frame;
    if (path == .wire_view) return screen.applyView(try @import("wire.zig").parseFrame(f.body));
    const got = try codec.decode(codec_kind, f.body, scratch.allocator());
    return screen.apply(got.reply.result.ok.picture.picture);
}

fn across(
    w: *mp.Writer,
    scratch: *std.heap.FixedBufferAllocator,
    p: frame.Picture,
    screen: *Screen,
) !@import("screen.zig").Applied {
    return acrossBy(.msgpack, w, scratch, p, screen);
}

const words = [_][]const u8{
    "const", " ", "x", " = ", "@import", "(", "\"std\"", ");", "pub", "fn", "main", "{", "}", "//", "42",
};
const class_names = [_][]const u8{ "", "keyword", "string", "comment", "dim" };

test "the host holds what the presenter drew after changes, drops and reconnects" {
    try hostHolds(.msgpack);
    try hostHolds(.wire_typed);
    try hostHolds(.wire_view);
}

fn hostHolds(path: Path) !void {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var screen: Screen = .init(gpa);
    defer screen.deinit();
    var w: mp.Writer = .{ .gpa = gpa };
    defer w.deinit();
    var scratch_buf: [256 * 1024]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&scratch_buf);

    var rows: [12][]const draft.Run = undefined;
    var storage: [12][6]draft.Run = undefined;
    for (&rows) |*r| r.* = &.{};

    var have: u64 = 0;
    var whole_count: usize = 0;
    var patch_count: usize = 0;
    for (0..400) |step| {
        // change a few rows (or none), sometimes blank the tail
        const edits = rnd.uintLessThan(usize, 4);
        for (0..edits) |_| {
            const i = rnd.uintLessThan(usize, rows.len);
            const n = rnd.uintLessThan(usize, 6);
            for (0..n) |k| storage[i][k] = .{
                .text = words[rnd.uintLessThan(usize, words.len)],
                .class = class_names[rnd.uintLessThan(usize, class_names.len)],
                .col = if (rnd.uintLessThan(usize, 8) == 0) @intCast(k * 7) else null,
            };
            rows[i] = storage[i][0..n];
        }
        const cursor: ?frame.Cursor = if (rnd.boolean()) .{
            .row = rnd.uintLessThan(u16, 12),
            .offset = rnd.uintLessThan(u32, 40),
        } else null;
        const f: draft.Frame = .{
            .lines = &rows,
            .cursor = cursor,
            .wake = if (step % 7 == 0) 100 else null,
        };

        // sometimes the host lost its frame (reconnect, a dropped patch) and asks with nothing
        if (rnd.uintLessThan(usize, 25) == 0) have = 0;
        scratch.reset();
        const pic = try sender.next(scratch.allocator(), f, have);
        switch (pic) {
            .whole => whole_count += 1,
            .patch => patch_count += 1,
        }
        // the sender's own scratch is the decoder's source; give the decoder its own
        var dec_buf: [256 * 1024]u8 = undefined;
        var dec: std.heap.FixedBufferAllocator = .init(&dec_buf);
        try std.testing.expectEqual(
            @import("screen.zig").Applied.ok,
            try acrossBy(path, &w, &dec, pic, &screen),
        );
        have = screen.seq;

        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        try draftRows(f, &want);
        try screenRows(&screen, &got);
        // a placed run in a draft is shown as a run with its column, so the two renderings agree
        try std.testing.expectEqualStrings(want.items, got.items);
        try std.testing.expectEqual(cursor, screen.cursor);
    }
    try std.testing.expect(whole_count > 5 and patch_count > 300);
}

test "a patch against a frame the host does not hold is stale; asking again is whole" {
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var a: Screen = .init(gpa);
    defer a.deinit();
    var b: Screen = .init(gpa); // a second host that missed the first frame
    defer b.deinit();
    var scratch_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch_buf);

    const row1 = [_]draft.Run{.{ .text = "one", .class = "dim" }};
    const row2 = [_]draft.Run{.{ .text = "two" }};
    const f1: draft.Frame = .{ .lines = &.{&row1} };
    const f2: draft.Frame = .{ .lines = &.{ &row1, &row2 } };

    try std.testing.expectEqual(
        @import("screen.zig").Applied.ok,
        try a.apply(try sender.next(fba.allocator(), f1, 0)),
    );
    fba.reset();
    const p2 = try sender.next(fba.allocator(), f2, a.seq);
    try std.testing.expect(p2 == .patch);
    try std.testing.expectEqual(@import("screen.zig").Applied.ok, try a.apply(p2));
    try std.testing.expectEqual(@import("screen.zig").Applied.stale, try b.apply(p2));
    try std.testing.expectEqual(@as(usize, 0), b.rowCount());
    fba.reset();
    const again = try sender.next(fba.allocator(), f2, 0);
    try std.testing.expect(again == .whole);
    try std.testing.expectEqual(@import("screen.zig").Applied.ok, try b.apply(again));
    try std.testing.expectEqual(sender.seq, b.seq); // asking again is a new picture, so a new seq
    try std.testing.expectEqual(@as(usize, 2), b.rowCount());
}

test "unchanged rows are not sent, and `clean` rows are not even looked at" {
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var scratch_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch_buf);
    var rows: [24][]const draft.Run = undefined;
    const base = [_]draft.Run{.{ .text = "same row", .class = "keyword" }};
    const other = [_]draft.Run{.{ .text = "changed", .class = "string" }};
    for (&rows) |*r| r.* = &base;
    _ = try sender.next(fba.allocator(), .{ .lines = &rows }, 0);
    fba.reset();

    rows[7] = &other;
    const p = try sender.next(fba.allocator(), .{ .lines = &rows }, sender.seq);
    try std.testing.expectEqual(@as(usize, 1), p.patch.rows.len);
    try std.testing.expectEqual(@as(u16, 7), p.patch.rows[0].row);
    try std.testing.expectEqual(@as(usize, 1), p.patch.new_classes.len); // "string" is new
    try std.testing.expect(!sender.last_empty);

    // nothing changed: an empty patch, and the sender says it is empty
    fba.reset();
    const q = try sender.next(fba.allocator(), .{ .lines = &rows }, sender.seq);
    try std.testing.expectEqual(@as(usize, 0), q.patch.rows.len);
    try std.testing.expect(sender.last_empty);

    // a presenter that says rows are clean: row 7 changed again but is promised clean, so it is not sent (a
    // broken promise shows as a stale row, which is the presenter's to avoid)
    rows[7] = &base;
    var clean: [24]bool = @splat(true);
    clean[7] = false;
    fba.reset();
    const r = try sender.next(fba.allocator(), .{ .lines = &rows, .clean = &clean }, sender.seq);
    try std.testing.expectEqual(@as(usize, 1), r.patch.rows.len);
    rows[7] = &other;
    clean[7] = true;
    fba.reset();
    const s = try sender.next(fba.allocator(), .{ .lines = &rows, .clean = &clean }, sender.seq);
    try std.testing.expectEqual(@as(usize, 0), s.patch.rows.len);
}

test "shrinking the picture is a change even when no row changed" {
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var scratch_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch_buf);
    const row = [_]draft.Run{.{ .text = "x" }};
    _ = try sender.next(fba.allocator(), .{ .lines = &.{ &row, &row, &row } }, 0);
    fba.reset();
    const p = try sender.next(fba.allocator(), .{ .lines = &.{&row} }, sender.seq);
    try std.testing.expectEqual(@as(u16, 1), p.patch.count);
    try std.testing.expectEqual(@as(usize, 0), p.patch.rows.len);
    try std.testing.expect(!sender.last_empty);
}

test "a screen applies a placed patch over the row it holds, by column" {
    var screen: Screen = .init(gpa);
    defer screen.deinit();
    const r0 = [_]frame.Run{ .{ .text = "a", .class = 1, .col = 2 }, .{ .text = "b", .class = 1, .col = 9 } };
    _ = try screen.apply(.{ .whole = .{ .seq = 1, .classes = &.{.{ .name = "wall" }}, .lines = &.{&r0} } });
    const move = [_]frame.Run{
        .{ .text = "A", .class = 1, .col = 2 },
        .{ .text = "c", .class = 1, .col = 5 },
    };
    const rows = [_]frame.RowPatch{.{ .row = 0, .runs = &move, .placed = true }};
    _ = try screen.apply(.{ .patch = .{ .seq = 2, .base = 1, .count = 1, .rows = &rows } });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try screenRows(&screen, &out);
    try std.testing.expectEqualStrings("A[wall]@2b[wall]@9c[wall]@5\n", out.items);
}

test "a push is a patch, or nothing and no new seq when nothing changed" {
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var scratch_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch_buf);
    const a = [_]draft.Run{.{ .text = "a" }};
    const b = [_]draft.Run{.{ .text = "b" }};
    var rows = [_][]const draft.Run{&a};
    // never attached
    try std.testing.expect(try sender.nextPush(fba.allocator(), .{ .lines = &rows }) == null);
    _ = try sender.next(fba.allocator(), .{ .lines = &rows }, 0);
    const seq = sender.seq;
    fba.reset();
    try std.testing.expect(try sender.nextPush(fba.allocator(), .{ .lines = &rows }) == null);
    try std.testing.expectEqual(seq, sender.seq); // unchanged: nothing sent, so the host's base still matches
    rows[0] = &b;
    fba.reset();
    const p = (try sender.nextPush(fba.allocator(), .{ .lines = &rows })).?;
    try std.testing.expectEqual(seq, p.patch.base);
    try std.testing.expectEqual(seq + 1, sender.seq);
}

fn rowsOf(a: std.mem.Allocator, n: usize, text: []const u8) ![]const []const draft.Run {
    const lines = try a.alloc([]const draft.Run, n);
    const run = try a.alloc(draft.Run, 1);
    run[0] = .{ .text = text };
    for (lines) |*l| l.* = run;
    return lines;
}

test "requests sent before the last reply was read get patches, not whole frames" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var screen: Screen = .init(gpa);
    defer screen.deinit();

    try std.testing.expectEqual(
        @import("screen.zig").Applied.ok,
        try screen.apply(try sender.next(a, .{ .lines = try rowsOf(a, 24, "a") }, 0)),
    );
    // what the host will say in each of the next three requests: it has read none of the replies
    const have = screen.seq;
    var pictures: [3]frame.Picture = undefined;
    const texts = [_][]const u8{ "b", "c", "d" };
    for (&pictures, texts) |*p, text| {
        p.* = try sender.next(a, .{ .lines = try rowsOf(a, 24, text) }, have);
        try std.testing.expect(p.* == .patch);
    }
    // the host reads them in order, each on top of the one before
    for (pictures) |p| try std.testing.expectEqual(@import("screen.zig").Applied.ok, try screen.apply(p));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try screenRows(&screen, &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "d[]\nd[]\n"));
    // a host that holds nothing, or something from a stream before a reset, is still sent the whole frame
    try std.testing.expect((try sender.next(a, .{ .lines = try rowsOf(a, 2, "e") }, 0)) == .whole);
    const ahead = sender.seq + 5;
    try std.testing.expect((try sender.next(a, .{ .lines = try rowsOf(a, 2, "e") }, ahead)) == .whole);
}

test "a frame of more rows than a u16 numbers is cut, not a crash" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    const first = try sender.next(a, .{ .lines = try rowsOf(a, 70_000, "a") }, 0);
    try std.testing.expectEqual(@import("sender.zig").max_rows, first.whole.lines.len);
    const second = try sender.next(a, .{ .lines = try rowsOf(a, 70_000, "b") }, sender.seq);
    try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), second.patch.count);
    try std.testing.expectEqual(@import("sender.zig").max_rows, second.patch.rows.len);
    try std.testing.expectEqual(
        @as(u16, std.math.maxInt(u16) - 1),
        second.patch.rows[second.patch.rows.len - 1].row,
    );
}

test "a stream with every class number taken sends a new class as plain" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    for (0..@import("sender.zig").max_classes) |i| {
        const name = try std.fmt.allocPrint(gpa, "c{d}", .{i});
        errdefer gpa.free(name);
        try sender.classes.append(gpa, .{ .name = name });
    }
    const row = [_]draft.Run{ .{ .text = "new", .class = "never-seen" }, .{ .text = "old", .class = "c7" } };
    const p = try sender.next(a, .{ .lines = &.{&row} }, 0);
    try std.testing.expectEqual(frame.plain, p.whole.lines[0][0].class);
    try std.testing.expectEqual(@as(frame.Class, 8), p.whole.lines[0][1].class);
    try std.testing.expectEqual(@import("sender.zig").max_classes, sender.classes.items.len);
}

test "a picture that could not be made leaves the sender as it was, so the next one is right" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sender: Sender = .init(gpa);
    defer sender.deinit();
    var screen: Screen = .init(gpa);
    defer screen.deinit();

    const mk = struct {
        fn row(a: std.mem.Allocator, text: []const u8, class: []const u8) ![]const draft.Run {
            const r = try a.alloc(draft.Run, 1);
            r[0] = .{ .text = text, .class = class };
            return r;
        }
    }.row;
    const a = arena.allocator();
    const f0: draft.Frame = .{ .lines = &.{
        try mk(a, "a", ""),
        try mk(a, "b", ""),
        try mk(a, "c", ""),
        try mk(a, "d", ""),
    } };
    const f1: draft.Frame = .{
        .lines = &.{
            try mk(a, "a", ""),
            try mk(a, "B", "dim"),
            try mk(a, "c", ""),
            try mk(a, "D", "keyword"),
        },
        .cursor = .{ .row = 1, .offset = 1 },
    };
    _ = try screen.apply(try sender.next(a, f0, 0));
    const held_seq = sender.seq;

    // every allocation of the attempt fails in turn; whichever way it ends, the host ends up showing `f1`
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = fail_at });
        const p = sender.next(failing.allocator(), f1, screen.seq) catch |e| {
            try std.testing.expectEqual(error.OutOfMemory, e);
            try std.testing.expectEqual(held_seq, sender.seq); // nothing was taken as sent
            continue;
        };
        try std.testing.expect(p == .patch);
        try std.testing.expectEqual(@as(usize, 2), p.patch.rows.len); // both changed rows are still in it
        try std.testing.expectEqual(@import("screen.zig").Applied.ok, try screen.apply(p));
        break;
    }
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    try draftRows(f1, &want);
    try screenRows(&screen, &got);
    try std.testing.expectEqualStrings(want.items, got.items);
}

/// An allocator that counts what is asked of it and passes it on.
const Counting = struct {
    inner: std.mem.Allocator,
    asked: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return self.inner.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return self.inner.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return self.inner.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(m, a, ra);
    }
};

test "once warm, a frame and a patch cross the seam without one request to the heap" {
    var heap: Counting = .{ .inner = gpa };
    const a = heap.allocator();
    var sender: Sender = .init(a);
    defer sender.deinit();
    var screen: Screen = .init(a);
    defer screen.deinit();
    var w: mp.Writer = .{ .gpa = a };
    defer w.deinit();
    var send_buf: [64 * 1024]u8 = undefined;
    var send: std.heap.FixedBufferAllocator = .init(&send_buf);
    var dec_buf: [64 * 1024]u8 = undefined;
    var dec: std.heap.FixedBufferAllocator = .init(&dec_buf);

    var rows: [24][]const draft.Run = undefined;
    var storage: [24][4]draft.Run = undefined;
    for (&rows, 0..) |*r, i| {
        for (&storage[i], 0..) |*run, k| run.* = .{
            .text = words[(i + k) % words.len],
            .class = class_names[(i + k) % class_names.len],
        };
        r.* = &storage[i];
    }
    var have: u64 = 0;
    var cycle: usize = 0;
    var warm_asked: usize = 0;
    while (cycle < 60) : (cycle += 1) {
        if (cycle == 10) warm_asked = heap.asked; // the first cycles size the buffers
        // a different run in one row each time, and the whole frame now and then
        storage[cycle % 24][cycle % 4].text = words[cycle % words.len];
        const f: draft.Frame = .{ .lines = &rows, .cursor = .{ .row = @intCast(cycle % 24), .offset = 1 } };
        send.reset();
        const pic = try sender.next(send.allocator(), f, if (cycle % 15 == 14) 0 else have);
        dec.reset();
        try std.testing.expectEqual(@import("screen.zig").Applied.ok, try across(&w, &dec, pic, &screen));
        have = screen.seq;
    }
    try std.testing.expectEqual(warm_asked, heap.asked);
}

test "a placed row, a dropped row and a stale patch behave the same in place as typed" {
    // two screens, one fed typed and one fed in place, through the same pictures
    var typed: Screen = .init(gpa);
    defer typed.deinit();
    var viewed: Screen = .init(gpa);
    defer viewed.deinit();
    var w: mp.Writer = .{ .gpa = gpa };
    defer w.deinit();
    var buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);

    const base_row = [_]frame.Run{ .{ .text = "#####" }, .{ .text = "o", .col = 2, .class = 1 } };
    const lines = [_]frame.Row{ &base_row, &base_row, &base_row };
    const defs = [_]frame.ClassDef{.{ .name = "dot", .look = .{ .fg = 0xffff00 } }};
    const whole: frame.Picture = .{ .whole = .{
        .seq = 1,
        .classes = &defs,
        .lines = &lines,
        .cursor = .{ .row = 1, .offset = 2 },
    } };
    const moved = [_]frame.Run{
        .{ .text = "o", .col = 3, .class = 1 },
        .{ .text = "o", .col = 2, .class = 1 },
    };
    const gone = [_]frame.Run{.{ .text = "past the count" }};
    // the dropped one first: its text is skipped, not read as the next row's
    const rows = [_]frame.RowPatch{
        .{ .row = 5, .runs = &gone },
        .{ .row = 1, .runs = &moved, .placed = true },
    };
    const patch: frame.Picture = .{ .patch = .{
        .seq = 2,
        .base = 1,
        .count = 3,
        .rows = &rows,
        .cursor = .{ .set = null },
        .wake = .{ .set = 50 },
    } };
    const stale: frame.Picture = .{ .patch = .{ .seq = 9, .base = 7, .count = 3 } };
    for ([_]frame.Picture{ whole, patch, stale }) |p| {
        const a = try acrossBy(.wire_typed, &w, &fba, p, &typed);
        const b = try acrossBy(.wire_view, &w, &fba, p, &viewed);
        try std.testing.expectEqual(a, b);
        var ta: std.ArrayList(u8) = .empty;
        defer ta.deinit(gpa);
        var tb: std.ArrayList(u8) = .empty;
        defer tb.deinit(gpa);
        try screenRows(&typed, &ta);
        try screenRows(&viewed, &tb);
        try std.testing.expectEqualStrings(ta.items, tb.items);
        try std.testing.expectEqual(typed.cursor, viewed.cursor);
        try std.testing.expectEqual(typed.wake, viewed.wake);
        try std.testing.expectEqual(typed.seq, viewed.seq);
    }
    try std.testing.expectEqual(@as(usize, 3), viewed.rowCount()); // the row past the count was dropped
    try std.testing.expectEqual(@as(?u32, 50), viewed.wake);
}
