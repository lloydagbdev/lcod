# Sessions

**Status: core done** (2026-11-24, `src/editor/runtime_session.zig`). The hosts call it at quit and at start in the next step; the layout
(splits, panes, docks) is not part of this file yet. The tests are `src/editor/runtime_session_test.zig`.

A session is a handful of facts about the open documents, not the documents: which files were open, where their primary caret was, and
which one was current. Unsaved text is not kept here: recovery (`design-recovery.md`) keeps a copy of it outside the project, so a crash
does not lose it. A buffer with no file (a scratch buffer) is left out of the session. The point is to come back to the same work, not to
recover changes in this file.

## The file

`<root>/.lcod/session.zon`, next to the project's `launch.zon`. It is written when the user quits and read when the editor starts with no
file named on the command line. Its shape:

```zig
.{
    .current = "a.zig",
    .files = .{
        .{ .path = "a.zig", .line = 3, .col = 1 },
        .{ .path = "sub/b.zig", .line = 1, .col = 5 },
    },
}
```

- `files` is in the order the buffers were opened (`BufferInfo` order, not the most-recently-used order). `current` is the file that was
  current, or `""` when the current buffer had no file.
- `path` is relative to the root when the file is under it, and absolute otherwise. It follows `Runtime.nameFor`.
- `line` is 0-based; `col` is 0-based **in bytes** of the line (`Position.byte_in_line`), so it is not a codepoint count and not a display
  cell. The caret is restored through the normal move command (`.move.to` with the byte offset), which leaves one caret and no selection.
  A path with bytes that need escaping is escaped as any `.zon` string is.

## Rules and limits

- **Atomic enough.** The text goes to a temporary file beside the target and replaces it in one rename (`atomic_write.zig`); `.lcod` is
  made when it is not there. A crash leaves the old session or the whole new one, never half of it.
- **A failing write is silent** (rule 4): the editor keeps working, and the next quit tries again. With no file-backed buffer the old
  session file is removed instead (and a missing file is not an error).
- **Anything odd on read is no session, never a crash** (rule 5): not there, not UTF-8, nested deeper than `zon_guard.max_nesting`, larger
  than `max_file_bytes` (512 KiB: room for 64 paths of the usual 4096-byte limit and their places), or not the shape above. Parsing is
  `std.zon` with diagnostics, as for `launch.zon` and the settings file.
- **At most `max_files` (64) entries** are read, and the same number is written (the first ones in open order). The bound keeps a hostile
  file small and the restore cheap.
- **A file that is gone is skipped** (so is a folder, or one that cannot be read). Carets are clamped to the text as it is now; a line or
  column in the middle of a character after an edit moves back to the character's start.
- **Opening goes through `Runtime.open`**, so recently used files behave as when the user opens a file. Buffers that are already open are
  left alone (caret included) and are not counted. The return value is the number of files opened. The current file is focused again at the
  end when it is open; a missing one is not opened as an empty buffer.
- Out of memory is the only error either function returns.
