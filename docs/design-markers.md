# User markers

A user marker is a place in the code the user marks, with an optional short note. It is listed, gone to, removed, and kept with the
project rather than in the file. The specification is `src/editor/runtime_marks_test.zig`; the core is `src/editor/runtime_marks.zig`.

What the marker can become (an author, a kind, a status, filters, events for agents and `--listen`) is proposed in
[design-annotations.md](design-annotations.md); this file stays the description of what exists.

This document records the decisions the core makes. The hosts (leader chords, the picker, the gutter glyph) are a later unit; the
core already has every command and `Runtime.markList` for them.

## What a mark is

A mark is a **line mark of one buffer**, like a breakpoint:

- it is a `Decoration` covering the first byte of its line (`[line start, line start + 1)`), so the buffer's ordinary edit mapping
  moves it with the text (`Buffer.transact` -> `mapDecorations`);
- it has its own **owner** (`decoration.Owner.mark`) and **kind** (`decoration.Kind.user_mark`). It does not share the debugger's
  `debug` owner or its `.breakpoint`/`.execution` kinds, so a breakpoint and a mark on the same line are two independent things;
- the snapshot turns it into `Row.user_mark` in the same loop that sets `Row.breakpoint`, and never puts it in
  `Row.decorations` (line marks are flags for the gutter, not ranges to draw);
- when the text deletes its line, the decoration is mapped away and the mark is gone. There is no separate "line deleted" state.

The **note** is kept in the buffer, keyed by the decoration's id (`Buffer.mark_notes`, the same pattern as
`Buffer.breakpoint_details`). The id survives edits, so the note follows the line the mark moves to. When the decoration goes
(deleted line, mark toggled off, buffer cleared or loaded) the note is freed; notes are freed with the buffer.

The checks are `toggleUserMark`, `removeUserMarkLine`, `setMarkNote`, `markNoteOnLine`, `userMarkIdOnLine`, `userMarkEntries`,
`userMarkCount`, `clearUserMarks` and `applyUserMarks`, in `src/editor/buffer_marks.zig` and aliased on `Buffer`.

## The file

Marks are kept in **`<root>/.lcod/marks.zon`**, written after every change of the marks (a mark put on or taken off, a note
changed, a line moved by an edit, a file opened or reloaded). It is a small file, made atomically; `.lcod` is created when it is
not there. A write that fails is **not** an error the user sees (rule 4): the marks in memory stay what the editor works with, and
the next change writes again.

```zig
.{
    .marks = .{
        .{ .path = "a.zig", .line = 3, .note = "check this" },
        .{ .path = "src/b.zig", .line = 12, .note = "" },
    },
}
```

- **Paths are relative to the root** when the file is under it; a file outside the root is kept by its absolute path.
  `Runtime.nameFor` gives exactly the name the buffer and file use.
- **Lines are 1-based.**
- Notes (and paths) are **Zig string literals**: quotes, backslashes and line breaks are escaped, any UTF-8 is kept (as `\xNN`
  where the escaper wants it). A byte or byte sequence that is not UTF-8 is written as `?`, so the file is always UTF-8; a note
  is allowed to be arbitrary bytes in memory.
- Reading uses the project's usual guarded `.zon` reading (`std.zon`, with the size and nesting bounds in `zon_guard`). A file
  that is missing, unreadable, not UTF-8, too large, nests too deep, or does not parse is **no marks**, never a crash. The next
  change rewrites it.

The runtime keeps **a store of every written mark** (`Runtime.marks.marks`), including the marks of open buffers. An open buffer
is the truth while it is open: `markList` takes its live marks, and `afterCommand` copies them back into the store and writes the
file when that changed anything. That is also why closing a buffer needs no separate save step: the last command before the close
already put its marks in the store. The store answers for files that are not open.

When a buffer is opened, or loaded again from disk, the store's marks for that path are put on it as decorations with fresh ids
and their notes (`applyToBuffer`); a line past the end of the file (or the empty last line, which has no byte to mark) is dropped.
A mark whose path does not exist is kept as written: the file may come back.

## The list and the commands

`Runtime.markList(rt, arena)` gives every mark, sorted by path then line:

- open buffers as they are now (the text of a line is the buffer's line, trimmed of blanks and cut to `text_max` bytes);
- files that are not open from the store (the text is that line on disk; an unreadable file gives `""`).

Each entry is a `MarkInfo` (`path`, 1-based `line`, `note`, `text`), copied into the caller's arena.

Commands (`Command`, routed in `runtime.zig` to `runtime_marks.runMarks`):

| Command | What it does |
| --- | --- |
| `mark_toggle` | Put a mark on the caret's line, or take the one there off (and with it its note). |
| `mark_note` | Set the caret line's note, making the mark when there is none; empty text clears the note and leaves the mark. |
| `mark_next`, `mark_previous` | Walk `markList` from the caret's place (its file and line), cross-file, wrapping. With no marks the message is `no marks` and the caret stays. |
| `mark_goto` | Go to the mark at an index of `markList`: open its file when needed and put the caret on the line. A bad index says `no such mark`. |
| `mark_remove` | Remove the mark at an index of `markList`, from the open buffer or from the store. A bad index says `no such mark`. |
| `mark_clear_file` | Remove every mark of the current buffer (not the other files'). |

All the marker commands answer `available` = true: an empty list is a message, not an unavailable command, and any line a buffer
has can carry a mark.

Messages use the debugger's message channel (`Runtime.dap.message`, the `Snapshot.debug_message` the hosts show in the status
line), with `Runtime.redraw` set. `Runtime.takeNote` is the other channel; it is a one-shot note a host shows as a toast
(`keymap/ui.zig`). The debug/status channel is the one these commands share with the debugger.

## Availability notes

The catalog has the four commands a picker/palette lists (`mark.toggle`, `mark.next`, `mark.previous`, `mark.clear_file`).
`mark_goto`, `mark_remove` and `mark_note` take an argument and are in `actions.not_catalogued`, like `goto_breakpoint`: the next
unit's mark picker runs them with an index, and the note prompt runs `mark_note` with the text.

## Tests

`zig build test` runs `runtime_marks_test.zig` with the rest of the core tests. The tests are the specification and were not
changed. The pty and desktop tests do not exercise markers yet: that is the hosts unit.
