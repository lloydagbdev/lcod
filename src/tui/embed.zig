//! `lcod --embed`: the terminal editor with no terminal, speaking the protocol (`docs/PROTOCOL.md`, `docs/EMBED.md`) on stdin and stdout.
//!
//! This is the host level: the client sends what the user did (`view` requests with a key, text, click or scroll, and the size) and gets the
//! screen back as a picture, rows of classed runs. It is the same editor as the terminal's: the events go through `main.State.handle`, the
//! screen is painted by `main.draw` into the `vaxis.Screen` of a `vaxis.Vaxis` that was never given a tty, and the cells of that screen become
//! the picture. Nothing here knows how to edit.
//!
//! What the client says about its terminal (what a real terminal answers to OSC 10 and 11) arrives as the `ext` op `terminal`, a map with
//! `fg` and `bg` as `0xRRGGBB`; the editor then derives its chrome from them exactly as it does from a terminal's answer. Until it comes the chrome
//! is plain (reverse video), as in a terminal that does not answer.
const std = @import("std");
const protocol = @import("protocol");
const editor = @import("editor");
const keymap = @import("keymap");
const vaxis = @import("vaxis");
const tui = @import("main.zig");
const embed_core = @import("embed_core.zig");

const mp = protocol.msgpack;

/// The keys `terminal`'s payload may hold: `fg` and `bg` today. A reader skips a key it does not know (so a later field is harmless); a bound
/// keeps a hostile map from being walked, and every entry costs at least two bytes, so this is a limit on nonsense, not on real payloads.
const max_terminal_fields: usize = 16;

/// The most wheel turns one `scroll` request becomes. A turn is three rows and the editor clamps at the ends of the text, so more than this
/// in one request cannot show more; it would only spend time.
const max_scroll_turns: u64 = 1024;

/// How soon the loop should call `tick` again while the editor has work left for later (a parse in slices): the same pace the terminal's
/// ticker uses.
const busy_wake_ms: u32 = 50;

/// The buffer of the discarding writer the editor is given where a terminal's writer would be: vaxis writes resize sequences and colour
/// queries there, and this mode has no terminal to say them to.
const discard_buffer_bytes: usize = 1024;

/// What the answer of a core op over the protocol's frame limit (16 MiB) is answered with: the client asks for less (a smaller `snapshot`, a
/// document in pieces).
const too_big_text = "the answer is too big for one frame";

