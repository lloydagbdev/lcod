//! Words, for moving and deleting by them. Pure: a text is anything with `len()` and `byteAt(i)` (the flat storage and the gap buffer both
//! have them). Three kinds of byte: word (ASCII letters and digits, `_`, and every byte of a non-ASCII character), space (blank and tab), and
//! punctuation (the rest). The newline is its own: a move stops at the end of a line, and crossing it is one step.

pub const Class = enum { word, space, punct, newline };

pub fn classOf(c: u8) Class {
    return switch (c) {
        ' ', '\t' => .space,
        '\n' => .newline,
        'a'...'z', 'A'...'Z', '0'...'9', '_', 0x80...0xff => .word,
        else => .punct,
    };
}

/// Where Ctrl+Right goes from `at`: past the blanks that follow it (not past the end of the line), then to the end of the run of word bytes or
/// of punctuation that starts there. At the end of a line it goes to the start of the next one. At the end of the text it stays.
pub fn wordRight(text: anytype, at: usize) usize {
    const len = text.len();
    if (at >= len) return len;
    // at a newline: crossing it is one step, to the start of the next line
    if (text.byteAt(at) == '\n') return at + 1;
    var i = at;
    while (i < len and classOf(text.byteAt(i)) == .space) i += 1;
    if (i >= len) return len;
    if (text.byteAt(i) == '\n') return i; // blanks up to the end of the line: stop there
    const cls = classOf(text.byteAt(i));
    i += 1;
    while (i < len and classOf(text.byteAt(i)) == cls) i += 1;
    return i;
}

/// Where Ctrl+Left goes from `at`: at the start of a line it goes to the end of the previous one; otherwise back past the blanks, then to the
/// start of the run of word bytes or of punctuation that ends there (and to the start of the line when only blanks are before it). At the
/// start of the text it stays.
pub fn wordLeft(text: anytype, at: usize) usize {
    if (at == 0) return 0;
    var line_start = at;
    while (line_start > 0 and text.byteAt(line_start - 1) != '\n') line_start -= 1;
    // at the start of a line: to the end of the previous one
    if (at == line_start) return at - 1;
    var i = at;
    while (i > line_start and classOf(text.byteAt(i - 1)) == .space) i -= 1;
    if (i == line_start) return line_start; // only blanks before: the start of the line
    const cls = classOf(text.byteAt(i - 1));
    while (i > line_start and classOf(text.byteAt(i - 1)) == cls) i -= 1;
    return i;
}

/// The run of the same class that holds the byte at `at` (a blank run, a word, a run of punctuation), as `[start, end)` bounded by its line. At the
/// end of a line (at a newline or at the end of the text) it is the run that ends there; on an empty line, empty. `at` past the end counts as the end.
pub fn wordAt(text: anytype, at: usize) struct { start: usize, end: usize } {
    const len = text.len();
    if (len == 0) return .{ .start = 0, .end = 0 };
    // past the end counts as the end of the text
    const i = @min(at, len);
    // the start of the line that holds `i` (`i == len` after a final newline is the empty last line)
    var ls = i;
    while (ls > 0 and text.byteAt(ls - 1) != '\n') ls -= 1;
    // at a newline, or at the end of the text: the run that ends there
    if (i >= len or text.byteAt(i) == '\n') {
        if (i == ls) return .{ .start = i, .end = i }; // an empty line
        const cls = classOf(text.byteAt(i - 1));
        var start = i - 1;
        while (start > ls and classOf(text.byteAt(start - 1)) == cls) start -= 1;
        return .{ .start = start, .end = i };
    }
    const cls = classOf(text.byteAt(i));
    var start = i;
    while (start > ls and classOf(text.byteAt(start - 1)) == cls) start -= 1;
    var end = i + 1;
    while (end < len and text.byteAt(end) != '\n' and classOf(text.byteAt(end)) == cls) end += 1;
    return .{ .start = start, .end = end };
}
