//! Display columns: where a byte of a line lands on the screen, in cells. The view layer is measured in rows and cells of
//! text, not in pixels, so everything that places a caret, a selection, a click or a vertical move goes through here, and
//! the hosts do not measure strings themselves. (The desktop editor is a monospace cell grid, see the roadmap.)
//!
//! What a cell count means: a tab goes to the next multiple of the tab width, a wide character (CJK, most emoji) takes two
//! cells, a combining mark or a zero-width character none, and anything else one. The table is a placeholder: a few
//! hand-written ranges, not the full Unicode data. It is what to replace (with generated tables, or the terminal's own
//! answer) behind `cellWidth`, and nothing else has to change.
//!
//! A byte that is not valid UTF-8 counts as one cell of its own, so a line is always measurable.
const std = @import("std");

/// The cells a character takes, 0 to 2. Not for the tab, which depends on where it is: see `cellOf`.
pub fn cellWidth(cp: u21) u2 {
    if (cp < 0x300) return 1; // the common case, control characters included
    for (zero) |r| if (cp >= r[0] and cp <= r[1]) return 0;
    for (wide) |r| if (cp >= r[0] and cp <= r[1]) return 2;
    return 1;
}

const zero = [_][2]u21{
    .{ 0x0300, 0x036F }, .{ 0x0483, 0x0489 },   .{ 0x0591, 0x05BD }, .{ 0x05BF, 0x05BF }, .{ 0x05C1, 0x05C2 },
    .{ 0x05C4, 0x05C5 }, .{ 0x05C7, 0x05C7 },   .{ 0x0610, 0x061A }, .{ 0x064B, 0x065F }, .{ 0x0670, 0x0670 },
    .{ 0x06D6, 0x06DC }, .{ 0x06DF, 0x06E4 },   .{ 0x06E7, 0x06E8 }, .{ 0x06EA, 0x06ED }, .{ 0x0E31, 0x0E31 },
    .{ 0x0E34, 0x0E3A }, .{ 0x0E47, 0x0E4E },   .{ 0x1AB0, 0x1AFF }, .{ 0x1DC0, 0x1DFF }, .{ 0x200B, 0x200F },
    .{ 0x202A, 0x202E }, .{ 0x2060, 0x2064 },   .{ 0x20D0, 0x20FF }, .{ 0xFE00, 0xFE0F }, .{ 0xFE20, 0xFE2F },
    .{ 0xFEFF, 0xFEFF }, .{ 0xE0100, 0xE01EF },
};

const wide = [_][2]u21{
    .{ 0x1100, 0x115F },   .{ 0x231A, 0x231B },   .{ 0x2329, 0x232A },   .{ 0x23E9, 0x23EC },   .{ 0x23F0, 0x23F0 },
    .{ 0x23F3, 0x23F3 },   .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },
    .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },   .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },   .{ 0x26C4, 0x26C5 },
    .{ 0x26CE, 0x26CE },   .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },   .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },
    .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },   .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },   .{ 0x2728, 0x2728 },
    .{ 0x274C, 0x274C },   .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },   .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },   .{ 0x2B55, 0x2B55 },
    .{ 0x2E80, 0x303E },   .{ 0x3041, 0x33FF },   .{ 0x3400, 0x4DBF },   .{ 0x4E00, 0x9FFF },   .{ 0xA000, 0xA4CF },
    .{ 0xA960, 0xA97F },   .{ 0xAC00, 0xD7A3 },   .{ 0xF900, 0xFAFF },   .{ 0xFE10, 0xFE19 },   .{ 0xFE30, 0xFE6F },
    .{ 0xFF00, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },   .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A }, .{ 0x1F200, 0x1F251 }, .{ 0x1F300, 0x1F64F }, .{ 0x1F680, 0x1F6FF }, .{ 0x1F900, 0x1F9FF },
    .{ 0x1FA70, 0x1FAFF }, .{ 0x20000, 0x2FFFD }, .{ 0x30000, 0x3FFFD },
};

const Char = struct { cp: u21, len: usize, invalid: bool = false };

/// The replacement character, what is drawn for a byte that is not valid UTF-8 and for a control character.
const replacement = "\xef\xbf\xbd";

/// Whether a character is a control that must never reach a terminal: C0 (the tab aside), DEL, and C1.
fn isControl(cp: u21) bool {
    return (cp < 0x20 and cp != '\t') or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F);
}

