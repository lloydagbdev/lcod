//! How many cells a glyph takes. A picture's columns are cells, so a tool and the host must count them the same way
//! or a row will not line up between them. The rule is small and fixed, and every implementation follows it:
//!
//! - **0 cells**: C0 and C1 controls, combining marks (U+0300..036F and the other combining blocks), zero-width
//!   spaces and joiners (U+200B..200F, U+2060..2064), variation selectors (U+FE00..FE0F, U+E0100..E01EF).
//! - **2 cells**: East Asian Wide and Fullwidth (Hangul Jamo, CJK, kana, Hangul syllables, fullwidth forms) and
//!   emoji presented as pictures (U+1F300..1F64F, U+1F680..1F6FF, U+1F900..1F9FF and the listed singles).
//! - **1 cell**: everything else.
//!
//! A glyph is one code point: a sequence of code points (a flag, a family) is counted code point by code point.
//! The ranges below are the rule; `PROTOCOL.md` states it for implementers in other languages.
const std = @import("std");

const Range = struct { lo: u21, hi: u21 };

const zero_ranges = [_]Range{
    .{ .lo = 0x0000, .hi = 0x001f }, .{ .lo = 0x007f, .hi = 0x009f }, .{ .lo = 0x0300, .hi = 0x036f },
    .{ .lo = 0x0483, .hi = 0x0489 }, .{ .lo = 0x0591, .hi = 0x05bd }, .{ .lo = 0x0610, .hi = 0x061a },
    .{ .lo = 0x064b, .hi = 0x065f }, .{ .lo = 0x1ab0, .hi = 0x1aff }, .{ .lo = 0x1dc0, .hi = 0x1dff },
    .{ .lo = 0x200b, .hi = 0x200f }, .{ .lo = 0x2060, .hi = 0x2064 }, .{ .lo = 0x20d0, .hi = 0x20ff },
    .{ .lo = 0xfe00, .hi = 0xfe0f }, .{ .lo = 0xfe20, .hi = 0xfe2f }, .{ .lo = 0xe0100, .hi = 0xe01ef },
};

const wide_ranges = [_]Range{
    .{ .lo = 0x1100, .hi = 0x115f },   .{ .lo = 0x231a, .hi = 0x231b },   .{ .lo = 0x23e9, .hi = 0x23ec },
    .{ .lo = 0x23f0, .hi = 0x23f0 },   .{ .lo = 0x23f3, .hi = 0x23f3 },   .{ .lo = 0x25fd, .hi = 0x25fe },
    .{ .lo = 0x2614, .hi = 0x2615 },   .{ .lo = 0x2648, .hi = 0x2653 },   .{ .lo = 0x267f, .hi = 0x267f },
    .{ .lo = 0x2693, .hi = 0x2693 },   .{ .lo = 0x26a1, .hi = 0x26a1 },   .{ .lo = 0x26aa, .hi = 0x26ab },
    .{ .lo = 0x26bd, .hi = 0x26be },   .{ .lo = 0x26c4, .hi = 0x26c5 },   .{ .lo = 0x26ce, .hi = 0x26ce },
    .{ .lo = 0x26d4, .hi = 0x26d4 },   .{ .lo = 0x26ea, .hi = 0x26ea },   .{ .lo = 0x26f2, .hi = 0x26f3 },
    .{ .lo = 0x26f5, .hi = 0x26f5 },   .{ .lo = 0x26fa, .hi = 0x26fa },   .{ .lo = 0x26fd, .hi = 0x26fd },
    .{ .lo = 0x2705, .hi = 0x2705 },   .{ .lo = 0x270a, .hi = 0x270b },   .{ .lo = 0x2728, .hi = 0x2728 },
    .{ .lo = 0x274c, .hi = 0x274c },   .{ .lo = 0x274e, .hi = 0x274e },   .{ .lo = 0x2753, .hi = 0x2755 },
    .{ .lo = 0x2757, .hi = 0x2757 },   .{ .lo = 0x2795, .hi = 0x2797 },   .{ .lo = 0x27b0, .hi = 0x27b0 },
    .{ .lo = 0x27bf, .hi = 0x27bf },   .{ .lo = 0x2b1b, .hi = 0x2b1c },   .{ .lo = 0x2b50, .hi = 0x2b50 },
    .{ .lo = 0x2b55, .hi = 0x2b55 },   .{ .lo = 0x2e80, .hi = 0x303e },   .{ .lo = 0x3041, .hi = 0x33ff },
    .{ .lo = 0x3400, .hi = 0x4dbf },   .{ .lo = 0x4e00, .hi = 0x9fff },   .{ .lo = 0xa000, .hi = 0xa4cf },
    .{ .lo = 0xa960, .hi = 0xa97f },   .{ .lo = 0xac00, .hi = 0xd7a3 },   .{ .lo = 0xf900, .hi = 0xfaff },
    .{ .lo = 0xfe30, .hi = 0xfe6f },   .{ .lo = 0xff00, .hi = 0xff60 },   .{ .lo = 0xffe0, .hi = 0xffe6 },
    .{ .lo = 0x1f300, .hi = 0x1f64f }, .{ .lo = 0x1f680, .hi = 0x1f6ff }, .{ .lo = 0x1f900, .hi = 0x1f9ff },
    .{ .lo = 0x20000, .hi = 0x3fffd },
};

