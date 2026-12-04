//! Reading a buffer by its id, without being in it: the accessors a peer that is not the user needs (a listener on a socket, a tool that reads the editor's state).
//! `Runtime.documentText` and `selections` read the current buffer, which moves under whoever asks; these name the buffer, change nothing (no
//! caret, no view, no current buffer, no undo step) and never block. Offsets and columns are bytes, as everywhere in the core.
//!
//! Each function is aliased in `Runtime`, so a host calls `rt.readBytes(...)`.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const vcs = @import("vcs");

/// A stretch of a buffer's text, cut from the bytes as they are (not valid UTF-8 included).
pub const BufferText = struct {
    /// Owned by the caller (the allocator `readBytes` was given).
    text: []u8,
    /// Where `text` starts and ends in the buffer, after clamping: `0 <= start <= end <= total_bytes`.
    start: usize,
    end: usize,
    /// The buffer's text version when it was read (`Runtime.versionOf`).
    version: u64,
    total_bytes: usize,
};

/// The byte range of some whole lines (each with its newline, if it has one), after clamping to the text.
pub const LineSpan = struct {
    start: usize,
    end: usize,
    /// The first line and one past the last line covered: `from <= to <= total_lines`.
    from: usize,
    to: usize,
    total_lines: usize,
};

/// A place in a buffer: a line (0-based) and a column in bytes from the line's start.
pub const TextPosition = struct { line: usize, col: usize };

pub const DiagnosticSeverity = enum { err, warning, info, hint };

/// What a language server said about a range of a buffer.
pub const DiagnosticItem = struct {
    start: usize,
    end: usize,
    severity: DiagnosticSeverity,
    /// Borrowed from the runtime: valid until the next `poll` or command.
    message: []const u8,
};

/// The text version of buffer `id`: a number that changes whenever its text does (an edit, an undo, a redo, a load or reload), and not for carets, the view or saving. It
/// is a counter, not a hash: the same text can have a later number. Null for an id that is not open.
pub fn versionOf(rt: *const Runtime, id: core.BufferId) ?u64 {
    const ed = rt.ws.bufferOf(id) orelse return null;
    return ed.textVersion();
}

/// The bytes `[start, end)` of buffer `id`. Offsets past the end are clamped, and an `end` before `start` makes an empty range. The text is a copy, so it stays
/// as it was when the buffer changes. Null for an id that is not open.
pub fn readBytes(rt: *const Runtime, gpa: std.mem.Allocator, id: core.BufferId, start: usize, end: usize) std.mem.Allocator.Error!?BufferText {
    const ed = rt.ws.bufferOf(id) orelse return null;
    const text = ed.text();
    const total = text.len();
    const from = @min(start, total);
    const to = @max(@min(end, total), from);
    return .{ .text = try text.copyRange(gpa, from, to), .start = from, .end = to, .version = ed.textVersion(), .total_bytes = total };
}

/// Where `count` lines of buffer `id` starting at line `from` are, as byte offsets. Past the last line the range is empty and at the end of the text. Null for an id that is
/// not open.
pub fn lineSpan(rt: *const Runtime, id: core.BufferId, from: usize, count: usize) ?LineSpan {
    const text = (rt.ws.bufferOf(id) orelse return null).text();
    const total = text.lineCount();
    const first = @min(from, total);
    const last = @min(first +| count, total);
    return .{ .start = text.lineStart(first), .end = text.lineStart(last), .from = first, .to = last, .total_lines = total };
}

/// The line and byte column of `offset` (clamped to the text) in buffer `id`. Null for an id that is not open.
pub fn positionOf(rt: *const Runtime, id: core.BufferId, offset: usize) ?TextPosition {
    const text = (rt.ws.bufferOf(id) orelse return null).text();
    const at = @min(offset, text.len());
    const line = text.lineOf(at);
    return .{ .line = line, .col = at - text.lineStart(line) };
}

/// One run of consecutive lines the gutter marks the same way against the last commit.
pub const ChangeRun = struct {
    /// 1-based, both included.
    from_line: u32,
    to_line: u32,
    kind: vcs.diff.Mark,
};

/// The runs of changed lines of buffer `id` against the last commit (`Buffer.changeMarks`, which may be a little behind the text while the user types); empty when
/// the buffer has no marks or is not in a repository; null for an id that is not open. The caller frees the slice.
pub fn changeRuns(rt: *const Runtime, gpa: std.mem.Allocator, id: core.BufferId) std.mem.Allocator.Error!?[]ChangeRun {
    const ed = rt.ws.bufferOf(id) orelse return null;
    var out: std.ArrayList(ChangeRun) = .empty;
    errdefer out.deinit(gpa);
    for (ed.changeMarks(), 0..) |mark, i| {
        if (mark == .none) continue;
        const line: u32 = @intCast(i + 1);
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.kind == mark and last.to_line + 1 == line) {
                last.to_line = line;
                continue;
            }
        }
        try out.append(gpa, .{ .from_line = line, .to_line = line, .kind = mark });
    }
    return try out.toOwnedSlice(gpa);
}

/// The diagnostics a language server gave for buffer `id`, in the order of their ranges, following the text as it is now (they move with typing). The caller frees the
/// slice; the messages are borrowed (`DiagnosticItem.message`). Empty when there are none or no server is running; null for an id that is not open.
pub fn diagnosticsOf(rt: *const Runtime, gpa: std.mem.Allocator, id: core.BufferId) std.mem.Allocator.Error!?[]DiagnosticItem {
    const ed = rt.ws.bufferOf(id) orelse return null;
    const decos = ed.decos.get(.diagnostics).items;
    const out = try gpa.alloc(DiagnosticItem, decos.len);
    errdefer gpa.free(out);
    // the messages are the language server's, kept next to the document it was told about; a decoration carries the index of its text
    var messages: []const []u8 = &.{};
    for (rt.lsp.docs.items) |d| {
        if (d.id == id) messages = d.messages;
    }
    var n: usize = 0;
    for (decos) |d| {
        const severity: DiagnosticSeverity = switch (d.kind) {
            .diagnostic_error => .err,
            .diagnostic_warning => .warning,
            .diagnostic_info => .info,
            .diagnostic_hint => .hint,
            else => continue,
        };
        out[n] = .{ .start = d.start, .end = d.end, .severity = severity, .message = if (d.id < messages.len) messages[d.id] else "" };
        n += 1;
    }
    return try gpa.realloc(out, n);
}
