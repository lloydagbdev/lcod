//! What every storage behind the seam must pass, and what the editor must do on any of them. Two suites, each run for
//! each implementation (`Text`, the flat one, and `GapText`, a gap buffer), so a new storage is correct when it joins
//! the list at the bottom and these pass:
//!
//!   - `textSuite(T)`: the contract in `text.zig`, checked against a plain byte array that is trivially right: a long,
//!     deterministic run of random edits (with multi-byte characters, newlines and the empty text), and after each one
//!     every query is compared.
//!   - `bufferSuite(B)`: the editor's behaviour through `run`, on a `BufferOf(T)`: carets, undo, the text tools, columns
//!     and the view, all written against the public interface and nothing in the storage.
const std = @import("std");
const core = @import("root.zig");
const text_mod = @import("text.zig");

const testing = std.testing;

/// Every name the contract lists is there. (Their shapes are checked by using them.)
pub fn checkContract(comptime T: type) void {
    inline for (text_mod.Contract) |name| {
        if (!@hasDecl(T, name)) @compileError(@typeName(T) ++ " does not provide `" ++ name ++ "`");
    }
}

// ---- the storage contract ----

/// The model: a plain array and the obvious way of answering each query.
const Model = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(m: *Model) void {
        m.bytes.deinit(testing.allocator);
    }

    fn lineCount(m: *const Model) usize {
        return std.mem.count(u8, m.bytes.items, "\n") + 1;
    }

    fn lineStart(m: *const Model, n: usize) usize {
        var at: usize = 0;
        var k: usize = 0;
        while (k < n) : (k += 1) at = (std.mem.indexOfScalarPos(u8, m.bytes.items, at, '\n') orelse return m.bytes.items.len) + 1;
        return at;
    }

    fn line(m: *const Model, n: usize) []const u8 {
        const s = m.lineStart(n);
        const e = std.mem.indexOfScalarPos(u8, m.bytes.items, s, '\n') orelse m.bytes.items.len;
        return m.bytes.items[s..e];
    }
};

fn isBoundary(bytes: []const u8, at: usize) bool {
    return at == bytes.len or bytes[at] & 0xC0 != 0x80;
}

fn compare(t: anytype, m: *const Model) !void {
    const want = m.bytes.items;
    try testing.expectEqual(want.len, t.len());
    try text_mod.expectEqual(t, want);
    try testing.expectEqual(m.lineCount(), t.lineCount());
    for (0..m.lineCount()) |n| {
        try testing.expectEqual(m.lineStart(n), t.lineStart(n));
        try testing.expectEqualStrings(m.line(n), t.line(n));
    }
    try testing.expectEqual(want.len, t.lineStart(m.lineCount() + 3)); // past the last line: the end
    var at: usize = 0;
    // every offset on small texts; on big ones a stride (plus the ends), or this is quadratic
    const stride: usize = if (want.len <= 2000) 1 else want.len / 1500 + 1;
    while (at <= want.len) : (at = if (at == want.len) want.len + 1 else @min(want.len, at + stride)) {
        if (at < want.len) try testing.expectEqual(want[at], t.byteAt(at));
        const n = std.mem.count(u8, want[0..at], "\n");
        try testing.expectEqual(n, t.lineOf(at));
        if (!isBoundary(want, at)) continue;
        const ls = m.lineStart(n);
        const cols = std.unicode.utf8CountCodepoints(want[ls..at]) catch unreachable;
        try testing.expectEqual(cols, t.column(at));
        try testing.expectEqual(at, t.offsetAt(n, cols));
        var p = at;
        if (p > 0) {
            p -= 1;
            while (!isBoundary(want, p)) p -= 1;
        }
        try testing.expectEqual(p, t.prev(at));
        var q = at;
        if (q < want.len) {
            q += 1;
            while (!isBoundary(want, q)) q += 1;
        }
        try testing.expectEqual(q, t.next(at));
    }
    // the pieces, joined, are the text, whatever the range
    var s: usize = 0;
    while (s <= want.len) : (s += @max(1, want.len / 5)) {
        const e = @min(want.len, s + 7);
        const copy = try t.copyRange(testing.allocator, s, e);
        defer testing.allocator.free(copy);
        try testing.expectEqualStrings(want[s..e], copy);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(testing.allocator);
        var it = t.chunks(s, e);
        while (it.next()) |part| try joined.appendSlice(testing.allocator, part);
        try testing.expectEqualStrings(want[s..e], joined.items);
    }
}