fn within(table: []const Range, cp: u21) bool {
    for (table) |r| if (cp >= r.lo and cp <= r.hi) return true;
    return false;
}

/// The cells one code point takes: 0, 1 or 2.
pub fn ofCodepoint(cp: u21) u2 {
    if (cp < 0x300) return if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) 0 else 1; // the common case, fast
    if (within(&zero_ranges, cp)) return 0;
    if (within(&wide_ranges, cp)) return 2;
    return 1;
}

/// The cells `text` takes. Bytes that are not UTF-8 count one cell each, so a damaged string still has a width.
pub fn columns(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            n += 1;
            i += 1;
            continue;
        };
        if (i + len > text.len) {
            n += text.len - i;
            break;
        }
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            n += 1;
            i += 1;
            continue;
        };
        n += ofCodepoint(cp);
        i += len;
    }
    return n;
}

/// The byte offset of the glyph that covers cell `col` of `text`: for the second cell of a wide glyph, the glyph's own
/// offset. Zero-width glyphs belong to the glyph before them. A column past the end gives `text.len`. (What a click
/// at that cell means to a tool that counts bytes.)
pub fn offsetAt(text: []const u8, col: usize) usize {
    var seen: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + len, text.len);
        const w: usize = if (std.unicode.utf8Decode(text[i..end])) |cp| ofCodepoint(cp) else |_| 1;
        if (w > 0) {
            if (col < seen + w) return i;
            seen += w;
        }
        i = end;
    }
    return text.len;
}

const testing = std.testing;

test "controls and marks take none, wide glyphs two, the rest one" {
    try testing.expectEqual(@as(usize, 5), columns("hello"));
    try testing.expectEqual(@as(usize, 4), columns("←→↑↓"));
    try testing.expectEqual(@as(usize, 4), columns("日本")); // two wide glyphs
    try testing.expectEqual(@as(usize, 2), columns("😀"));
    try testing.expectEqual(@as(usize, 1), columns("e\u{301}")); // e and a combining acute
    try testing.expectEqual(@as(usize, 1), columns("a\u{200b}")); // a zero-width space
    try testing.expectEqual(@as(usize, 0), columns(""));
    try testing.expectEqual(@as(usize, 3), columns("a\xffb")); // damaged bytes: one cell each
}

test "the byte offset of the glyph under a column" {
    try testing.expectEqual(@as(usize, 0), offsetAt("abc", 0));
    try testing.expectEqual(@as(usize, 2), offsetAt("abc", 2));
    try testing.expectEqual(@as(usize, 3), offsetAt("abc", 9)); // past the end
    // "a日b": a is cell 0, 日 is cells 1-2 (bytes 1..4), b is cell 3
    try testing.expectEqual(@as(usize, 1), offsetAt("a日b", 1));
    try testing.expectEqual(@as(usize, 1), offsetAt("a日b", 2)); // the second cell of a wide glyph
    try testing.expectEqual(@as(usize, 4), offsetAt("a日b", 3));
    // a combining mark rides on the glyph before it: b is cell 1
    try testing.expectEqual(@as(usize, 3), offsetAt("e\u{301}b", 1));
}