/// The service `protocol.service.run` drives: one editor, one surface (0), the grid the client attached.
pub const Service = struct {
    /// What messages are written in now; `hello` sets it.
    codec: protocol.Codec = .msgpack,

    gpa: std.mem.Allocator,
    io: std.Io,
    rt: editor.Runtime,
    /// The shared host state: the chords, the pickers, the prompt, the clipboard, the message line.
    ui: keymap.Ui,
    clip: keymap.MemoryClipboard,
    mouse: keymap.Mouse,
    /// One snapshot per pane's view (one pane today: the terminal editor's panes, through the same `draw`).
    snaps: tui.Snaps,
    /// The runtime's events, copied out of it before every `ui.reportEvents` (which clears the runtime's list for the status line): the core
    /// level's `events` op answers from this queue, so no event is lost whichever level ran the command (`embed_core.Events`).
    events: embed_core.Events = .{},
    /// The terminal editor's state machine, over an editor with no terminal.
    state: tui.State,
    /// Vaxis with no tty: its screen is the picture's source. It needs an environment for the capabilities a terminal would answer; a client
    /// says nothing of that, so it gets an empty map.
    vx: vaxis.Vaxis,
    env: std.process.Environ.Map,
    /// Where vaxis writes what it would say to a terminal.
    discard: std.Io.Writer.Discarding,
    discard_buf: [discard_buffer_bytes]u8,
    /// Between a bracketed paste's start and end; the protocol has no bracketed paste, so it stays null.
    pasting: ?std.ArrayList(u8) = null,
    /// One arena per picture: the strings of the draft and the arrays the sender makes borrow it until the message is encoded.
    frame_arena: std.heap.ArenaAllocator,
    sender: protocol.sender.Sender,
    /// Whether a surface has been attached (a view of one that has not is `bad_request`).
    attached: bool = false,
    rows: u16 = 0,
    cols: u16 = 0,
    /// The key just applied took a key that types, so the `text` that follows it is the same typing twice: a chord takes its letters as keys, the
    /// text the client sends with `from_key` after them is dropped.
    swallow_text: bool = false,

    /// An editor with `files` opened (relative to `root`), not attached to any size yet. The service lives at the address it is created
    /// at: the editor's state points into it.
    /// The most events the core level keeps for a client that does not ask: when more come, the oldest go and are counted (`events`' `dropped`).
    pub const max_events: usize = embed_core.max_events;

    /// Whether the client's terminal may be sent colours (`NO_COLOR`): with `on` the chrome is plain reverse video whatever colours the client says its terminal has
    /// (`State.look`'s `mono`, which the terminal editor takes from the same variable). `run` calls it from the environment.
    pub fn setNoColor(self: *Service, on: bool) void {
        self.vx.caps.no_color = on;
        // the classes' looks change with the chrome: the next picture is whole again
        self.sender.reset();
    }

    pub fn create(gpa: std.mem.Allocator, io: std.Io, root: []const u8, files: []const []const u8) !*Service {
        const self = try gpa.create(Service);
        errdefer gpa.destroy(self);

        self.codec = .msgpack;
        self.gpa = gpa;
        self.io = io;
        self.attached = false;
        self.rows = 0;
        self.cols = 0;

        // As `main`: the first buffer is an empty untitled one; the first file replaces it.
        self.rt = try editor.Runtime.init(gpa, io, root, "untitled", "");
        errdefer self.rt.deinit();
        for (files) |path| _ = try self.rt.open(path);

        self.clip = .init(gpa);
        errdefer self.clip.deinit();

        self.env = .init(gpa);
        errdefer self.env.deinit();

        self.discard = .init(&self.discard_buf);
        self.vx = try vaxis.init(io, gpa, &self.env, .{});
        errdefer self.vx.deinit(gpa, &self.discard.writer);

        self.ui = .{ .clipboard = self.clip.clipboard() };
        tui.initUi(&self.ui);
        self.ui.syntax_supported = true;
        errdefer self.ui.deinit(gpa);
        self.ui.loadZone(gpa, io); // after the errdefer: it is freed with the rest of the Ui

        self.mouse = .{};
        self.snaps = tui.Snaps.init(gpa);
        errdefer self.snaps.deinit();
        self.events = .{};
        errdefer self.events.deinit(gpa);

        self.pasting = null;
        self.frame_arena = .init(gpa);
        errdefer self.frame_arena.deinit();

        self.sender = protocol.sender.Sender.init(gpa);
        errdefer self.sender.deinit();

        self.state = .{
            .gpa = gpa,
            .rt = &self.rt,
            .ui = &self.ui,
            .snaps = &self.snaps,
            .vx = &self.vx,
            .out = &self.discard.writer,
            .pointer = &self.mouse,
            .pasting = &self.pasting,
        };

        try self.events.capture(gpa, &self.rt);
        try self.ui.reportEvents(gpa, &self.rt);
        return self;
    }

    pub fn destroy(self: *Service) void {
        const gpa = self.gpa;
        self.sender.deinit();
        self.frame_arena.deinit();
        self.snaps.deinit();
        self.events.deinit(gpa);
        self.ui.deinit(gpa);
        self.vx.deinit(gpa, &self.discard.writer);
        self.env.deinit();
        self.clip.deinit();
        if (self.pasting) |*p| p.deinit(gpa);
        self.rt.deinit();
        gpa.destroy(self);
    }

    /// Whether the user has quit (Ctrl+Q, once its questions are answered). The loop ends the process after writing what the request that quit
    /// caused: the client sees its answer, then the end of the stream. Nothing is applied or answered after that.
    pub fn done(self: *const Service) bool {
        return !self.ui.running;
    }

    /// One message from the client: answers it into `out`. `hello`, `open`, `close`, `focus`, `attach` (the size; the reply is the first picture,
    /// whole), `detach`, `view` (apply the input, then the picture; `look.rows` and `look.cols` resize; `look.have` says what the client holds),
    /// and `ext` with the op `terminal`. Everything else is `unsupported`; a `view` of a surface that is not attached is `bad_request`.
    pub fn handle(self: *Service, channel: protocol.Channel, m: protocol.Message, out: *mp.Writer) !void {
        _ = channel; // a service with no children speaks on channel 0, and answers there
        switch (m) {
            .request => |req| try self.request(req, out),
            // The host does not send replies or events; one is a message this side cannot answer.
            .reply, .event => {},
        }
    }

    fn request(self: *Service, req: protocol.Request, out: *mp.Writer) !void {
        if (self.done()) return; // frames read together with the one that quit
        switch (req.body) {
            .hello => |h| {
                if (!protocol.speaks(h.proto)) {
                    try self.fail(out, req.id, .unsupported);
                    return;
                }
                self.codec = protocol.codec.negotiate(h.codecs, &.{.msgpack}) orelse .msgpack;
                try self.reply(out, req.id, .{ .ok = .{ .hello = .{
                    .tool = "lcod",
                    .caps = .{ .grid = true },
                    .codec = self.codec,
                } } });
            },
            .open => try self.reply(out, req.id, .{ .ok = .{ .opened = 1 } }),
            .close => {
                self.detachSurface();
                try self.reply(out, req.id, .{ .ok = .done });
            },
            .focus => try self.reply(out, req.id, .{ .ok = .done }),
            .detach => {
                self.detachSurface();
                try self.reply(out, req.id, .{ .ok = .done });
            },
            .attach => |att| {
                if (att.surface != 0) {
                    try self.fail(out, req.id, .bad_request);
                    return;
                }
                try self.resize(att.rows, att.cols);
                self.attached = true;
                self.sender.reset(); // the first picture of a fresh stream is whole
                try self.answerView(out, req.id, 0);
            },
            .view => |v| {
                if (!self.attached or v.surface != 0) {
                    try self.fail(out, req.id, .bad_request);
                    return;
                }
                if (v.look.rows != null or v.look.cols != null) {
                    try self.resize(v.look.rows orelse self.rows, v.look.cols orelse self.cols);
                }
                if (v.input) |in| {
                    self.applyInput(in) catch {
                        try self.fail(out, req.id, .bad_request);
                        return;
                    };
                    try self.events.capture(self.gpa, &self.rt);
                    try self.ui.reportEvents(self.gpa, &self.rt);
                }
                try self.answerView(out, req.id, v.look.have);
            },
            .ext => |ext| {
                if (std.mem.eql(u8, ext.op, "terminal")) {
                    try self.terminal(ext.payload, out, req.id);
                    return;
                }
                // the core level: one answer map per op (`embed_core.zig`)
                var result: mp.Writer = .{ .gpa = self.gpa };
                defer result.deinit();
                const known = embed_core.answer(self.gpa, &self.rt, &self.ui, &self.events, ext.op, ext.payload, &result) catch |err| switch (err) {
                    error.BadPayload => return self.fail(out, req.id, .bad_request),
                    // the answer passed the writer's limit (a document over the frame limit): an error reply, not the end of the connection
                    error.TooLarge => return self.failText(out, req.id, .failed, too_big_text),
                    else => |e| return e,
                };
                if (!known) return self.fail(out, req.id, .unsupported);
                try self.events.capture(self.gpa, &self.rt);
                try self.ui.reportEvents(self.gpa, &self.rt);
                self.reply(out, req.id, .{ .ok = .{ .ext = .{ .op = ext.op, .payload = result.bytes() } } }) catch |err| switch (err) {
                    // the payload fits, but the reply that frames it does not
                    error.FrameTooLarge => return self.failText(out, req.id, .failed, too_big_text),
                    else => |e| return e,
                };
            },
            else => try self.fail(out, req.id, .unsupported),
        }
    }

    pub fn unreadable(self: *Service, channel: protocol.Channel, id: ?protocol.Id, _: protocol.codec.DecodeError, out: *mp.Writer) !void {
        _ = channel;
        const rid = id orelse return; // no id: there is nothing to answer
        try self.fail(out, rid, .bad_request);
    }

    /// The clock's turn: polls the editor (files, language servers, parsing) and, when something changed that the client has not been shown, pushes a
    /// `frame` event with the picture. The result is how long until the next turn (while the editor is busy), or null.
    pub fn tick(self: *Service, now_ms: u64, out: *mp.Writer) !?u32 {
        _ = now_ms; // the editor's own clock is what its services poll with
        if (self.done()) return null;
        const acted = try self.state.handle(.tick);
        if (acted) try self.pushFrame(out);
        return self.nextWake();
    }

    pub fn nextWake(self: *const Service) ?u32 {
        return if (self.rt.busy()) busy_wake_ms else null;
    }

    // ---- the protocol's answers ----

    fn reply(self: *Service, out: *mp.Writer, id: protocol.Id, result: protocol.Result) !void {
        try protocol.codec.encodeOn(self.codec, out, protocol.own_channel, .{ .reply = .{ .id = id, .result = result } });
    }

    fn fail(self: *Service, out: *mp.Writer, id: protocol.Id, code: protocol.ErrorCode) !void {
        try self.reply(out, id, .{ .err = .{ .code = code } });
    }

    /// A failed answer with text: what went wrong, in a word a client can show.
    fn failText(self: *Service, out: *mp.Writer, id: protocol.Id, code: protocol.ErrorCode, text: []const u8) !void {
        try self.reply(out, id, .{ .err = .{ .code = code, .text = text } });
    }

    /// The picture of the whole screen as it is now, answering `have` (a whole picture when the client holds nothing or another stream).
    fn answerView(self: *Service, out: *mp.Writer, id: protocol.Id, have: u64) !void {
        const pic = try self.buildPicture(have);
        try self.reply(out, id, .{ .ok = .{ .picture = .{ .surface = 0, .picture = pic } } });
    }

    /// A picture nobody asked for: a patch against what the sender last sent, or nothing when nothing changed.
    fn pushFrame(self: *Service, out: *mp.Writer) !void {
        if (!self.attached) return;
        _ = self.frame_arena.reset(.retain_capacity);
        const a = self.frame_arena.allocator();
        const frame = try self.buildDraft(a);
        const pic = (try self.sender.nextPush(a, frame)) orelse return;
        try protocol.codec.encodeOn(self.codec, out, protocol.own_channel, .{ .event = .{ .frame = .{ .surface = 0, .picture = pic } } });
    }

    fn buildPicture(self: *Service, have: u64) !protocol.Picture {
        _ = self.frame_arena.reset(.retain_capacity);
        const a = self.frame_arena.allocator();
        const frame = try self.buildDraft(a);
        return try self.sender.next(a, frame, have);
    }

    fn detachSurface(self: *Service) void {
        self.attached = false;
        self.sender.reset();
    }

    /// Gives the screen the size the client asked for, as a terminal's resize event would.
    fn resize(self: *Service, rows: u16, cols: u16) !void {
        self.rows = rows;
        self.cols = cols;
        _ = try self.state.handle(.{ .winsize = .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 } });
    }

    // ---- the client's terminal ----

    /// The `ext` op `terminal`: one MessagePack map with `fg` and `bg` (what OSC 10 and 11 answer), fed to the state as colour reports. The chrome
    /// is derived from them, so every class may change: the next picture is whole again.
    fn terminal(self: *Service, payload: []const u8, out: *mp.Writer, id: protocol.Id) !void {
        var fg: ?[3]u8 = null;
        var bg: ?[3]u8 = null;
        var cur = mp.Cursor.init(payload);
        const n = cur.readMapLen() catch {
            try self.fail(out, id, .bad_request);
            return;
        };
        if (n > max_terminal_fields) {
            try self.fail(out, id, .bad_request);
            return;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const key = cur.readStr() catch {
                try self.fail(out, id, .bad_request);
                return;
            };
            if (std.mem.eql(u8, key, "fg") or std.mem.eql(u8, key, "bg")) {
                const v = cur.readUint() catch {
                    try self.fail(out, id, .bad_request);
                    return;
                };
                if (v > 0xffffff) {
                    try self.fail(out, id, .bad_request);
                    return;
                }
                const rgb: [3]u8 = .{ @intCast(v >> 16), @intCast((v >> 8) & 0xff), @intCast(v & 0xff) };
                if (key[0] == 'f') fg = rgb else bg = rgb;
            } else {
                // a field a later version added: skipped, as every reader skips a key it does not know
                cur.skip() catch {
                    try self.fail(out, id, .bad_request);
                    return;
                };
            }
        }
        if (cur.remaining() != 0) {
            try self.fail(out, id, .bad_request);
            return;
        }
        if (fg) |rgb| _ = try self.state.handle(.{ .color_report = .{ .kind = .fg, .value = rgb } });
        if (bg) |rgb| _ = try self.state.handle(.{ .color_report = .{ .kind = .bg, .value = rgb } });
        self.sender.reset();
        try self.reply(out, id, .{ .ok = .{ .ext = .{ .op = "terminal" } } });
    }

    // ---- input ----

    /// Runs what the player did through the state, as the terminal's loop would: a key press, the text a key typed (one event per code point),
    /// a click or a scroll.
    fn applyInput(self: *Service, in: protocol.Input) !void {
        switch (in) {
            .key => |k| {
                if (k.action == .release) return; // an editor ignores the key coming up
                const cp = keyCodepoint(k.key) orelse return;
                // A plain character key is the key that types text, and the text comes as `input.text` (the protocol says a tool that takes the
                // key does not take the text twice): outside a chord it is not applied, so typing comes only from text. A chord does take
                // letters as letters, and the text the client sends after that key is then the same typing twice: dropped.
                if (plainCharacter(k.key, k.mods)) {
                    if (!self.ui.chord.active()) {
                        self.swallow_text = false;
                        return;
                    }
                    self.swallow_text = true;
                } else {
                    self.swallow_text = false;
                }
                _ = try self.state.handle(.{ .key_press = .{ .codepoint = cp, .mods = modsOf(k.mods) } });
            },
            .text => |t| {
                if (t.from_key and self.swallow_text) {
                    self.swallow_text = false; // the chord took this key already
                    return;
                }
                self.swallow_text = false;
                var view = std.unicode.Utf8View.init(t.utf8) catch return error.BadText;
                var it = view.iterator();
                while (it.nextCodepoint()) |cp| {
                    if (self.done()) break; // what was typed after the answer that quit is not applied
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch return error.BadText;
                    _ = try self.state.handle(.{ .key_press = .{ .codepoint = cp, .text = buf[0..n] } });
                }
            },
            .click => |c| {
                self.swallow_text = false;
                _ = try self.state.handle(.{ .mouse = .{
                    .col = saturateI16(c.col),
                    .row = saturateI16(c.row),
                    .button = switch (c.button) {
                        .left => .left,
                        .right => .right,
                        .middle => .middle,
                    },
                    .mods = .{ .shift = c.mods.shift, .alt = c.mods.alt, .ctrl = c.mods.ctrl },
                    .type = switch (c.phase) {
                        .press => .press,
                        .drag => .drag,
                        .release => .release,
                    },
                } });
            },
            .scroll => |delta| {
                self.swallow_text = false;
                const width = self.vx.screen.width;
                const height = self.vx.screen.height;
                if (width == 0 or height == 0) return;
                const mag: u64 = if (delta < 0) @intCast(-@as(i64, delta)) else @intCast(delta);
                // three lines a turn, rounded up: the lines `State.addWheel` takes off one wheel report
                var turns: u64 = (mag + 2) / 3;
                if (turns > max_scroll_turns) turns = max_scroll_turns;
                if (turns == 0) return;
                const mouse: vaxis.Mouse = .{
                    .col = @intCast(width / 2),
                    .row = @intCast(height / 2),
                    .button = if (delta < 0) .wheel_up else .wheel_down,
                    .mods = .{},
                    .type = .press,
                };
                for (0..turns) |_| _ = try self.state.handle(.{ .mouse = mouse });
                try self.state.flushWheel();
            },
        }
    }

    // ---- the picture ----

    /// Draws the screen as the terminal would and turns its cells into a draft: one row per screen row, a run where the style changes, the
    /// cursor where `draw` placed it. Allocated from `a`; the sender borrows it until the message is encoded.
    fn buildDraft(self: *Service, a: std.mem.Allocator) !protocol.draft.Frame {
        const width = self.vx.screen.width;
        const height = self.vx.screen.height;

        // The same function that paints a terminal paints this screen: one render path, so the picture cannot drift from it.
        try tui.draw(self.vx.window(), &self.rt, &self.snaps, &self.ui, a, self.state.look());

        // Where `draw` put the cursor (read after it drew, not before).
        const cursor_row: ?usize = if (self.vx.screen.cursor_vis and @as(usize, self.vx.screen.cursor.row) < height)
            self.vx.screen.cursor.row
        else
            null;
        const cursor_col: usize = if (cursor_row != null and @as(usize, self.vx.screen.cursor.col) < width)
            self.vx.screen.cursor.col
        else
            width;

        const lines = try a.alloc([]const protocol.draft.Run, height);
        var styles: std.ArrayList(protocol.draft.Style) = .empty;
        var cursor: ?protocol.Cursor = null;

        for (0..height) |r| {
            // Where each cell's glyph starts in the row's text, for the cursor's byte offset.
            const offsets = try a.alloc(usize, width);
            var text: std.ArrayList(u8) = .empty;
            var runs: std.ArrayList(RunMeta) = .empty;
            var run_style: ?vaxis.Style = null;
            var run_start: usize = 0;

            var col: usize = 0;
            while (col < width) {
                const cell = self.vx.screen.readCell(@intCast(col), @intCast(r)) orelse break;
                // A wide glyph is written at its own column and its continuation cell is left blank: the glyph's own width says how many
                // cells belong to it, and they all point at its text.
                const w: usize = @max(1, @as(usize, cell.char.width));
                const at = text.items.len;
                var next = col;
                while (next < @min(col + w, width)) : (next += 1) offsets[next] = at;
                try text.appendSlice(a, cell.char.grapheme);
                if (run_style) |s| {
                    if (!vaxis.Style.eql(s, cell.style)) {
                        try addRun(a, &runs, &styles, run_start, at, s);
                        run_style = cell.style;
                        run_start = at;
                    }
                } else {
                    run_style = cell.style;
                    run_start = at;
                }
                col += w;
            }
            if (run_style) |s| try addRun(a, &runs, &styles, run_start, text.items.len, s);

            // The cursor's offset is into the row's text (the gutter and all); the row keeps at least the bytes before it when blank cells at
            // the end are dropped.
            var floor: usize = 0;
            var caret: ?u32 = null;
            if (cursor_row != null and cursor_row.? == r) {
                const at = if (cursor_col < width) offsets[cursor_col] else text.items.len;
                floor = at;
                caret = std.math.cast(u32, at) orelse std.math.maxInt(u32);
            }
            trimTrailing(&runs, &text, floor);
            const owned = try text.toOwnedSlice(a);
            const line = try a.alloc(protocol.draft.Run, runs.items.len);
            for (runs.items, 0..) |meta, i| line[i] = .{ .text = owned[meta.start..meta.end], .class = meta.class };
            lines[r] = line;
            if (caret) |offset| cursor = .{
                .row = @intCast(r),
                .offset = @min(offset, std.math.cast(u32, owned.len) orelse std.math.maxInt(u32)),
                .shape = shapeOf(self.vx.screen.cursor_shape),
            };
        }

        return .{ .lines = lines, .cursor = cursor, .styles = styles.items };
    }
};