pub fn textSuite(comptime T: type) !void {
    comptime checkContract(T);
    var t: T = .{ .gpa = testing.allocator };
    defer t.deinit();
    var m: Model = .{};
    defer m.deinit();
    try compare(&t, &m); // empty

    try t.setAll("héllo\nwörld\n\nlast");
    try m.bytes.appendSlice(testing.allocator, "héllo\nwörld\n\nlast");
    try compare(&t, &m);

    // a long deterministic run of edits at random places, so the gap (or whatever the storage keeps) moves around
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    const pieces = [_][]const u8{ "a", "é", "\n", "xyz\n", "日本", "", "line one\nline two", "\n\n" };
    for (0..400) |_| {
        // edit on codepoint boundaries, as the editor does
        var start = rnd.uintAtMost(usize, m.bytes.items.len);
        while (!isBoundary(m.bytes.items, start)) start -= 1;
        var end = @min(m.bytes.items.len, start + rnd.uintAtMost(usize, 5));
        while (!isBoundary(m.bytes.items, end)) end += 1;
        const piece = pieces[rnd.uintLessThan(usize, pieces.len)];
        // `reserve` is the promise that an edit that adds at most this much cannot fail
        if (piece.len > end - start) try t.reserve(piece.len - (end - start));
        try t.replace(start, end, piece);
        try m.bytes.replaceRange(testing.allocator, start, end - start, piece);
        if (rnd.uintLessThan(u8, 8) == 0) try compare(&t, &m);
    }
    try compare(&t, &m);

    // the two special cases of `replace`
    try t.insert(0, "[");
    try m.bytes.insertSlice(testing.allocator, 0, "[");
    t.remove(0, 1);
    m.bytes.replaceRangeAssumeCapacity(0, 1, &.{});
    try compare(&t, &m);

    try t.setAll("");
    m.bytes.clearRetainingCapacity();
    try compare(&t, &m);
    try t.setAll("one\ntwo");
    m.bytes.clearRetainingCapacity();
    try m.bytes.appendSlice(testing.allocator, "one\ntwo");
    try compare(&t, &m);
}

/// Big edits: pieces up to 3000 bytes with many newlines, spans up to 2000, so a chunked storage splits and merges
/// chunks, empties them and crosses their boundaries. Slower than `textSuite`, so it compares every 25 edits.
pub fn textSuiteBig(comptime T: type) !void {
    comptime checkContract(T);
    var t: T = .{ .gpa = testing.allocator };
    defer t.deinit();
    var m: Model = .{};
    defer m.deinit();
    var prng = std.Random.DefaultPrng.init(0xb16);
    const r = prng.random();
    var piece: std.ArrayList(u8) = .empty;
    defer piece.deinit(testing.allocator);

    // start from a text of a few thousand bytes so the first edits already land inside the structure
    try makePiece(&piece, r, 6000);
    try t.setAll(piece.items);
    try m.bytes.appendSlice(testing.allocator, piece.items);
    try compare(&t, &m);

    for (0..300) |i| {
        var start = r.uintAtMost(usize, m.bytes.items.len);
        while (!isBoundary(m.bytes.items, start)) start -= 1;
        var end = @min(m.bytes.items.len, start + r.uintAtMost(usize, if (i % 7 == 0) 2000 else 6));
        while (!isBoundary(m.bytes.items, end)) end += 1;
        // keep the text under ~20 KB so `compare` stays cheap
        const room: usize = if (m.bytes.items.len > 20_000) 0 else 3000;
        try makePiece(&piece, r, if (r.uintLessThan(u8, 3) == 0) 0 else r.uintAtMost(usize, room));
        if (piece.items.len > end - start) try t.reserve(piece.items.len - (end - start));
        try t.replace(start, end, piece.items);
        try m.bytes.replaceRange(testing.allocator, start, end - start, piece.items);
        if (i % 25 == 24) try compare(&t, &m);
    }
    try compare(&t, &m);

    // delete everything in steps, then grow again from empty
    while (m.bytes.items.len > 0) {
        var end = @min(m.bytes.items.len, 1500);
        while (!isBoundary(m.bytes.items, end)) end += 1;
        t.remove(0, end);
        m.bytes.replaceRangeAssumeCapacity(0, end, &.{});
        if (m.bytes.items.len < 2000) try compare(&t, &m);
    }
    try compare(&t, &m);
}

/// Valid UTF-8 of about `len` bytes (it stops after the character that reaches it): short lines, blank lines, indentation, and multi-byte characters.
fn makePiece(out: *std.ArrayList(u8), r: std.Random, len: usize) !void {
    out.clearRetainingCapacity();
    while (out.items.len < len) {
        switch (r.uintLessThan(u8, 12)) {
            0 => try out.append(testing.allocator, '\n'),
            1 => try out.appendSlice(testing.allocator, "日本語"),
            2 => try out.appendSlice(testing.allocator, "é\n"),
            3 => try out.appendSlice(testing.allocator, "    "),
            4 => try out.appendSlice(testing.allocator, "😀"),
            else => try out.append(testing.allocator, 'a' + r.uintLessThan(u8, 26)),
        }
    }
}

