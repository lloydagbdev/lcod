# Version control (git) awareness

**Status: built for 0.0.1a** (the line diff, the git directory and branch, the committed text, the runtime and snapshot, the change bars and the branch in both editors, the two jump actions on `Alt+K h n` / `Alt+K h p`, a commit made outside the editor on the current branch is noticed, revert of the change under the caret, the changed files read from `git status`, blame of the caret's line in the status bar, the core of the diff view, and the diff pane's model in `src/keymap/diff_pane.zig`). Not built: the hosts' keys for revert and picker for the changed files, the hosts' drawing of the diff pane, and the "Not yet" items under "Order of work". Decisions 1 to 13 below are the ones the code follows. What an editor in daily use is expected to show without being asked: which lines of the file changed since the last
commit, which branch is checked out, and a way to walk the changes. Git only (it is what the author uses; another system would be another
module behind the same marks).

## What the user sees

- **Gutter marks** beside the line numbers: green for an added line, blue for a modified one, a small red mark where lines were removed.
  They follow the text as it is typed (the comparison is the buffer against the last commit, not the file on disk against it).
- **The branch** in the status bar (the short commit when the head is detached). Nothing when the directory is not in a repository.
- **Jump between changes**: next and previous change (the first line of the next/previous hunk), in the catalog like every action, so
  the palette and the leader chords have them: `Alt+K h n` and `Alt+K h p` (`h` for hunks: `v` is selection mode).
- A **file that is not in the last commit** (new, or ignored by git) shows no marks: see decision 7.
- **Revert the change under the caret** (`vcs.revert_hunk`, palette "Revert change"): the committed lines go back over the hunk, as
  one undo step. A caret outside every changed stretch is told "no change here". No chord yet: it is in the palette and the catalog
  until the hosts give it keys (they draw the note and the redraw it causes).
- **The changed files of the project** (`Runtime.changedFiles`): the list `git status` gave at its last look, paths relative to the
  project root and sorted. The picker that shows it (and the keys around it) is the hosts' next unit; the core's list is ready.
- **Blame of the caret's line** in the status bar: `Ada, 3 days ago: first commit`, from `git blame --porcelain -L n,n -- <path>`
  (`vcs.git.parseBlame`, `blame.zig` for the words). Git is asked from `poll`, never while typing, once the caret has stayed on a line of
  a clean buffer for `blame_quiet_ms`; a dirty buffer is not asked (a line whose change mark is not `none` says `Not committed yet`,
  the others say nothing), since git reads the file on disk. A commit or checkout asks again.
- **The diff of the current file** (`Runtime.diffView`): the buffer's text now against its committed text, as unified hunks with three lines of
  context (see "Order of work"). The core answers the whole view in one call; the pane that shows it is the hosts' next unit. `Runtime.diffVersion()`
  is the cheap number a host keeps, so it asks again only when the view would differ.
- Later (see "Order of work"): stage a hunk, the hosts' diff pane.

## How it fits

Same seams as the rest (see ROADMAP "Separation of concerns"): the core knows what changed, the hosts draw it.

```
src/vcs     (module `vcs`, no editor types)
   diff.zig     pure line diff: base text + new text -> hunks -> a Mark per line (none, added, modified, removed)
   gitdir.zig   finds the repository (walks up for `.git`, a directory or a `gitdir:` file) and reads `HEAD` (branch or short commit)
   git.zig      the committed text of a file (`git show HEAD:<path>`) and the changed files (`git status --porcelain=v1 -z -uall`), one
                short process each (objects may be packed)
src/editor   (the Runtime connects it to buffers)
   runtime_vcs.zig   state `rt.vcs`: the repository (found when a root is set), the branch (re-read when `.git/HEAD` changes: `poll`), and per
                     buffer the base text loaded when the file is opened and when it is saved (`Base`: text, untracked, unavailable)
                     and the marks, recomputed in `poll` once the text has been quiet for 150 ms (the same debounce idea as language-server sync).
                     Also the last `git status` answer (polled, `changed_poll_ms`) and the revert of the hunk under the caret.
   snapshot     `Row.change` (a `vcs.Mark`) beside `breakpoint` and `execution`, `Snapshot.branch`
   diff_view.zig `Runtime.diffView(arena)` and `Runtime.diffVersion()`: the buffer's text against the entry's base as unified hunks (context,
                 old/new line numbers, git's headers) with a line cap; pure but for the entry it reads, no process, no interface
   actions      `vcs.next_change`, `vcs.previous_change`, `vcs.revert_hunk` (catalog entries, group `.vcs`), run by the buffer from the marks it
                is given (the revert is the runtime's: it holds the committed text)
hosts          draw the bar in the gutter, the branch in the status bar; chords `Alt+K h n` / `Alt+K h p`; the palette has "Revert change"
```

