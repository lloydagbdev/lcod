# Terminal panes (window editor)

Decided 2026-11-26. The desktop editor can show a terminal in a tiled pane, beside files. The terminal editor does not (you are already in
a terminal): an explicit exception to "both interfaces or neither". It answers the chords with "terminal panes are a window editor feature".

## Pieces

- `src/term` (done): the pty and the emulator, behind two handles. Knows no window.
- `src/desktop/terminals.zig`: the running terminals, by id: start, poll, type, paste, resize, lock, end. Draws nothing.
- `src/desktop/term_keys.zig`: pure: who a key is for, and what bytes it sends.
- `src/desktop/term_mouse.zig`: pure: wheel-report encoding in the formats a program requests.
- `src/desktop/panes.zig`: a tile holds a view or a terminal id.
- `src/keymap`: the two shell actions and what pane commands do when a pane without a view has the focus.

The core knows nothing of terminals.

## A terminal pane is not a view

A tile holds `view` or `term`. As with a dock, a focused terminal leaves the core's focused view where it was (on the last file pane), so a file
opened from the palette appears there and no editor command needs to know about terminals. `Backend.list` names views only, so the shared
`syncPanes` never sees a terminal. `Backend.host` is how the shared pane commands reach a focused terminal:

| command with a terminal focused | does |
|---|---|
| focus left/right/up/down | moves from the terminal to what lies that way |
| split | opens another terminal on that side |
| close | ends the terminal and closes its pane; never `view.close` |
| exchange, resize | the terminal's pane |
| paste | the clipboard goes to the program |
| copy | the selection goes to the clipboard (nothing selected: a message) |
| cut | says a terminal's text cannot be cut |

## Input and the lock

| key | unlocked (the default) | locked |
|---|---|---|
| Alt+K (leader), Alt+W, Alt+arrows, Alt+1/2/3, Alt+Shift+1/2/3 | lcod | program |
| text size keys (Ctrl and `+`, `-`, `0`) | lcod | program |
| Ctrl+Shift+V | paste | paste |
| Ctrl+Shift+C | copy the selection | copy the selection |
| Ctrl+Shift+Delete | locks; never sent | unlocks; never sent |
| every other key, Ctrl+C, Ctrl+Q, Esc and F-keys included | program | program |

While lcod has a chord, a picker, a prompt or a pane mode open, keys are lcod's. `Alt+K w t` opens a terminal below the focused pane,
`Ctrl+Shift+Delete` locks the focused one and unlocks it again (`Alt+K w i` locks too). Any later kind of pane that
takes every key uses the same key. A locked pane shows a dot in its top right corner and nothing else; while the pane's controls show, the dot
sits just left of them (`pane_bar.dotBeside`), never under them.

## Behaviour

- The shell is `$SHELL`, else `/bin/sh` (`%COMSPEC%` on Windows), started in the editor's root.
- The pane closes when the shell ends. Closing a terminal that runs a program in the foreground takes a second ask (the cross or the pane close
  again); typing into it or leaving the pane takes the first one back. Windows cannot tell, and closes at once.
- Output is read from `update`, a bounded amount per terminal per turn; the pty descriptors join the runtime's watch set. gris cannot be woken
  by a descriptor on Windows, so there the window asks for a turn every few tens of milliseconds while a terminal is open.
- Typing returns a scrolled-back view to the live screen. The wheel scrolls the history while the program has not requested mouse reporting.
- A press on the cells starts a selection there and gives the pane the focus: one click by cells, two (within the click time) by a word, three
  by a line; a drag extends it, Shift+press extends the selection the pane already has, and the button's release ends the drag. A word is the run
  of cells that are not delimiters, so a path or a URL is taken whole; a line is a whole row, and rows joined by wrapping come back as one
  line. The row is `viewTop` plus the cell row, so the selection stays on its text while the view scrolls. A pointer outside the grid is held to
  its edge; while the button is down above or below the grid one row a turn scrolls that way and the selection grows with it.
  `src/desktop/term_select.zig` is the model (and its tests the contract), `term_view.zig` paints it, `main.zig` reads the mouse.
- Copy is `Ctrl+Shift+C`, `Alt+K e c` or the palette: the selection's text goes to `ui.clipboard` and the bar says `copied N characters`
  (`nothing selected to copy`, the clipboard untouched, when a plain click left nothing). The selection stays after a copy. A terminal's text
  cannot be cut. There is no copy on select and no middle-click paste.
- A program that asks for mouse reporting (DECSET 1000/1002/1003) gets vertical and horizontal wheel presses in its requested format
  (X10, UTF-8, SGR, URXVT or SGR pixels), at the visible cell. Those events go to the program instead of the window's history. Button presses,
  releases and motion still select and scroll the pane; full mouse reporting is not yet implemented.
- Once the history is full, its oldest rows shift away; a selection whose rows are no longer there copies nothing rather than other text.
- A terminal pane has the same controls at its top right corner as a file pane: the grab handle drags it onto another pane (the tiles' `drop`), the
  two splits open another terminal, and its cross closes it (a terminal always closes; only the last file pane's cross is faded).
- `-Dterminal=false` builds without an emulator; opening a terminal then says so.
- Windows cross-compiles use the GNU ABI (`-Dtarget=x86_64-windows-gnu`): ghostty does not cross-compile for MSVC.

## Where the window's code differs from the first sketch

- A terminal is started at a provisional 80×24 and told its tile's cells in the same frame: `tiles.openTerm` needs the id, so the program has to exist
  before its pane can be measured.
- The focus returns to a file when the core's focused view **or the buffer that view shows** changes. `Tiles.follow` only knows views; the window keeps
  the buffer too, because opening another file in the same view is still something the user asked to see.
- A terminal tile is drawn as the whole tile, with no status bar: there is nothing of the editor to say about a program.

## Not yet

Button and motion mouse reporting to programs (wheel reporting is done); keeping terminals in the session; asking before a quit ends a
running program (closing one pane does ask).