// ---- the promises the editor leans on beyond the model check ----

/// `reserve(growth)` is the promise `Buffer.transact` relies on: after it, ANY number of edits applied in descending
/// order whose net growth `sum(max(0, inserted - removed))` is at most `growth` cannot fail, deletes included (a pure
/// delete is `reserve(0)`). The allocator is made to fail every allocation and resize after the reserve, so a storage that
/// allocates inside an edit (a node for a split piece, a chunk, a line record, an index slot) fails here. Many edits are
/// applied (up to 300), because a multi-caret edit is exactly that.
pub fn reserveSuite(comptime T: type) !void {
    comptime checkContract(T);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var t: T = .{ .gpa = failing.allocator() };
    defer t.deinit();
    var m: Model = .{};
    defer m.deinit();
    var prng = std.Random.DefaultPrng.init(0x4e5e12e);
    const r = prng.random();
    var piece: std.ArrayList(u8) = .empty;
    defer piece.deinit(testing.allocator);

    try makePiece(&piece, r, 8000);
    try t.setAll(piece.items);
    try m.bytes.appendSlice(testing.allocator, piece.items);

    const Plan = struct { start: usize, end: usize, text: []const u8 };
    var plan: std.ArrayList(Plan) = .empty;
    defer plan.deinit(testing.allocator);
    const texts = [_][]const u8{ "", "x", "\n", "é", "ab\ncd", "日本", "" };

    for (0..40) |round| {
        // `mode`: 0 mixed, 1 only deletes (reserve(0)), 2 only inserts, 3 many tiny inserts into one place
        const mode = round % 4;
        plan.clearRetainingCapacity();
        const count: usize = 1 + r.uintLessThan(usize, 300);
        var growth: usize = 0;
        var at: usize = 0;
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const room = m.bytes.items.len - at;
            if (room == 0) break;
            const gap = if (mode == 3) 0 else r.uintLessThan(usize, @max(1, @min(room, 2 * m.bytes.items.len / count + 1)));
            var s = at + gap;
            while (s < m.bytes.items.len and !isBoundary(m.bytes.items, s)) s += 1;
            const del: usize = if (mode == 2 or mode == 3) 0 else r.uintLessThan(usize, 6);
            var e = @min(m.bytes.items.len, s + del);
            while (e < m.bytes.items.len and !isBoundary(m.bytes.items, e)) e += 1;
            const text: []const u8 = if (mode == 1) "" else if (mode == 3) "z" else texts[r.uintLessThan(usize, texts.len)];
            try plan.append(testing.allocator, .{ .start = s, .end = e, .text = text });
            growth += text.len -| (e - s);
            at = e;
        }
        try t.reserve(growth);
        // from here no allocation may succeed
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        var i = plan.items.len;
        while (i > 0) {
            i -= 1;
            const p = plan.items[i];
            try t.replace(p.start, p.end, p.text);
            try m.bytes.replaceRange(testing.allocator, p.start, p.end - p.start, p.text);
        }
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try compare(&t, &m);
        // keep the text from shrinking to nothing or growing without bound
        if (m.bytes.items.len < 3000 or m.bytes.items.len > 40_000) {
            try makePiece(&piece, r, 8000);
            try t.reserve(piece.items.len);
            try t.setAll(piece.items);
            m.bytes.clearRetainingCapacity();
            try m.bytes.appendSlice(testing.allocator, piece.items);
        }
    }
}