/// Whether what is drawn for this character is not its own bytes.
fn needsReplacement(c: Char) bool {
    return c.invalid or isControl(c.cp);
}

/// The character starting at `line[i]`; an invalid byte is a character of its own, one byte long.
fn charAt(line: []const u8, i: usize) Char {
    const n = std.unicode.utf8ByteSequenceLength(line[i]) catch return .{ .cp = 0xFFFD, .len = 1, .invalid = true };
    if (i + n > line.len) return .{ .cp = 0xFFFD, .len = 1, .invalid = true };
    const cp = std.unicode.utf8Decode(line[i..][0..n]) catch return .{ .cp = 0xFFFD, .len = 1, .invalid = true };
    return .{ .cp = cp, .len = n };
}

/// The text a host draws for the character starting at `line[i]`: the character's own bytes, U+FFFD for a byte that is not
/// valid UTF-8 or for a control (see `isControl`), and a space for a tab (the host draws tabs as cells of spaces). What a caret
/// shows when it covers one cell of the text. A host that draws a whole line goes through `expandTabs` or `dropCells`.
pub fn shownAt(line: []const u8, i: usize) []const u8 {
    if (i >= line.len) return " ";
    const c = charAt(line, i);
    if (c.cp == '\t') return " ";
    if (needsReplacement(c)) return replacement;
    return line[i .. i + c.len];
}

fn advance(cell: usize, c: Char, tab: usize) usize {
    if (c.cp == '\t') return cell + (tab - cell % tab);
    return cell + cellWidth(c.cp);
}

/// The cell `byte` lands on, in `line`: the cells taken by everything before it.
pub fn cellOf(line: []const u8, byte: usize, tab: usize) usize {
    var cell: usize = 0;
    var i: usize = 0;
    while (i < byte and i < line.len) {
        const c = charAt(line, i);
        cell = advance(cell, c, tab);
        i += c.len;
    }
    return cell;
}

/// The byte offset a caret goes to for `cell`: the start of the character that covers it, or the end of it when the cell is
/// in its right half (so a click on the far side of a wide character or a tab lands after it). A combining mark stays with
/// its base. Past the end of the line, the end of the line.
pub fn offsetAtCell(line: []const u8, cell: usize, tab: usize) usize {
    var at: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const c = charAt(line, i);
        var next = i + c.len;
        const after = advance(at, c, tab);
        // marks that follow belong to this character
        while (next < line.len) {
            const m = charAt(line, next);
            if (m.cp == '\t' or cellWidth(m.cp) != 0) break;
            next += m.len;
        }
        if (cell < after) {
            const w = after - at;
            return if (cell - at < w - w / 2) i else next;
        }
        at = after;
        i = next;
    }
    return line.len;
}

/// Appends `text` to `out` with every tab replaced by the spaces that reach the next tab stop, given that `text` starts at
/// cell `start`. What a host draws, so that its cells and the editor's agree.
pub fn expandTabs(text: []const u8, start: usize, tab: usize, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var cell = start;
    var i: usize = 0;
    var from: usize = 0;
    while (i < text.len) {
        const c = charAt(text, i);
        if (c.cp == '\t') {
            try out.appendSlice(gpa, text[from..i]);
            const n = tab - cell % tab;
            try out.appendNTimes(gpa, ' ', n);
            cell += n;
            from = i + 1;
        } else if (needsReplacement(c)) {
            // an invalid byte or a control is one cell of U+FFFD: what the terminal is safe to show, and what `cellWidth` counts
            try out.appendSlice(gpa, text[from..i]);
            try out.appendSlice(gpa, replacement);
            cell += cellWidth(c.cp);
            from = i + c.len;
        } else {
            cell += cellWidth(c.cp);
        }
        i += c.len;
    }
    try out.appendSlice(gpa, text[from..]);
}