/// One run of a row while it is being built: where its text starts and ends in the row's text, and its class (empty: plain).
const RunMeta = struct {
    start: usize,
    end: usize,
    class: []const u8,
};

/// Adds the run `text[start..end]` in `style`: its class name is computed once per run, its look is remembered in `styles` when the class is new.
fn addRun(
    a: std.mem.Allocator,
    runs: *std.ArrayList(RunMeta),
    styles: *std.ArrayList(protocol.draft.Style),
    start: usize,
    end: usize,
    style: vaxis.Style,
) !void {
    const name = try className(a, style);
    if (name.len > 0) {
        var known = false;
        for (styles.items) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                known = true;
                break;
            }
        }
        if (!known) try styles.append(a, .{ .name = name, .look = lookOf(style) });
    }
    try runs.append(a, .{ .start = start, .end = end, .class = name });
}

/// Drops the blank plain cells at the end of a row (the host leaves the rest of the row blank), keeping at least `floor` bytes: the text before
/// the cursor, which is an offset into the row's text and must stay valid. A styled run's spaces are kept: they are the terminal's background.
fn trimTrailing(runs: *std.ArrayList(RunMeta), text: *std.ArrayList(u8), floor: usize) void {
    var keep = runs.items.len;
    var end = text.items.len;
    while (keep > 0) {
        const m = runs.items[keep - 1];
        if (m.class.len != 0) break; // a styled run keeps its own background to the end
        var e = end;
        while (e > m.start and e > floor and text.items[e - 1] == ' ') e -= 1;
        if (e > m.start) {
            end = e;
            runs.items[keep - 1].end = e;
            break;
        }
        if (m.start < floor) {
            // the floor is inside this blank run: keep up to it
            end = floor;
            runs.items[keep - 1].end = floor;
            break;
        }
        keep -= 1;
        end = m.start;
    }
    runs.shrinkRetainingCapacity(keep);
    text.shrinkRetainingCapacity(end);
}

