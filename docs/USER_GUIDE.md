# Lcod user guide

Lcod 0.0.3a, an alpha.

## 1. What lcod is

Lcod is a code editor with two front ends: `lcod`, which runs in a terminal, and `lcod-desktop`, which runs in a window. Both drive the same editor core, so a file, a selection, a search or a language-server answer behaves the same in either. It is non-modal: typing always inserts text. Everything that is not typing is behind one leader key, `Alt+K`, whose chords are plain letters; a which-key list shows what can follow. Multiple carets are a first-class part of editing, and the text tools that many editors leave to plugins — case changes, sorting, sequences, trimming, recorded command sequences — are built in. It also has a language server (completion, hover, go to definition, format document and selection, diagnostics) and a debugger. Git awareness shows what changed since the last commit and the current branch (section 10). This is an alpha, for Linux only.

## 2. Install and run

### Installing

The release tarball has an `install.sh` (`--prefix DIR`, default `~/.local`; `--no-desktop` to skip the window editor; `--uninstall`), and from a source checkout `scripts/install.sh` builds and installs the same way. The steps, the requirements and the uninstall are in `docs/RELEASE_0.0.1a.md` and the README. Both programs are built in ReleaseSafe mode for installs.

### Running

```
lcod file.zig
lcod-desktop file.zig
lcod
lcod-desktop
```

Each program takes any number of files and opens them as buffers; the first file replaces the empty startup buffer. With no file, the editor starts with an empty buffer named `untitled`.

The root directory is the directory you started the editor in. Relative paths in prompts and pickers are resolved against it, and a file inside it is shown by its path relative to it.

`lcod --version` (or `-V`) prints the version and the platform and exits; `lcod --help` (or `-h`) prints the usage, the options and the environment variables the editor reads, and exits. `lcod-desktop` takes the same options, except `--embed` and `--listen`, which only `lcod` has: it runs the editor with no terminal, speaking a protocol on standard input and output, for tests and for programs that host the editor (`docs/EMBED.md`). `lcod --listen file` (experimental, Linux only) also listens on a socket in `$XDG_RUNTIME_DIR/fugon/`, which only your own user can enter, so that other programs (an agent, a script) can read what the editor holds: the open buffers with their unsaved text, what you have selected, and what the language server says. They cannot change anything; the status line says where it listens, or why it does not (the editor works the same either way). Files outside the root and files that keep secrets by their name (`.env`, `*.pem`, `*.key`, `id_rsa`) and files git ignores (`.gitignore`, `.git/info/exclude`, your global ignore file) are not shown to them at all (not listed, no events, and asking for one is answered as for a buffer that is not open). For an agent that speaks MCP (Claude Code, OpenCode), `zig build mcp` builds `lcod-mcp`, which gives it those readings as tools: `claude mcp add lcod -- /path/to/lcod-mcp`, or an entry in OpenCode's global config (where each tool call names the project with `project`, since OpenCode starts the server in `/tmp`). The status bar says `listening`, and `AGENTS 1: name` while programs are attached; `Alt+K i d` disconnects them all and refuses new connections (the bar says `listening (paused)`) until `Alt+K i r`, and `Alt+K i s` stops listening. What it is and what it is not yet is in `docs/design-listen.md`. An unknown option starting with `-` prints an error and exits with status 2; `--` ends the options, so a file whose name starts with `-` can follow it.

## 3. The basics

### Typing and saving

Type to insert at every caret. `Tab` inserts a tab's width of spaces (four by default; see section 12), or indents the lines a multi-line selection touches; `Enter` breaks the line at every caret. A file is bytes: one whose bytes are not valid UTF-8 opens as usual, and each invalid byte (and each control character other than tab) is shown as `�` (`U+FFFD`), one cell, so nothing unsafe reaches the terminal; its bytes are kept as they are and written back exactly when you save. The status bar says once, when the file is opened or reloaded, `the file is not valid UTF-8: its bytes are kept as they are`. A file that looks binary (a NUL byte in its first 8192 bytes), a directory, or a file over 256 MiB is refused with a message and does not open.

A file whose lines all end in `\r\n` (a Windows file: CRLF) is read with the carriage returns taken off, so the text shows ordinary line breaks; the pane's bar says `CRLF`, and saving writes the `\r\n` back. Opening and saving such a file changes nothing, and `Enter` in it continues the file's convention. A file that mixes the two kinds of line ending is left exactly as it is: its `\r` stay characters of the text. There is no command that converts a file between LF and CRLF yet.

`Ctrl+S` saves the current buffer. A buffer with no file has nowhere to save: use `Alt+K f a` (Save as) to name it. Save as refuses a name that already exists. `Alt+K f l` saves every buffer that has a file and unsaved changes, in tab order; the current buffer stays current, and a buffer whose file changed on disk is reported and left alone while the others are still written.

If `settings.zon` turns on `.trim_trailing_whitespace` or `.final_newline` (section 12), a save first tidies the buffer: the spaces and tabs come off the end of every line, and one line break is added when a non-empty text does not end with one. The tidy is one undo step and the buffer shows what was written. Trailing whitespace is left alone in Markdown (`.md`, `.markdown`), where two spaces at the end of a line are a line break. A save that is refused because the file changed on disk tidies nothing.

A save writes the text to a new file next to the old one, flushes it to disk and only then replaces the old file with it in one step. A crash, a full disk or a kill in the middle of a save therefore leaves either the old file or the whole new one, never half a file. The file keeps its permissions (an executable script stays executable); its owner, its other hard links and its extended attributes are not kept, because the saved file is a new file. A symbolic link is followed: the link stays a link and the file it points to is replaced. A file that nobody may write (mode `444`) is not replaced: the save fails with a permission error, as it always did. A target that does not exist yet is created. In a folder where no new file can be made (it is not writable, or the file system is read-only) but the file itself can be written, the text goes into the existing file in place, as before, so a save that worked keeps working; only then can a crash leave half a file.

A buffer that changes on disk is watched. If it has no unsaved changes it is reloaded by itself and the status bar says so. If it has unsaved changes it is left alone, the status bar shows `[CHANGED ON DISK]`, and `Ctrl+S` does not write it but asks whether to overwrite; `Alt+K f o` saves over the disk version directly, and `Alt+K f v` discards your changes and reloads directly. `Alt+K f r` reloads, asking first when the buffer has unsaved changes. A file deleted on disk keeps its text in the buffer; saving writes it again.

The looking is the editor's **disk checks**: on at first, and the last dot on the right of the status bar says so (`●` on, `○` off). With `.disk_checks = false` in `settings.zon` (section 12) they start off, and `Alt+K f w` or the palette entry *Toggle disk checks* switches them for the session. With them off the editor never looks at a file's disk copy by itself: a change made by another program is noticed when you save (the save refuses, as above), and the window can sleep longer when idle.

On Linux the editor does not poll the disk while idle: it watches the open files' directories, the project root and the repository's git directory with the system's directory watcher (inotify), and sleeps until the system says that something there changed. It then looks at the files it cares about, so an idle window costs no CPU; a directory the system would not let it watch keeps the old timer, and a look every 30 seconds is a safety net for a change the system did not report.

### Opening

`Ctrl+O` opens the file picker. `Ctrl+P` opens quick open, which lists the files under the root. `Alt+K f p` asks for a path directly. A path that does not exist opens an empty buffer, and saving it creates the file.

### Quitting

`Ctrl+Q` or `Alt+K q` quits, and so does the window's close button. If any buffer has unsaved changes, the editor shows each in turn and asks about it: `s` saves it, `d` discards it, `Esc` cancels the quit and keeps every buffer, also the ones already answered with `d`.

**Questions before work is lost.** A question is one line naming the buffer and the keys that answer it. While it is up it has every key: other keys, `Enter` and pasted text do nothing.

| When | Keys |
|---|---|
| Closing a buffer with unsaved changes (`Alt+K b d`, or `c` in the buffer list), and quitting | `s` save, `d` discard, `Esc` cancel |
| Saving (`Ctrl+S`, `Alt+K f s`) a file that changed on disk | `o` overwrite, `Esc` cancel |
| Reloading (`Alt+K f r`) a buffer with unsaved changes | `d` discard and reload, `Esc` cancel |

`s` on a buffer with no file asks for a name first (Save as); the close or quit follows only if that save works. If the file changed on disk, `s` leads to the overwrite question. Saving all (`Alt+K f l`) does not ask: it reports a file that changed on disk and leaves it alone.

### Sessions

The files that are open, each one's caret and which file was current are kept in `.lcod/session.zon` under the root. Unsaved text is not kept there (recovery keeps a copy of it; see the next paragraph), and a buffer with no file is left out; a file that is gone when the session comes back is skipped, and a caret past the end of a shorter file is clamped to the text. At most 64 files are kept, in the order they were opened. `LCOD_NO_SESSION` set to any value turns sessions off: nothing is restored and nothing is kept.

In both editors the session is read at the start and written at quit **only when no file was named on the command line**: `lcod` alone brings the project's last session back, while `lcod notes.txt` (or an `$EDITOR` call) opens just that file and leaves the session alone. Opening the files goes through the usual recent-files path. The panes' layout is not kept yet. See `docs/design-session.md`.

**Recovery** is the other half. While a buffer has unsaved changes, a copy of its text is kept under `recovery/` next to the settings file (`settings.zon`), one folder per running editor and never in the project, so half-written text cannot show up in `git status` and a scratch buffer is covered too. A crash, a kill or a power cut then loses nothing: the next editor brings the text back as unsaved changes, with a note in the status bar, and one undo gives the file's text on disk. A file that changed on disk since the copy was made is marked changed on disk, so a plain save is refused; the user's file is never written by recovery itself. Saving the buffer, undoing back to the saved text or closing it removes its copy, and a quit you asked for discards them all. `LCOD_NO_RECOVERY` set to any value turns recovery off: nothing is kept and nothing is restored. See `docs/design-recovery.md`.

### Buffers

Every open file is a buffer, and you can have several.

| Key | What it does |
|---|---|
| `Alt+K b b` | Show the buffer picker |
| `Alt+K b n` | Next buffer, in the order the buffers were opened |
| `Alt+K b p` | Previous buffer, in that order |
| `Alt+K b c` | New, empty buffer named `untitled` |
| `Alt+K b d` | Close the current buffer; the last one is replaced by an empty buffer |
| `Alt+K b a`, `b o`, `b u` | Close all buffers, all the others, or those with no unsaved changes |
| `Alt+B` | The buffer mode: one key per buffer command (see "Panes") |

The buffer picker lists the most recently used buffer first and selects the previous one, so `Alt+K b b` then `Enter` goes back to it. Up and Down move, Enter switches, Esc closes the picker without switching. Opening a file that is already open switches to its buffer. The status bar shows `[2/3]` when there is more than one buffer.

### Undo and redo

`Ctrl+Z` undoes and `Ctrl+Y` redoes, or use `Alt+K e u` and `Alt+K e r`. One command is one undo step, however many carets it touched. The `*` of a modified buffer follows the history, not a counter: undo (or redo) back to the text that was loaded or last saved and the `*` goes away; undo past that point, or make a new edit after undoing, and it is back.

### Copy, cut and paste

A selection that runs past the end of a line includes that line's newline, and it is drawn as one extra selected cell after the text, so an empty line inside a selection shows that it is selected.

`Ctrl+C`, `Ctrl+X` and `Ctrl+V` copy, cut and paste; `Alt+K e c`, `e x` and `e v` are the same. A copy takes one selection per line when there are several. A paste with as many lines as carets gives each caret its own line (a final newline does not count as another line); any other paste puts the whole text at every caret. A paste is one undo step, and `\r\n` becomes `\n`.

In the terminal, the ordinary clipboard is a register inside the editor: `Ctrl+V` pastes it, and a copy or cut also sends the text to the terminal's own clipboard through OSC 52 where the terminal allows that. The terminal's own paste shortcut (usually `Ctrl+Shift+V`) pastes the system clipboard and arrives as one bracketed paste, not as typing. To use the system clipboard from the editor itself, `Alt+K e s`: then `c` and `x` copy and cut to it (and to the register), and `v` asks the terminal for its clipboard and pastes the answer. Many terminals allow only writing or ask first; if there is no answer, nothing happens.

In the window, the clipboard is the system clipboard; `Alt+K e s` does the same as `Alt+K e`.

### The status bars

There are two kinds, and each says only what it is responsible for.

- **A pane's bar** (the row under each pane, a quiet band) says what the pane holds: on the left the file's name, the path relative to the root, with `*` when it has unsaved changes and `[CHANGED ON DISK]` when the file changed on disk while it had unsaved changes; on the right the caret's place and the size, then the file's language, line ending and tab width, and where the view is in the text, `12:6  59 lines  Zig  LF  Tab 4  45%` (line and column, both 1-based, the column counting characters, not display cells). The language is `Text` when the editor knows none; the line ending is `LF` or `CRLF`; `Tab 4` is the width of a tab. A file whose bytes were not valid UTF-8 when it was last read or saved also says `not UTF-8`, before the language. The last field is always three characters, so what is left of it stays still: `All` when every line is in view, `Top` or `Bot` at an end, else the share of the lines outside the view that are above it (`45%`, ` 7%`). In a pane too narrow for all of it, the tab width is left out first, then the language, then the line ending.
- **The window's bar** (the last row) has no background: it sits at the bottom as plain text, in both editors. On the left it says the root folder with the home folder written as `~` and the branch after a colon (`~/code/lcod:dev`; the folder alone when there is no branch), then the language server's diagnostic under the caret (`error: ...`, `warning: ...`, `info: ...` or `hint: ...`) and the debugger's last message (`stopped at ...`); a message of the editor's own (`saved`, `not found`, ...) replaces those until the next key. On the right it says the states that are on, as small coloured words: `3 carets`, `SELECT`, `REC`, `find 2/7` (a search is active; this is the current match), the buffer's number `[2/3]`, and `LEADER` while a chord is in progress. A prompt takes this row.

The terminal editor takes its chrome colours — the caret's line, the status bar, the selection, search matches, the line numbers and those small labels — from the terminal's own background and foreground when the terminal says them (most do), so the look follows the terminal's theme, and keeps following it if the theme changes while the editor runs. When the terminal does not answer, or with `NO_COLOR`, the chrome is plain, like vi: reverse video, the palette's own colours and no tint. The window's colours are its own and do not follow the terminal. It draws the box-drawing and block characters itself, so lines and blocks join from one row to the next whatever the font. The window's title is `lcod - ` and the root folder (with `~` for the home folder, as the status bar writes it), and it follows the root when you change it.

| `LEADER` | A leader chord is in progress |

## 4. The leader and the command palette

The leader is `Alt+K`; `Ctrl+K` works too, where Alt is awkward in a terminal. After the leader, plain letters still walk the tree, one per level: they are the fast way. The selection can also be walked with `Up` and `Down` (they wrap round the ends), entered with `Right` or `Enter` (`Enter` runs an action as its letter would; `Right` only opens menus), left with `Left` or `Backspace` (one level, and out of the chord from the first menu), and left entirely with `Esc`. A letter that is not in the current list leaves it too without doing anything. The letter is what that key types on your layout, so the chords work on a Spanish or German keyboard as well as a US one.

While the chord walks, a which-key list is drawn at the bottom. Its header is a trail of the menus entered so far (`Alt+K › text › case`) and the keys that move in the list, one row per key, and `>` after a key that opens another level. Actions that do not apply right now are dim and do nothing. Each row also says what pressing it does, and a row that opens another level lists what is in it, in order; the details start in one column. A row whose action has a direct key (section 5) shows that key before its description, for example `Ctrl+Z  Undo`.

The command palette lists every editor action that applies right now and, beside them, the shell's own actions. An entry shows its keys in a column first, then its description: the direct key and the chord, such as `Ctrl+S, Alt+K f s`, or only the one it has (`Alt+K g` for Go to line); an action with neither shows just the description. The header says how many entries match out of all of them, for example `Run  und   1/3`, and how to use the list. The list is always the same height, twelve rows, whether everything matches or nothing does; it scrolls to keep the selected entry in view. Some actions have no chord (plain movement, and the keys for the completion list) and are shown without one.

