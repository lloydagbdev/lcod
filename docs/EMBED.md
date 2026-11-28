# `lcod --embed`: the editor as a process others drive

Status: both levels are built (`src/tui/embed.zig`, `src/tui/embed_core.zig`, `lcod --embed`). This file says what `--embed` is for, which two levels
it has, and the order they are built in. The protocol is `src/protocol` (`docs/PROTOCOL.md`), copied from an earlier exploration, with its optional binary codec removed
and the class look extended with underline, reverse, dim and palette indexes.

`lcod --embed` starts the terminal executable with no terminal: it reads frames from stdin, writes frames to stdout, and speaks the protocol of
`docs/PROTOCOL.md` (framed MessagePack, version 2). The idea is nvim's `--embed`: whoever starts it owns the screen and the keyboard, and the editor
is the engine. It does not read the settings file (`settings.zon`, `docs/USER_GUIDE.md` section 12): a test host must be deterministic and supplies
everything itself. Three users, in this order:

1. **Tests and validation by agents.** Keys in, the screen out, no pty, no tmux, no timing. A test says what the terminal answers (its colours) and
   what time it is, so a run is deterministic.
2. **A workspace** that hosts the editor beside other tools (the fgn idea), as a tool that shows a grid surface.
3. **The desktop editor**, later, as a client of the same process (the core as a separate process was always the plan).

## Two levels, one process

| | Host level | Core level |
| --- | --- | --- |
| What the client sends | keys, text, clicks, scroll (`view` requests with `input`), the size | `ext` requests carrying a `Command`, or asking for a `Snapshot`, a file, the catalog |
| What comes back | a **picture**: the screen as rows of classed runs, the cursor | the data: the `Snapshot` rows (diagnostics are its marks), selections, the available actions, the runtime's events (a file changed on disk, a save that failed) |
| What runs | the terminal editor's own code: `keymap.Ui` (chords, pickers, which-key, palette, prompts) and the terminal's drawing | `editor.Runtime` alone |
| Who it is for | tests of what the user sees; a workspace tile; a GUI that wants the terminal editor's behaviour | a GUI that draws the editor itself; tests of the core |

The host level is a **grid surface**: the standard `attach`, `key`, `text`, `click`, `scroll` and `grid` requests of the protocol, nothing special,
so any host of the protocol can show the editor with no knowledge of lcod. The core level uses the protocol's `ext` op (an opaque payload, named
ops); the payloads are the editor's own data, described in this file once they exist.

### One render path

The picture is made by the same function that paints the real terminal (`draw` in `src/tui/main.zig`), drawing into an in-memory screen instead of
the tty; the screen's cells are then turned into runs. There is no second renderer to drift from the first.