/// Any bytes in, no panic out. The text here is NOT valid UTF-8 (lone continuation bytes, truncated sequences, NUL, 0xFF),
/// or has CRLF, no final newline, only newlines, or one huge line. Offsets of edits are on `isBoundary` of the bytes (a byte
/// that is not a continuation byte), as the editor passes them. Checked against the plain array: the structure of the text
/// (length, bytes, lines, `lineOf`, chunks, copies) and `prev`/`next`; `column` and `offsetAt` only have to stay in range
/// (what a column is inside invalid bytes is not specified).
pub fn hostileSuite(comptime T: type) !void {
    comptime checkContract(T);
    const texts = [_][]const u8{
        "",
        "\n",
        "\n\n\n\n\n",
        "no final newline",
        "one\r\ntwo\r\nthree\r\n",
        "mixed\r\nends\nand\rlone cr\n",
        "\x80\x80\x80 continuation first \xbf\n",
        "truncated \xe6\x97 and \xf0\x9f\x98 and \xc3\n",
        "nul \x00 inside\n\x00\x00\n",
        "\xff\xfe\xfd all high \xf8\xf9\xfa\n",
        "ok é 日本 😀 ok\n\xc0\xaf overlong\n\xed\xa0\x80 surrogate\n",
    };
    for (texts) |text| {
        var t: T = .{ .gpa = testing.allocator };
        defer t.deinit();
        var m: Model = .{};
        defer m.deinit();
        try t.setAll(text);
        try m.bytes.appendSlice(testing.allocator, text);
        try compareStructure(&t, &m);
        // every byte value once, then edits of random bytes at boundaries
        var prng = std.Random.DefaultPrng.init(text.len +% 11);
        const r = prng.random();
        for (0..120) |_| {
            var start = r.uintAtMost(usize, m.bytes.items.len);
            while (start < m.bytes.items.len and !isBoundary(m.bytes.items, start)) start += 1;
            var end = @min(m.bytes.items.len, start + r.uintAtMost(usize, 4));
            while (end < m.bytes.items.len and !isBoundary(m.bytes.items, end)) end += 1;
            var junk: [9]u8 = undefined;
            const n = r.uintAtMost(usize, junk.len);
            for (junk[0..n]) |*b| b.* = switch (r.uintLessThan(u8, 5)) {
                0 => '\n',
                1 => '\r',
                2 => 0x80 + r.uintLessThan(u8, 0x40), // a lone continuation byte
                3 => 0xc0 + r.uintLessThan(u8, 0x40), // a lead byte with nothing after it
                else => r.int(u8),
            };
            if (n > end - start) try t.reserve(n - (end - start));
            try t.replace(start, end, junk[0..n]);
            try m.bytes.replaceRange(testing.allocator, start, end - start, junk[0..n]);
            // a replace may leave `start` inside a sequence it made; the next pick walks to a boundary again
        }
        try compareStructure(&t, &m);
    }

    // one huge line (a minified file), edited in the middle and at the ends; and a text of only newlines
    {
        var t: T = .{ .gpa = testing.allocator };
        defer t.deinit();
        var m: Model = .{};
        defer m.deinit();
        try m.bytes.appendNTimes(testing.allocator, 'x', 300_000);
        try t.setAll(m.bytes.items);
        try t.replace(150_000, 150_000, "\n");
        try m.bytes.insertSlice(testing.allocator, 150_000, "\n");
        try t.replace(0, 0, "é");
        try m.bytes.insertSlice(testing.allocator, 0, "é");
        try testing.expectEqual(m.bytes.items.len, t.len());
        try testing.expectEqual(@as(usize, 2), t.lineCount());
        try testing.expectEqual(m.lineStart(1), t.lineStart(1));
        try testing.expectEqualStrings(m.line(0), t.line(0));
        try testing.expectEqualStrings(m.line(1), t.line(1));
        try testing.expectEqual(@as(usize, 1), t.lineOf(m.bytes.items.len));
        try testing.expect(t.column(m.bytes.items.len) <= m.bytes.items.len - m.lineStart(1));
        try testing.expectEqual(@as(usize, 0), t.offsetAt(0, 0));
    }
    {
        var t: T = .{ .gpa = testing.allocator };
        defer t.deinit();
        var m: Model = .{};
        defer m.deinit();
        try m.bytes.appendNTimes(testing.allocator, '\n', 5000);
        try t.setAll(m.bytes.items);
        try compareStructure(&t, &m);
        try t.replace(2500, 2500, "x");
        try m.bytes.insertSlice(testing.allocator, 2500, "x");
        t.remove(0, 1000);
        m.bytes.replaceRangeAssumeCapacity(0, 1000, &.{});
        try compareStructure(&t, &m);
    }
}

/// What must hold for any bytes: everything but the meaning of a column inside invalid UTF-8.
fn compareStructure(t: anytype, m: *const Model) !void {
    const want = m.bytes.items;
    try testing.expectEqual(want.len, t.len());
    try text_mod.expectEqual(t, want);
    try testing.expectEqual(m.lineCount(), t.lineCount());
    for (0..m.lineCount()) |n| {
        try testing.expectEqual(m.lineStart(n), t.lineStart(n));
        try testing.expectEqualStrings(m.line(n), t.line(n));
    }
    try testing.expectEqual(want.len, t.lineStart(m.lineCount() + 3));
    const stride: usize = if (want.len <= 2000) 1 else want.len / 1500 + 1;
    var at: usize = 0;
    while (at <= want.len) : (at = if (at == want.len) want.len + 1 else @min(want.len, at + stride)) {
        if (at < want.len) try testing.expectEqual(want[at], t.byteAt(at));
        const n = std.mem.count(u8, want[0..at], "\n");
        try testing.expectEqual(n, t.lineOf(at));
        if (!isBoundary(want, at)) continue;
        // in range, whatever it means: a column never exceeds the bytes before it, and offsetAt stays inside its line
        try testing.expect(t.column(at) <= at - m.lineStart(n));
        const back = t.offsetAt(n, t.column(at));
        try testing.expect(back >= m.lineStart(n) and back <= m.lineStart(n) + m.line(n).len);
        var p = at;
        if (p > 0) {
            p -= 1;
            while (p > 0 and !isBoundary(want, p)) p -= 1; // the text may start with continuation bytes
        }
        try testing.expectEqual(p, t.prev(at));
        var q = at;
        if (q < want.len) {
            q += 1;
            while (q < want.len and !isBoundary(want, q)) q += 1;
        }
        try testing.expectEqual(q, t.next(at));
    }
}

