# The protocol

How a host (the Desktop) and a tool (a service) talk. This is written for someone implementing one end in another
language. The Zig code in `src/core` is the reference, `conformance/` holds golden messages to test against, and this
file says how they fit. Where this text and the code disagree, the code and the corpus are right and this is a bug.

Version: **2** (`message.version`). The first message says it, and a peer that does not speak it refuses.

## Roles and shape

- The **host** starts the tool as a child process and talks to it over the tool's stdin and stdout, in both
  directions, as a stream of frames. Nothing else is shared. (`src/host` is the reference host, `src/service` the
  reference service loop.)
- Three kinds of message cross:
  - a **request**, host to tool, with an `id` the host chose;
  - a **reply**, tool to host, carrying the `id` of the request it answers: a success or an error;
  - an **event**, tool to host, a push with no `id`. It can arrive at any time, even between a request and its reply. An
    event caused by a request comes after that request's reply.
- A tool that hosts children may also send requests (a capability `call`, see below), with ids of its own; the host
  answers them on the same channel. Ids of the two directions are independent.
- The tool owns the picture; the host owns the pane. The tool says what to show as rows of styled runs, the host's
  theme decides how it looks.

## Framing

```
[ length: u32, big-endian ][ channel: u32, big-endian ][ body: length bytes ]
```

- `length` counts the body only. A body over 16 MiB (`max_frame`) ends the connection: the length is no longer a safe
  guide to where the next frame starts, and that is known as soon as the 4 length bytes are read.
- `channel` says which conversation of the connection the frame belongs to. **Channel 0 is the process on the other
  end.** Other channels are the children of a service that hosts children; a message is identical on any channel, the
  channel lives only in this header.
- Read the 4-byte length first and reject a too-large one before waiting for the rest.

## Starting a connection

1. The host sends **`hello`**, always in **MessagePack**, always on channel 0. It names the protocol version, who is
   asking (for a log), the codecs it can speak best first, and two flags: `channels` ("I understand channels") and
   `capabilities` ("I route capabilities").
2. The tool answers with a **hello reply**: its name (`tool`), what it can do (`caps`), how it wants to be shown,
   and `codec`, the codec for **everything after this reply**. It is the first codec in the host's list that the tool
   also speaks (`codec.negotiate`), or `msgpack` when there is no other.
3. The host sends `open`; the reply carries a session number. Pictures are asked for with `grid` requests (below).

A service that offers nothing (it shows no grid, hosts no children and provides no capability) is refused by the host.
A tool sends nothing on a nonzero channel, and no capability request, unless the host said it understands them.

## Codecs

Two codecs carry the same typed messages. **`msgpack`** is the one every peer can do and the one to implement first.
**`wire`** is a binary layout for two processes on one machine; it is optional, little-endian only, and a peer that
cannot speak it simply does not offer it in `hello`.

### msgpack

One message is one MessagePack **map with string keys**, so a message can grow a field without breaking a reader: a reader
**skips a key it does not know**. A field at its default value is not sent. The map tells its own kind:

| kind | shape |
| --- | --- |
| request | `{"id": n, "op": "<op>", ...}` |
| success reply | `{"id": n, "ok": true, ...}` |
| error reply | `{"id": n, "ok": false, "code": "<code>", "error": "<text>"}` |
| event | `{"event": "<name>", ...}` |