## The diff pane

`src/keymap/diff_pane.zig` is the pane's model, host code shared by both editors: the core knows no pane, it answers `Runtime.diffView` and the
host draws. The model turns an `editor.DiffView` into rows: one header row per hunk (`@`, the hunk's `header`, tone `header`), then its lines
(`+` added, `-` removed, ` ` context, each with its old and new numbers), and, when the view is `truncated`, one dim last row "more changes are
not shown". A view that is not a diff has no rows and says why: "no changes" (unchanged), "not tracked by git" (untracked), "no comparison here"
(unavailable), "too large to compare" (too large). The texts are borrowed from the view (valid while it is); only the `lines` slice is allocated,
from the frame's allocator, so a host can draw it and drop it.

`Pane` keeps a cursor row and the first row shown. The cursor is clamped at each use (the diff may have shrunk under it), and `follow(rows)` keeps
it inside the host's window; `reset` forgets both for another file or another diff.

Keys: Up and Down by one row, PageUp and PageDown by the rows the host can show (at least one), Home and End to the first and last row; `n` and
`p` for the next and previous hunk (the next header after the cursor, and the last header before it: from a header, `p` goes to the hunk above);
Enter answers `goto` with the 1-based buffer line (a header's or a removed line's `goto_line`, a context or added line's own `new_line`); `r` (the
host may also map a Revert key) answers `revert` with the hunk's `goto_line` for any row of a hunk. The cut-short note row has neither effect.
The host carries an effect out: it moves the caret and runs `vcs.revert_hunk` (one undo step); the pane itself only reads. Drawing the pane
(inline or side by side), the keys in each host and how it opens and closes are still the hosts' work.

Decisions made so far (change them here before the code gets in the way):

1. **The base is the last commit (`HEAD`)**, not the index. Simpler and what most people expect from the gutter.
2. **No process on a keystroke.** `git show` runs when a file is opened and after it is saved, and when `HEAD` changes (a checkout, a commit,
   a pull): the branch is read from `.git/HEAD` by the runtime's polling, which already looks at the disk twice a second. The diff itself is
   ours (`diff.zig`), so typing never waits for git.
3. **A bounded diff**: more than `diff.max_lines` lines on either side gives no marks (not a slow keystroke); a committed file over
   `git.max_base_bytes` is not compared.
4. **A process that fails is not an error**: no git, no repository, a file outside the repository, a broken `.git`: no marks, no branch, no
   message. The runtime keeps working as before.
5. **Line endings**: a `\r` before `\n` does not count when lines are compared, so CRLF against LF is not "everything changed".
6. **The runtime owns the process**, like it owns the files: `std.process.run` with a short output (blocking, but a `git show` is a few
   milliseconds). If it ever is a problem on a huge repository it moves to the polled process of `rpc.Transport`'s kind; nothing above changes.

## Order of work

1. `src/vcs`: `diff`, `gitdir`, `git`, each with tests (pure, no editor).
2. The runtime and the snapshot: `rt.vcs`, `Row.change`, `Snapshot.branch`, the two actions. Tested with a temporary repository.
3. The hosts: the gutter bar, the status bar, the chords; pty and headless tests.
4. Later, each on its own:
   - **Revert hunk** (`vcs.revert_hunk`): done in the core (2026-11-24): the base lines go back over the hunk under the caret, as one
     undo step, with no process; the hosts' chord and palette wiring around it is the next unit.
   - **Changed files** (`Runtime.changedFiles`): done in the core (2026-11-24): `git status --porcelain=v1 -z -uall`, polled off the key
     path, merged and sorted, relative to the project root. The picker in quick open and the file picker, and the keys that open it, are
     the hosts' next unit.
   - **Stage hunk**: needs `git apply --cached` (a process that writes): a decision about whether the editor writes to the index at all.
   - **Blame** of the caret's line in the status bar: done (2026-11-24). `git blame --porcelain -L n,n -- <path>` is asked from `poll`
     (`vcs.git.blameLine`), at most once after the caret has stayed on one line of a clean buffer for `blame_quiet_ms` (300 ms), and again
     when the line, the text's `changeSeq`, the dirty flag or the `HEAD` stamp changes. A dirty buffer is never asked, because git reads the
     file on disk and its line numbers are the buffer's only while nothing was edited: a line whose change mark is not `none` says
     `Not committed yet`, every other line says nothing. `blame.format` is pure (the age takes the wall clock from the caller); an untracked
     file, or a git that fails, says nothing.
   - **A diff view**: done in the core (2026-11-24). `Runtime.diffView(arena)` diffs the buffer's text now against the entry's base
     (`vcs.diff.diffLines`, no process and no waiting for the marks) and answers the unified hunks: `context_lines = 3` round every stretch,
     stretches whose contexts touch or overlap joined into one; each line with its 1-based old and new number (0 on the side where it does not
     exist) and its text without the line break (`\r` dropped too); git's `@@ -a,b +c,d @@` header, with an empty side starting at the line
     before (0 at the top); `goto_line` the first changed line of the buffer (for a pure removal, the line that now follows it). The statuses
     are `changed`, `unchanged`, `untracked`, `unavailable` (version control off, no file, no entry, no base) and `too_large`; a view stops at
     `max_view_lines = 5000` lines and says `truncated`. `Runtime.diffVersion()` hashes the buffer id, its `changeSeq` and the base, so a host
     knows when to ask again without diffing. Everything is allocated from the caller's arena. Left: the hosts' drawing of the pane (inline or side by
     side) and its keys; the pane's model is in `src/keymap/diff_pane.zig` (see "The diff pane").

7. **An untracked file has no marks** (the base is `untracked`). Showing every line as added would paint build output and caches (`zig-out`,
   `.zig-cache`, anything in `.gitignore`) as walls of green, and telling a new file from an ignored one needs a second process
   (`git check-ignore`). The changed-files list (decision 13) tells a new file from an ignored one; using it to mark untracked buffers is
   a later unit.
8. **Marks are told apart by shape as well as colour**: added and modified are a bar in the gutter (a thin vertical line in the window, `▎` in
   the terminal), removed is a different shape (a small wedge in the window, `▔` at the top edge of the line in the terminal). So the three
   read without telling red from green.
9. **Colours**: the terminal uses its own palette so the user's theme decides the exact shade (added: green, modified: blue, removed: red, the ANSI
   indexes 2, 4 and 1); the window has three named colours next to the others in its `colors` table (`vcs_added`, `vcs_modified`,
   `vcs_removed`), the usual green, blue and red, dimmer than the text so a bar beside a breakpoint dot does not shout. The breakpoint dot
   and the execution arrow keep their column; the change bar is drawn in the last column of the gutter, next to the text.
