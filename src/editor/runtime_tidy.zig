//! Tidying a buffer when it is saved: `settings.trim_trailing_whitespace` takes the spaces and tabs off the end of every line, and
//! `settings.final_newline` adds the one line break a non-empty text lacks at its end. The policy is here; the edit is
//! `Buffer.transact`, so the whole tidy is one undo step (none when there is nothing to change) and the carets keep their place:
//! one that was inside a removed run of blanks ends where the run began, and the others follow their text.
//!
//! Trailing whitespace is left alone in Markdown (`.md`, `.markdown`): two spaces at the end of a line are a line break there. A
//! text that ends in several blank lines keeps them: `final_newline` only adds a break when the last byte is not one. The tidy is
//! of the text the buffer holds, so a CRLF file is tidied as LF text and written back with CRLF, as every save does.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;

/// Tidies the buffer `id` in one `transact`, per the settings. Nothing is edited (and no undo step is added) when there is
/// nothing to change.
pub fn tidy(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    const ed = rt.ws.bufferOf(id) orelse return;
    const trim = rt.settings.trim_trailing_whitespace and !isMarkdown(rt.ws.pathOf(id));
    if (!trim and !rt.settings.final_newline) return;

    const text = try ed.text().toOwned(rt.gpa);
    defer rt.gpa.free(text);
    if (text.len == 0) return; // nothing to trim, and a final newline is never added to an empty text

    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: std.ArrayList(core.Edit) = .empty;

    if (trim) {
        var start: usize = 0;
        while (true) {
            const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
            const end = nl orelse text.len;
            const line = text[start..end];
            const kept = std.mem.trimEnd(u8, line, " \t");
            if (kept.len != line.len) {
                try edits.append(a, .{ .start = start + kept.len, .end = end, .text = "" });
            }
            if (nl == null) break;
            start = end + 1;
        }
    }
    if (rt.settings.final_newline and text[text.len - 1] != '\n') {
        try edits.append(a, .{ .start = text.len, .end = text.len, .text = "\n" });
    }
    try ed.transact(edits.items, .keep);
}

/// Whether a file is Markdown by its extension, where trailing spaces can be a line break.
fn isMarkdown(path: ?[]const u8) bool {
    const p = path orelse return false;
    const ext = std.fs.path.extension(std.fs.path.basename(p));
    return std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown");
}
