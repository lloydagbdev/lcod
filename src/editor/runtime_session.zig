//! Restoring a session: the files that were open, where each one's caret was, and which was current, kept in `<root>/.fugon/session.zon`. Only paths and places are kept,
//! never text (an unsaved change is not a session). The hosts call `sessionSave` when the user quits and `sessionRestore` at the start when no file was named on the
//! command line. The tests in `runtime_session_test.zig` are the specification.
const std = @import("std");
const core = @import("root.zig");
const Runtime = core.Runtime;

/// The most files a session keeps (the most recently used ones): a session is a handful of files, and a bound keeps a hostile file small.
pub const max_files = 64;

/// Writes the session: the file-backed buffers in the order they were opened, each with its primary caret's line and column (0-based, the column in bytes), and the
/// current one. No file-backed buffer: any session file there was is removed. A failure to write is not an error the user sees (rule 4): it returns without a word.
pub fn sessionSave(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    @panic("TODO");
}

/// Opens the files of the saved session (those that still exist, at most `max_files`), puts each one's caret where it was (clamped to the text as it is now), and makes the
/// one that was current current again. Returns how many files were opened; 0 with no session file, a bad one (never a crash) or no file left. Buffers already open stay.
pub fn sessionRestore(rt: *Runtime) Runtime.Error!usize {
    _ = rt;
    @panic("TODO");
}