/// A style's class name, from the style itself: `fg=i4 bg=#fdf6e3 b u:curly rev dim`, in that order. Empty (plain) for the default style. The
/// name must tell two looks apart, so a class the sender numbered once keeps its look; attributes the picture cannot carry (strike-through,
/// blink) are left out, so styles differing only in those share a class.
fn className(a: std.mem.Allocator, style: vaxis.Style) ![]const u8 {
    if (vaxis.Style.eql(style, .{})) return "";
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    if (style.fg != .default) {
        try comma(&out, a, &first);
        try appendColor(&out, a, "fg", style.fg);
    }
    if (style.bg != .default) {
        try comma(&out, a, &first);
        try appendColor(&out, a, "bg", style.bg);
    }
    if (style.bold) try word(&out, a, &first, "b");
    if (style.italic) try word(&out, a, &first, "i");
    switch (style.ul_style) {
        .off => {},
        .single, .double, .dashed => try word(&out, a, &first, "u:single"), // the picture has one single underline; the others read as it
        .curly => try word(&out, a, &first, "u:curly"),
        .dotted => try word(&out, a, &first, "u:dotted"),
    }
    if (style.reverse) try word(&out, a, &first, "rev");
    if (style.dim) try word(&out, a, &first, "dim");
    if (out.items.len == 0) return ""; // only attributes the picture drops
    return out.toOwnedSlice(a);
}