| Key | What it does |
|---|---|
| `F1` or `Alt+P` | Open the command palette |
| `Alt+K p` | Open the command palette |
| `Ctrl+Shift+P` | Open the command palette in the window; in a terminal only when the terminal reports Shift with Ctrl |
| Type | Narrow the list; it matches letters in order, best match first |
| `Up`, `Down`, `PageUp`, `PageDown` | Move the selection |
| `Enter` | Run the selected action |
| `Backspace` | Remove the last character of the query |
| `Ctrl+U` | Clear the query |
| `Esc` | Close the palette |

### The chord tree

This is every chord that follows the leader, in the order the tree lists them. "Shell" means the host does it (a picker, a prompt, the clipboard, quitting); "editor" means it is an action in the editor's catalog.

The tree is organized by what a command acts on. `files` is opening, saving and reloading files and changing the root; `buffers` is the buffer picker and moving between or closing buffers; `edit` is everyday work on the text and the clipboard, with undo, redo, select all, collapse and the lines operations; `text` is the built-in text tools that work on a selection: case, sort lines, sequences, trimming, indent, outdent and comment; `search` is find, replace, next, previous, clear and search in files; `go to line` is a single chord on its own; `language` is the language server, `debug` the debugger and `changes (git)` the walk over changed lines; `recording` is the macro recorder; and `v`, `p` and `q` stay at the top for selection mode, the command palette and quitting.

