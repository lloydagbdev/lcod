# Fugon 0.0.1ab

Polish on 0.0.1a, found by using the editor every day, and a first set of the things a daily editor needs. Still an alpha, for **Linux and Windows (x86_64)** (Windows packaging is new: a zip with an installer), made for its
author's daily use; not open source (all rights reserved, see `LICENSE`). Everything below is in `docs/USER_GUIDE.md`.

## What is new since 0.0.1a

- **Typing.** Typing `(`, `[`, `{`, a quote or a backtick also types the closing one (not before a word, not in a comment or a string); typing the closer steps
  over it; Backspace in an empty pair deletes both; typing an opener over a selection wraps it. In a Rust file `'` after `<` or `&` is a lifetime and does not pair.
  A tab's width is a setting.
- **Keys.** A new leader tree (`Alt+K`, then plain letters: files, buffers, edit, text, search, go to line, language, code, debug, git...), arrow navigation of the
  which-key list, descriptions in it, and a command palette (`F1`) that shows each action's keys. The old chords that moved are listed in the guide.
- **Looks.** The terminal editor takes its chrome from the terminal's own colours (no themes of its own); syntax colours come in three densities and six hue
  variants each (`FUGON_SYNTAX`, or the picker `Alt+K l s`); the default looks like a quiet Ayu on a terminal with that palette. Selection, status bar and gutter are quieter.
- **Code structure.** Bracket pairs are marked next to the caret, `Alt+K c b/s/e/r` go to, select, expand and shrink by the syntax tree, and Enter indents by it.
- **Settings.** A settings file, `settings.zon` (`tab_width`, `syntax`, `auto_close`, `format_on_save`), opened and created from the editor with `Alt+K f c`.
- **Saving.** Saves are atomic (a temporary file next to the target replaces it in one step; permissions kept, links followed). `Alt+K f l` saves every buffer with
  unsaved changes.
- **Line endings.** A file whose lines all end in `\r\n` (CRLF) opens without the carriage returns, the status bar says `CRLF`, and a save writes them back: opening
  and saving it changes nothing, and `Enter` continues the file's convention. A mixed file is left exactly as it is; files that are not UTF-8 are still refused.
- **Search.** Regular expressions in the find bar, in replacements (`$1`..`$9`) and in search in files (`Alt+R` in the bar); an invalid pattern says so. Replace in
  files (`Alt+K s e`) edits every file with a match in a buffer, unsaved, one undo step per file.
- **Language servers.** Format the document (`Alt+K l f`) and format on save (a setting); find references (`Alt+K l r`, a list that opens the place); rename a
  symbol across files (`Alt+K l n`; other files are left unsaved). These are tested against the fake server and against the real `zls`.
- **`fugon --embed`.** The editor core speaks the protocol on its standard streams, so a tool can drive it (`docs/EMBED.md`); `zig build screen` shows the terminal
  editor's screen without a terminal.
- **Long lines.** A line longer than the text area scrolls sideways with the caret, keeping a few cells of margin, in both editors; a click lands on the display
  cell under the pointer. Soft wrap is still to do.
- **Fixes.** Search in files no longer crashes when its result list is open while a new search runs.

## Known gaps

- Not there yet: splits, tabs, a file tree, themes, soft wrap, go to symbol, folds, the debugger's variables and call stack panels, git staging and committing,
  blame and a diff view, code actions and format selection, regex flags beyond case (no lookaround or backreferences), key bindings in the settings file.
- Files with invalid bytes are refused.
- The terminal and the window editors were exercised through tests and the screen tool; both were looked at by hand only during development, and the window editor
  has been used with a real window less than the terminal editor.
- `fugon --embed`: an oversized `text` reply fails as an internal error, `NO_COLOR` is ignored, clicks and scroll are untested, and the core level has no events.
- Rename applies the server's edits to a buffer that has unsaved changes the server has not been told about (a buffer without a language-server document) without a
  staleness check.