fn comma(out: *std.ArrayList(u8), a: std.mem.Allocator, first: *bool) !void {
    if (!first.*) try out.append(a, ' ');
    first.* = false;
}

fn word(out: *std.ArrayList(u8), a: std.mem.Allocator, first: *bool, text: []const u8) !void {
    try comma(out, a, first);
    try out.appendSlice(a, text);
}

fn appendColor(out: *std.ArrayList(u8), a: std.mem.Allocator, prefix: []const u8, c: vaxis.Cell.Color) !void {
    switch (c) {
        .default => {},
        .rgb => |rgb| try out.print(a, "{s}=#{x:0>2}{x:0>2}{x:0>2}", .{ prefix, rgb[0], rgb[1], rgb[2] }),
        .index => |index| try out.print(a, "{s}=i{d}", .{ prefix, index }),
    }
}

/// The look a class brings: the colours and weights of the style, as the picture's `Look` can carry them. `fg`/`bg` are RGB, the `_index` forms a
/// palette colour, and the underline is single, curly or dotted (the others have no form of their own and read as single).
fn lookOf(style: vaxis.Style) protocol.ClassDef.Look {
    var look: protocol.ClassDef.Look = .{
        .bold = style.bold,
        .italic = style.italic,
        .underline = switch (style.ul_style) {
            .off => .none,
            .curly => .curly,
            .dotted => .dotted,
            else => .single,
        },
        .reverse = style.reverse,
        .dim = style.dim,
    };
    switch (style.fg) {
        .default => {},
        .rgb => |rgb| look.fg = rgbOf(rgb),
        .index => |index| look.fg_index = index,
    }
    switch (style.bg) {
        .default => {},
        .rgb => |rgb| look.bg = rgbOf(rgb),
        .index => |index| look.bg_index = index,
    }
    return look;
}

