//! User markers: places in the code the user marks, with an optional note; listed, gone to, removed, kept with the project (docs/ROADMAP.md, "User markers").
//! A mark is a line mark of its buffer that moves with the text (`Row.user_mark`), and is kept in `<root>/.fugon/marks.zon` (relative paths, 1-based lines, notes),
//! so it survives closing the file and the editor. The tests in `runtime_marks_test.zig` are the specification.
const std = @import("std");
const core = @import("root.zig");
const Runtime = core.Runtime;

/// One mark as the list shows it.
pub const MarkInfo = struct {
    /// The file, relative to the project's root (as `.fugon/marks.zon` has it).
    path: []const u8,
    /// 1-based.
    line: u32,
    /// "" when the mark has no note.
    note: []const u8,
    /// The text of that line (for a file that is not open, as it is on disk), trimmed of blanks at both ends and cut to a short length: what a picker shows beside the note.
    text: []const u8,
};

/// Whether a marker command would do something now.
pub fn marksAvailable(rt: *const Runtime, cmd: core.Command) bool {
    _ = .{ rt, cmd };
    return false; // skeleton: a stub that answers, so the palette and the catalog tests keep running; the tests say what it must be
}

/// The marker commands (see `Command.mark_toggle` and the others).
pub fn runMarks(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    _ = .{ rt, cmd };
    @panic("TODO");
}

/// Every mark of the project (open buffers as they are now, files not open as `.fugon/marks.zon` has them), sorted by path then line, copied into `arena`.
pub fn markList(rt: *Runtime, arena: std.mem.Allocator) Runtime.Error![]const MarkInfo {
    _ = .{ rt, arena };
    @panic("TODO");
}