/// Appends to `out` what of `text` shows right of the first `left` cells of the line, given that `text` starts at cell `start`:
/// tabs as spaces (as `expandTabs`), a character that is cut by the edge (a wide one, or a tab) as the spaces of its part that
/// shows, a combining mark only when its base shows. Returns the cell the appended text starts at: `max(start, left)`, so the
/// pieces of a line that follow one another stay contiguous. What a host draws when the view is scrolled sideways.
pub fn dropCells(text: []const u8, start: usize, left: usize, tab: usize, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !usize {
    var at = start;
    var i: usize = 0;
    while (i < text.len) {
        const c = charAt(text, i);
        const after = advance(at, c, tab);
        if (after <= left) { // wholly left of the view
            at = after;
            i += c.len;
            continue;
        }
        if (at >= left) {
            if (c.cp == '\t') {
                try out.appendNTimes(gpa, ' ', after - at);
            } else if (needsReplacement(c)) {
                try out.appendSlice(gpa, replacement);
            } else {
                try out.appendSlice(gpa, text[i .. i + c.len]);
            }
        } else {
            // cut by the edge: the cells of it that show, as spaces
            try out.appendNTimes(gpa, ' ', after - left);
        }
        at = after;
        i += c.len;
    }
    return @max(start, left);
}

test "dropCells keeps what is right of the left edge, one cell at a time" {
    const t = std.testing;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);

    out.clearRetainingCapacity();
    try t.expectEqual(@as(usize, 2), try dropCells("abcdef", 0, 2, 4, t.allocator, &out));
    try t.expectEqualStrings("cdef", out.items);

    out.clearRetainingCapacity(); // the piece starts inside the view: all of it, at its own cell
    try t.expectEqual(@as(usize, 5), try dropCells("xy", 5, 2, 4, t.allocator, &out));
    try t.expectEqualStrings("xy", out.items);

    out.clearRetainingCapacity(); // wholly left of the view: nothing, and it "starts" at the edge
    try t.expectEqual(@as(usize, 5), try dropCells("ab", 0, 5, 4, t.allocator, &out));
    try t.expectEqualStrings("", out.items);

    out.clearRetainingCapacity(); // no scroll: the same as expandTabs
    try t.expectEqual(@as(usize, 1), try dropCells("\tx", 1, 0, 4, t.allocator, &out));
    try t.expectEqualStrings("   x", out.items); // the tab at cell 1 reaches cell 4
}

test "dropCells: a wide character or a tab cut by the edge leaves spaces, a mark goes with its base" {
    const t = std.testing;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);

    // a=0, 日=1..2, b=3: the edge at 2 cuts 日 in two
    try t.expectEqual(@as(usize, 2), try dropCells("a日b", 0, 2, 4, t.allocator, &out));
    try t.expectEqualStrings(" b", out.items);

    out.clearRetainingCapacity(); // the tab covers cells 0..3: two of them show
    try t.expectEqual(@as(usize, 2), try dropCells("\tx", 0, 2, 4, t.allocator, &out));
    try t.expectEqualStrings("  x", out.items);

    out.clearRetainingCapacity(); // e + combining acute at cell 0: both gone; x at cell 1 stays
    try t.expectEqual(@as(usize, 1), try dropCells("e\u{301}x", 0, 1, 4, t.allocator, &out));
    try t.expectEqualStrings("x", out.items);

    out.clearRetainingCapacity(); // the base shows: its mark does too
    try t.expectEqual(@as(usize, 0), try dropCells("e\u{301}x", 0, 0, 4, t.allocator, &out));
    try t.expectEqualStrings("e\u{301}x", out.items);

    out.clearRetainingCapacity(); // bytes that are not UTF-8 are one cell each, drawn as U+FFFD
    try t.expectEqual(@as(usize, 1), try dropCells("\xff\xfe", 0, 1, 4, t.allocator, &out));
    try t.expectEqualStrings("\xef\xbf\xbd", out.items);
}

test "narrow, wide and combining characters" {
    try std.testing.expectEqual(@as(u2, 1), cellWidth('a'));
    try std.testing.expectEqual(@as(u2, 1), cellWidth(0xE9)); // é
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x65E5)); // 日
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x1F600)); // an emoji
    try std.testing.expectEqual(@as(u2, 0), cellWidth(0x0301)); // a combining accent
    try std.testing.expectEqual(@as(u2, 0), cellWidth(0x200D)); // a zero-width joiner
}

test "a tab goes to the next stop, wherever it is" {
    try std.testing.expectEqual(@as(usize, 4), cellOf("\tx", 1, 4));
    try std.testing.expectEqual(@as(usize, 4), cellOf("a\tx", 2, 4)); // a, then up to the stop at 4
    try std.testing.expectEqual(@as(usize, 8), cellOf("abc\t\tx", 5, 4));
    try std.testing.expectEqual(@as(usize, 5), cellOf("ab\tcd", 4, 4)); // after the tab at 4, then c
}