fn rgbOf(rgb: [3]u8) protocol.Rgb {
    return (@as(protocol.Rgb, rgb[0]) << 16) | (@as(protocol.Rgb, rgb[1]) << 8) | rgb[2];
}

/// The picture's shape for a vaxis cursor: a block, an underline, or the bar it defaults to.
fn shapeOf(shape: vaxis.Cell.CursorShape) protocol.Shape {
    return switch (shape) {
        .block, .block_blink => .block,
        .underline, .underline_blink => .underline,
        else => .bar,
    };
}

/// A protocol click coordinate (a cell, from bytes that may say anything) as vaxis has it: past the end of a terminal's memory it is clamped,
/// where the state ignores it, rather than a panic.
fn saturateI16(v: u16) i16 {
    return @intCast(@min(v, std.math.maxInt(i16)));
}

fn modsOf(mods: protocol.Mods) vaxis.Key.Modifiers {
    return .{ .shift = mods.shift, .alt = mods.alt, .ctrl = mods.ctrl, .super = mods.super };
}

/// Whether a key is one that types a character rather than naming an action: a letter, a digit, space, comma, minus or equal, with no control
/// modifier. Shift is not a shortcut modifier here (it changes the character, which `input.text` carries); Ctrl, Alt and Super make a key a
/// command.
fn plainCharacter(k: protocol.Key, mods: protocol.Mods) bool {
    if (mods.ctrl or mods.alt or mods.super) return false;
    const cp = keyCodepoint(k) orelse return false;
    // The typing keys are the printable ASCII ones: letters, the number row, space, comma, minus, equal. Every named key (enter, tab, the
    // arrows, the function keys) is outside that range, and so is a key this side has no name for.
    return cp >= 0x20 and cp < 0x7f;
}