The kind of a success reply is told by the field it carries: `tool` (hello reply), `session` (opened), `seq` (a picture),
`file_lines` (a file was opened), `name` (a tool's own op answered), `children`, `child` (a child was started), `objects`,
or none of these (`done`). The lists `children` and `objects` are always present, even empty, to tell them from `done`.

**Requests** (`op`): `hello`, `open`, `close`, `attach` (`surface`, `rows`, `cols`; the reply is the surface's first
picture, whole), `detach` (`surface`), `focus` (`surface`, `on`), the view family below, `open_file` (`path`), `ext`
(`name`, `payload`), `children`, `start_child` (`source`, `args`), `stop_child` (`child`), `objects`, and the capability
requests `call` (`capability`, `name`, `payload`, `from`), `subscribe` and `unsubscribe` (`capability`, `topic`).

**The view family.** A request for a picture is `grid` when it carries no input, and otherwise it is named for the
input: `key`, `text`, `click`, `scroll`. All of them may carry `surface` (absent is 0), the size `rows` and `cols`
(the tool remembers the last it was told), `ms` (a time of the request's own, for scripts and tests), and **`have`**,
the `seq` of the newest picture the host holds (absent: 0, "send me everything").

- `key`: `name` (a key by position or role: `a`, `enter`, `left`, ...; the vocabulary is `input.Key`), `action`
  (`press` default, `repeat`, `release`), and the modifiers `ctrl`, `shift`, `alt`, `super` (present and `true`
  when held).
- `text`: `text` (UTF-8), `from_key` (`true` when this text is what the preceding key typed; a tool that takes the
  key does not take the text twice).
- `click`: `row`, `offset` (a byte offset into the row's text), `col` (the cell column), `button` (`left` default,
  `right`, `middle`), `phase` (`press` default, `drag`, `release`), and modifiers. The host has already turned the
  pointer into the pane's cells.
- `scroll`: `delta`, rows, negative is back or up.

**Events** (`event`): `frame` (a picture nobody asked for), `open` (`path`, `with`), `focus` (`surface`), `title`
(`surface`, `title`), `layout` (`index`), `dirty` (`count`), `ext` (`name`, `payload`), `publish` (`capability`,
`topic`, `payload`), `child_added` / `child_changed` (`info`), `child_ended` (`child`, `reason`, `exit_code`, `text`),
`object_added` / `object_changed` (`info`), `object_ended` (`key`). **A host ignores an event it does not know; a tool
answers an op it does not know with an `unsupported` error.**

**Error codes**: `bad_request`, `no_such_object`, `stale`, `unsupported`, `unavailable`, `failed`, `denied`.

**Opaque payloads.** `payload` of `ext`, `call` and `publish` is one MessagePack value embedded as it is (not wrapped in a
`bin`), and `nil` stands for "no payload". The protocol does not read it.

The hello and hello reply carry more (units, accepts, surfaces, layouts, kinds, provides); `message.zig` documents
each field, and `conformance/surfaces.json` and `service.json` show them in use.

### wire

Pictures as columns of fixed-width integers plus one text arena, validated in one pass and read in place; every other
message is its typed fields in a fixed layout behind a 32-byte head. The layout is described at the top of
`src/core/wire.zig`, and every message in the corpus is given in it too (`"wire"`). It is an optimisation, not a
second protocol: a port may skip it and lose nothing but speed.

## Pictures

A picture is the whole screen of a surface: **rows of runs**. A run is a stretch of UTF-8 text in one **class**; a row is
its runs one after another.

- A **class** is a role, not a colour: `plain` is 0 and is never in the table; the host's theme styles the others
  (`keyword`, `dim`, `status`, ...), and a class the host does not know is drawn plain. A tool that must have its own
  colours (a game) sends a class with a `look` (`fg`, `bg` as `0xRRGGBB`, `bold`, `italic`).
- In msgpack a row is an array of runs, and a run is the string itself (class 0, follows the previous run),
  `[text, class]`, or `[text, class, col]` (starts at cell column `col`, for a sparse row).
- **Columns are cells, and every end counts them the same way** (the rule is `src/core/width.zig`; `protocol.width`
  has `columns`, `ofCodepoint` and `offsetAt`). A glyph is one code point: **2 cells** for East Asian Wide and
  Fullwidth (Hangul Jamo, CJK, kana, Hangul syllables, fullwidth forms) and picture emoji (U+1F300..1F64F,
  U+1F680..1F6FF, U+1F900..1F9FF, and the listed single emoji such as U+2705); **0 cells** for C0/C1 controls,
  combining marks (U+0300..036F and the other combining blocks), zero-width spaces and joiners (U+200B..200F,
  U+2060..2064) and variation selectors; **1 cell** for everything else. A sequence of code points (a flag, a family)
  is counted one code point at a time. A wide glyph's two cells both belong to it: a click on either carries the
  glyph's own `offset`, and a mark belongs to the glyph before it. `col` and a run's `col` are cells; `offset` is
  bytes. Text that is not UTF-8 counts one cell per byte. The ranges are in `width.zig`; a port copies them and
  checks itself against the `wide` file.
- The **cursor** is `{row, offset, shape}` (`shape` `bar` default, `block`, `underline`); `offset` is a byte offset into
  the row's text, the runs joined.
- `wake` says the tool will draw again in that many milliseconds with no request (it pushes a `frame`); `tick` counts
  its steps.

**Whole and patch.** A **whole** picture (`seq`, `classes`, `lines`, `cursor`, `wake`, `tick`) replaces what the host
holds, class table included; its entry `i` is class `i + 1`. A **patch** (`seq`, `base`, `count`, `patch`, optional
`classes`, `cursor`, `wake`, `tick`) changes only what it names, and applies only on top of the picture whose `seq` is
`base`:

- `count` is how many rows the picture has now (rows past it are dropped); blank rows at the end are not sent.
- `patch` is a list of `[row, runs]`, or `[row, runs, true]` for a **placed** row: it is made only of runs with a `col`,
  and each replaces the run that starts at its column (or joins the row there) instead of replacing the row.
- `classes` in a patch are new entries; the host appends them.
- In a patch an **absent** `cursor` or `wake` means "as before" and **`null`** means "none now". In a whole picture
  absent means none.

**Staying in step.** `have` in a request is the `seq` of the newest picture the host holds. The tool answers `have: 0`
with a whole picture and any other value with a patch against the picture it sent last: the stream is ordered, so a
`have` that is behind means pictures are in flight, not lost. A host that does not hold a patch's `base` **refuses it**
(it is stale), keeps its screen as it was, and asks again with `have` 0. A patch with no rows and nothing changed means
nothing changed. A `seq` is 1, 2, ... in the stream of a surface.

## Surfaces, children, objects, capabilities

- A tool with no `surfaces` in its hello reply has one anonymous surface, 0. Otherwise `surface` is an index into the list
  it gave. A surface that is not attached is not drawn, and a view of it is refused.
- Each listed surface has a `placement`, `tile` (the default, and left out of the msgpack map) or `dock`. A host shows a
  `dock` surface only in a dock pane and a `tile` surface only in a tile. Version 2 also had `either`; a reader takes any
  placement it does not know as `tile`.
- A service that **hosts children** (`caps.children`) answers `children`, `start_child` and `stop_child` on channel 0
  and speaks for each child on the child's channel. Its rules are in `src/core/channels.zig` and are checked there:
  `child_added` comes before any message on a channel, and a channel is greater than every earlier one (never reused);
  the service says nothing on a child's channel until the host has said `hello` on it; `child_ended` is the last
  thing said about a channel. Channel 0 is always open.
- A service with `caps.objects` lists the things it holds apart from their views (`objects`, `object_*`). **What an
  object `key` promises:** a host that saves a layout writes the key down and, next run, asks `start_child` with it as the
  `source`. So a key must mean the same thing to the service tomorrow (a file's path does), and the service decides what
  `start_child` does with a key it no longer holds: open it, make it afresh, or answer with an error, which leaves the
  pane empty. A key lasts only as far as the service's own memory; nothing here makes a service keep its objects.
- **Capabilities** are named, versioned services between tools (`fs.watch/1`), routed by the host: a tool `call`s,
  `subscribe`s or `publish`es, and the host forwards. The host fills in `from` and never believes what a tool put
  there. `denied` means the host does not let the caller use it; `unavailable` means nobody provides it.

## Limits

- Frame body: 16 MiB. Nesting of values: 32. A child's `text`: 4096 bytes.
- Never trust what the bytes claim: an array longer than the bytes left to hold it is malformed before anything is
  allocated.
- Wire only: a surface has at most 32767 rows in a patch (15 bits), a run's text is at most 65535 bytes, `seq` and
  `base` are 32 bits there. A thing the layout cannot say is an error, never cut silently.

## Conformance

`conformance/*.json` is the corpus. Each file is a conversation, and each line a step; `src/core/corpus.zig` says what is
in one. To test an implementation:

1. **Decode**: for every message step, cut the `msgpack` hex into frames (`length`, `channel`, body), decode the body,
   and check you get the map in `json` (a generic MessagePack decode compared to the JSON is enough to start). Check the
   channel too.
2. **Encode**: build the same message from your typed value and compare. Your bytes should equal `msgpack`; if your
   library orders map keys differently, compare after decoding and aim for equal bytes later.
3. **Pictures**: apply every picture to a copy of the surface, and check each `screen` step. A step with `"stale":
   true` must be refused and leave the screen unchanged.
4. **Channels**: the conversations that do not use the control plane (`echo`, `game`, `surfaces`, `watcher`) are
   replayed in the Zig tests on channels 1, 7, 0x01000000 and 0xffffffff; the frame names the channel and nothing else
   changes.

`zig build corpus` writes the corpus from the Zig conversations (`src/core/conformance.zig`) and `zig build check-corpus`
fails if the files differ, so the corpus is always what the code does. The conversations cover every `op` and every
event of the msgpack form, and every kind of input with its modifiers, in seven files:
`echo` (a prompt), `game` (placed runs, a clock, own colours), `surfaces` (several surfaces, a layout, errors), `service`
(children), `watcher` (capabilities) and `controls` (input, own ops, objects, dirty, layout, detach) and `wide` (wide glyphs: columns, offsets and clicks).

## Compatibility

What the code does today, which a port can rely on:

- `proto` is an integer, in `hello` and in its reply. Only the same number is spoken (`protocol.speaks`); nothing is
  negotiated down. A service that gets another `proto` answers `hello` with `unsupported` and chooses no codec; a host
  that gets a reply with another `proto` treats the tool as unusable and goes on without it.
- In msgpack a new field is added with a default and old readers skip it, so adding a field does not bump `proto`.
  A change an old reader would misread (a field's meaning, a new required field, a new frame rule) does.
- A new event is safe to add: a host ignores events it does not know. A new op is not: a tool must answer it
  `unsupported`, and the host must be ready for that.
- `hello` is always msgpack on channel 0, so any two versions can at least tell they cannot talk.

Not yet decided: how long two versions are kept side by side, and whether `wire` is versioned apart from `proto` (it has
its own `version` byte in the head today).