10. **The branch is in the status bar, right after the file name**, in parentheses: `main.zig (main)`, and `main.zig (@0123456)` for a detached head
    (the `@` says it is a commit, not a branch). No icon: a glyph that needs a patched font does not belong in a default. Hidden when the
    directory is not in a repository. It is plain text in the same colours as the name.
11. **Staging and committing are not the editor's.** Writing to the index or the history changes shared state outside the buffer, in ways that
    are easy to get wrong and that the user's own tools already do well (the terminal, `lazygit`); an editor that reads git is safe, one that
    writes it needs far more care. So: marks, branch, jumping, and **revert hunk** (which only edits the buffer, as one undo step) are in;
    stage hunk and commit are out until there is a clear need, and then as an explicit action, never implicit.
12. **Revert is the hunk under the caret, compared now.** The command makes the hunks again from the buffer's current text and the entry's
    base (the marks may be a little behind the text), so it never reverts a stretch that has moved under a stale mark. A hunk with new lines
    is the stretch those lines cover; a pure removal is the line `new_start` (the line the removal mark is drawn on, the last line when the
    removal is at the end). The edit goes through `Buffer.transact` like every other, so it is one undo step; the caret goes to the start of
    the first restored line, and the marks are made again by the normal service. A caret outside every stretch is the note "no change here",
    not an error and not an edit. The last newline follows the buffer's own convention (missing final newlines are not a change in the diff).
13. **The changed-files list is `git status`, merged and sorted.** `git status --porcelain=v1 -z -uall`, never `-uno`: `-z` keeps names
    with spaces, quotes and accents exact, `-uall` lists the files of an untracked directory one by one, and ignored files never appear.
    Staged and unstaged changes are one entry per path (the editor does not tell them apart, since it does not stage); a rename is the new
    path with `.renamed`; `??` is untracked, `A` added, `D` deleted, an unmerged path (`U` in a column, `AA`, `DD`) conflicted, anything
    else modified. Paths are relative to the project root, `/` separated (the repository root is the project's or above it: the list is
    filtered and the prefix stripped here, because `git status` has no `--relative`), and sorted by their bytes. It is asked from `poll` at
    most every `changed_poll_ms` (0 asks every poll), like the branch; a failing git leaves the last list and is never an error the user
    sees. Off, or outside a repository: no list. `Runtime.changedFiles` copies the paths into the caller's arena.

## Open questions for the user

None right now; the list of decisions above is the answer to the earlier ones (colours, new files, the branch's place, staging). Say if a
decision is wrong for how you work.