/// The codepoint vaxis would report for a protocol key: a letter is its lowercase codepoint, a digit its character, and the named keys their
/// vaxis codepoints. A key with no such form (a modifier on its own, a keypad add) is nothing to apply.
fn keyCodepoint(k: protocol.Key) ?u21 {
    // The vocabulary is declared in order (letters, the number row, the function keys); its order is the arithmetic's only assumption.
    const n: u32 = @backingInt(k);
    const letters: u32 = @backingInt(protocol.Key.a);
    if (n >= letters and n < letters + 26) return @intCast('a' + (n - letters));
    const digits: u32 = @backingInt(protocol.Key.n0);
    if (n >= digits and n < digits + 10) return @intCast('0' + (n - digits));
    const functions: u32 = @backingInt(protocol.Key.f1);
    if (n >= functions and n < functions + 12) return @intCast(vaxis.Key.f1 + (n - functions));
    return switch (k) {
        .space => ' ',
        .comma => ',',
        .minus => '-',
        .equal => '=',
        .enter => vaxis.Key.enter,
        .tab => vaxis.Key.tab,
        .escape => vaxis.Key.escape,
        .backspace => vaxis.Key.backspace,
        .delete => vaxis.Key.delete,
        .insert => vaxis.Key.insert,
        .left => vaxis.Key.left,
        .right => vaxis.Key.right,
        .up => vaxis.Key.up,
        .down => vaxis.Key.down,
        .home => vaxis.Key.home,
        .end => vaxis.Key.end,
        .page_up => vaxis.Key.page_up,
        .page_down => vaxis.Key.page_down,
        else => null,
    };
}

/// `lcod --embed [files]`: runs the service on stdin and stdout until the client closes stdin.
pub fn run(init: std.process.Init, files: []const []const u8) !void {
    const svc = try Service.create(init.gpa, init.io, ".", files);
    defer svc.destroy();
    // The environment, as `main` reads it: the syntax style, whether the version control marks are on, the servers to run, and `NO_COLOR` (as
    // vaxis reads it for the terminal editor: an empty value is not set, and then no colour is sent).
    svc.setNoColor(if (init.environ_map.get("NO_COLOR")) |v| v.len != 0 else false);
    svc.ui.syntax_style = keymap.SyntaxStyle.parse(init.environ_map.get("LCOD_SYNTAX"));
    svc.rt.vcs.enabled = init.environ_map.get("LCOD_NO_VCS") == null;
    try svc.rt.configureServers(init.arena.allocator(), init.environ_map);
    protocol.service.run(Service, init, svc);
}

test {
    _ = embed_core;
    _ = @import("embed_test.zig");
}
