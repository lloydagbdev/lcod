# Recovery of unsaved text

**Status: implemented** (`src/editor/runtime_recover.zig`, 2026-11-26). The design is this file; the tests in `runtime_recover_test.zig` are the
specification. Both hosts turn it on after the settings load, restore after the files and the session, and discard only on a quit the user
asked for.

A session (`design-session.md`) keeps which files were open, never their text. Recovery is the other half: while a buffer has unsaved changes,
a copy of its text is kept, so a crash, a kill or a power cut does not lose it.

## Where

`recovery/` next to the settings file, per user, **not** in the project: half-written text must not show up in `git status`, and it must work for
scratch buffers and files outside the root. One folder per running editor (`<instance>/`, a random name), holding `lock` and, per buffer,
`<n>.txt` (the text byte for byte, LF as the buffer holds it) and `<n>.zon` (root, path or "", line ends, disk stamp, caret). On POSIX the folders
are made with mode 0700: unsaved text can hold secrets.

## When

- Written from `Runtime.poll` after `quiet_ms` without a change, and at the latest `max_wait_ms` after the first unwritten change. Atomically
  (`atomic_write.zig`), the text before its `.zon`. At most `writes_per_poll` per poll. `idleWake` includes the time left.
- A text that cannot be kept (larger than `max_bytes`, no room in `max_entries`, a failed write) is remembered as tried: it is not retried and the
  host is not woken for it until the text changes. With no folder to write to (`unavailable`) nothing is waited for at all. If the whole instance
  folder disappeared while a write failed, a new one is made and the text is written once more.
- Removed when the buffer is clean again (saved, undone, reloaded) or gone, and all of them by `recoverDiscard`, which a host calls only after a
  quit the user asked for. Not by `deinit`: an error that ends the editor, a closed window or a signal keep the copies.

## Coming back

A host calls `recoverEnable` after `loadSettings`, then `recoverRestore` after the session (also when files were named on the command line).
`LCOD_NO_RECOVERY` set to any value turns it off.

- Only folders whose lock can be taken: those of editors that are gone. Only entries made under the current root. Every folder is looked at (up to
  `max_folders`), and an empty one whose lock is free is removed: leftovers of killed editors must not hide a real copy or stay for good.
- An editor that loses the race for a folder name (another editor's restore locks or removes the folder between its creation and its `tryLock`)
  tries another random name instead of giving up.
- The file is opened (a scratch buffer gets a new one) and its text replaced in one edit: the buffer is unsaved, and one undo gives the disk's text.
  A buffer that already has unsaved changes is not overwritten: the recovered text comes as a new unnamed buffer.
- If the file's disk stamp differs from the one kept, the buffer is marked changed on disk, so a plain save is refused.
- The recovered text is written to this instance's folder first, and only then removed from the old one; a folder left with no entry is removed.
- The user's file is never written. Anything odd (not UTF-8 or not ZON, too large, nested too deep, a missing `.txt`) is skipped and left in place.

## Limits

`max_buffer_bytes` (16 MiB per buffer; `State.max_bytes` is the field it fills), `max_entries` (64), `max_folders` (4096 instance folders
looked at by one restore: a killed editor with nothing unsaved leaves an empty one), `max_meta_bytes`. Named in `runtime_recover.zig` with their
reasons. A failing write or read is silent (the editor keeps working).