// ---- the editor on any storage ----

fn made(comptime B: type, contents: []const u8) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(contents);
    return ed;
}

fn expectDoc(ed: anytype, want: []const u8) !void {
    try text_mod.expectEqual(ed.text(), want);
}

pub fn bufferSuite(comptime B: type) !void {
    // typing at three carets is one undo step, and redo puts it back
    {
        var ed = try made(B, "a\nb\nc");
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.add_cursor_below);
        try ed.run(.{ .insert = "x" });
        try expectDoc(&ed, "xa\nxb\nxc");
        try ed.run(.undo);
        try expectDoc(&ed, "a\nb\nc");
        try ed.run(.redo);
        try expectDoc(&ed, "xa\nxb\nxc");
        try testing.expect(ed.isDirty());
        ed.markSaved();
        try testing.expect(!ed.isDirty());
    }
    // multi-byte text: columns count codepoints, deletion removes a whole one
    {
        var ed = try made(B, "héllo wörld");
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 3 } });
        try testing.expectEqual(@as(usize, 2), ed.position().col);
        try ed.run(.delete_back);
        try expectDoc(&ed, "hllo wörld");
        try ed.run(.{ .move = .line_end });
        try testing.expectEqual(@as(usize, 10), ed.position().col);
        try testing.expectEqual(@as(usize, 11), ed.position().byte_in_line);
    }
    // the text tools act on the selection, whatever the storage does with it
    {
        var ed = try made(B, "hello big world");
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.{ .change_case = .upper });
        try expectDoc(&ed, "HELLO BIG WORLD");
        try ed.run(.{ .change_case = .title });
        try expectDoc(&ed, "Hello Big World");
    }
    {
        var ed = try made(B, "b\nc\na");
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.{ .sort_lines = .{} });
        try expectDoc(&ed, "a\nb\nc");
        try ed.run(.{ .sort_lines = .{ .descending = true } });
        try expectDoc(&ed, "c\nb\na");
        try ed.run(.undo);
        try expectDoc(&ed, "a\nb\nc");
    }
    {
        var ed = try made(B, "a  \nb\t \nc");
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.trim_trailing);
        try expectDoc(&ed, "a\nb\nc");
        try ed.run(.{ .insert_sequence = .{ .kind = .numbers } });
        try expectDoc(&ed, "1"); // the sequence replaces what is selected
    }
    // up and down keep the column across a short line; the view follows the caret
    {
        var ed = try made(B, "abcdef\nx\nabcdef");
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 4 } });
        try ed.run(.{ .move = .{ .lines = 1 } });
        try testing.expectEqual(@as(usize, 1), ed.position().col);
        try ed.run(.{ .move = .{ .lines = 1 } });
        try testing.expectEqual(@as(usize, 4), ed.position().col);
        ed.setViewSize(2);
        try ed.run(.{ .move = .{ .to = ed.text().len() } });
        try testing.expect(ed.viewport().top >= 1);
    }
    // display cells: a tab and wide characters take the room they take on the screen, and vertical moves keep the cell
    {
        var ed = try made(B, "a\tb\n日本語xyz\nabcdefgh");
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 2 } }); // after a and the tab
        try testing.expectEqual(@as(usize, 2), ed.position().col); // two characters in
        try testing.expectEqual(@as(usize, 4), ed.position().cell); // four cells in
        try ed.run(.{ .move = .{ .lines = 1 } }); // cell 4 of the next line is the start of 語
        try testing.expectEqual(@as(usize, 2), ed.position().col);
        try testing.expectEqual(@as(usize, 4), ed.position().cell);
        try ed.run(.{ .move = .{ .lines = 1 } }); // and cell 4 of the last line
        try testing.expectEqual(@as(usize, 4), ed.position().col);
        try ed.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 2 } } }); // the left half of 本: before it
        try testing.expectEqual(@as(usize, 1), ed.position().col);
        try ed.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 3 } } }); // its right half: after it
        try testing.expectEqual(@as(usize, 2), ed.position().col);
        try ed.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 99 } } }); // past the end
        try testing.expectEqual(@as(usize, 6), ed.position().col);
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.add_cursor_below); // a caret on the next line at the same cell (0), then one more
        try ed.run(.add_cursor_below);
        try testing.expectEqual(@as(usize, 3), ed.selections().len);
    }
    // the clipboard: what a copy takes, what a cut leaves, and how a paste is shared out between carets
    {
        var ed = try made(B, "one two\nthree four\nfive");
        defer ed.deinit();
        try testing.expectEqual(@as(?[]u8, null), try ed.selectedText(testing.allocator)); // nothing selected
        // select "one" and "thr" (two selections: a caret on each line, both extended three characters)
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.add_cursor_below);
        try ed.run(.{ .extend = .right });
        try ed.run(.{ .extend = .right });
        try ed.run(.{ .extend = .right });
        const text = (try ed.selectedText(testing.allocator)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("one\nthr", text);
        // as many lines as carets: one each; the selections are replaced
        try ed.run(.{ .paste = "A\nB" });
        try expectDoc(&ed, "A two\nBee four\nfive");
        try ed.run(.undo); // the whole paste was one step
        try expectDoc(&ed, "one two\nthree four\nfive");
        // any other number of lines: the whole text at every caret, with `\r\n` as `\n`
        try ed.run(.{ .paste = "x\r\ny\r\nz" });
        try expectDoc(&ed, "x\ny\nz two\nx\ny\nzee four\nfive");
    }
    {
        var ed = try made(B, "abc def");
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 4 } });
        try ed.run(.add_cursor_below); // no line below: still one caret
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.{ .extend = .{ .to = 3 } }); // "abc" selected
        try ed.run(.add_cursor_above); // none above either
        try testing.expect(ed.available(.delete_selection));
        try ed.run(.delete_selection);
        try expectDoc(&ed, " def");
        try testing.expect(!ed.available(.delete_selection)); // a caret only: nothing to delete
        try ed.run(.delete_selection);
        try expectDoc(&ed, " def");
        // a trailing newline does not count as a line when sharing a paste out
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.{ .paste = "P" });
        try expectDoc(&ed, "P def");
    }
    {
        var ed = try made(B, "a\nb");
        defer ed.deinit();
        try ed.run(.add_cursor_below); // carets at the start of each line... after the first move
        try ed.run(.{ .move = .line_start });
        try ed.run(.{ .paste = "1\n2\n" }); // two lines and a trailing newline: one line each
        try expectDoc(&ed, "1a\n2b");
    }
    // search: the matches, next and previous around the ends, and the matches following the text as it changes
    {
        var ed = try made(B, "Foo bar foo\nbaz FOO foo");
        defer ed.deinit();
        try testing.expect(!ed.available(.search_next)); // nothing to step through yet
        try ed.run(.{ .search = .{ .query = "foo" } }); // smart case: all four
        const st = ed.searchStatus();
        try testing.expect(st.active);
        try testing.expectEqual(@as(usize, 4), st.count);
        try testing.expectEqual(@as(usize, 1), st.index);
        try testing.expectEqual(@as(usize, 3), ed.position().col); // the first match is selected, the caret at its end
        try ed.run(.search_next);
        try testing.expectEqual(@as(usize, 2), ed.searchStatus().index);
        try testing.expectEqual(@as(usize, 11), ed.position().col);
        try ed.run(.search_next);
        try ed.run(.search_next);
        try ed.run(.search_next); // the fourth was the last: around to the first
        try testing.expectEqual(@as(usize, 1), ed.searchStatus().index);
        try ed.run(.search_previous); // and back around to the last
        try testing.expectEqual(@as(usize, 4), ed.searchStatus().index);
        // a capital makes it exact
        try ed.run(.{ .search = .{ .query = "FOO" } });
        try testing.expectEqual(@as(usize, 1), ed.searchStatus().count);
        // typing more of the query keeps the match the selection is on
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.{ .search = .{ .query = "f" } });
        try ed.run(.{ .search = .{ .query = "fo" } });
        try testing.expectEqual(@as(usize, 1), ed.searchStatus().index);
        // an edit: the matches follow the text
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.{ .insert = "foo " });
        try testing.expectEqual(@as(usize, 5), ed.searchStatus().count);
        try ed.run(.search_clear);
        try testing.expect(!ed.searchStatus().active);
        try testing.expect(!ed.available(.search_clear));
    }
    // replace one at a time, and all at once
    {
        var ed = try made(B, "a cat and a cat");
        defer ed.deinit();
        try ed.run(.{ .search = .{ .query = "cat" } });
        try ed.run(.{ .replace_current = "dog" }); // replaces the first and moves to the second
        try expectDoc(&ed, "a dog and a cat");
        try testing.expectEqual(@as(usize, 1), ed.searchStatus().count);
        try testing.expectEqual(@as(usize, 15), ed.position().col); // the second match is selected
        try ed.run(.{ .replace_current = "" }); // replacing with nothing deletes it
        try expectDoc(&ed, "a dog and a ");
        try ed.run(.undo);
        try expectDoc(&ed, "a dog and a cat");
        try ed.run(.undo);
        try expectDoc(&ed, "a cat and a cat");
    }
    {
        var ed = try made(B, "x.x.x\nx");
        defer ed.deinit();
        try ed.run(.{ .search = .{ .query = "x" } });
        try testing.expectEqual(@as(usize, 4), ed.searchStatus().count);
        try ed.run(.{ .replace_all = "yy" });
        try expectDoc(&ed, "yy.yy.yy\nyy");
        try testing.expectEqual(@as(usize, 0), ed.searchStatus().count); // none left, the search stays
        try testing.expect(ed.searchStatus().active);
        try ed.run(.undo); // all four in one step
        try expectDoc(&ed, "x.x.x\nx");
        try testing.expectEqual(@as(usize, 4), ed.searchStatus().count);
        try ed.run(.{ .search = .{ .query = "x", .whole_word = true } });
        try testing.expectEqual(@as(usize, 4), ed.searchStatus().count); // dots end a word: each x stands alone
        try ed.run(.{ .replace_all = "xx" });
        try ed.run(.{ .search = .{ .query = "x", .whole_word = true } });
        try testing.expectEqual(@as(usize, 0), ed.searchStatus().count); // "xx" is one word that is not "x"
    }
    {
        var ed = try made(B, "ab ab");
        defer ed.deinit();
        try ed.run(.record_start);
        try ed.run(.{ .search = .{ .query = "ab" } });
        try ed.run(.{ .replace_current = "Z" });
        try ed.run(.record_stop);
        try expectDoc(&ed, "Z ab");
        try ed.run(.replay); // a recording holds the query and the text, and runs them again
        try expectDoc(&ed, "Z Z");
    }
    // the change log: what a parser or a language server is told, one note per transaction, with lines and byte columns
    {
        var ed = try made(B, "ab\ncdé\nfg");
        defer ed.deinit();
        const seq0 = ed.changeSeq();
        try testing.expectEqual(@as(usize, 0), ed.changesSince(seq0).?.len);
        try ed.run(.{ .move = .{ .to = 4 } }); // a move is not a change
        try testing.expectEqual(seq0, ed.changeSeq());
        try ed.run(.{ .insert = "\nXY" }); // inside line 1, after "c"... at byte 4, which is after "cd"? it is inside é's line
        const one = ed.changesSince(seq0).?;
        try testing.expectEqual(@as(usize, 1), one.len);
        try testing.expectEqual(@as(usize, 4), one[0].start);
        try testing.expectEqual(@as(usize, 4), one[0].old_end);
        try testing.expectEqual(@as(usize, 7), one[0].new_end);
        try testing.expectEqual(core.Point{ .row = 1, .col = 1 }, one[0].start_pt); // byte columns, not cells
        try testing.expectEqual(core.Point{ .row = 1, .col = 1 }, one[0].old_end_pt);
        try testing.expectEqual(core.Point{ .row = 2, .col = 2 }, one[0].new_end_pt);
        const seq1 = ed.changeSeq();
        try ed.run(.undo); // an undo is a change too, back the other way
        const back = ed.changesSince(seq1).?;
        try testing.expectEqual(@as(usize, 1), back.len);
        try testing.expectEqual(@as(usize, 4), back[0].start);
        try testing.expectEqual(@as(usize, 7), back[0].old_end);
        try testing.expectEqual(@as(usize, 4), back[0].new_end);
        try ed.run(.redo);
        try testing.expectEqual(@as(usize, 3), ed.changesSince(seq0).?.len);
        // several carets: one note from the first start to the last end
        try ed.run(.select_all);
        try ed.run(.{ .insert = "a\nb\nc" });
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.add_cursor_below);
        try ed.run(.add_cursor_below);
        const seq2 = ed.changeSeq();
        try ed.run(.{ .insert = "-" });
        const multi = ed.changesSince(seq2).?;
        try testing.expectEqual(@as(usize, 1), multi.len);
        try testing.expectEqual(@as(usize, 0), multi[0].start);
        try testing.expectEqual(@as(usize, 4), multi[0].old_end); // the last caret's position, in the old text
        try testing.expectEqual(@as(usize, 7), multi[0].new_end);
        // a load starts everyone over
        try ed.load("fresh");
        try testing.expect(ed.changesSince(seq0) == null);
        try testing.expect(ed.changesSince(seq2) == null);
        try testing.expectEqual(@as(usize, 0), ed.changesSince(ed.changeSeq()).?.len);
    }
    // decorations move with the text: shifted after an edit, stretched by one inside them, dropped when replaced away
    {
        var ed = try made(B, "let x = foo(1);");
        defer ed.deinit();
        try ed.setDecorations(.syntax, &.{
            .{ .start = 0, .end = 3, .kind = .syntax, .class = .keyword }, // let
            .{ .start = 8, .end = 11, .kind = .syntax, .class = .function }, // foo
        });
        try ed.setDecorations(.diagnostics, &.{.{ .start = 4, .end = 5, .kind = .diagnostic_warning }}); // x
        var out: std.ArrayList(core.Decoration) = .empty;
        defer out.deinit(testing.allocator);
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.{ .insert = "// " }); // before everything
        try ed.decorationsBetween(testing.allocator, 0, ed.text().len(), &out);
        try testing.expectEqual(@as(usize, 3), out.items.len);
        try testing.expectEqual(@as(usize, 3), out.items[0].start); // let, shifted by three
        try testing.expectEqual(@as(usize, 6), out.items[0].end);
        try ed.run(.{ .move = .{ .to = 13 } }); // inside foo: "// let x = fo|o"
        try ed.run(.{ .insert = "__" });
        out.clearRetainingCapacity();
        try ed.decorationsBetween(testing.allocator, 0, ed.text().len(), &out);
        var foo: ?core.Decoration = null;
        for (out.items) |d| {
            if (d.kind == .syntax and d.class == .function) foo = d;
        }
        try testing.expectEqual(@as(usize, 11), foo.?.start); // 8 + 3
        try testing.expectEqual(@as(usize, 16), foo.?.end); // stretched by the two inserted bytes: foo is now fo__o
        // undo and redo move them too
        try ed.run(.undo);
        try ed.run(.undo);
        out.clearRetainingCapacity();
        try ed.decorationsBetween(testing.allocator, 0, ed.text().len(), &out);
        try testing.expectEqual(@as(usize, 3), out.items.len);
        try testing.expectEqual(@as(usize, 0), out.items[0].start);
        try testing.expectEqual(@as(usize, 3), out.items[0].end);
        try ed.run(.redo);
        out.clearRetainingCapacity();
        try ed.decorationsBetween(testing.allocator, 0, ed.text().len(), &out);
        try testing.expectEqual(@as(usize, 3), out.items[0].start);
        // a range replaced away is dropped
        try ed.run(.select_all);
        try ed.run(.{ .insert = "z" });
        out.clearRetainingCapacity();
        try ed.decorationsBetween(testing.allocator, 0, ed.text().len(), &out);
        try testing.expectEqual(@as(usize, 0), out.items.len);
    }
    // load resets everything; a reload of the same text leaves the buffer clean
    {
        var ed = try made(B, "one");
        defer ed.deinit();
        try ed.run(.{ .insert = "x" });
        try ed.load("fresh\ntext");
        try expectDoc(&ed, "fresh\ntext");
        try testing.expect(!ed.isDirty());
        try ed.run(.undo); // no history survives a load
        try expectDoc(&ed, "fresh\ntext");
    }
    // marks: the selected range and the carets of a line, in bytes from its start
    {
        var ed = try made(B, "abcdef\nabcdef");
        defer ed.deinit();
        try ed.run(.{ .move = .right });
        try ed.run(.{ .extend = .right });
        try ed.run(.{ .extend = .right });
        const m = ed.marks(0);
        try testing.expectEqual(@as(usize, 1), m.selected().len);
        try testing.expectEqual(@as(usize, 1), m.selected()[0].start);
        try testing.expectEqual(@as(usize, 3), m.selected()[0].end);
        try testing.expectEqual(@as(?usize, 3), m.primary);
    }
}

test "the contract is checked for every storage" {
    comptime checkContract(core.Text);
    comptime checkContract(core.GapText);
    comptime checkContract(core.ChunkTreeText);
}

test "text conformance: flat" {
    try textSuite(core.Text);
}

test "text conformance: gap buffer" {
    try textSuite(core.GapText);
}

test "buffer conformance: on the flat storage" {
    try bufferSuite(core.BufferOf(core.Text));
}

test "buffer conformance: on the gap buffer" {
    try bufferSuite(core.BufferOf(core.GapText));
}

test "text conformance: chunk tree" {
    try textSuite(core.ChunkTreeText);
}

test "buffer conformance: on the chunk tree" {
    try bufferSuite(core.BufferOf(core.ChunkTreeText));
}

test "big edits, the reserve promise and hostile bytes: every storage" {
    inline for (.{ core.Text, core.GapText, core.ChunkTreeText }) |T| {
        try textSuiteBig(T);
        try reserveSuite(T);
        try hostileSuite(T);
    }
}
