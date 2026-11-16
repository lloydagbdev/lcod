# Version control (git) awareness

Draft for discussion. What an editor in daily use is expected to show without being asked: which lines of the file changed since the last
commit, which branch is checked out, and a way to walk the changes. Git only (it is what the author uses; another system would be another
module behind the same marks).

## What the user sees

- **Gutter marks** beside the line numbers: green for an added line, blue for a modified one, a small red mark where lines were removed.
  They follow the text as it is typed (the comparison is the buffer against the last commit, not the file on disk against it).
- **The branch** in the status bar (the short commit when the head is detached). Nothing when the directory is not in a repository.
- **Jump between changes**: next and previous change (the first line of the next/previous hunk), in the catalog like every action, so
  the palette and the leader chords have them: `Alt+K v n` and `Alt+K v p`.
- A **file that is new** (not in the last commit) shows every line as added, like VS Code does.
- Later (see "Not yet"): revert a hunk, stage a hunk, changed files in the pickers, blame for the line, a diff view.

## How it fits

Same seams as the rest (see ROADMAP "Separation of concerns"): the core knows what changed, the hosts draw it.

```
src/vcs     (module `vcs`, no editor types)
   diff.zig     pure line diff: base text + new text -> hunks -> a Mark per line (none, added, modified, removed)
   gitdir.zig   finds the repository (walks up for `.git`, a directory or a `gitdir:` file) and reads `HEAD` (branch or short commit)
   git.zig      the committed text of a file: `git show HEAD:<path>`, one short process (objects may be packed)
src/editor   (the Runtime connects it to buffers)
   runtime_vcs.zig   state `rt.vcs`: the repository (found when a root is set), the branch (re-read when `.git/HEAD` changes: `poll`), and per
                     buffer the base text loaded when the file is opened and when it is saved (`Base`: text, untracked, unavailable)
                     and the marks, recomputed in `poll` once the text has been quiet for 150 ms (the same debounce idea as language-server sync).
   snapshot     `Row.change` (a `vcs.Mark`) beside `breakpoint` and `execution`, `Snapshot.branch`
   actions      `vcs.next_change`, `vcs.previous_change` (catalog entries, group `.vcs`), run by the buffer from the marks it is given
hosts          draw the bar in the gutter, the branch in the status bar; chords `Alt+K v n` / `Alt+K v p`
```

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
   - **Revert hunk** (`vcs.revert_hunk`): put the base lines back over the hunk under the caret: one undo step, no process.
   - **Stage hunk**: needs `git apply --cached` (a process that writes): a decision about whether the editor writes to the index at all.
   - **Changed files** in quick open and the file picker (`git status --porcelain`, polled, off the key path).
   - **Blame** of the caret's line in the status bar (`git blame --porcelain`, polled).
   - **A diff view** (a UX decision: split or inline).

## Open questions for the user

- Colours (the TUI uses the terminal's palette: green, blue, red; the desktop has its own theme).
- A new file: every line added (proposed), or no marks?
- Where the branch goes in the status bar (proposed: after the file name).
- Is staging part of the editor, or is the terminal the place for it?