| Chord | Action | What it does | Kind |
|---|---|---|---|
| `Alt+K f f` | Find file... | List the project's files. | shell |
| `Alt+K f b` | Browse files... | Open the file picker (a file browser). | shell |
| `Alt+K f p` | Open path... | Ask for a path to open. | shell |
| `Alt+K f s` | Save | Write the current buffer to its file; refuses if the file changed on disk. | editor |
| `Alt+K f a` | Save as... | Ask for a file name and save the buffer there. | shell |
| `Alt+K f o` | Save over changes on disk | Write the current buffer even though the file changed on disk. | editor |
| `Alt+K f r` | Reload from disk | Read the file again, if the buffer has no unsaved changes. | editor |
| `Alt+K f v` | Discard changes and reload | Read the file again, throwing away unsaved changes. | editor |
| `Alt+K f c` | Open settings file | Open `settings.zon`, creating it with every setting as a commented example if it is not there. | editor |
| `Alt+K f l` | Save all | Write every buffer that has a file and unsaved changes. | editor |
| `Alt+K f d` | Change root directory... | Ask for a new root directory. | shell |
| `Alt+K f e` | Recent files... | List the files opened recently, most recent first, to open one (kept between sessions). | shell |
| `Alt+K f t` | Recent directories... | List the root directories used recently, most recent first, to make one the root (kept between sessions). | shell |
| `Alt+K f y p` | Copy file path | Copy the current file's full path. | shell |
| `Alt+K f y y` | Copy file relative path | Copy the current file's path from the root. | shell |
| `Alt+K f w` | Toggle disk checks | Look at the open files on disk now and then, or stop (the dot at the bottom right). | editor |
| `Alt+K b b` | Buffers... | Show the open buffers in a picker. | shell |
| `Alt+K b n` | Next buffer | Switch to the next buffer, in the order they were opened. | editor |
| `Alt+K b p` | Previous buffer | Switch to the previous buffer, in the order they were opened. | editor |
| `Alt+K b c` | New buffer | Open a new, empty buffer. | editor |
| `Alt+K b d` | Close buffer | Close the current buffer; the last one is replaced by an empty one. | editor |
| `Alt+K b a` | Close all buffers | Close every buffer, asking about each unsaved one; an empty buffer is left. | shell |
| `Alt+K b o` | Close other buffers | Close every buffer but this one, asking about each unsaved one. | shell |
| `Alt+K b u` | Close saved buffers | Close every buffer that has no unsaved changes. | shell |
| `Alt+K e c` | Copy | Copy the selection to the editor's clipboard. | shell |
| `Alt+K e x` | Cut | Cut the selection to the editor's clipboard. | shell |
| `Alt+K e v` | Paste | Paste the editor's clipboard at the carets. | shell |
| `Alt+K e d` | Delete selection | Delete what is selected; carets that select nothing are left alone. | editor |
| `Alt+K e u` | Undo | Undo the last change, at every caret it touched. | editor |
| `Alt+K e r` | Redo | Redo the change that was undone. | editor |
| `Alt+K e a` | Select all | Select the whole text. | editor |
| `Alt+K e k` | Collapse to one caret | Keep only the newest caret and clear the selection. | editor |
| `Alt+K e l d` | Duplicate lines | Copy the lines the carets touch below them. | editor |
| `Alt+K e l k` | Delete lines | Remove the lines the carets touch. | editor |
| `Alt+K e l u` | Move lines up | Swap the lines the carets touch with the line above. | editor |
| `Alt+K e l j` | Move lines down | Swap the lines the carets touch with the line below. | editor |
| `Alt+K e s c` | Copy to the system clipboard | Copy the selection to the system clipboard (and the editor's). | shell |
| `Alt+K e s x` | Cut to the system clipboard | Cut the selection to the system clipboard (and the editor's). | shell |
| `Alt+K e s v` | Paste from the system clipboard | Paste the system clipboard; the terminal asks for it. | shell |
| `Alt+K t c u` | Upper case | Change the selected text to upper case. | editor |
| `Alt+K t c l` | Lower case | Change the selected text to lower case. | editor |
| `Alt+K t c t` | Title case | Change the selected text to title case. | editor |
| `Alt+K t s a` | Sort lines ascending | Sort the lines each selection spans, A to Z. | editor |
| `Alt+K t s d` | Sort lines descending | Sort the lines each selection spans, Z to A. | editor |
| `Alt+K t n n` | Number sequence | Write 1, 2, 3, ... at the carets, top to bottom. | editor |
| `Alt+K t n l` | Letter sequence | Write A, B, C, ... at the carets, top to bottom. | editor |
| `Alt+K t t` | Trim trailing spaces | Remove trailing spaces and tabs from every line a selection touches. | editor |
| `Alt+K t i` | Indent lines | Put a tab's worth of spaces at the start of the lines the carets touch. | editor |
| `Alt+K t o` | Outdent lines | Take one level of indentation off the lines the carets touch. | editor |
| `Alt+K t m` | Toggle comment | Comment or uncomment the lines the carets touch. | editor |
| `Alt+K s f` | Find... | Open the find bar. | shell |
| `Alt+K s n` | Next match | Select the next match of the search, wrapping around. | editor |
| `Alt+K s p` | Previous match | Select the previous match of the search, wrapping around. | editor |
| `Alt+K s r` | Replace... | Ask for the replacement of the current match. | shell |
| `Alt+K s a` | Replace all... | Ask for the replacement of every match. | shell |
| `Alt+K s c` | Clear search | Forget the search and stop highlighting its matches. | editor |
| `Alt+K s s` | Search in files... | Ask for text to find in the project's files. | shell |
| `Alt+K s e` | Replace in files... | Ask for text to find in the project's files, then what to replace it with. | shell |
| `Alt+K g` | Go to line... | Ask for a line and column. | shell |
| `Alt+K l c` | Complete | Ask the language server for completions at the caret. | editor |
| `Alt+K l h` | Hover | Show what the language server says about the place under the caret. | editor |
| `Alt+K l d` | Go to definition | Open where the name under the caret is defined. | editor |
| `Alt+K l f` | Format document | Format the whole file as the language server does; one undo step. | editor |
| `Alt+K l v` | Format selection | Format the lines the selection touches as the language server does; one undo step. | editor |
| `Alt+K l x` | Code actions | List what the language server can do here, and apply the chosen one. | editor |
| `Alt+K l r` | Find references | List every place the name under the caret is used, and open one. | editor |
| `Alt+K l o` | Document symbols | List the functions, types and fields of this file, to open one. | editor |
| `Alt+K l e` | Diagnostics... | List the language server's errors, warnings and hints of every open file, errors first, to open one. | shell |
| `Alt+K l n` | Rename symbol | Ask for the new name of the name under the caret in a prompt (`Esc` cancels); files other than the current one are left unsaved. | editor |
| `Alt+K l b` | Go back | Return to where the last jump to a definition came from. | editor |
| `Alt+K l a` | Toggle completion as you type | Ask for completions while typing (off at first, not remembered). | editor |
| `Alt+K l s` | Syntax colours... | Pick how much the terminal editor colours and which hues, from a list that says what each colours. | shell |
| `Alt+K l l` | Languages... | List the languages with the state of their servers; `Tab` offers their health check and what to copy. | shell |
| `Alt+K c b` | Go to matching bracket | Move each caret next to a bracket or a quote to its partner, on the same side of it. | editor |
| `Alt+K c s` | Select bracket pair | Select from a bracket or a quote next to each caret to its partner, both included. | editor |
| `Alt+K c e` | Expand selection | Grow each selection to the next larger piece of the syntax tree. | editor |
| `Alt+K c r` | Shrink selection | Undo the last expansion of the selection. | editor |
| `Alt+K d b` | Toggle breakpoint | Set or remove a breakpoint on the caret's line. | editor |
| `Alt+K d s` | Launch configurations... | List the configurations of `.lcod/launch.zon` to start one; with no file, offer to create one or to run the language's default. | shell |
| `Alt+K d r` | Start debugging | Start what `F5` would: the configuration used last, the default one, or the only one. | editor |
| `Alt+K d c` | Continue | Run on to the next breakpoint. | editor |
| `Alt+K d n` | Step over | Run to the next line of this function. | editor |
| `Alt+K d i` | Step into | Run to the first line of the call on this line. | editor |
| `Alt+K d o` | Step out | Run until this function returns. | editor |
| `Alt+K d x` | Stop debugging | End the program and the debugging. | editor |
| `Alt+K d l` | Breakpoints... | List the breakpoints of the open files, to open one. | shell |
| `Alt+K h n` | Next change | Go to the next changed stretch of lines against the last commit. | editor |
| `Alt+K h p` | Previous change | Go to the previous changed stretch of lines against the last commit. | editor |
| `Alt+K h r` | Revert change | Put the committed lines back over the changed stretch the caret is in (one undo step; nothing to revert says so). | editor |
| `Alt+K h f` | Changed files... | List the files that differ from the last commit (`M` modified, `A` added, `D` deleted, `R` renamed, `?` untracked, `U` conflicted), to open one. | both |
| `Alt+K h d` | Diff view | Show the current file against its last commit in the right dock (the same as `Alt+2`): each changed stretch with three lines of context. | both |
| `Alt+K h h` | Changes... | List the changed hunks of the open files against the last commit, to open one. | shell |
| `Alt+K r r` | Start recording | Record the commands that follow. | editor |
| `Alt+K r s` | Stop recording | Stop recording. | editor |
| `Alt+K r p` | Play recording | Run the recorded commands again. | editor |
| `Alt+K w h` | Split pane left | Show the focused pane's view in a new pane on the left; the new pane takes the focus. | shell |
| `Alt+K w j` | Split pane down | Show the focused pane's view in a new pane below it; the new pane takes the focus. | shell |
| `Alt+K w k` | Split pane up | Show the focused pane's view in a new pane above it; the new pane takes the focus. | shell |
| `Alt+K w l` | Split pane right | Show the focused pane's view in a new pane on the right; the new pane takes the focus. | shell |
| `Alt+K w s` | Resize panes | Move the focused pane's edges with the arrows until `Esc`. | shell |
| `Alt+K w f h` | Focus pane left | Give the focus to the pane on the left. | shell |
| `Alt+K w f j` | Focus pane down | Give the focus to the pane below. | shell |
| `Alt+K w f k` | Focus pane up | Give the focus to the pane above. | shell |
| `Alt+K w f l` | Focus pane right | Give the focus to the pane on the right. | shell |
| `Alt+K w m h` | Exchange pane left | Trade places with the pane on the left. | shell |
| `Alt+K w m j` | Exchange pane down | Trade places with the pane below. | shell |
| `Alt+K w m k` | Exchange pane up | Trade places with the pane above. | shell |
| `Alt+K w m l` | Exchange pane right | Trade places with the pane on the right. | shell |
| `Alt+K w m m` | Move pane | Choose a place for the focused pane with the arrows; `Enter` moves it, `Esc` leaves it. | shell |
| `Alt+K w d l` | Left dock | Show or hide the left dock (the files tree); showing it gives it the focus. | shell |
| `Alt+K w d r` | Right dock | Show or hide the right dock (the agent and the diff view); showing it gives it the focus. | shell |
| `Alt+K w d b` | Bottom dock | Show or hide the bottom dock; showing it gives it the focus. While a debug session runs it holds the debug pane; it is empty otherwise. | shell |
| `Alt+K w o l` | Send dock to the left | Move what the focused dock holds to the left dock; the focus follows. | shell |
| `Alt+K w o r` | Send dock to the right | Move what the focused dock holds to the right dock; the focus follows. | shell |
| `Alt+K w o b` | Send dock to the bottom | Move what the focused dock holds to the bottom dock; the focus follows. | shell |
| `Alt+K w c` | Close pane | Close the focused pane's view; the file stays open. | editor |
| `Alt+K w n` | Next pane | Give the focus to the next view, in the order the views were made. | editor |
| `Alt+K w p` | Previous pane | Give the focus to the previous view, in the order the views were made. | editor |
| `Alt+K w t` | Open terminal | Open a shell in a new pane below the focused one, in the window only. | shell |
| `Alt+K w i` | Lock terminal input | Give the focused terminal every key, lcod's own included, until `Ctrl+Shift+Delete`. | shell |
| `Alt+K a i` | Bigger text | Make the buffer text one pixel bigger in the window (not the shell's). | shell |
| `Alt+K a o` | Smaller text | Make the buffer text one pixel smaller in the window. | shell |
| `Alt+K a r` | Reset text size | Put the buffer text back to the `font_size` setting in the window. | shell |
| `Alt+K a t` | Themes... | List the window's built-in themes and theme files, and switch to one. | shell |
| `Alt+K a l` | Reload theme | Read the current theme again from its file, to see a change without restarting. | shell |
| `Alt+K v` | Selection mode | Toggle selection mode: moves extend the selection until it is turned off. | editor |
| `Alt+K p` | Command palette | List every action that applies now. | shell |
| `Alt+K q` | Quit | Quit; asks about each unsaved buffer first. | shell |

The pane chords are in the shared host code, and both editors draw the panes (the window's look is below). `Alt+W` (the palette's "Pane mode") puts the keys in a pane
mode for one key: an arrow splits the focused pane that way (the new pane takes the focus), `w` closes it, `m` starts the move mode, `s` turns on the resize mode, `d` the docks mode (below),
`Shift` and an arrow trade places with the neighbour that way, and `Esc` cancels. The mode lists its keys over the bottom rows, like the list `Alt+K` shows (headed `Alt+W`; `Alt+W › Resize` and `Alt+W › Move` in the other two modes), and takes the next key, so it is never
typed. In the move mode the arrows step through the places the focused pane can take: on another pane's left, in its place (they trade), on its right, above
it or below it. `Enter` moves it there and `Esc` leaves it where it was; every other key is swallowed. The place chosen is shown while you step: the window
draws the target pane and the exact half as the drag's preview, the terminal draws a box saying `Move here` in the middle of it. The pane keeps the focus,
and in the window a terminal's pane moves the same way. With a dock focused it says the dock moves with `Alt+Shift+1/2/3`; with one pane it says there is
nothing to move. The resize mode (`Alt+W s`, or the leader's `Alt+K w s`) keeps the arrows: each one moves the focused pane's edge that way (by 50
thousandths in the terminal, a step in the window), and `Esc` ends it. The mouse drags a seam between two panes to move it.
`Alt+Left`, `Alt+Right`, `Alt+Up` and `Alt+Down` move the focus to the neighbouring pane, and at the edge of the panes into an open dock (nothing at the edge of the window); a click gives the focus to the pane
under the pointer, and the wheel scrolls the pane under it. There are at most 16 panes in the terminal and 8 in the window. With one pane and no dock open these keys do nothing.

`Alt+B` is the buffer mode, listed the same way (headed `Alt+B`): `d` closes the current buffer, `a` all of them, `o` all the others, `u` the ones with no unsaved changes, `s` saves, `w` saves all, `c` opens a new one, `l` lists them, and `n` and `p` step through them with the mode staying on until another key. Closing all or the others asks about each unsaved buffer in turn (`s`, `d`, `Esc`); `Esc` stops there, and what was already closed stays closed. The same three commands are `Alt+K b a`, `b o` and `b u`. In a terminal pane, `Alt+B` goes to the program.

The docks mode (`Alt+W d`, headed `Alt+W › Docks`) stays on until `Esc`, like the resize mode: `1`, `2` and `3` show or hide the left, right and bottom dock (as `Alt+1`, `Alt+2` and `Alt+3` do), `n` and `p` step the focused dock's tabs, `o` and then `1`, `2` or `3` sends the focused dock's tabs to that side (the first `Esc` backs out of the send), and the arrows move the focus between the docks and the panes. `l` lists the panels you can show (`f` Files, `a` Agent, `d` Diff, `b` Debug), each with the dock it is in and whether it is the tab shown there: its letter shows that panel, opens its dock with the focus and ends the mode, and `Esc` goes back to the docks mode.

Each pane has its own status bar, on the row under it and as wide as it: with one pane that is the row above the window's bar, and panes side by side have their bars on
that same row. When panes are stacked, the upper pane's bar is the line between them, so there is no separate border there. A pane's bar says only its own file (see "The status bars"); the messages and the `LEADER` badge are in the window's bar, and the other panes' bars are dimmer. The vertical lines between panes side by side have the status
bars' colour, so the bars and the seams read as one frame.

### The docks

A **dock** is an area against the left, right or bottom edge of the window, outside the tree of panes. Both editors have the same three docks, **all hidden when the editor starts**, and each holds **tabs**: the **left** dock holds the **files tree**, the **right** dock the **agent** (section 9c) and the **diff view** (section 10), and the **bottom** dock the **debug pane** (section 9). A dock with more than one tab draws a strip of their names on its first row (the shown one bright) and the panel below it. The terminal draws a dock on the terminal's own background, like the buffer views, set apart by the seams; the window draws it as a rounded, bordered surface like a pane, with its tabs in the title strip, and a dock without the focus is dimmed by `pane_dim` as a pane without it is. In the window a dock's inner divider is dragged with the mouse, with the resize cursor over it, and a click on a tab shows it.

| Key | What it does |
|---|---|
| `Alt+1`, `Alt+2`, `Alt+3` | Show or hide the left, right and bottom dock. Showing a dock gives it the focus; hiding the focused dock gives the focus back to the pane that had it. |
| `Alt+,`, `Alt+.` | The focused dock shows its previous or next tab (with no dock focused, the first open dock that has several). Terminal only as keys; the window has the chords below and the mouse. Neither key needs a symbol that is an AltGr combination on a Spanish layout. |
| `Alt+K w d p`, `Alt+K w d n` | The same, through the leader: previous and next tab. |
| `Alt+K f x` | Show the files tree, with the cursor on the current file, or hide it. |
| `Alt+Shift+1`, `Alt+Shift+2`, `Alt+Shift+3` | Send what the focused dock holds (all its tabs) to the left, right or bottom dock; the two docks trade. In the terminal on a US layout these arrive as `Alt+!`, `Alt+@` and `Alt+#`; on other layouts the shifted digit is another character and the key cannot be told, so use `Alt+K w o l`, `Alt+K w o r` or `Alt+K w o b`. The window reports the digit with Shift, so the keys work there. |
| `Alt+K w d l`, `Alt+K w d r`, `Alt+K w d b` | The same as `Alt+1`, `Alt+2` and `Alt+3`, through the leader: these work on every layout. |
| `Alt+K w o l`, `Alt+K w o r`, `Alt+K w o b` | The same as `Alt+Shift+1`, `Alt+Shift+2` and `Alt+Shift+3`, through the leader. |
| `Alt+Left`, `Alt+Right`, `Alt+Up`, `Alt+Down` | Move the focus between panes and docks: from a pane with no neighbour that way, into the open dock beyond that edge; from a dock, to the panes or the dock that lies that way. A closed dock is never a target. |
| `Esc` | Leave a focused dock: it stays open and the focus goes back to the pane that had it (a click in a pane does the same). |
| `Alt+W s`, `Alt+K w s` | In the resize mode the arrows move the focused dock's inner edge: the arrow from the dock toward the panes makes it bigger, the opposite one smaller; the other axis does nothing. |

While a dock has the focus, **no text is typed into any buffer**: printable keys, `Enter`, `Backspace`, `Delete` and a paste are swallowed. The leader, the palette, the Alt chords above and `Esc` still work. A click in a dock gives it the focus; a click in a pane gives the focus to that pane and takes it from the dock.

### The files tree

`Alt+1` (or `Alt+K f x`) shows the project in the left dock: folders first, then files, each by name, the `.git` folder left out. The cursor starts on the file you are editing and, while the tree has no focus, **follows the buffer** you switch to (`f` turns that off). Everything git sees is marked at the right edge: `M` modified, `A` added, `?` untracked, `R` renamed, `!` conflicted, and `D` for a file git deleted, which stays in the list where it was, struck as deleted (it cannot be opened); a folder that holds any of these has a dot. What git ignores is hidden, and `i` shows it dimmed. The tree **follows the disk**: a file made, removed or changed outside the editor, or by a `git` command, appears in the open folders and in the marks by itself (the folders shown open are watched; git's status is asked at most every three seconds).

| Key | What it does |
|---|---|
| Up, Down, PageUp, PageDown, Home, End | Move the cursor. |
| Right | Open the folder; on an open one, go into it. |
| Left | Close the folder; on a file or a closed one, go to its folder. |
| Enter | Open the file (the focus goes to the panes) or open or close the folder. In the window a click does the same. |
| `i` | Show or hide what git ignores. |
| `c` | Close every folder. |
| `r` | Show the current file (opens the folders above it). |
| `f` | Follow the current buffer, or stop following it. |
| `n` | Make a file: in the folder under the cursor (opened), or beside the file under it. The prompt has the folder filled in; a name with `/` makes the folders above it. The new file opens. |
| `N` | Make a folder, the same way. |
| `m`, `F2` | Move or rename what is under the cursor (the prompt starts with its path; editing it to another folder moves it). Open buffers of the moved files follow them. |
| `d`, `Delete` | Delete what is under the cursor after the prompt `Delete (type y to confirm)` is answered with `y`. A folder goes with everything in it, and the deletion is **not** put in a trash. A buffer open on a deleted file stays, and says its file is gone. |

Nothing is ever overwritten (a name that exists says so), and the `.git` folder, the project's root and paths outside the project are refused. A project that is itself inside a folder git ignores (a scratch checkout) shows everything as not ignored. The tree's own keys are letters, so while it has the focus they are not typed into any buffer; `Esc` leaves it.

In the window the panes are tiles: a gap between them and round the window, rounded corners and a border, with the pane's own status bar at its
bottom; the panes that do not have the focus are dimmed (`pane_dim`, 30 percent at first; `pane_focus_border = true` also highlights the focused pane's border), and the lists and the prompt are drawn over the panes, across the whole window. A pane's divider is dragged with the
mouse (the pointer turns into a resize arrow over it). A pane's **controls** show at its top right corner when the pointer comes near the pane's top: the grab handle (three dots) to move it, then split down, split right and close. Press the handle and drag, and the pane that would be taken as the drop target is previewed: let go over the middle of another pane to trade places with it, or near its edge to put the pane beside it; let go anywhere else and it stays. The moved pane has the focus. The two splits take the focus and act on that pane, and the close does too; the close of the last file pane is faded and does nothing, and a terminal's close is always live. With one pane and no dock open the window looks as it always did (no gap, no border), but its pane has the same controls. The gap, the corner radius, the border's width and the height of the controls are
settings (`pane_gap`, `pane_radius`, `pane_border`, `pane_grab`, in pixels, and `pane_dim`, `pane_focus_border`: section 12).

The window draws two text sizes. `font_size` is the buffer's: the text, the gutter, the carets and selections and the line marks (breakpoints, the execution line, changed lines), and it is what sets how many rows and columns the editor shows. `shell_font_size` is the editor's own chrome: the pane bars and the window's bar, the lists (the which-key list, the pickers, the palette), the prompts, the hover box and the text of the completion list. Both are in logical pixels, 13 by default, and both are settings (section 12). `Ctrl+=`, `Ctrl++`, `Ctrl+keypad plus`, `Ctrl+-`, `Ctrl+keypad minus` and `Ctrl+0` change only the buffer's size, one pixel a step within 8 to 48, for the session; the chords are `Alt+K a i`, `a o` and `a r`, and the palette has "Bigger text", "Smaller text" and "Reset text size". Nothing in the window's chrome changes size with them, and the terminal editor ignores both settings and says the terminal's font is the terminal's.

The which-key list uses a few shorter labels than the palette; for example `Alt+K f b` appears there as `browse files...`.

### Terminal panes

The window can show a terminal beside the files. The terminal editor does not (you are already in one) and answers these chords with `terminal panes are a window editor feature`. `Alt+K w t` opens a shell in a new pane below the focused one, and the pane takes the focus. The shell is `$SHELL`, or `/bin/sh` when it is not set (`%COMSPEC%`, or `cmd.exe`, on Windows), started in the editor's root. Splitting while a terminal has the focus (an arrow in the `Alt+W` mode, or `Alt+K w h`, `w j`, `w k`, `w l`) opens another terminal on that side; `Alt+arrows` move the focus out of it and back, a click in a terminal gives it the focus and a click in a file pane takes it away. The wheel over a terminal scrolls its history while the program has not requested mouse reporting; when it has, wheel events go to the program. Typing returns a scrolled-back view to the live screen. A press on the cells starts a selection: one click selects by cells, two (in the same cell within 400 ms) by a word, three by a line, and a drag extends it; Shift+press extends the selection the pane already has. A word takes the whole run between delimiters, so a path or a URL comes whole; a line takes the row, and a row wrapped by the width comes back as one line. Dragging above or below the grid scrolls its history one row a turn and the selection grows with it. `Ctrl+Shift+C`, `Alt+K e c` or the palette's "Copy" puts the selection on the clipboard and the bar says `copied N characters`; with nothing selected it says `nothing selected to copy` and leaves the clipboard alone. A terminal's text cannot be cut. There is no copy on select and no middle-click paste. Copying a selection of very old rows after the history has filled can show other text, because the history shifts its oldest rows away. Wheel events reach a program that asks for mouse reporting; button presses, releases and motion still select and scroll the pane.

A terminal starts **unlocked**: the leader (`Alt+K`), `Alt+W`, the `Alt+` arrows and digits, the text size keys and the other lcod chords are lcod's, and every other key is the program's, `Ctrl+C`, `Ctrl+Q`, `Esc` and the function keys included. `Ctrl+Shift+Delete` locks the focused pane and unlocks it again (it is never sent; `Alt+K w i` locks too). Locked, every key goes to the program except it, `Ctrl+Shift+V` (paste) and `Ctrl+Shift+C` (copy). A locked pane shows a small orange dot in its top right corner, and nothing else marks it; while the pane's controls show, the dot moves just left of them. `Ctrl+Shift+V`, and `Alt+K e v`, paste the clipboard to the program; `Ctrl+Shift+C` (and `Alt+K e c`) copy the selection, while cut says a terminal's text cannot be cut.

`Alt+K w c`, and the palette's "Close pane", end the program and close the pane. The pane also closes when the shell exits. Quitting the editor closes every terminal, which ends the programs still running in them; there is no question first yet. The terminal's background and its default text colour are the theme's, not the emulator's, and its cells are the buffer font's; it fills its pane (it has no status bar). A terminal pane has the same controls as a file pane: its grab handle drags it like any other pane, its splits open another terminal, and its cross closes it (`Alt+K w c` does the same); `Alt+W m` moves it with the keyboard like any pane. When a program is running in the terminal, the first close only warns: close again to end it (typing into the terminal or leaving the pane cancels that; on Windows it closes at once). `Ctrl+Shift+Delete` does nothing in a file pane. A build with `-Dterminal=false` has no emulator: opening a terminal says so and adds no pane.

Not yet: button and motion mouse reporting to programs (wheel reporting is done); keeping terminals in the session; and asking before a quit ends a running program.

### The window's themes

The window ships two themes, `dark` and `light`; `.theme` in `settings.zon` chooses one (section 12). Every other theme is a file `themes/<name>.zon` next to `settings.zon` (a `themes` folder beside the file, wherever the settings file is), and `.theme = "<name>"` chooses it. The folder is read at startup: the names are the file names without `.zon`, and a folder or a dot file is not a theme.

A theme file is a Zig object literal like the settings file. It names a built-in `.base` to start from (`dark` when it says nothing) and gives only what differs; an unknown field is ignored. Colours are `"#rrggbb"` or `"#rgb"` strings (each digit of the short form is doubled, so `"#f80"` is `"#ff8800"`). The fields are the base colours `.background`, `.foreground` (derived from the base when the file does not name one) and `.accent`; the syntax colours `.syntax_keyword`, `.syntax_string`, `.syntax_number`, `.syntax_function`, `.syntax_type` and `.syntax_operator`, and `.comment` (the colour of comments, line numbers and other dim text), which are optional — a theme that names no syntax colour keeps the shared hue table, and one that names no comment keeps the derived dim colour; the surface steps `.window_step`, `.gutter_step`, `.status_step`, `.popup_step`, `.current_line_step`, `.border_step`, `.grab_step` and `.selection_step`, each `-0.5` to `0.5` (a positive step raises a surface towards the foreground, a negative one recesses it); and the readability minimums `.min_text`, `.min_dim` and `.min_mark`, each `1` to `21`. For example:

```zig
.{
    .base = "dark",
    .background = "#101820",
    .accent = "#f80",
    .syntax_keyword = "#ff8f40",
    .comment = "#8a939e",
    .status_step = 0.05,
    .min_text = 5.5,
}
```

A syntax or comment colour is used as it is when it reads on every surface it is drawn on (the pane, the caret's line and the selection for a syntax colour; the pane, the gutter, the lists and the status bar for a comment). A colour that does not read is moved in lightness only — its hue stays — just enough to reach the minimum, lighter on a dark theme and darker on a light one, so the readability rule applies to the theme's own colours as it does to the derived ones.

A bad file — not valid `.zon`, a colour that is not hex, a `.base` that is not a built-in, a step or a minimum outside its range, a file over 64 KiB or one that nests too deep — is named in one line with its place when the parser knows it (`themes/night.zon:3:5: ...`). The window says so and keeps the theme it had; it never applies half a theme. The same is true of a theme the setting names that cannot be had: the window starts in `dark` and says why. A theme file named like a built-in is listed and read once, as the built-in.

`Alt+K a t` opens the theme picker: the built-in `dark` and `light`, then the theme files found in the `themes` folder, with the one in force marked `current` and selected at first. Type to narrow the list, move with Up and Down, Enter to switch; Esc closes it without changing anything. The palette has the same entry ("Themes..."). `Alt+K a l` re-reads the theme in force from its file (or the built-in, which has no file), so a theme file edited while the editor runs can be seen without restarting; it re-reads the theme only, not `settings.zon`. The terminal editor answers both chords with `themes are a window editor feature`.

### Changed chords since 0.0.1a

Several chords moved to make the tree easier to remember: the text tools now live together under `text`, and search under `search`. Chords that do not appear here did not change.

| Old | New | What moved |
|---|---|---|
| `Alt+K c u`, `Alt+K c l`, `Alt+K c t` | `Alt+K t c u`, `Alt+K t c l`, `Alt+K t c t` | Case changes, under `text` |
| `Alt+K s a`, `Alt+K s d` | `Alt+K t s a`, `Alt+K t s d` | Sort lines, under `text` |
| `Alt+K n n`, `Alt+K n l` | `Alt+K t n n`, `Alt+K t n l` | Sequences, under `text` |
| `Alt+K t` | `Alt+K t t` | Trim trailing spaces |
| `Alt+K e i`, `Alt+K e o`, `Alt+K e m` | `Alt+K t i`, `Alt+K t o`, `Alt+K t m` | Indent, outdent and comment, under `text` |
| `Alt+K g f`, `g n`, `g p`, `g r`, `g a`, `g c`, `g s` | `Alt+K s f`, `s n`, `s p`, `s r`, `s a`, `s c`, `s s` | The search menu moved from `g` to `s` |
| `Alt+K g l` | `Alt+K g` | Go to line is one chord now |
| `Alt+K u`, `Alt+K y`, `Alt+K a`, `Alt+K x` | `Alt+K e u`, `Alt+K e r`, `Alt+K e a`, `Alt+K e k` | Undo, redo, select all and collapse, under `edit` |
| `Alt+K f f`, `Alt+K f k`, `Alt+K b l` | `Alt+K f b`, `Alt+K f f`, `Alt+K b b` | The file browser is `f b`, quick open (the file finder) is `f f`, the buffer picker is `b b` (changed after 0.0.3a) |

Note that `Alt+K s a` used to sort lines ascending and now means replace all; sorting is `Alt+K t s a`.

## 5. Keys that are not chords

These are the direct bindings, the keys you press without the leader. `Shift` with an arrow, `Home`, `End`, `PageUp` or `PageDown` extends the selection instead of moving the caret. The which-key list shows them beside the action they run, and the command palette in a column before the action's description, so a key can be found there when it is not remembered.

### Movement and selection

| Key | What it does |
|---|---|
| `Left`, `Right` | One character left or right |
| `Up`, `Down` | One line up or down, keeping the display cell |
| `Home`, `End` | Start or end of the line |
| `PageUp`, `PageDown` | One screen up or down |
| `Ctrl+Left`, `Ctrl+Right` | Start of the word before, or end of the word after |
| `Ctrl+Home`, `Ctrl+End` | Very start or very end of the text |
| `Shift` + a movement | Extends the selection to where the movement would go |
| `Ctrl+A` | Select all |
| `Esc` | Back to one caret and no selection; also leaves a dock (giving the focus back to its pane), leaves a chord, dismisses a hover box, or ends a search |

Moving up from the first line goes to the very start of the text; moving down from the last line goes to the very end. Vertical movement keeps the display cell, so a short line in between does not lose the column.

### Deleting

| Key | What it does |
|---|---|
| `Backspace` | Delete the character before the caret, or the selection |
| `Delete` | Delete the character after the caret, or the selection |
| `Ctrl+Backspace`, `Alt+Backspace` | Delete back to the start of the word before the caret |
| `Ctrl+Delete`, and `Alt+Delete` in the terminal | Delete forward to the end of the next word |

A word is a run of letters, digits, `_` or non-ASCII characters; the end of a line is its own step.

### Lines and indentation

| Key | What it does |
|---|---|
| `Tab` | Insert a tab's width of spaces (four by default; section 12), or indent the lines a multi-line selection touches |
| `Shift+Tab` | Outdent the lines the carets touch |
| `Alt+Shift+Up`, `Alt+Shift+Down` | Move the lines the carets touch up or down |
| `Alt+K e l d` | Duplicate the lines the carets touch |
| `Alt+K e l k` | Delete the lines the carets touch |
| `Alt+K t i`, `Alt+K t o` | Indent or outdent |
| `Alt+K t m` | Toggle line comments |
| `Ctrl+/` | Toggle line comments in the terminal only (see the table below) |

The comment prefix depends on the file name: `//` for `.zig`, `.zon`, `.c`, `.h`, `.cc`, `.cpp`, `.hpp`, `.rs`, `.go`, `.js`, `.jsx`, `.ts`, `.tsx`, `.mjs`, `.java`, `.cs`, `.swift`, `.kt`, `.dart`, `.scala`, `.php` and `.jsonc`; `#` for `.py`, `.sh`, `.bash`, `.toml`, `.yml`, `.yaml`, `.rb`, `.nix`, `.conf`, `.mk`, `.pl` and `.r`, and for the file names `Dockerfile`, `Makefile`, `CMakeLists.txt` and `.gitignore`; `;` for `.el`, `.lisp` and `.clj`; `--` for `.lua`, `.sql`, `.hs` and `.elm`; `%` for `.tex`. The extension is compared without regard to case, and a file name is the whole base name, so `CMakeLists.txt.bak` is of no known kind. A file of any other kind, or a buffer with no file, has no comment prefix and the command does nothing. The command works on the lines the carets touch, not only the line of one caret: over a multi-line selection every line gets the prefix at the smallest indentation among them, or, when every one of them already has it, the prefix (and one space) is removed from all of them; blank lines are left alone.

### Go to line

`Ctrl+G`, or `Alt+K g`, asks for a line. `12` goes to line 12, column 1; `12:5` goes to line 12, column 5. The numbers are 1-based; anything else is refused with `not a line`. A line or column past the end is clamped to the text.

### Find and replace

`Ctrl+F` opens the find bar on the status row. It starts with the selected text when that is one line of at most 200 bytes, otherwise with the previous query. The search follows the typing: matches are highlighted, the current one is selected, and the bar shows where you are (`Find 2/7`).

| Key | What it does |
|---|---|
| `Ctrl+F`, `Alt+K s f` | Open the find bar |
| `Enter` | Select the next match; the bar stays open |
| `Esc` | Close the bar and keep the matches highlighted |
| `F3`, `Shift+F3` | Next or previous match, also with the bar closed |
| `Alt+C` | In the bar: match case on or off |
| `Alt+W` | In the bar: whole words only on or off |
| `Alt+R` | In the bar: regular expression on or off (also in search in files) |
| `Ctrl+R` | Ask what to replace the current match with |
| `Alt+K s a` | Ask what to replace every match with |
| `Alt+K s c` | Clear the search and its highlights |
| `Esc` when no bar is open | Dismiss a hover box first, then end the search; a further `Esc` collapses the carets |
| `Ctrl+U` | Clear the prompt line; `Ctrl+A` and `Ctrl+E` go to its start and end |

Case is smart by default: case is ignored until the query contains an upper-case letter. Replace needs an active search; with none it says `nothing to replace: search first (Ctrl+F)`. A replacement may be empty, which deletes the match. Replace all is one undo step.

`Alt+K s e` replaces across the project's files. It asks for the text to find and then, in a second prompt, for what to replace it with; the find bar's options apply to the query as they do in search in files (`Alt+C`, `Alt+W`, `Alt+R`, and the title shows them). An empty text, a pattern that does not compile, or a text that occurs nowhere closes the prompts with a message instead of asking for the replacement. Every file with a match is edited in a buffer, one undo step per file, and the buffers are left unsaved: nothing is written to disk until `Alt+K f l` saves them all. At most 100 files are touched; more than that says so and changes nothing.

`Alt+R` makes the query a regular expression, in the find bar and in search in files; the bar shows `.*` while it is on, and the options always read case (`Aa`), word (`word`), regex (`.*`). The syntax is small and does not backtrack:

| Syntax | What it matches |
|---|---|
| `.` | any one character except a line break |
| `[a-z]`, `[^x]` | one character in the set, or not in it |
| `\d`, `\w`, `\s` | a digit; a letter, digit or `_`; a space, tab or line break (ASCII) |
| `\b` | a word boundary |
| `^`, `$` | the start or the end of a line |
| `*`, `+`, `?`, `{n,m}` | repeat the previous item (greedy); also `{n}` and `{n,}` |
| `*?`, `+?`, `??`, `{n,m}?` | the same repetitions, lazy |
| `\|` | either side |
| `(...)`, `(?:...)` | a capturing group, and a group that does not capture |
| `(?i)`, `(?s)`, `(?m)` | from here on: ignore case, let `.` match a line break, make `^`/`$` match lines (on by default); `(?-i)`, `(?-s)`, `(?-m)` take one back |
| `(?is)`, `(?i-s)` | several at once, and some taken back |
| `(?i:...)`, `(?-m:...)` | the flags for that group only (it does not capture) |

Matching is leftmost, and greedy before lazy and left before right at the same place. A flag holds from where it is written to the end of its group, and a scoped group `(?i:...)` puts the flags back afterwards. The `i` flag starts from the case mode (smart case, `Aa`), `s` starts off and `m` starts on. Case folding is ASCII only, and there is no lookaround and no backreferences: the engine never backtracks. An invalid pattern says `(invalid pattern)` in the bar and finds nothing. An empty match is not shown, so `a*` finds the runs of `a`, not the gaps between them. With a pattern, a replacement may use `$1`..`$9` for its groups, `$0` for the whole match and `$$` for a dollar sign; without one the replacement is literal. Whole words still apply to a pattern.

### Multiple carets

`Ctrl+Alt+Up` adds a caret on the line above the newest one, and `Ctrl+Alt+Down` on the line below; the new caret keeps the display cell. `Esc` goes back to the newest caret alone, and `Alt+K e k` does the same.

Typing, `Backspace`, `Delete`, `Enter` and `Tab` act at every caret, and one command is one undo step. The status bar shows how many carets there are. A copy takes one selection per line; a paste with as many lines as carets gives each caret its own line, and any other paste puts the whole text at every caret. Carets that touch merge.

### Selection mode

`Alt+K v` turns selection mode on and off. While it is on, every movement extends the selection; turn it off to move the caret again. `Shift` extends the selection whether the mode is on or not. `Esc` collapses to one caret and turns the mode off. A plain click also leaves one caret.

### Terminal vs window

Most keys are the same. These are the differences.

| What | Terminal (`lcod`) | Window (`lcod-desktop`) |
|---|---|---|
| Toggle comment | `Ctrl+/`, or `Alt+K t m` | `Alt+K t m`; the window has no slash key |
| Delete word backward | `Ctrl+Backspace` only when the terminal reports it, else `Alt+Backspace` | `Ctrl+Backspace` or `Alt+Backspace` |
| Delete word forward | `Ctrl+Delete` or `Alt+Delete` | `Ctrl+Delete` |
| Command palette | `F1`, `Alt+P` or `Alt+K p`; `Ctrl+Shift+P` only when the terminal reports Shift with Ctrl | `F1`, `Alt+K p` or `Ctrl+Shift+P` |
| Clipboard | An editor register; `Ctrl+C` also writes OSC 52 where allowed; `Alt+K e s` for the system clipboard | The system clipboard; `Alt+K e s` is the same as `Alt+K e` |
| Paste from another program | The terminal's paste shortcut, arriving as one bracketed paste | `Ctrl+V` |
| Wheel | Three lines per turn, with a burst of turns added up | Three lines per wheel step |
| Text size | Nothing: the terminal's font is the terminal's | `Ctrl+=`, `Ctrl++` or `Ctrl+keypad plus` bigger; `Ctrl+-` or `Ctrl+keypad minus` smaller; `Ctrl+0` back to the setting |
| Docks | Left, right and bottom, with tabs: `Alt+1/2/3`, `Alt+Shift+1/2/3`, `Alt+,`/`Alt+.`, `Alt+K w d`/`w o` | Left, right and bottom, with tabs: the same keys and chords (no `Alt+,`/`Alt+.`: use `Alt+K w d n/p` or click the tab) (`Alt+Shift+1/2/3` works here too) |

A terminal can be unable to tell some keys apart. Without a keyboard protocol, `Ctrl+Backspace` usually arrives as a plain `Backspace`, and `Ctrl+Shift` plus a letter arrives as `Ctrl` plus that letter. In those terminals, use `Alt+Backspace` for a word back, and use the chord (`Alt+K ...`) or the command palette for anything that depends on `Ctrl+Shift`. The chord and the palette are the reliable way.

## 6. The mouse

A left click places the caret. `Shift`+click extends the selection from the current anchor to the click and is never treated as a multi-click. A click is placed by display cell: the left half of a wide character lands before it, the right half after it, and the same holds for a tab.

Two clicks in the same place within 400 ms select the word (or the run of blanks or punctuation) under the pointer; a third selects the whole line, its newline included; a fourth starts again at one click. Dragging with the button down extends the selection to the pointer; in the terminal, a drag below the text keeps extending to the last row. Releasing the button ends the drag.

The wheel scrolls the view three lines per turn without moving the carets, and stops at the ends of the text. Typing or running a command brings the primary caret back into view. When the pointer is over the hover box, the wheel scrolls the box instead of the text.

A line longer than the text area scrolls sideways so the caret stays in view, with a few cells of margin kept between the caret and the edge; `Home` and `End` still go to the line's real ends, and a click lands on the display cell under the pointer. Soft wrap is not there yet.

## 7. Text tools

Each text tool works on every selection or caret at once, and each change is one undo step.

| Tool | Chord | What it does |
|---|---|---|
| Upper case | `Alt+K t c u` | Change the selected text to upper case |
| Lower case | `Alt+K t c l` | Change the selected text to lower case |
| Title case | `Alt+K t c t` | Change the selected text to title case |
| Sort lines ascending | `Alt+K t s a` | Sort the lines each selection spans, A to Z |
| Sort lines descending | `Alt+K t s d` | Sort the lines each selection spans, Z to A |
| Number sequence | `Alt+K t n n` | Write 1, 2, 3, ... at the carets, top to bottom |
| Letter sequence | `Alt+K t n l` | Write A, B, C, ... at the carets, top to bottom |
| Trim trailing spaces | `Alt+K t t` | Remove trailing spaces and tabs from every line a selection touches |
| Indent lines | `Alt+K t i` | Put a tab's worth of spaces at the start of the lines the carets touch |
| Outdent lines | `Alt+K t o` | Take one level of indentation off the lines the carets touch |
| Toggle comment | `Alt+K t m` | Comment or uncomment the lines the carets touch |
| Start recording | `Alt+K r r` | Record the commands that follow |
| Stop recording | `Alt+K r s` | Stop recording |
| Play recording | `Alt+K r p` | Run the recorded commands again |

Case changes need a selection and use ASCII case mapping only. Sorting works on the lines each selection spans and compares their bytes; a selection inside one line has nothing to sort. A sequence replaces the selections at the carets, in text order. Trimming touches every line a selection covers, and a line touched by two carets is trimmed once.

Recording records the commands that follow, including typing, movement and the text tools; actions the host does itself, such as opening a file, a picker or the palette, are not recorded. Starting a new recording replaces the previous one. Replay runs the recorded commands in order. The status bar shows `REC` while recording.

## 8. Languages

### Syntax colours

The language is chosen by the file name; a file whose name has no extension at all can also be chosen by a `#!` line at its start (see below). In both editors the file is coloured by tree-sitter, and the colours follow your typing while the parser catches up.

| File name | Language |
|---|---|
| `.zig`, `.zon`, `build.zig.zon` | Zig |
| `.c`, `.h` | C |
| `.json`, `.jsonc` | JSON |
| `.md`, `.markdown` | Markdown |
| `.py`, `.pyi`, `.pyw` | Python |
| `.cs`, `.csx` | C# |
| `.sql` | SQL |
| `.js`, `.mjs`, `.cjs`, `.jsx` | JavaScript |
| `.ts`, `.mts`, `.cts` | TypeScript |
| `.tsx` | TSX |
| `.html`, `.htm` | HTML |
| `.css` | CSS |
| `.yml`, `.yaml` | YAML |
| `.toml`, `Cargo.lock` | TOML |
| `.sh`, `.bash`, `.zsh`, `.bashrc`, `.bash_profile`, `.bash_login`, `.bash_logout`, `.bash_aliases`, `.profile`, `.zshrc`, `.zshenv`, `.zprofile`, `.zlogin` | Shell |
| `.rs` | Rust |
| `.go` | Go |
| `.cpp`, `.cc`, `.cxx`, `.hpp`, `.hh`, `.hxx`, `.ipp`, `.tpp`, `.inl` | C++ |
| `.java` | Java |
| `.kt`, `.kts` | Kotlin |
| `.dockerfile`, `Dockerfile`, `Containerfile` | Dockerfile |
| `.mk`, `.mak`, `Makefile`, `makefile`, `GNUmakefile` | Makefile |
| `.xml`, `.csproj`, `.fsproj`, `.vbproj`, `.props`, `.targets`, `.svg`, `.xaml`, `.xsl`, `.xslt`, `.plist`, `.resx`, `.nuspec` | XML |
| `.lua` | Lua |
| `.php`, `.phtml` | PHP |
| `.rb`, `.rake`, `.gemspec`, `Gemfile`, `Rakefile` | Ruby |
| `.swift` | Swift |
| `.hs`, `.lhs` | Haskell |
| `.ml` | OCaml |
| `.mli` | OCaml interface |
| `.ex`, `.exs` | Elixir |
| `.proto` | Protocol Buffers |
| `.nix` | Nix |
| `.ps1`, `.psm1`, `.psd1` | PowerShell |
| `.glsl`, `.vert`, `.frag`, `.comp` | GLSL |
| `.scss` | SCSS |
| Anything else | Plain text |

A whole file name in the table wins over an extension. Shell files are chosen by their name too, the startup files among them (`.bashrc`, `.profile`, ...), and so are `Makefile`, `makefile`, `GNUmakefile`, `Dockerfile`, `Containerfile`, `Gemfile` and `Rakefile`.

A file whose name has no extension at all (`deploy`, `configure`, `.envrc`) takes its language from a `#!` line instead: `#!/usr/bin/env python3` is Python, `#!/bin/sh` is Shell, `#!/usr/bin/env -S python3 -u` is Python (the first word after `env` that is not an option or a `NAME=value` assignment), and a trailing version is ignored (`python3.11`, `lua5.4`). The interpreters known are `python`, `pypy`, `node`, `nodejs`, `deno`, `bun`, `sh`, `bash`, `zsh`, `dash`, `ksh`, `ash`, `lua`, `luajit`, `php` and `ruby`; any other, or no `#!` line, leaves the file plain. A file name with an extension that says nothing, such as `notes.txt`, stays plain even with a `#!` line. The colours and the language server follow the shebang, and typing or deleting it changes both at once.

A `.h` file is C: C++ headers are `.hpp`, `.hh` and `.hxx`. XML covers the XML-shaped files as well as `.xml`: `.csproj`, `.fsproj`, `.vbproj`, `.props`, `.targets`, `.svg`, `.xaml`, `.xsl`, `.xslt`, `.plist`, `.resx` and `.nuspec`. Makefile, PowerShell and GLSL are coloured only: they have no server by default. `.ml` and `.mli` are two grammars of the same OCaml package: the interface grammar colours `.mli`, and both start `ocamllsp`.

Markdown is coloured by two grammars: the block one (headings, list and quote markers, fences and the text around them) and the inline one inside each paragraph (code spans and links). A fenced block is coloured as the language its info string names — `python`, `js`, `sh`, `c++`, `yml`, and the other names the editor knows — and a fence with no language or one it does not know stays plain. YAML front matter is coloured as YAML, TOML front matter as TOML, and a block of HTML as HTML. HTML is coloured as HTML; what a `<script>` element holds is coloured as JavaScript and what a `<style>` element holds as CSS. Bold and italic are not coloured (the themes have no group for them), and the injections of other grammars are not done yet (the inline grammar's HTML tags and LaTeX blocks, and the JSDoc, regular-expression and tagged-template injections of the code languages).

In the terminal editor the colours are the terminal's own palette (red, green, yellow, blue, magenta, cyan and the grey of comments), so they follow the terminal's theme. Two choices say how: the **density**, how much is coloured, and the **variant**, a number that says which hue each part gets.

| Density | What is coloured |
|---|---|
| `quiet` (the default) | Keywords, strings, numbers and constants, and comments (dim grey, italic) |
| `rich` | Those, and functions, types and operators |
| `none` | Only comments |

| Variant | keyword | string | number | function | type | operator |
|---|---|---|---|---|---|---|
| 1 (the default) | red | green | magenta | yellow | blue | red |
| 2 | blue | green | magenta | yellow | cyan | red |
| 3 | yellow | green | magenta | blue | cyan | red |
| 4 | cyan | yellow | magenta | green | blue | red |
| 5 | red | green | yellow | blue | magenta | cyan |
| 6 | green | yellow | red | magenta | blue | cyan |

Variant 1, the default, is arranged to resemble the Ayu themes: the keyword is warm, the function yellow and the type blue. The actual colours are the terminal theme's own.

Under `quiet` only the first three columns apply. Set it with the environment variable `LCOD_SYNTAX`, as `quiet`, `rich`, `none`, or a density and a variant, `rich:3` (case does not matter; an unknown value means `quiet:1`; `none` has no variant). While the editor runs, `Alt+K l s` opens a list of every style (`quiet:1` to `quiet:6`, `rich:1` to `rich:6`, `none`), each with what it colours and the current one marked; Enter picks it. The command palette also has **Syntax colours: next density** and **Syntax colours: next variant**. The status bar says what the style is now (`syntax colours: rich:3`); that choice is not remembered, so put the variable in your shell's startup file, or `.syntax` in `settings.zon` (section 12), to keep it. The window editor does not read it: its colours are its own. `NO_COLOR` still turns all colour off.

Extensions are compared without regard to case. A file over 2 MiB is not coloured. A buffer with no file is plain.

### Brackets, quotes and structure

The `code` chords (`Alt+K c`) and the editor's marks use the structure of the code. They need no setting.

**The pair next to the caret.** When the caret is next to a bracket or a quote, both delimiters of the pair are marked: bold and underlined in the terminal, a bar under each in the window. Next to means the byte after the caret, or else the byte before it, so a caret just inside or just outside either delimiter finds it. The mark is drawn for the primary caret only. The pairs are `()`, `[]`, `{}`, `<>`, `""`, `''` and backticks.

- With a language (a file whose name the editor knows, section 8), the pairs come from the syntax tree. A bracket inside a string or a comment is not a bracket, so it has no partner and the real one skips it. `a < b` and `a >> 1` have no pair, because the `<` and `>` there are operators; `<stdio.h>` in C is a pair. While the tree is not ready (the first moments of a big file) the text is read instead, as below.
- Without a language, for a file over 2 MiB, or before the first parse is done, the text is read: a bracket pairs with the next one of its own kind, counting nesting; a quote pairs within its line, and a backslash escapes it; `<` and `>` pair only on one line; and a partner more than 64 KiB away is not found.

**`Alt+K c b`, go to the matching bracket,** moves every caret next to a pair to its partner and keeps its side: a caret just outside the opener goes just outside the closer, and one just inside goes just inside, so pressing it twice returns. **`Alt+K c s`, select the bracket pair,** selects from the opener to the closer, delimiters included. Carets that are not next to a pair stay where they are.

**`Alt+K c e`, expand the selection,** grows each selection to the next larger piece of the syntax tree, for each caret: from a name to the arguments inside the call's parentheses, then the parentheses, then the whole call, the statement, the block, up to the whole text. Pressing it again goes up one step. **`Alt+K c r`, shrink the selection,** goes back down the same steps, as long as nothing else was done in between; after typing, moving or any other command, the steps are forgotten. Selections that grow into each other become one, and shrinking gives them back. It needs a language: in plain text it does nothing.

**Enter** indents the new line from the structure when the file has a language. Inside a bracket pair it is one level in from the line where that pair opens, which is not always the line above: after a call that went over several lines, the next statement is indented as the block is. Between `{` and `}` the closer goes on its own line. At the top level there is no indentation. In a comment or a string the line keeps its own indentation and no more. Without a language, or while the tree is not ready, Enter keeps the line's indentation and adds one level after an opening bracket, as before.

**Typing a closer** (`)`, `]` or `}`) on a line that has only blanks before the caret moves it to the indentation of the line where its bracket opens, so a block closes in line with its start. It is one undo step, and it needs a language. It does nothing in a comment or a string, after other text on the line, when nothing is open, or when the text is pasted.

**Typing an opener or a quote closes it.** `(`, `[` and `{` type their closer too, with the caret between; so do `"`, `'` and a backtick. It happens where what follows leaves room for the pair: the end of the text or of the line, a space, a tab, a comma, a semicolon, or a closer. A quote does not pair inside a word (after a letter, a digit, `_` or a non-ASCII character), so `don't` and `a'` stay as typed, and it does not pair right after the same quote (`""` and then `"` is just a third quote). In a Rust file a `'` right after `<` or `&` is a lifetime, so it stays as typed instead (`fn f<'a>`, `&'static str`). Which quotes are quotes at all follows the kind of file, read from its extension. A backtick pairs only where it quotes something: markdown's inline code span, JavaScript and TypeScript's template strings, Go's raw strings, and shell and SQL quoting; in the other code kinds (Zig, the C family, Rust, Java, C#, Python, Ruby, Lua, Swift, Kotlin, and the JSON, TOML and YAML data formats) it is typed as it is, and one already after the caret is not stepped over there either. A single quote does not pair in markdown or in Emacs Lisp, Lisp, Scheme, Clojure, OCaml and Haskell, where it is prose punctuation (`don't`) or a symbol (`'expr`, a type variable's `'a`); a quote already after the caret is still stepped over there. Wrapping a selection works in every kind, and so does the pairing in a file of a kind the editor does not know (and in a file with no name). With a language, nothing pairs in a comment or a string. Typing the closer or the quote when it is already right after the caret steps over it instead of typing it again; `)`, `]` and `}` do that when their opener is before the caret. Over a selection, an opener or a quote surrounds it instead (the selection stays, one byte in, and typing another one wraps it again). Backspace between the two halves of an empty pair deletes both. Each of these is one undo step. There is no setting to turn it off yet.

### The language server

A server is started for a language the first time a file of that language is opened, if the program is on the `PATH` and runs in the project root. It is not started again if it is not installed, and a server that dies is not restarted. Servers are optional: a missing one leaves the editor plain; the colours stay.

| Language | Server | Variable to replace it |
|---|---|---|
| Zig | `zls` | `LCOD_LSP_ZIG` |
| C | `clangd` | `LCOD_LSP_C` |
| JSON | none: highlighting only | `LCOD_LSP_JSON` names one |
| Markdown | `marksman server` | `LCOD_LSP_MARKDOWN` |
| Python | `pyright-langserver --stdio` | `LCOD_LSP_PYTHON` |
| C# | `csharp-ls` | `LCOD_LSP_C_SHARP` |
| SQL | none: highlighting only | `LCOD_LSP_SQL` names one |
| JavaScript | `typescript-language-server --stdio` | `LCOD_LSP_JAVASCRIPT` |
| TypeScript | `typescript-language-server --stdio` | `LCOD_LSP_TYPESCRIPT` |
| TSX | `typescript-language-server --stdio` | `LCOD_LSP_TSX` |
| HTML | `vscode-html-language-server --stdio` | `LCOD_LSP_HTML` |
| CSS | `vscode-css-language-server --stdio` | `LCOD_LSP_CSS` |
| YAML | `yaml-language-server --stdio` | `LCOD_LSP_YAML` |
| TOML | `taplo lsp stdio` | `LCOD_LSP_TOML` |
| Shell | `bash-language-server start` | `LCOD_LSP_BASH` |
| Rust | `rust-analyzer` | `LCOD_LSP_RUST` |
| Go | `gopls` | `LCOD_LSP_GO` |
| C++ | `clangd` | `LCOD_LSP_CPP` |
| Java | `jdtls --jvm-arg=-Djava.import.generatesMetadataFilesAtProjectRoot=false` | `LCOD_LSP_JAVA` |
| Kotlin | `kotlin-language-server` | `LCOD_LSP_KOTLIN` |
| Dockerfile | `docker-langserver --stdio` | `LCOD_LSP_DOCKERFILE` |
| Makefile | none: highlighting only | `LCOD_LSP_MAKE` names one |
| XML | `lemminx` | `LCOD_LSP_XML` |
| Lua | `lua-language-server` | `LCOD_LSP_LUA` |
| PHP | `intelephense --stdio` | `LCOD_LSP_PHP` |
| Ruby | `solargraph stdio` | `LCOD_LSP_RUBY` |
| Swift | `sourcekit-lsp` | `LCOD_LSP_SWIFT` |
| Haskell | `haskell-language-server-wrapper --lsp` | `LCOD_LSP_HASKELL` |
| OCaml | `ocamllsp` | `LCOD_LSP_OCAML` |
| OCaml interface | `ocamllsp` | `LCOD_LSP_OCAML_INTERFACE` |
| Elixir | `elixir-ls` | `LCOD_LSP_ELIXIR` |
| Protocol Buffers | `protols` | `LCOD_LSP_PROTO` |
| Nix | `nil` | `LCOD_LSP_NIX` |
| PowerShell | none: highlighting only | `LCOD_LSP_POWERSHELL` names one |
| GLSL | none: highlighting only | `LCOD_LSP_GLSL` names one |
| SCSS | `some-sass-language-server --stdio` | `LCOD_LSP_SCSS` |

JavaScript, TypeScript and TSX share one program, but each language starts its own copy of it: a `.ts` and a `.tsx` file open together run two servers. C and C++ share `clangd` the same way: each language starts its own copy. OCaml and OCaml interface share `ocamllsp` the same way. JSON, SQL, Makefile, PowerShell and GLSL have no server by default, so there is nothing to replace, but their variables name one and switch it on. The variable is a command line, split at spaces.

A missing server changes nothing else: the editor keeps working without diagnostics, completion, hover, definitions, references, rename, code actions or formatting.

### The list of languages

`Alt+K l l` (or the palette's **Languages...**) lists every language of the table, one row each, in the table's order: its name, then what its server is doing, and (when open buffers use it) how many. The state is `servers off` when `LCOD_NO_LSP` is set, `highlighting only` for a language with no server (SQL, for instance: this is not an error), and otherwise the server program's name with `not found` (not on `PATH`), `found` (on `PATH`, not started), `running`, `failed to start` or `stopped`. A row therefore reads `Python  pyright-langserver: running  2 open` or `Rust  rust-analyzer: not found`. The list is how the editor says a missing program out loud: a missing server is never an error anywhere else.

Type to narrow the list, Up and Down to move, `Enter` to see the health check of the selected language, and `Esc` to close the list. `Tab` on a row opens a small menu: **Check health** always; **Copy server command** when the language has one (it puts the command line, as the editor runs it, on the clipboard and says `copied server command`); **Copy install hint** when the table has a hint (it says `copied install hint`). Their letters are `h`, `s` and `i`; a letter, or `Up` and `Down` with `Enter`, does the action and goes back to the list, and `Esc` (or Left) goes back without doing anything.

The health check is a list titled `<language>: health`, one row per fact, with `ok`, `warn`, `bad` or `info` after it. It says whether the syntax is in this build; the server command in force and where it came from (the language table or `LCOD_LSP_<NAME>`); whether the program is on `PATH` and, when it is not, the table's install hint. When there is one, `runs from {path}` names the copy the editor would run, and `{n} more on PATH behind it (which -a {program})` warns that other copies of the same name are behind it: a stale copy earlier on `PATH` is how a good one stops working (`which -a` lists them all). The check then says the server's state this session and, for one that failed to start or stopped, the first line it wrote on its standard error (`server said: ModuleNotFoundError: No module named 'pyright'`): that line is usually the reason. While the server runs, the check shows the features it said in its `initialize` answer that it has (`can: ...`) and those it does not (`cannot: ...`), which explains why one command works with one server and does nothing with another. Last come the editor's other tools: the debugger (`LCOD_DAP`) and git, found on `PATH` or not, and `debugger: off (LCOD_NO_DAP)` and `git: off (LCOD_NO_VCS)` when those are switched off. The server's exit status is not shown, and on Windows its standard error is not read yet, so there the report stops at `server failed to start`. `Esc` in the check goes back to the list on the same row; `Enter` does nothing there.

In the terminal, diagnostics are underlined: errors and warnings with a curly underline, information and hints with a dotted one. In the window, each is a thin coloured bar under the text. A line with a diagnostic has a mark in the gutter's first column (where a breakpoint's dot is, when there is none): red for an error, yellow for a warning, blue for information and hints; it is a `!` or a dot in the terminal and a small square in the window. The message for the most serious diagnostic under the caret is shown in the status bar. A diagnostic is placed only while the text is still the text the server was told about.

Completion is asked for with `Ctrl+Space` or `Alt+K l c`, at one caret. (In a terminal, `Ctrl+Space` may arrive as `Ctrl+@`; both work.) The list appears under the word, or above its line when there is no room below. Up and Down move, `Enter` or `Tab` puts the selected completion in, and `Esc` closes the list. Typing narrows an open list by itself. Completion as you type is off at first and is not remembered: `Alt+K l a` toggles it, and the status bar says `completion as you type: on` or `off`. When it is on, a request is made after typing `.` or after typing the second character of a word.

Hover is `Alt+K l h`. The server's answer appears in a box beside the caret, up to 80 cells wide and 12 lines high. `Ctrl+Up` and `Ctrl+Down` scroll it a line, `Ctrl+PageUp` and `Ctrl+PageDown` a boxful, the wheel scrolls it when the pointer is over it, and `Esc` closes it. Moving the caret or changing the text forgets the answer; ask again. With nothing to say, the status bar says `nothing to say here`.

Go to definition is `F12` or `Alt+K l d`. The first definition the server returns is opened, the caret goes to it, and the place you came from is remembered. `Ctrl+Alt+Left` or `Alt+K l b` goes back; with nothing remembered it says `nowhere to go back to`. No definition gives `no definition found`.

Find references is `Alt+K l r`. The places the server returns for the name under the caret are listed like search in files, under the title `References` (`References (first N)` when there are more places than are listed): a row is the file (relative to the root when it is under it) and the line number, with the line's text. Up and Down move, Enter opens the place the selected row names with the caret on the name (the list stays open, as in search in files), and Esc closes the list. A name with no places says `no references found`. The list is what the server answered for the text it was told about: if the text changes before the answer comes, the answer is dropped. An answer that arrives while a prompt or another list has the keys is dropped too, with `references: close the prompt first`, so what you are typing is kept.

Format document is `Alt+K l f`. The server's edits for the whole file are applied as one undo step, so `undo` puts the text back in one move; the carets stay with the text they were on. A server without formatting answers with an error, and the status bar says `formatting failed: ...` with its message, leaving the text as it was. If the text is already formatted nothing changes and the status bar says `already formatted`. If you type between asking and the answer, the answer is not applied (`text changed while formatting: not formatted`): its positions would cut the wrong bytes.

Format selection is `Alt+K l v`. It asks the server to format the first selection that selects something (a plain caret is not a selection), and the answer is applied as for Format document: one undo step, the same notes, and an answer for a text that changed since the request is not applied. A selection that ends at the start of a line does not include that line; a backwards selection works the same as a forwards one. A save never waits for it: format on save is always the whole document. With no selection the command is not available.

Format on save (`.format_on_save = true` in `settings.zon`, section 12) makes a save ask the server to format the file first, so the formatted text is what is written. It is off at first, and it works only when there is a language server for the file and it is ready: with none, or one that is not ready, the save is written at once as always. While the answer is out the file on disk is not touched; a save waits for the server for at most five seconds, and one that is not answered by then is written unformatted (`formatting took too long: saved without it`), so a dead server never makes a save do nothing. A server that cannot format does not stop the save either: the status bar says `formatting failed: ...` and the file is written as it was. Typing while the save waits cancels the save and says so (`text changed while formatting: not saved`): nothing is written and the buffer keeps what you typed. The formatting is one undo step, as for Format document, and a second save while the first waits does not write twice. `save_overwrite`, `save_as`, reload and revert are not delayed.

Rename is `Alt+K l n`. The prompt (`Rename to`) starts with the name under the caret; type the new name and press `Enter`, or press `Esc` to cancel and change nothing. With no language server for the file the status bar says `no rename here: no language server for this file` and no prompt opens; with nothing under the caret it says `no name under the caret to rename`. The new name is not compared with the old one: `Enter` with the same name asks the server anyway (it usually answers with edits that change nothing). The server's edits are applied as one undo step per file, so `undo` in a file puts that file back in one move. Files other than the current one are edited in their buffers and left unsaved: save them when you are ready. A URI that is not a file, a file that cannot be opened, and an open buffer whose text changed since the server was told about it are skipped. The status bar says `renamed N places in M file(s)`, with `(unsaved)` when a file other than the current one changed and `(K skipped)` when some could not be done. If the text of the document changes between asking and the answer, nothing is applied (`text changed while renaming: not renamed`). A server that cannot rename answers with an error, and the status bar says `rename failed: ...` with its message; with nothing under the caret to rename it says `nothing to rename`.

Code actions are `Alt+K l x`. They ask the server what it can do for the selection, or at the caret when nothing is selected (`textDocument/codeAction`), and list the answers under the title `Code actions`: a row is the action's title, with its kind (`quickfix`, `refactor.extract`, ...) dimmed after it when it has one, and the action the server marks as preferred says `preferred` in the keys column. The rows keep the server's order; type to narrow the list, Up and Down move, `Enter` closes it and applies the selected action, and `Esc` closes it and applies nothing. The action's edits are applied as a rename's are: one undo step per file, and files that were not open are opened and left unsaved. Only actions that carry their own edit are listed: an action that is only a command, or that needs a second round trip (`codeAction/resolve`, which real servers use for many actions), is skipped, so some servers offer fewer actions than their own editor does. A list that arrives while a prompt or another list has the keys is dropped, with `code actions: close the prompt first`, so what you are typing is kept. A server that cannot answer sets `code actions failed: ...` with its message, and a text that changes before the answer comes sets `text changed while asking: no code actions`. Applying an action that was listed for an older text is refused (`text changed since the actions were listed: not applied`).

The language-server variables are `LCOD_NO_LSP` (any value keeps all servers off) and one per language, `LCOD_LSP_<NAME>`, where `<NAME>` is the language's name in capitals: `LCOD_LSP_ZIG`, `LCOD_LSP_C`, `LCOD_LSP_C_SHARP` for C#, `LCOD_LSP_JSON`, and so on for every language in the table above. Each is a command line whose words are separated by spaces, tabs or line breaks, to run another server for that language; a value with no words (empty or only blanks) keeps the language's default command. JSON, SQL, Makefile, PowerShell and GLSL have no server by default, so there is nothing to replace, but their variables name one and switch it on. The full list is in section 12.

## 9. Debugging

### Breakpoints

`F9` or `Alt+K d b` sets or removes a breakpoint on the caret's line. A breakpoint is a dot in the gutter. Breakpoints belong to their buffer and move with the lines as you edit; while a session is running, the adapter is told the current lines. If the adapter says it could not place one (the program has no code on that line), the dot is hollow while the session lasts; see "What is shown".

### Conditions and logpoints

A breakpoint can have a **condition**: the program then stops there only when the condition is true (the adapter evaluates it, so it is written in the language being debugged). A breakpoint with a **log message** is a **logpoint**: reaching it does not stop the program; the adapter prints the message, with any `{expression}` pieces in it evaluated, as a line of the debug console. A logpoint's message wins if it has a condition too.

The editor keeps each breakpoint's condition and log message with the breakpoint, so they follow its line through edits; taking the breakpoint off forgets them. The breakpoints list shows them, and the core tells the adapter on every sync. A condition or a message is limited to the same length as a watch (1024 bytes). The keys and prompts for setting them from the debug pane come with the pane's next unit; until then a host reaches them through `Command.debug_inspect` (`breakpoint_condition` and `breakpoint_log`).

### Starting, continuing and stepping

| Key | What it does |
|---|---|
| `F5` | Start debugging, or continue when the program is stopped |
| `Alt+K d r` | Start debugging: the same as `F5` when nothing is stopped |
| `Alt+K d s` | Launch configurations: choose one to start |
| `Alt+K d c` | Continue to the next breakpoint |
| `F10`, `Alt+K d n` | Step over: run to the next line of this function |
| `F11`, `Alt+K d i` | Step into: run to the first line of the call on this line |
| `Shift+F11`, `Alt+K d o` | Step out: run until this function returns |
| `Shift+F5`, `Alt+K d x` | Stop debugging |

Start reads `.lcod/launch.zon` under the root. `F5` starts the configuration used last in this session, else the one the file names as `.default`, else its only configuration; with several and none chosen, and with no file when `launch_default` is `ask` (the default), it opens the launch picker, below. A bad file says its line and starts nothing (`launch.zon:LINE:COLUMN: ...`), and a `launch_default` other than `ask` decides what happens with no file (below). `Alt+K d r` starts what `F5` would; `Alt+K d s` always opens the picker. The adapter starts in the root, every open buffer's breakpoints are given to it, and the program runs. Continue and the steps need a program that is stopped.

### The launch picker

`Alt+K d s` opens a list of the configurations of `.lcod/launch.zon`, and so does `F5` when it cannot choose one. A row is `name  language  program`, with the program as written (`main  zig  ${workspaceFolder}/prog`): the configurations for the current buffer's language come first, the others after, each group in the file's order, and a configuration with no language shows `any`. The file's default says `default` on its row, the configuration started last in this session `last used` (and `default, last used` when it is both). The last used is selected at first, else the default, else the first row. Typing narrows the rows, Up and Down move, `Enter` starts the selected configuration, and `Esc` closes the picker.

With no file, the picker offers `Run the built-in default for {language}` (from memory, writing nothing) and `Create .lcod/launch.zon for {language}` (writes the language's default, then shows its new row). A language with no built-in default has neither, and with nothing to offer the status bar says `no .lcod/launch.zon, and no default launch configuration for {language}` (or `for this file`).

`Tab` on a configuration opens its menu (letters `s`, `p`, `o`): `Start` (the same as `Enter`), `Copy program path` (the program as written, on the clipboard, saying `copied program path`) and `Open launch.zon` (opens `.lcod/launch.zon` under the root and closes the picker). The built-in and create rows have no menu. The picker closes before the chosen command runs, so a command that opens a prompt or a list of its own has the keys.

### What is shown

A breakpoint is a red dot in the terminal's gutter, or a small red square in the window's. When the adapter says it could not place a breakpoint (there is no code on that line, so the program will never stop there), the mark is hollow: a red `○` in the terminal, a red ring in the window, in the same colour. The line where the program is stopped gets a yellow `▶` in the terminal, and a yellow square plus a tinted row in the window. The caret moves to that line. The status bar carries the debugger's words: `starting debugger`, `stopped at breakpoint in main (a.zig:3)`, `exited with code 0`, or an error. A program that ends without ever stopping while some breakpoints had no code says why: `exited with code 0 without stopping: 2 breakpoints had no code (a.zig:8, a.zig:10)` (one is `1 breakpoint had no code`).

### The debug pane

While a session runs the bottom dock holds the **debug pane**, so its tabs sit where the dock is: Stack, Variables, Watch, Breakpoints, Console and Output. It opens by itself when the session begins (the focus stays in the buffer) and closes when the session ends, unless you had the dock open yourself, in which case it stays as you left it. `Alt+3` shows or hides it by hand and `Esc` leaves it (the dock stays open). `Tab` and `Shift+Tab` change the tab, Up and Down move through its rows, `Home`/`End` and the page keys go to the ends and by a page, and the cursor's row is marked while the dock has the focus.

The **Breakpoints** tab is the list of every breakpoint of the open files: the files in the order they were opened, the lines in order in each, as `● a.zig:8`, with a hollow dot for a breakpoint the adapter could not place while a session runs. `Enter` opens that file (it need not be the buffer you are in) and puts the caret on the line, the view following it. `Delete` takes the breakpoint off its line, without moving the caret or changing the buffer you are in; while a session runs, the adapter is told. An empty list says `no breakpoints (F9 toggles one)`. The list comes from the marks in the open buffers, not from the session: without one, every dot is solid, and the bottom dock (`Alt+3`) shows the pane with no session too (the other tabs say `not debugging`).

**Conditions and logpoints.** On a row of the Breakpoints tab, `c` asks for a **condition** (the program stops there only when it is true; the text is the adapter's expression, prefilled with the one it has, and an empty text clears it) and `l` for a **log message** (the breakpoint becomes a **logpoint**: it prints the message, with `{expression}` pieces evaluated, to the Console tab and does not stop). The row reads `◆ a.zig:3  if x > 3` or `◇ a.zig:5  log hit {x}`, and the gutter shows the same mark: a diamond for a conditional breakpoint, a hollow diamond for a logpoint (in the window the same shapes). They move with their line like the breakpoint, and are forgotten when it is removed. The adapter has to support them (`lldb-dap` does).

The other tabs are the stop's: Stack (Enter selects a frame; the caret and the execution mark go to it), Variables (Left and Right close and open a scope or a value), Watch (`a` adds an expression, Delete removes one), Console (`e` evaluates an expression; the answers stay) and Output (what the debugged program printed, also while it runs; with `.input = true` in its configuration, `i` or Enter types a line to it, see "Typing to the program").

### `.lcod/launch.zon`

The file is a Zig object literal, as `settings.zon` is: comments and trailing commas are fine, and the keys are the `.zon` form. It holds one or more configurations and, optionally, the name of the one `F5` runs without asking. Only `program` is required; `name`, `language`, `args`, `cwd`, `adapter` and `input` are optional.

```zig
.{
    // the configuration F5 runs without asking
    .default = "run",
    .configurations = .{
        .{
            .name = "run",
            .language = "zig",
            .program = "${workspaceFolder}/zig-out/bin/app",
            .args = .{ "--verbose" },
            .cwd = "${workspaceFolder}",
        },
        .{
            .name = "tests",
            .program = "${workspaceFolder}/zig-out/bin/app-tests",
        },
    },
}
```

`${workspaceFolder}` is the root folder. `${file}`, `${fileDirname}` and `${fileBasenameNoExtension}` are the current buffer's file: its absolute path, the folder it is in, and its name without the extension. A variable with nothing to stand for (the file's ones when the buffer has no file) and any other `${...}` stay as written; the core reads no environment, so there is no `${env:...}`. `cwd` defaults to the workspace folder and `name` to `launch`.

`language` is the language's tag from the language table (`zig`, `c`, `cpp`, `rust`, `c_sharp`, `javascript`, ...), and it chooses the debug adapter for that configuration; with none, the current buffer's language chooses it. `adapter` is a command line that replaces it (`.adapter = .{ "lldb-dap" }`), and `LCOD_DAP` replaces every adapter. Other keys are accepted and ignored.

A malformed file says `launch.zon:LINE:COLUMN: ...` with the first problem, a file with no configurations says `launch.zon: no configurations`, and a `.default` that names no configuration says so. A missing file is what `launch_default` decides about, below.

### Typing to the program

A debug adapter has no way to type to the program it runs, so a program that reads its standard input (a chat, a prompt) would wait for ever. Put `.input = true` in its configuration and the editor makes a named pipe, tells the adapter to give it to the program as its standard input, and lets you type to it from the debug pane: on the **Output** tab, `i` (or Enter) opens the prompt `Program input`, and Enter sends the line and a line break. The line is added to the output as you typed it, and the program's replies follow while it runs; the Output tab then keeps to its last line until you move up. An empty line is sent too. A line is at most 1024 bytes. The pipe is removed when the session ends.

Limits: it works with `lldb-dap` only (another adapter ignores the setting, and the line goes nowhere) and on Linux; input goes a line at a time, not key by key, so there is no Ctrl-C or Ctrl-D for the program; while the session lasts the program never sees the end of its input, so end a program that reads until then by a command of its own (`/quit`). When the program does not read, `the program is not reading its input` says that the pipe is full. `no program input: set .input = true in launch.zon` says the configuration did not ask for it.

### When there is no launch file

`F5` does what the `launch_default` setting says (section 12):

| Value | What `F5` does |
|---|---|
| `ask` (the default) | opens the launch picker, which offers to create one or to run the language's default |
| `create` | writes `.lcod/launch.zon` with the language's default and starts it (`created .lcod/launch.zon: check the program`) |
| `builtin` | runs the language's default from memory, writing nothing |
| `off` | says `no .lcod/launch.zon` |

The built-in default exists for Zig (`${workspaceFolder}/zig-out/bin/<root folder's name>`), Rust (`${workspaceFolder}/target/debug/<name>`, from the `[package]` table of `Cargo.toml`), C and C++ (`${workspaceFolder}/a.out`), Python (the current file, `${file}`) and C# (`bin/Debug/<framework>/<assembly>.dll` of a project, run in its folder). For C# the project is the `.csproj` of the nearest folder above the current file that has one; there is no default when that folder has several, when it is a library, when it gives no `TargetFramework` itself (one set in `Directory.Build.props` is not read) or when a value is an MSBuild property. A language without a debugger, and a buffer with no file or language, has none: `F5`, the create action and the built-in run say `no default launch configuration for <language>` (or `for this buffer`) and write nothing. A file is never written over one that is there (`.lcod/launch.zon already exists`). The create action and the built-in run are in the command palette as **Create launch.zon** and **Start debugging with the language's default**, and in the launch picker as its last rows.

### The adapter and its variables

A Zig program that does input or output is not stopped by `SIGIO`: Zig's `std.Io` wakes a blocked thread with that signal, and lldb stops on it by default, so without this every message sent or line read would stop the program in `std/os/linux/x86_64.zig`. For a configuration whose language is Zig (or, with none named, whose current buffer is Zig) the editor tells `lldb-dap` to pass `SIGIO` to the program without stopping, before it starts. A program in another language is left as lldb has it.

The adapter for a configuration is its language's (`lldb-dap` for Zig, C, C++ and Rust, `netcoredbg` for C#, `python3 -m debugpy.adapter` for Python, `python` on Windows), or the configuration's own `.adapter`. `LCOD_DAP` replaces every adapter's command line (split at spaces, tabs and line breaks; a value with no words keeps the default); `LCOD_NO_DAP` (any value) turns debugging off, and then starting says `debugging is off`. An adapter that is not installed says `debug adapter not found: <command>`.

Python is debugged with [`debugpy`](https://github.com/microsoft/debugpy), which has to be installed for the Python on the `PATH` (`python3 -m pip install debugpy`); start the editor from an activated virtual environment to use that one. Without it the status line says `debug adapter exited:` and Python's own reason. `F5` with no launch file does what `launch_default` says, and the built-in default runs the current file. Processes the program starts run normally but are not debugged: a breakpoint does not stop in them. Typing to the program (`.input`) does not work with it.

C# is debugged with `netcoredbg --interpreter=vscode`; its `.program` is the built `.dll`. Build with `dotnet build` first: the editor does not. Typing to the program (`.input`) does not work with it. `docs/LANGUAGE_SERVERS.md`, "Debugging C#", has the install command and a whole configuration.

## 9b. Markers

A marker is a line you mark for yourself, with an optional short note: a place to come back to, a reminder, a bookmark. It belongs
to the project, not to the file: the marks are kept in `.lcod/marks.zon` under the root, and a mark moves with its line when the
text above it changes, as a breakpoint does. Marks survive closing the file and the editor. A mark on a line that is deleted goes
with it. A file outside the root is kept by its absolute path; a mark of a file that is gone is kept, because the file may come
back. A mark is a small blue `▪` in the terminal's first gutter column, a small blue triangle in the window's (below the debugger's marks in priority: a breakpoint or the stopped line wins the column).

| Chord | What it does |
|---|---|
| `Alt+K m t` | Toggle a mark on the caret's line. |
| `Alt+K m n` / `m p` | Go to the next / previous mark of the project (across files; wraps). |
| `Alt+K m l` | List the marks (`a.zig:12  note  \| the line`); Enter goes to one. |
| `Alt+K m e` | Write the note of the mark on the caret's line (the mark is made when there is none). |
| `Alt+K m c` | Take off every mark of this file. |

The commands are in the command palette under the mark group:

| Palette name | What it does |
|---|---|
| Toggle mark | Put a mark on the caret's line, or take one off (with its note). |
| Next mark | Go to the next mark of the project, across files, wrapping at the end; with no marks it says `no marks`. |
| Previous mark | The same backwards. |
| Clear marks in this file | Take off every mark of the current buffer only. |

The mark list, the picker over it, and leader chords for these commands come with the next version; the core (the commands above,
the list, the file, and the marks that move with the text) is done. The palette and the commands are the same in both editors.

## 9c. The agent

The terminal editor and the window editor can run a coding agent that speaks ACP (Agent Client Protocol) in the first tab of the right dock (`Alt+2` or `Alt+K i o`; type, Enter sends, `Ctrl+U` clears the prompt, `Ctrl+C` or `Esc` stops a turn, `y`/`a`/`n` answer a question). lcod does not ship one: name it with
`LCOD_ACP`, for example `LCOD_ACP="opencode acp" lcod` (the agent needs its own login and settings).

- `LCOD_ACP_MODEL` asks the agent for a model when a session opens (`session/set_config_option` for opencode, `session/set_model` for agents that have `models`), by the name the agent uses (for opencode, `provider/model`, see `opencode models`); the pane says `model: ...` when it took it and why when it did not. Without it the agent uses its own choice, and the pane says which when it tells.
- `Alt+K i o` opens or hides the pane and gives it the focus; type and press Enter to send; `Esc` leaves the pane. `Alt+K i c` cancels the turn, `Alt+K i n` starts a new thread.
- The agent reads the editor through **`lcod-mcp`**, an MCP server `zig build` installs next to `lcod`. With `LCOD_ACP` set, the editor listens on a socket in
  `$XDG_RUNTIME_DIR/lcod/` (so that variable must be set to an absolute path) and gives the agent `lcod-mcp` when it opens a session. `LCOD_MCP` names another program.
- Read tools: `get_workspace`, `list_buffers`, `read_buffer` (including unsaved text), `get_selection`, `get_marks`, `get_changes` (the changed files and the changed lines against the last commit), `get_diagnostics`, `get_events` (which also says `marks_changed` when any mark is added, changed or removed: read `get_marks` again).
- The agent can leave marks of its own: `add_mark` (path, line, note, kind `todo`/`finding`/`question`/`change`/`warning`) and `remove_mark`, and change the status of its own with `set_mark_status` (`open`, `resolved`, `dismissed`). They go in the same list as yours (`get_marks` shows who made each, its kind and status), never on a line that already has a mark, and the agent can remove or change only its own. `.lcod/marks.zon` keeps the author. In the gutter an agent's mark is a purple diamond (a magenta `◆` in the terminal) where yours is a flag (`▪`), and the marks list (`Alt+K m l`) tags it `[agent name, kind]`.
- Choosing at run time: `Alt+K i a` lists the agent that runs and a few presets (opencode, Gemini CLI, Claude Code's adapter) and a row to type any ACP command line; Enter makes it the agent, the thread starts afresh, and the editor starts listening for its tools if it was not. `Alt+K i m` shows the models the agent offers as a list you can filter by typing (the one in use is selected; the last row types any id). With no session open it starts the agent, sends nothing, and the list opens when the agent has answered; pressed again while waiting it asks for an id instead. The model changes at once and is kept for new threads. `LCOD_ACP` and `LCOD_ACP_MODEL` only set what the editor starts with. The choice is saved in `agent.txt` next to the settings file (two lines, `command ...` and `model ...`) and comes back at the next start; `LCOD_ACP` and `LCOD_ACP_MODEL`, when set, win over it for that run.
- `propose_edit` (with `list_proposals` and `withdraw_proposal`) lets the agent propose a change to an open buffer. The bar says `N proposals`; `Alt+K i v` opens the oldest in the agent pane as a diff (`-` removed, `+` added; `PgUp`/`PgDn` scroll, `Esc` closes); there `y` accepts it (one undo step, marked as the agent's) and `x` rejects it. `Alt+K i y` and `Alt+K i x` decide the oldest without opening it.
- Permissions: by default lcod refuses the agent's permission requests and file writes. With `LCOD_ACP_PERMISSIONS=ask` the pane asks instead (`allow edit: file? y yes, a always, n no`; type the letter). When the question is about a file change the pane shows what differs as a diff (`-` removed, `+` added, a few lines of context; `PgUp`/`PgDn` scroll) above the question. When it is about a command, the pane shows the command (`$ first line`, `> ` for the next lines) from the agent's `rawInput`. What the agent asks is up to the agent's own settings: opencode asks only for what its `permission` setting says is `ask` (for example `OPENCODE_CONFIG_CONTENT='{"permission":{"edit":"ask","bash":"ask"}}'`); with its defaults it edits files and runs commands without asking lcod. lcod's own write seam stays closed. The agent's own file and shell tools are its own and do not go through lcod.
- `lcod --listen file` alone (no agent pane) lets any MCP client read the editor: `claude mcp add lcod -- /path/to/lcod-mcp`. The bar shows `AGENTS n: names` while
  programs are attached; `Alt+K i d` disconnects them and refuses new ones, `Alt+K i r` lets them in again, `Alt+K i s` stops listening. Linux only for now.

## 10. Git

Lcod reads git so you can see what you have changed without leaving the editor. It needs the `git` program on your `PATH` and a file inside a repository; with neither, nothing is shown and nothing complains.

**Change marks.** The gutter shows how the text in the buffer differs from the last commit (`HEAD`), and follows the text as you type (it is recomputed about 150 milliseconds after you stop typing):

| Mark | Meaning |
|---|---|
| green bar `▎` (terminal), green bar at the gutter's edge (window) | a line that was added |
| blue bar | a line that was changed |
| red `▔` on the top edge of a line (terminal), a small red bar (window) | lines were removed just above this line |

In the terminal the bar is in the last column of the gutter, between the line numbers and the text; in the window it sits at the gutter's right edge. The three marks differ in shape as well as colour. A file that is not in the last commit (a new file, or one that git ignores) shows no marks. A file of more than 20,000 lines, or whose committed version is over 4 MiB, is not compared. A change that rewrites nearly everything is shown as one block.

**The branch.** The window's status bar shows the checked-out branch after the root folder, separated by a colon: `~/code/lcod:dev`. With a detached head it shows `(@` and the first seven characters of the commit`)`. Outside a repository only the folder is shown. A checkout, or a commit made from another tool, is noticed within about half a second and the marks are made again against the new commit.

**Walking the changes.** `Alt+K h n` goes to the next changed stretch of lines and `Alt+K h p` to the previous one; past the last one it wraps to the first. A stretch is a run of lines with the same mark. The palette has them as "Next change" and "Previous change". With no changes they do nothing.

**Reverting a change.** `Alt+K h r` ("Revert change") puts the committed lines back over the stretch the caret is in: an added stretch is removed, a modified one gets its old lines back, a removed one is inserted again. It is one undo step, so `Ctrl+Z` brings the change back. The editor does not stage or commit; this only edits the buffer.

**Changed files.** `Alt+K h f` lists the files that differ from the last commit, from `git status` (asked every few seconds, never while you type), as `M a.zig`; Enter opens one (a deleted file says it is gone).

**The diff view.** `Alt+K h d` (or `Alt+2`) opens the right dock with the current file's changes against the last commit, as hunks with three lines of context: a header `@@ -2,1 +2,1 @@`, then the lines, `-` for what the commit has and `+` for what the buffer has (red and green). It is made from the text as it is now, not from the gutter marks, and follows what you type and the file you switch to; a file with no changes says "no changes", an untracked one "not tracked by git". In the dock, with the focus: Up/Down, PageUp/PageDown and Home/End move; `n` and `p` go to the next and previous hunk; Enter goes to the line in the buffer and gives the focus back (a removed line goes to where it was removed); `r` puts the committed lines back over the hunk under the cursor (the same revert as `Alt+K h r`, one undo step). A very large diff stops at 5000 lines and says so. The editor shows and reverts changes; it never stages or commits.

**Reverting a change.** The palette has "Revert change": the committed lines go back over the stretch the caret is in, as one undo step, so `Alt+K e u` brings the change back. An added stretch is removed, a changed one gets its old lines, a removed one is inserted again. With the caret outside every changed stretch nothing is edited and the status bar says "no change here". It compares the buffer as it is now with the last commit, so a stretch the text has moved is still reverted where it is now. There is no chord for it yet: use the palette (`Alt+K p`) until the hosts give it keys.

**The changed files.** The core keeps the list `git status` gives for the project (every modified, added, deleted, renamed, untracked or conflicted path, sorted, relative to the root, ignored files left out), asked at most every three seconds and never on a keypress. The picker that shows it is not in this version yet; see "Not yet".

**Turning it off.** `LCOD_NO_VCS` set to any value turns all of this off: no marks, no branch, no changed-files list, and `git` is never started.

Not in this version: staging or committing (use your terminal for that), a diff view, marks for a file that is new, a key for "Revert change" and the picker for the changed files.

## 11. Search in files, quick open, the file picker and the root

### Search in files

`Alt+K s s` asks for a text to search the project's files for. Enter lists the matching lines, each as `path:line` with the line's text beside it. Choose one with Up and Down, and Enter opens that file with the caret on the match. **The list stays open**: Up, Down and Enter go on to the next hit with no search to redo, typing narrows the rows (by the path or by the text of the line), and the opened line is kept above the list, never under it. Esc closes the list.

The find bar's options apply here too: `Alt+C` for match case, `Alt+W` for whole words and `Alt+R` for a regular expression; the title shows them in the same order. A pattern runs on one line at a time, so `^` and `$` are the line and a match cannot cross a line break. An invalid pattern says `invalid pattern: ...` and opens no list.

The walk covers the files under the root, skipping hidden directories and `zig-out`, `zig-pkg`, `node_modules` and `target`, and does not follow links. Files over 2 MiB and binary files are skipped. Only the files on disk are searched: unsaved buffer text is not. There is at most one hit per line, at most 500 hits are listed (the title then says `Search (first 500)`), and no match gives `no matches for "..."`. `Alt+K s e` replaces in files instead: it asks for the text and the replacement, applies the same options, and edits every file with a match in a buffer, unsaved, one undo step per file; `Alt+K f l` saves them all (see Find and replace).

### Quick open

`Ctrl+P` or `Alt+K f f` lists every file under the root. Type to narrow it: the letters must appear in order, and a match that starts a word, keeps letters together or is in a shorter path ranks higher. `Up`, `Down`, `PageUp` and `PageDown` move, Enter opens the file, and Esc closes the list. Hidden directories and the same build and dependency directories are skipped; links are not followed; at most 20,000 files are listed. With no files it says `no files under the root`.

### The file picker

`Ctrl+O` or `Alt+K f b` opens the picker on the current file's directory, or on the root when the buffer has no file. With no filter it shows `..` first, then directories (marked with `/`), then files. The filter is a case-insensitive subsequence: typing `rtz` matches `runtime.zig`. Hidden entries appear when the filter starts with `.`.

| Key | What it does |
|---|---|
| Type | Narrow the listing |
| `Up`, `Down`, `PageUp`, `PageDown` | Move the selection |
| `Enter` | Open the selected file, go into a directory, or go up on `..` |
| `Enter` with nothing matching | Make a new file with the name you typed, in this directory |
| `Backspace` | Remove a filter character; on an empty filter, go up a directory |
| `Esc` | Close the picker |

### The root

`Alt+K f d` asks for a new root directory. The root starts as the directory you launched the editor in. Relative paths in prompts and pickers are resolved against it; a buffer inside it is named by its path relative to it, and a buffer outside it by its absolute path. Changing the root recomputes the open buffers' names; their files do not move.

## 11b. Lists

Everything that lists something works the same way: it opens at the bottom of the screen, over the lowest pane's bar and down to the row above the window's bar (so a pane's file name and place are hidden while a list is open), you type to narrow it, Up and Down move, Enter chooses, Esc closes. Two kinds:

- **Lists of places stay open.** Search in files, references, diagnostics, symbols, changes and breakpoints list places in files. Enter opens the place and the list stays, with its rows, its filter and the selected row, so you can look at one hit after another; the opened line is kept above the list. Esc closes it. `Alt+K s l` shows the last list of places again, as it was, with no search to redo. Typing narrows the rows by the path and by the text of the line.
- **Lists that are a choice close on Enter:** the command palette, quick open, the buffer list, the file browser, recent files and directories, code actions and the syntax picker.

| Chord | List | What a row is |
|---|---|---|
| `Alt+K l e` | Diagnostics | An error, warning or hint of any open file (`error: message`), errors first, then by file and line. Type a file name to see one file. |
| `Alt+K l o` | Document symbols | A function, type or field of this file (`fn main`), in the order of the text. |
| `Alt+K l w` | Symbols in the project | Asks for a text, then lists the matching symbols of the whole project, each in its own file. |
| `Alt+K l i` | Implementations | The places that implement the name under the caret. |
| `Alt+K l t` | Type definition | Goes to where the type of the name under the caret is defined (like `Alt+K l d` for the definition). |
| `Alt+K h h` | Changes | The changed hunks of the open files against the last commit, `added`, `modified` or `removed`, with the first line. |
| `Alt+K d l` | Breakpoints | The breakpoints of the open files, with their lines. |
| `Alt+K f e` | Recent files | The files opened recently, most recent first; kept between sessions. |
| `Alt+K f t` | Recent directories | The root directories used recently; Enter makes one the root; kept between sessions. |

The recent lists are kept in `recent.txt` next to `settings.zon` (50 files, 20 directories); a file or directory that is gone from the disk is left out. A list with nothing to show says so in the status bar (`no diagnostics`, `no recent files`, ...) instead of opening.

**The file browser** (`Alt+K f b`) shows beside each entry its size (`-` for a folder) and when it last changed, `2026-11-27 16:48`, in the system's time zone (`/etc/localtime`; UTC where that cannot be read, as on Windows, and the `TZ` variable is not looked at). Going up (`..`, or `Backspace` with nothing typed) selects the folder you came from, unless it is a hidden one. Every entry of a folder is listed; only the first 5000 have a size and a time.

**The wheel** over an open list, the `Alt+K` list included, moves its selection and leaves the text alone.

**Paths with suggestions.** Wherever a path is typed (open path `Alt+K f p`, save as `Alt+K f a`, change root `Alt+K f d`) the entries that fit are listed under the prompt as you type: the directory part of what you typed is read (relative to the root, or absolute; there is no `~`), and the names that start with the last part, ignoring case, are shown, directories first and with their `/`, hidden names only when you start with a dot. Change root lists directories only. `Tab` completes: one match is filled in whole (a directory gets its `/`, so the next `Tab` goes into it), several are extended to what they share, and when there is nothing to add each further `Tab` takes the next name, round; typing anything else starts over. A path that is not there lists nothing and says nothing. In the file browser (`Alt+K f b`) `Tab` completes the filter the same way: a file fills the filter, a directory is entered, several extend to what they share and then the selection steps to the next row (with an empty filter `Tab` opens the row's actions, below).

**Actions on a row.** `Tab` on a row of the buffer list (`Alt+K b b`), the file browser (`Alt+K f b`), quick open (`Alt+K f f`), the recent lists and the lists of places opens a small menu for that row, headed by the list and the row (`Buffers › a.txt`). Each action has a letter, a name and a line saying what it does. Its letter does it at once; `Up` and `Down` with `Enter` do too; `Esc`, `Left` or `Backspace` go back without doing anything.

| Letter | Action | On which rows |
|---|---|---|
| `c` | Close buffer (unsaved changes are asked about, section 3) | buffer list |
| `p` | Copy path, the absolute one | any row with a path |
| `y` | Copy relative path (relative to the root) | any row with a path |
| `s` | Open in a split beside | buffers, files and places; not directories |
| `u` | Open in a split below | the same |
| `w` | Copy name | any row with a path |
| `f` | Show in file browser, on its directory with the row selected | every list above except the file browser itself |

A split of a place goes to its line. A list that is a choice closes after a split and a list of places stays; nothing is split when no more panes fit or the file is gone. The list keeps its filter and its row after the other actions. The rows of the languages list and the launch picker have their own actions (their sections), with letters too. The palette, code actions and the syntax picker have no row actions.

Narrowing any list, and completing a path, ignores case for accented Latin, Greek and Cyrillic letters as for plain ones (`año` finds `AÑO.txt`). Accents still count: `a` does not find `á`.

## 12. Configuration

The editor reads one settings file, `settings.zon`, once at startup; a change takes effect after a restart. A missing file is the defaults and no message. It looks for the file in this order:

1. the path `LCOD_CONFIG` names, when it names one;
2. `lcod/settings.zon` under `XDG_CONFIG_HOME`;
3. `~/.config/lcod/settings.zon` (`HOME`), on Windows `lcod\settings.zon` under `APPDATA`.

When none of those variables is set there is no settings file. The file is a Zig object literal that names only what it changes; everything else keeps its default:

```zig
.{
    // how wide a tab is, in columns: 1 to 16 (default: 4)
    .tab_width = 4,
    // the terminal editor's syntax colours, as `LCOD_SYNTAX` says them: quiet, rich, none, or a density and a variant (default: quiet:1)
    .syntax = "rich:2",
    // typing an opening bracket or quote also types the closing one (default: true)
    .auto_close = false,
    // a save first asks the language server to format the file (default: false)
    .format_on_save = false,
    // a save takes the spaces and tabs off the end of every line, not in Markdown (default: false)
    .trim_trailing_whitespace = false,
    // a save adds the line break a non-empty text lacks at its end (default: false)
    .final_newline = false,
    // what F5 does when there is no .lcod/launch.zon: ask, create, builtin or off (default: ask)
    .launch_default = .ask,
    // the window editor's buffer text size, in logical pixels, 8 to 48 (default: 13)
    .font_size = 13,
    // the window editor's chrome text size (bars, lists, prompts, the hover box), 8 to 48 (default: 13)
    .shell_font_size = 13,
    // the window editor's theme: "dark", "light", or the name of a file themes/<name>.zon next to this one (default: dark)
    .theme = "dark",
    // leader chords of your own: the letters after Alt+K and what they run (default: none)
    .bindings = .{ .{ .chord = "xu", .action = "text.upper" } },
}
```

The fields are `tab_width`, `syntax`, `auto_close`, `disk_checks`, `format_on_save`, `trim_trailing_whitespace`, `final_newline`, `launch_default`, `font_size`, `shell_font_size`, `theme`, `pane_gap`, `pane_radius`, `pane_border`, `pane_grab`, `pane_dim`, `pane_focus_border` and `bindings`. The `pane_` fields are the window editor's; the first four are in pixels: `pane_gap` (default 6) is the gap between panes and round the window, `pane_radius` (6) the corner radius of a pane, `pane_border` (1) its border's width, and `pane_grab` (14) the height of the controls at a pane's top right, held between 18 and 40 whatever the value says; each has a range (`0` to `32`, `0` to `32`, `0` to `8`, `4` to `40`), and a value outside it is a problem the editor says, as for `tab_width`. `pane_dim` (default 30, `0` to `80`) is how many percent the panes that do not have the focus are dimmed, and `pane_focus_border` (default `false`) highlights the focused pane's border as well. `tab_width` is a number from `1` to `16` (default `4`): how wide a tab is drawn, and how many spaces `Tab`, `Enter` after an opening bracket and outdent use; it applies at startup, to every open buffer and to files opened later. `syntax` is the terminal editor's style (section 8), and `LCOD_SYNTAX`, when set, wins over the file; the window editor's colours are its theme's. `disk_checks` (default `true`) is whether the editor looks at the open files on disk now and then (section 4); the status bar's last dot shows it. `auto_close = false` makes an opening bracket or quote a plain insert: no closing half, no wrapping a selection and no stepping over a closer, and Backspace between an empty pair deletes one byte. The electric closer (a closer that dedents to its opener) still works. `format_on_save = true` makes a save first ask the language server to format the file, and write the formatted text; it is off at first, needs a ready server for the file (section 8), waits for it at most five seconds, and writes the file at once when there is no server, when the server fails, or when it takes too long. Typing while a save waits cancels that save and says so in the status bar. `trim_trailing_whitespace = true` makes a save take the spaces and tabs off the end of every line, the last one included; it does nothing in Markdown (`.md`, `.markdown`), where two trailing spaces are a line break. `final_newline = true` makes a save add one line break when a non-empty text does not end with one; a text that ends in several blank lines is left as it is. Both are one undo step, made before the bytes are written, so `save`, `save all`, `save as` and format on save all tidy, while a save refused because the file changed on disk tidies nothing. `launch_default` picks what `F5` does when there is no `.lcod/launch.zon` (section 9): `ask` (default) opens the launch picker, `create` writes the language's default and starts it, `builtin` runs it from memory without writing, and `off` says there is none. `font_size` and `shell_font_size` are the window editor's two text sizes in logical pixels, `8` to `48`, both `13` at first: the buffer's (the text, gutter, carets, selections and line marks, and the rows and columns the editor lays out) and the chrome's (the pane bars and the window's bar, the lists, the prompts, the hover box and the completion list's text); a value outside the range is a problem the editor says, as for `tab_width`. `Ctrl+=` and `Ctrl+-` change the buffer's for the session (section 5), and the terminal editor reads and ignores both. `theme` is the window editor's theme: `"dark"` (default), `"light"`, or the name of a file `themes/<name>.zon` next to the settings file (section 5); the terminal editor ignores it. The name is checked for its shape (not empty, at most 64 bytes, no folder, no `..`, no leading dot and no `.zon` extension); whether the file is there is the window's business.

`bindings` is a list of leader chords of your own. A *chord* is the letters pressed after the leader (`Alt+K`), one to four lower case letters `a` to `z`: `"xu"` is `Alt+K`, `x`, `u`. An *action* is a catalog id such as `"text.upper"` or `"edit.toggle_comment"`, a shell action written `"shell:<name>"` such as `"shell:find"`, or `"none"`, which takes a built-in chord away. For example, `.bindings = .{ .{ .chord = "xu", .action = "text.upper" }, .{ .chord = "tm", .action = "none" } }` makes `Alt+K x u` uppercase the selection and removes the built-in `Alt+K t m` (toggle comment). A chord whose letters lead into a built-in menu adds to that menu; a longer chord whose first letter is not there yet starts a new menu, labelled with the letters pressed so far in the which-key list; a later entry for the same chord wins over an earlier one. Taking away a chord that is not there is not a problem.

A bad entry — a chord that is not one to four lower case letters, an action that is not in the catalog or a `shell:` name that is not a shell action, a letter before the last one that is an action rather than a menu, or a last letter that is a menu when the entry tries to run something or take it away — is skipped, and the startup message names it in one line (`settings.zon: bindings: chord "...": ...`). The other entries still apply: this is the one place where one bad line does not throw the whole file away. Only leader chords can be changed: direct keys such as `Ctrl+S` belong to the host and stay as they are. The command palette's key column shows the built-in chords, not the ones you add; the which-key list (`Alt+K`) shows the merged tree.

`Alt+K f c`, or the palette entry "Open settings file", opens `settings.zon`. When it is not there, the editor creates the folder and the file, holding every setting as a commented example; an existing file is opened as it is, never overwritten. Changes apply after a restart: the file is read once at startup.

The file is applied whole or not at all: a syntax error, an unknown field or a value of the wrong type leaves every setting at its default, and the editor names the first problem in one line as its startup message (`settings.zon:3:5: ...`). The one exception is `bindings`, whose bad entries are skipped and named one by one while the rest apply. `lcod --embed` does not read the file: an embedded host is deterministic and supplies everything itself.

The other configuration is the environment variables below.

| Variable | Read by | What it does |
|---|---|---|
| `LCOD_CONFIG` | Both editors | The settings file to read, instead of the one under the configuration folder (section 12) |
| `LCOD_NO_LSP` | Both editors | Any value keeps every language server off |
| `LCOD_LSP_<NAME>` | Both editors | A command line, split at spaces, tabs and line breaks, to run instead of the language's own server, where `<NAME>` is the language's name in capitals: `LCOD_LSP_ZIG` replaces `zls`, `LCOD_LSP_C` replaces `clangd`, `LCOD_LSP_C_SHARP` (C#) replaces `csharp-ls`; a value with no words keeps the default; JSON, SQL, Makefile, PowerShell and GLSL have no server by default, so their variables name one to start (section 8 lists them all) |
| `LCOD_NO_DAP` | Both editors | Any value turns debugging off |
| `LCOD_DAP` | Both editors | A command line, split at spaces, tabs and line breaks, to run instead of `lldb-dap`; a value with no words keeps the default |
| `LCOD_TUI_TRACE` | Terminal only | A file path; one line per loop iteration is appended, for diagnosis |
| `LCOD_SYNTAX` | Terminal only | The syntax colours: `quiet`, `rich` or `none`, optionally with a variant, `rich:2` (section 8) |
| `NO_COLOR` | Terminal only | A non-empty value makes the terminal editor send no colours |

The window editor does not read `NO_COLOR`; its colours are fixed.

## 13. Not yet

These are known gaps in 0.0.3a, and nothing in this guide should be read as promising them.

- Editor tabs (the docks have tabs; the buffers do not).
- Soft wrap.
- Themes beyond the built-in dark and light and `.zon` theme files (the switcher is `Alt+K a t`). The first built-in themes are a first version and will be reworked.
- Go to symbol, bracket matching, folds, indent hints and text objects.
- Debug panels beyond the pane: the thread list (when there is more than one) in the docks. The debug pane's Stack, Variables, Watch, Breakpoints, Console and Output tabs are there (section 9).
- Git staging and committing (section 10 describes what is there). The diff view shows unified hunks only: there is no inline or side-by-side mode yet.
- Lookaround and backreferences in patterns (the engine never backtracks, so those are out by design), non-ASCII case folding, and regex flags other than `i`, `s` and `m`.
- A language server for JSON, SQL, Makefile, PowerShell or GLSL (none has one by default).
- Files with invalid bytes. A file that is not UTF-8 text is refused, and a pasted `\r\n` becomes `\n`.
- A complete display-width table. The current table covers common ranges only.
- In the terminal: `Ctrl+Backspace` and `Ctrl+Shift` plus a letter need a terminal that reports them (section 5); `Ctrl+/` depends on the terminal sending it; the system clipboard needs a terminal that allows OSC 52; and the leader needs Alt to arrive as Alt.

## 14. Troubleshooting

**The leader does nothing in the terminal.** The terminal may be sending Alt as a separate Escape, so `Alt+K` never arrives as one key. Set the terminal to send Alt as Meta (sometimes called "Option as Meta" or "Alt sends Escape"), or use `Ctrl+K` instead; both are the leader.

**There are no colours in the terminal.** If `NO_COLOR` is set to a non-empty value, the terminal editor sends no colours. Unset it and start again. The window does not read `NO_COLOR`.

**A language server is not installed.** Nothing happens, and the editor works normally. There are no diagnostics, completion, hover, definitions or formatting for that language. The server is looked for when the first file of the language is opened and is not tried again during the session; install the server section 8 names for the language, or set its variable (`LCOD_LSP_<NAME>`, such as `LCOD_LSP_ZIG`, `LCOD_LSP_C` or `LCOD_LSP_C_SHARP`) at another server, and start the editor again. JSON, SQL, Makefile, PowerShell and GLSL have no server by default; set `LCOD_LSP_JSON`, `LCOD_LSP_SQL`, `LCOD_LSP_MAKE`, `LCOD_LSP_POWERSHELL` or `LCOD_LSP_GLSL` to one to have it, and start the editor again.

**`zls` or `lldb-dap` is not found.** For a language server, see the previous item. For debugging, starting says `debug adapter not found: lldb-dap`; install `lldb-dap`, or set `LCOD_DAP` to its command line.

**A key does not work in Ghostty or kitty.** Both support the kitty keyboard protocol, and the terminal editor turns it on when the terminal reports it. That is what makes `Ctrl+Backspace` and `Ctrl+Shift` plus a letter distinct. In a terminal without it, use `Alt+Backspace`, and use the leader chord or the command palette instead of a `Ctrl+Shift` key. Ghostty can also report mouse positions in pixels; the editor asks for cell reports and places clicks by cell.

**The system clipboard does not answer in the terminal.** `Alt+K e s v` asks the terminal through OSC 52. Many terminals allow only writing to their clipboard and not reading it, or ask first. If there is no answer, nothing happens; the editor's own register (`Ctrl+C`, `Ctrl+V`) still works. The keyboard protocol is also what distinguishes `Ctrl+Shift` plus a letter.

## 15. Things to watch

Problems seen but not understood yet. If you meet one, a report with the steps before it and what the editor printed is worth more than anything else.

**The window editor crashed once (not reproduced).** Seen on 2026-11-22 with a build from the status-bar and path-suggestion work (commit `ed62040`), while using the window editor. What was being done at that moment is not known, and there is no stack trace. It could not be reproduced in a Debug build on X11 (through XWayland) with the path prompts and their Tab completion, the file browser, the palette on `Alt+P`, every list (including their row menus and `Close buffer`), splits and closing panes, mouse clicks and the wheel, and resizing the window down to a few pixels and back. It has not been tried on the native Wayland backend (input cannot be driven there by the test scripts), on a Release build, or with a language server or the debugger running. If it happens again:

- start the window editor from a terminal (`lcod-desktop file`, or `zig-out/bin/lcod-desktop file` from a checkout) and keep the terminal open: a panic prints its message and stack there; a Debug build (`zig build`) prints the most;
- note what you did just before (a chord, a list, a click, a resize, a split) and which session it was (Wayland or X11, one pane or several, a language server running);
- report it with that.

**After a window is made very small and large again, the text can stay scrolled.** The view keeps its top line (and its left column) while the window changes size, so a buffer whose caret is on line 4 can show from line 4 after the window grows back. Moving the caret brings it back. Not a crash; noted in case it bothers.

Report problems at the repository.