test "wide characters take two cells, combining marks none" {
    const line = "a日e\u{301}b";
    try std.testing.expectEqual(@as(usize, 1), cellOf(line, 1, 4)); // before 日
    try std.testing.expectEqual(@as(usize, 3), cellOf(line, 4, 4)); // after 日
    try std.testing.expectEqual(@as(usize, 4), cellOf(line, line.len - 1, 4)); // e and its accent: one cell
    try std.testing.expectEqual(@as(usize, 5), cellOf(line, line.len, 4));
}

test "a cell maps back to the character that covers it, and to its far side from the right half" {
    const line = "a日b";
    try std.testing.expectEqual(@as(usize, 0), offsetAtCell(line, 0, 4));
    try std.testing.expectEqual(@as(usize, 1), offsetAtCell(line, 1, 4)); // the left half of 日
    try std.testing.expectEqual(@as(usize, 4), offsetAtCell(line, 2, 4)); // its right half: after it
    try std.testing.expectEqual(@as(usize, 4), offsetAtCell(line, 3, 4)); // b
    try std.testing.expectEqual(@as(usize, 5), offsetAtCell(line, 40, 4)); // past the end
    // a tab covers cells 1 to 3: the left half is before it, the right half after
    try std.testing.expectEqual(@as(usize, 1), offsetAtCell("a\tb", 2, 4));
    try std.testing.expectEqual(@as(usize, 2), offsetAtCell("a\tb", 3, 4));
    // a mark stays with its base
    try std.testing.expectEqual(@as(usize, 3), offsetAtCell("e\u{301}x", 1, 4));
}

test "cell and offset agree on every boundary" {
    const line = "a\t日b\u{301}c\td";
    var i: usize = 0;
    while (i <= line.len) : (i += 1) {
        if (i < line.len and line[i] & 0xC0 == 0x80) continue; // not a boundary
        const cell = cellOf(line, i, 4);
        const back = offsetAtCell(line, cell, 4);
        // the cell of the result is the same cell (a mark after the base shares it)
        try std.testing.expectEqual(cell, cellOf(line, back, 4));
    }
}

test "tabs are expanded from where the piece starts" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try expandTabs("\tb\tc", 0, 4, std.testing.allocator, &out);
    try std.testing.expectEqualStrings("    b   c", out.items);
    out.clearRetainingCapacity();
    try expandTabs("\tx", 2, 4, std.testing.allocator, &out); // starts at cell 2: two spaces to the stop at 4
    try std.testing.expectEqualStrings("  x", out.items);
}

test "what is drawn never holds an invalid byte or a control character: each is one U+FFFD, one cell, and the cells agree with cellOf" {
    const t = std.testing;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    const fffd = "\xef\xbf\xbd";

    try expandTabs("a\xffb", 0, 4, t.allocator, &out);
    try t.expectEqualStrings("a" ++ fffd ++ "b", out.items);
    out.clearRetainingCapacity();
    try expandTabs("\xe2\x82", 0, 4, t.allocator, &out); // a cut sequence: a character of its own for each byte
    try t.expectEqualStrings(fffd ++ fffd, out.items);
    out.clearRetainingCapacity();
    try expandTabs("a\x1bb\x00c\x7f\xc2\x85d", 0, 4, t.allocator, &out); // ESC, NUL, DEL and a C1 control (U+0085): never sent to a terminal
    try t.expectEqualStrings("a" ++ fffd ++ "b" ++ fffd ++ "c" ++ fffd ++ fffd ++ "d", out.items);
    out.clearRetainingCapacity();
    try expandTabs("ok \xc3\xa9 \xf0\x9f\x98\x80\t.", 0, 4, t.allocator, &out); // valid text, tabs included: as before
    try t.expectEqualStrings("ok \xc3\xa9 \xf0\x9f\x98\x80 .", out.items); // the tab starts at cell 7: one space to the stop at 8

    out.clearRetainingCapacity();
    try t.expectEqual(@as(usize, 2), try dropCells("ab\xffcd", 0, 2, 4, t.allocator, &out)); // the view starts after "ab"
    try t.expectEqualStrings(fffd ++ "cd", out.items);
    out.clearRetainingCapacity();
    _ = try dropCells("\xff\xfe\x1b", 0, 1, 4, t.allocator, &out); // one cell dropped: the first of three
    try t.expectEqualStrings(fffd ++ fffd, out.items);

    // the cells of the text and of what is drawn are the same
    try t.expectEqual(@as(usize, 3), cellOf("a\xffb", 3, 4));
    try t.expectEqual(@as(usize, 4), cellOf("a\x1b\xffb", 4, 4));
}
