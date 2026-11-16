//! Words, for moving and deleting by them. Pure: a text is anything with `len()` and `byteAt(i)` (the flat storage and the gap buffer both
//! have them). Three kinds of byte: word (ASCII letters and digits, `_`, and every byte of a non-ASCII character), space (blank and tab), and
//! punctuation (the rest). The newline is its own: a move stops at the end of a line, and crossing it is one step.

pub const Class = enum { word, space, punct, newline };

pub fn classOf(c: u8) Class {
    _ = c;
    return .word; // TODO
}

/// Where Ctrl+Right goes from `at`: past the blanks that follow it (not past the end of the line), then to the end of the run of word bytes or
/// of punctuation that starts there. At the end of a line it goes to the start of the next one. At the end of the text it stays.
pub fn wordRight(text: anytype, at: usize) usize {
    _ = text;
    return at; // TODO
}

/// Where Ctrl+Left goes from `at`: at the start of a line it goes to the end of the previous one; otherwise back past the blanks, then to the
/// start of the run of word bytes or of punctuation that ends there (and to the start of the line when only blanks are before it). At the
/// start of the text it stays.
pub fn wordLeft(text: anytype, at: usize) usize {
    _ = text;
    return at; // TODO
}