A cell's look becomes a **class** of the picture: the protocol's classes carry a `look` (colours, bold, italic), extended here with what the
terminal editor uses and the first protocol had no use for: underline (single, curly, dotted), reverse video, dim, and palette colours by index
(a client without a terminal maps an index through its own theme, as a terminal would). The editor does not decide colours in the terminal story
(the terminal's theme does), and this carries it over: the client decides.

### What a client says about its terminal

The embedded editor asks no terminal for colours: the client tells it. A `hello` extension or an `ext` op `terminal` carries the foreground and
background (what OSC 10 and 11 would answer), and whether colour-scheme changes will be sent. A test uses it to try a dark and a light theme.

## The host level, as built

`lcod --embed [files]` reads frames on stdin and writes frames on stdout until stdin closes or the user quits. A quit (Ctrl+Q, once the
questions about unsaved text are answered) is not a message: the request that quit is answered, then the process ends with status 0, so a client
takes the end of the stream as the end of the editor. `hello`, `open`, `attach` (rows and cols), then `view` requests carrying
a `key` (chords and named keys; a plain character comes as `text`, except that a letter pressed while a chord is open walks the chord), `text`, `click` or `scroll`, and
optionally a new size. The reply is a picture, a patch against `look.have`. The `ext` op `terminal` (`{fg, bg}` as `0xRRGGBB`) tells the editor what its terminal looks like;
until then the chrome is plain. Classes are named from the cell style (`fg=i4 bg=#fdf6e3 b u:curly rev dim`) and carry a `look`. `NO_COLOR` set (and not empty) in the
environment keeps the chrome plain reverse video, whatever the client says its terminal looks like: the same rule the terminal editor takes from vaxis.

## The core level, as built

`ext` ops on the same connection and the same editor (a core `insert` shows in the next `view`). Each takes and answers one MessagePack map; the table is the module comment of `src/tui/embed_core.zig`.

| op | payload | answer |
| --- | --- | --- |
| `actions` | `{}` | `{actions: [{id, label, group, available}]}` |
| `run` | `{action: id}` | `{ran}`: runs a catalog action as the palette does |
| `insert` | `{text}` | `{}` |
| `move` | `{to}` | `{}`: one caret at the byte offset (clamped) |
| `select` | `{anchor, head}` | `{}` |
| `text` | `{}` | `{text, path, dirty, selections, primary}` |
| `snapshot` | `{rows, top}` | `{total_lines, line, col, rows: [{line, text, marks: [[start, end, kind]]}]}` |
| `events` | `{}` | `{events: [{kind, id, op?, reason?}], dropped}`: the runtime's events since the last `events` (a save, a reload, a conflict, a deleted file, a failed command), oldest first |

A payload that is not the map an op reads is `bad_request`; an op nobody knows is `unsupported`. A MessagePack `str` is UTF-8: when the text (or a line in `snapshot`) holds a byte that is not valid UTF-8, the answer has one `U+FFFD` for it, one per byte; the buffer keeps the byte itself. An answer that does not fit the protocol's frame limit (16 MiB) is answered with an error reply, `failed` and the text "the answer is too big for one frame", and the service goes on; `snapshot` keeps its rows under that limit by leaving out a row whose text would not fit (a row's marks are byte offsets into its line, so its text is never cut). Every event names its buffer's `id` (a `failed` one with no buffer of its own names the current buffer), and `failed` also carries `op` and `reason`; `dropped` counts the oldest events the queue had no room for since the last answer (at most `Service.max_events` wait). Diagnostics are not an event: they are the `marks` of `snapshot`'s rows.

## Looking at the editor without a terminal

`zig build screen -- file.zig -- size:12x50 key:end text:} show attrs` starts `lcod --embed` over pipes and prints the screen as text (`show`) and the runs that are not plain with their look (`attrs`). Steps: `key:alt+k`, `text:abc`, `size:RxC`, `colors:light|dark|plain`, `show`, `attrs` (`tests/screen.zig`).

## Order of work

1. `src/protocol`: the copy (done), then the optional `wire` codec removed, then the look extended (underline, reverse, dim, palette index).
2. Host level: `src/tui/embed.zig`, a service (hello, open, attach, view with input, close), `lcod --embed` in `src/tui/main.zig`, and a test
   helper that starts it in-process and asserts screens (`tests/`). Golden screens for what has been built: the pair marks, `Alt+K c`, Enter's
   indentation, the electric closer, the which-key list, the palette.
3. Core level: `ext` ops `actions`, `run`, `insert`, `move`, `select`, `text`, `snapshot` and `events` (done); one test per op through the same helper.
4. The docs and the user guide's section on `--embed`.

## What is not decided

- Whether the two levels share one connection with a surface each, or the core level is another surface kind (the protocol's `surfaces` already
  lets a tool list several).
- Whether the core level will want its own codec for snapshots (a snapshot per keystroke over MessagePack is fine for tests; a GUI may want patches
  like pictures have).
- Mouse reports and the hover box in a picture (a box over the text is drawn by the terminal editor; the picture holds it as cells, which is what a
  terminal shows).
