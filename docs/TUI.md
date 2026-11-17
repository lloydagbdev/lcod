# The terminal editor (`fugon`)

What is specific to the terminal editor: what it asks of the terminal, how its look follows the terminal's theme, what degrades when a
terminal lacks something, and which terminals have been tried. `USER_GUIDE.md` covers what the editors do; this covers where the two differ.

## What the editor asks of the terminal

Nothing is required beyond a terminal that can draw text and read keys. Everything below is asked for when the terminal says it has it, and
the editor works without it.

| Feature | Used for | Without it |
| --- | --- | --- |
| Truecolor | Tinted chrome, syntax colours | Palette colours only; the chrome is plain |
| OSC 10 / OSC 11 (colour queries) | Reading the terminal's foreground and background so the chrome can follow the theme | The chrome is plain (reverse video, like vi) |
| Colour-scheme reports (CSI ?2031) | Re-reading the colours when the theme changes while the editor runs | The chrome keeps the colours it read at start |
| Kitty keyboard protocol | `Ctrl+Backspace`, `Ctrl+Shift` plus a letter | Use `Alt+Backspace` and the leader chords |
| OSC 52 | Copy to, and paste from, the system clipboard | The editor's own register still works |
| Bracketed paste | The terminal's paste arrives as one paste, not as typing | Pasted text is typed in |
| Mouse reports | Clicks, drags, the wheel | Keyboard only |
| Curly and dotted underlines | Diagnostics | Plain underline |
| Alt sent as Escape or Meta | The leader `Alt+K` | Use `Ctrl+K` |

## How the chrome follows the terminal

The chrome is what is not text: the caret's line, the status bar, the selection, search matches, line numbers and the small `SEL`, `REC`
and leader labels.

1. At start the editor asks the terminal for its background and foreground (OSC 11 and OSC 10).
2. If both come back, every chrome colour is a blend of those two (`src/tui/chrome.zig`, `derive`). A dark and a light terminal each get
   a quiet caret line, a status bar a little off the background, a blue selection, and an ochre match that stays readable on both.
3. If the terminal sends colour-scheme reports, the editor asks again when the theme changes.
4. If the terminal does not answer, the chrome is plain, like vanilla vi or vim: the status bar and selection are reverse video, there is
   no caret-line tint, line numbers use the palette's grey and matches the palette's yellow. Syntax colours still use the terminal's own
   palette, so they follow the theme either way.
5. `NO_COLOR` (any non-empty value) always wins: no colours are sent, and reverse video marks the selection and the status bar.

Syntax colours use the palette too, in a density (`quiet`, `rich`, `none`) and one of six numbered variants of hues, set with `FUGON_SYNTAX` or the
command palette; see the user guide, section 8. The default is quiet: keywords, strings, numbers and dim comments only, like vim.

The tints are held to contrast limits by tests against six themes (dark, black, white, solarized light and dark, gruvbox light). A theme
where a tint is too faint or too strong is a bug: report the terminal and the theme, and its colours go into those tests.

## Terminals

Only what has been seen is listed as seen. The rest is a to-do, not a promise.

| Terminal | Status | Notes |
| --- | --- | --- |
| Konsole | Tried, dark, and light (cream, then BlackOnLightYellow) | Answers OSC 10/11; no colour-scheme reports |
| Ghostty | Tried, dark; light answer checked | Answers OSC 10/11 and supports colour-scheme reports |
| kitty | Dark tried; light answer checked | Answers OSC 10/11 and supports colour-scheme reports |
| foot | Dark tried; light answer checked | Same. Its light colours are set with `colors-dark.*` options (foot 1.28) |
| GNOME Terminal (VTE 0.84), Tilix, xfce4-terminal | Dark tried; light answer checked | Answer OSC 10/11 and support colour-scheme reports |
| Alacritty | Dark tried; light answer checked | Answers OSC 10/11; does not support colour-scheme reports, so the colours stay until restart |
| xterm | Dark tried; light answer checked | Answers OSC 10/11; no colour-scheme reports |
| tmux | Tried only with colour replies fed by hand | A tmux in front of a real terminal is untested; it may need passthrough |
| WezTerm, st | Not installed | st may not answer colour queries: the plain look |
| Linux virtual console | To try | 16 colours, no truecolor: the plain look |
| Windows Terminal, conhost, WSL | To try | Windows is a later target |
| macOS Terminal.app, iTerm2 | To try | Not a current target |

"Light answer checked" means a probe, not the editor: each terminal was started with a light theme (solarized light, `#fdf6e3` on `#657b83`)
and asked OSC 10, OSC 11 and the colour-scheme report mode; every one gave the light colours back. That the editor then looks right on
them is expected from the tests and from Konsole and the tmux run, and has not been looked at in each window.

### Checklist for a terminal

Run `fugon` on a file with a few lines, then:

- The status bar, the caret line and the line numbers sit quietly on the background; nothing is a black or white band.
- Select text (`Shift+Arrows`): the selection is visible and the text stays readable. Search (`Ctrl+F`, type): matches are visible, the current
  one more so.
- `Alt+K` opens the which-key list; if it does not, set the terminal to send Alt as Escape, or use `Ctrl+K`.
- Change the terminal's theme while the editor runs: do the colours follow?
- Start with `NO_COLOR=1 fugon file`: reverse video, no colours.
- Try a low-contrast theme and a high-contrast one.
- Over `ssh` and inside `tmux`: does the look settle at start, with no flicker from plain to tinted?

## Debugging

`FUGON_TUI_TRACE=/path/file` appends one line per loop iteration. To see what the editor sent, run it in `tmux` and read the pane with
`tmux capture-pane -e -p`: attribute changes are only emitted when they change, so a reverse video selection can continue across lines.
The pty tests (`zig build test-tui`) feed the colour replies themselves, with `\x1b]10;rgb:...\x1b\\` and `\x1b]11;rgb:...\x1b\\`.
