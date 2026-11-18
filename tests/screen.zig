//! `zig build screen -- [files...] -- step...`: drives `fugon --embed` from the command line and prints what the screen shows, so a person (or an agent)
//! can look at the terminal editor without a terminal. It starts the editor as a child process and speaks the protocol with it over pipes, as a
//! workspace would; nothing here is the editor.
//!
//! Steps, run in order after the editor has been attached at 24 rows by 80 columns:
//!
//! | step | does |
//! | --- | --- |
//! | `key:alt+k` | presses a key (the protocol's key names, `+` between modifiers `ctrl` `shift` `alt` `super` and the key: `enter`, `left`, `page_down`, `f1`, `a`) |
//! | `text:abc` | types the text after the first colon (it may hold colons and spaces) |
//! | `size:12x60` | resizes the screen (rows by columns) |
//! | `colors:light` | tells the editor its terminal is light (solarized light, fg `#657b83` bg `#fdf6e3`); `dark` (fg `#839496` bg `#002b36`); `plain` is the start, no answer |
//! | `show` | prints the screen as text, with the cursor |
//! | `attrs` | prints the runs that are not plain, with their look |
//!
//! Example: `zig build screen -- a.zig -- key:end text:} show attrs`. The exit status is 0 when every step ran.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

/// The look of a terminal the editor is told about: what its OSC 10 and 11 answers would be.
pub const Colors = enum { light, dark, plain };

/// One step of a script.
pub const Step = union(enum) {
    key: protocol.KeyPress,
    text: []const u8,
    size: struct { rows: u16, cols: u16 },
    colors: Colors,
    show,
    attrs,
};

/// A step that is not one of the table's, or whose argument is wrong (an unknown key name, `size:24`, `size:0x80`, `colors:purple`).
pub const BadStep = error.BadStep;

/// Reads one step. `text:` keeps what follows the first colon as it is (no trimming); the others are exact.
pub fn parseStep(arg: []const u8) error{BadStep}!Step {
    if (std.mem.eql(u8, arg, "show")) return .show;
    if (std.mem.eql(u8, arg, "attrs")) return .attrs;
    if (std.mem.startsWith(u8, arg, "text:")) return .{ .text = arg["text:".len..] };
    if (std.mem.startsWith(u8, arg, "colors:")) {
        const name = arg["colors:".len..];
        if (std.mem.eql(u8, name, "light")) return .{ .colors = .light };
        if (std.mem.eql(u8, name, "dark")) return .{ .colors = .dark };
        if (std.mem.eql(u8, name, "plain")) return .{ .colors = .plain };
        return error.BadStep;
    }
    if (std.mem.startsWith(u8, arg, "size:")) {
        const rest = arg["size:".len..];
        const x = std.mem.indexOfScalar(u8, rest, 'x') orelse return error.BadStep;
        const rows = try decimal(rest[0..x]);
        const cols = try decimal(rest[x + 1 ..]);
        if (rows == 0 or cols == 0) return error.BadStep;
        return .{ .size = .{ .rows = rows, .cols = cols } };
    }
    if (std.mem.startsWith(u8, arg, "key:")) return .{ .key = try parseKey(arg["key:".len..]) };
    return error.BadStep;
}

/// A decimal number that fits a `u16`, and nothing else: no sign, no space, no digits of another base.
fn decimal(s: []const u8) error{BadStep}!u16 {
    if (s.len == 0) return error.BadStep;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return error.BadStep;
    return std.fmt.parseInt(u16, s, 10) catch error.BadStep;
}

/// `ctrl+shift+end`: the parts before the last `+` are modifiers, in any order, and the last is the key's name.
fn parseKey(s: []const u8) error{BadStep}!protocol.KeyPress {
    var mods: protocol.Mods = .{};
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, at, '+')) |plus| {
        try addModifier(&mods, s[at..plus]);
        at = plus + 1;
    }
    const name = s[at..];
    if (name.len == 0) return error.BadStep;
    const key = std.meta.stringToEnum(protocol.Key, name) orelse return error.BadStep;
    return .{ .key = key, .mods = mods };
}

/// Sets the modifier `part` names; a modifier said twice is not a step (the parts are exact).
fn addModifier(mods: *protocol.Mods, part: []const u8) error{BadStep}!void {
    if (std.mem.eql(u8, part, "ctrl")) {
        if (mods.ctrl) return error.BadStep;
        mods.ctrl = true;
    } else if (std.mem.eql(u8, part, "shift")) {
        if (mods.shift) return error.BadStep;
        mods.shift = true;
    } else if (std.mem.eql(u8, part, "alt")) {
        if (mods.alt) return error.BadStep;
        mods.alt = true;
    } else if (std.mem.eql(u8, part, "super")) {
        if (mods.super) return error.BadStep;
        mods.super = true;
    } else {
        return error.BadStep;
    }
}

/// The screen as text: a header `screen rows=N cursor=R:O` (`cursor=none` without one; `O` is the byte offset in the row, as the protocol says),
/// then each of the rows the screen holds as `|` and the row's text with trailing blanks cut.
pub fn writeScreen(w: *std.Io.Writer, screen: *const protocol.screen.Screen) std.Io.Writer.Error!void {
    const rows = screen.rowCount();
    if (screen.cursor) |c| {
        try w.print("screen rows={d} cursor={d}:{d}\n", .{ rows, c.row, c.offset });
    } else {
        try w.print("screen rows={d} cursor=none\n", .{rows});
    }
    for (0..rows) |row| {
        try w.writeByte('|');
        // Where the row's text stops saying something: the byte after its last non-blank one. Trailing blanks are the host's padding.
        var end: usize = 0;
        var at: usize = 0;
        for (0..screen.runCount(row)) |j| {
            const text = screen.run(row, j).text;
            for (text, 0..) |ch, i| {
                if (ch != ' ') end = at + i + 1;
            }
            at += text.len;
        }
        var written: usize = 0;
        var j: usize = 0;
        while (j < screen.runCount(row) and written < end) : (j += 1) {
            const text = screen.run(row, j).text;
            const take = @min(text.len, end - written);
            try w.writeAll(text[0..take]);
            written += take;
        }
        try w.writeByte('\n');
    }
}

/// The runs whose class has a look, one per line: `R:C0-C1 "text" look` with the cell columns of the run (`C1` exclusive) and the look as words in
/// this order: `fg=#rrggbb` or `fg=iN`, `bg=...`, `bold`, `italic`, `underline=single|curly|dotted`, `reverse`, `dim`. Runs of a class with no look
/// are not shown; a look with no word at all shows as `plain-look`.
pub fn writeAttrs(w: *std.Io.Writer, screen: *const protocol.screen.Screen) std.Io.Writer.Error!void {
    for (0..screen.rowCount()) |row| {
        // Where the next run that has no column of its own starts, in cells. A placed run says its own.
        var cells: usize = 0;
        for (0..screen.runCount(row)) |j| {
            const part = screen.run(row, j);
            const c0: usize = if (part.col) |col| col else cells;
            const c1 = c0 + protocol.width.columns(part.text);
            cells = c1;
            const look = screen.classLook(part.class) orelse continue;
            try w.print("{d}:{d}-{d} \"", .{ row, c0, c1 });
            try w.writeAll(part.text);
            try w.writeAll("\" ");
            try writeLook(w, look);
            try w.writeByte('\n');
        }
    }
}

/// A look as words, in a fixed order, separated by one space; `plain-look` when it carries nothing the picture can say.
fn writeLook(w: *std.Io.Writer, look: protocol.ClassDef.Look) std.Io.Writer.Error!void {
    var first = true;
    // The protocol says an `fg` wins over an `fg_index`; the same for the background.
    if (look.fg) |rgb| {
        try word(w, &first);
        try w.print("fg=#{x:0>2}{x:0>2}{x:0>2}", .{ (rgb >> 16) & 0xff, (rgb >> 8) & 0xff, rgb & 0xff });
    } else if (look.fg_index) |index| {
        try word(w, &first);
        try w.print("fg=i{d}", .{index});
    }
    if (look.bg) |rgb| {
        try word(w, &first);
        try w.print("bg=#{x:0>2}{x:0>2}{x:0>2}", .{ (rgb >> 16) & 0xff, (rgb >> 8) & 0xff, rgb & 0xff });
    } else if (look.bg_index) |index| {
        try word(w, &first);
        try w.print("bg=i{d}", .{index});
    }
    if (look.bold) try literal(w, &first, "bold");
    if (look.italic) try literal(w, &first, "italic");
    switch (look.underline) {
        .none => {},
        .single => try literal(w, &first, "underline=single"),
        .curly => try literal(w, &first, "underline=curly"),
        .dotted => try literal(w, &first, "underline=dotted"),
    }
    if (look.reverse) try literal(w, &first, "reverse");
    if (look.dim) try literal(w, &first, "dim");
    if (first) try literal(w, &first, "plain-look");
}

/// The space between two look words.
fn word(w: *std.Io.Writer, first: *bool) std.Io.Writer.Error!void {
    if (!first.*) try w.writeByte(' ');
    first.* = false;
}

/// One look word.
fn literal(w: *std.Io.Writer, first: *bool, text: []const u8) std.Io.Writer.Error!void {
    try word(w, first);
    try w.writeAll(text);
}

// ---- the conversation with the editor ----

/// The grid the editor is attached at: the terminal editor's usual 24 rows by 80 columns.
const attach_rows: u16 = 24;
const attach_cols: u16 = 80;

/// How long a read may wait for the editor to answer. A reply that a correct editor never sends (it answers every request) would otherwise wait
/// forever; ten seconds is far past any reply, even on a loaded machine, and short enough that a person (or an agent) does not sit waiting.
const read_timeout_ms: i32 = 10_000;

/// The one-line summary of the step table, printed when an argument is not a step.
const step_summary = "steps: key:<mods+key> text:<text> size:<rows>x<cols> colors:light|dark|plain show attrs";

/// A message on stderr; the exit status is the caller's.
fn note(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("fugon-screen: " ++ fmt ++ "\n", args) catch {};
    w.flush() catch {};
}

/// The arguments are not a script: say what a step looks like and exit 2, as a program does for a usage error.
fn usage(io: std.Io) noreturn {
    note(io, "{s}", .{step_summary});
    std.process.exit(2);
}

/// The messages that put the editor and the client in step before the steps: `hello`, `open`, `attach`; and then, for each step, a view. The
/// real work: start `fugon --embed files...`, run `steps`, print to `out`.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(gpa);
    var raw_steps: std.ArrayList([]const u8) = .empty;
    defer raw_steps.deinit(gpa);
    var fugon: ?[]const u8 = null;

    var after_dash = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (after_dash) {
            try raw_steps.append(gpa, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--fugon")) {
            i += 1;
            if (i >= args.len) usage(io);
            fugon = args[i];
            continue;
        }
        try files.append(gpa, arg);
    }

    var steps: std.ArrayList(Step) = .empty;
    defer steps.deinit(gpa);
    for (raw_steps.items) |arg| {
        const step = parseStep(arg) catch usage(io);
        try steps.append(gpa, step);
    }

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    run(gpa, io, fugon orelse "fugon", files.items, steps.items, &out.interface) catch |e| {
        if (e != error.Reported) note(io, "failed: {s}", .{@errorName(e)});
        std.process.exit(1);
    };
    try out.flush();
}

/// The client end of the protocol: the editor as a child process, the bytes read from it and the screen it has shown.
const Client = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    /// The request being written: `hello` is msgpack and everything after it is too.
    w: protocol.msgpack.Writer,
    /// The frames read but not decoded yet; `off` is how far the frames already used reach.
    buf: std.ArrayList(u8) = .empty,
    off: usize = 0,
    /// The arrays of the message being handled: a message borrows them and the bytes it was cut from, so it lives only until the next read.
    arena: std.heap.ArenaAllocator,
    screen: protocol.screen.Screen,
    next_id: protocol.Id = 1,
    /// A pushed picture did not apply (the screen missed one): ask for a whole one when the reply being read has been handled.
    need_resync: bool = false,

    fn deinit(self: *Client) void {
        // Idempotent: after `finish` waited, this does nothing. Before that, a failed run must not leave the editor behind.
        self.child.kill(self.io);
        self.buf.deinit(self.gpa);
        self.w.deinit();
        self.arena.deinit();
        self.screen.deinit();
    }

    /// The messages of the handshake, then the first picture.
    fn handshake(self: *Client) !void {
        const hello = try self.call(.{ .hello = .{ .client = "fugon-screen", .codecs = &.{.msgpack} } });
        switch (hello.result) {
            .err => |e| return self.refusal(e),
            .ok => |ok| switch (ok) {
                .hello => |h| if (!protocol.speaks(h.proto))
                    return self.report("the editor speaks protocol {d}, this tool {d}", .{ h.proto, protocol.version }),
                else => return self.report("the editor did not answer hello with a hello", .{}),
            },
        }

        const opened = try self.call(.{ .open = {} });
        switch (opened.result) {
            .err => |e| return self.refusal(e),
            .ok => |ok| switch (ok) {
                .opened => {},
                else => return self.report("the editor did not open a session", .{}),
            },
        }

        const attached = try self.call(.{ .attach = .{ .surface = 0, .rows = attach_rows, .cols = attach_cols } });
        try self.expectPicture(attached);
    }

    /// One step: what the player did (a view), a new size, a terminal's colours, or printing the screen.
    fn step(self: *Client, s: Step, out: *std.Io.Writer) !void {
        switch (s) {
            .key => |k| try self.view(.{ .look = .{ .have = self.screen.seq }, .input = .{ .key = k } }),
            .text => |text| try self.view(.{ .look = .{ .have = self.screen.seq }, .input = .{ .text = .{ .utf8 = text } } }),
            .size => |size| try self.view(.{ .look = .{ .have = self.screen.seq, .rows = size.rows, .cols = size.cols } }),
            .colors => |which| try self.setColors(which),
            .show => {
                try writeScreen(out, &self.screen);
                try out.flush();
            },
            .attrs => {
                try writeAttrs(out, &self.screen);
                try out.flush();
            },
        }
    }

    /// Tells the editor what its terminal looks like (as OSC 10 and 11 would), then asks for the picture the new chrome makes. `plain` is the
    /// editor's start and sends nothing; the view still asks for the picture it has.
    fn setColors(self: *Client, colors: Colors) !void {
        if (colors != .plain) {
            const light = colors == .light;
            const fg: u24 = if (light) 0x657b83 else 0x839496;
            const bg: u24 = if (light) 0xfdf6e3 else 0x002b36;
            var payload: protocol.msgpack.Writer = .{ .gpa = self.gpa };
            defer payload.deinit();
            try payload.map(2);
            try payload.str("fg");
            try payload.uint(fg);
            try payload.str("bg");
            try payload.uint(bg);
            const reply = try self.call(.{ .ext = .{ .op = "terminal", .payload = payload.bytes() } });
            switch (reply.result) {
                .err => |e| return self.refusal(e),
                .ok => {},
            }
        }
        try self.view(.{ .look = .{ .have = self.screen.seq } });
    }

    /// Asks for a picture, applies it and prints nothing: the screen is always what the last reply showed.
    fn view(self: *Client, v: protocol.View) !void {
        const reply = try self.call(.{ .view = v });
        try self.expectPicture(reply);
    }

    /// Sends one request with the next id and reads until its reply. Events before the reply are handled as they come, in order.
    fn call(self: *Client, body: protocol.Body) !protocol.Reply {
        const id = self.next_id;
        self.next_id +%= 1;
        self.w.clear();
        protocol.codec.encodeOn(.msgpack, &self.w, protocol.own_channel, .{ .request = .{ .id = id, .body = body } }) catch |e| {
            return self.report("cannot write a request: {s}", .{@errorName(e)});
        };
        const stdin = self.child.stdin orelse return self.report("the editor's input is closed", .{});
        stdin.writeStreamingAll(self.io, self.w.bytes()) catch |e| {
            return self.report("cannot send to the editor: {s}", .{@errorName(e)});
        };
        return self.await(id);
    }

    /// Reads messages until the reply to `id`: a pushed `frame` is a picture and is applied like one; other events and the tool's own requests
    /// are not for this client.
    fn await(self: *Client, id: protocol.Id) !protocol.Reply {
        while (true) {
            const body = try self.nextBody();
            _ = self.arena.reset(.retain_capacity);
            const message = protocol.codec.decode(.msgpack, body, self.arena.allocator()) catch |e| {
                return self.report("the editor sent a frame that does not read: {s}", .{@errorName(e)});
            };
            switch (message) {
                .reply => |reply| {
                    if (reply.id != id) return self.report("the editor answered request {d}, not {d}", .{ reply.id, id });
                    return reply;
                },
                .event => |event| switch (event) {
                    .frame => |pushed| {
                        if ((try self.screen.apply(pushed.picture)) == .stale) self.need_resync = true;
                    },
                    else => {},
                },
                .request => {},
            }
        }
    }

    /// The next frame's body, on the process's own channel. It borrows the read buffer and is good only until the next call.
    fn nextBody(self: *Client) ![]const u8 {
        while (true) {
            switch (protocol.codec.next(self.buf.items[self.off..])) {
                .frame => |f| {
                    self.off += f.used;
                    if (f.channel != protocol.own_channel) continue;
                    return f.body;
                },
                .need_more => try self.readMore(),
                .too_large => return self.report("a frame from the editor is over the protocol's limit", .{}),
            }
        }
    }

    /// Reads what the editor has, waiting `read_timeout_ms` for it: a request written but never answered must fail, not hang.
    fn readMore(self: *Client) !void {
        if (self.off > 0) {
            const rest = self.buf.items.len - self.off;
            std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[self.off..]);
            self.buf.shrinkRetainingCapacity(rest);
            self.off = 0;
        }
        const stdout = self.child.stdout orelse return self.report("the editor's output is closed", .{});
        const ready = waitReadable(self.io, stdout, read_timeout_ms) catch |e| {
            return self.report("cannot wait for the editor: {s}", .{@errorName(e)});
        };
        if (!ready) return self.report("the editor did not answer within {d} s", .{@divTrunc(read_timeout_ms, 1000)});
        var tmp: [64 * 1024]u8 = undefined;
        const n = stdout.readStreaming(self.io, &.{&tmp}) catch |e| switch (e) {
            error.EndOfStream => return self.report("the editor ended before the last reply", .{}),
            else => return self.report("cannot read from the editor: {s}", .{@errorName(e)}),
        };
        try self.buf.appendSlice(self.gpa, tmp[0..n]);
    }

    /// A reply that should carry a picture: applies it, and asks for a whole one when a patch could not apply. Events may have left that need.
    fn expectPicture(self: *Client, reply: protocol.Reply) !void {
        switch (reply.result) {
            .err => |e| return self.refusal(e),
            .ok => |ok| switch (ok) {
                .picture => |p| {
                    if ((try self.screen.apply(p.picture)) == .stale) self.need_resync = true;
                },
                else => return self.report("the editor answered with something other than a picture", .{}),
            },
        }
        try self.settle();
    }

    /// A patch against a picture this client does not hold is stale: ask for everything (`have` 0), as the protocol says. A whole picture never
    /// is; if even that does not apply, the stream is broken and the run ends.
    fn settle(self: *Client) !void {
        var rounds: usize = 0;
        while (self.need_resync) {
            self.need_resync = false;
            if (rounds == max_resyncs) return self.report("the editor keeps sending pictures this client cannot apply", .{});
            rounds += 1;
            const reply = try self.call(.{ .view = .{ .surface = 0, .look = .{ .have = 0 } } });
            switch (reply.result) {
                .err => |e| return self.refusal(e),
                .ok => |ok| switch (ok) {
                    .picture => |p| {
                        if ((try self.screen.apply(p.picture)) == .stale) self.need_resync = true;
                    },
                    else => return self.report("the editor answered with something other than a picture", .{}),
                },
            }
        }
    }

    /// Closes the editor's input and waits for it, as a host that is done does.
    fn finish(self: *Client) !void {
        if (self.child.stdin) |stdin| {
            stdin.close(self.io);
            self.child.stdin = null;
        }
        const term = self.child.wait(self.io) catch |e| {
            return self.report("cannot wait for the editor: {s}", .{@errorName(e)});
        };
        switch (term) {
            .exited => |code| if (code != 0) return self.report("the editor exited with status {d}", .{code}),
            else => return self.report("the editor ended without an exit status", .{}),
        }
    }

    /// A refusal from the editor is its own message; it ends the run.
    fn refusal(self: *Client, e: protocol.Error) error{Reported} {
        if (e.text.len > 0) return self.report("the editor refused: {s}: {s}", .{ @tagName(e.code), e.text });
        return self.report("the editor refused: {s}", .{@tagName(e.code)});
    }

    /// Says what went wrong on stderr and returns the error `main` turns into exit status 1 without saying it twice.
    fn report(self: *Client, comptime fmt: []const u8, args: anytype) error{Reported} {
        note(self.io, fmt, args);
        return error.Reported;
    }
};

/// How many whole pictures a stale stream may cost before it is a failure: one is the protocol's own answer to a stale patch; more is broken.
const max_resyncs: usize = 4;

/// Whether `file` has something to read within `ms`. POSIX asks `poll`, which also says so when the other end closed (the read then says why).
fn waitReadable(io: std.Io, file: std.Io.File, ms: i32) !bool {
    if (builtin.os.tag == .windows) {
        // No `poll` for pipes there: look at what waits, and sleep a little between looks. `PeekNamedPipe` failing means a read will tell.
        const win = struct {
            extern "kernel32" fn PeekNamedPipe(
                handle: std.os.windows.HANDLE,
                buf: ?*anyopaque,
                size: u32,
                read: ?*u32,
                avail: ?*u32,
                left: ?*u32,
            ) callconv(.winapi) c_int;
        };
        const began = std.Io.Clock.awake.now(io).nanoseconds;
        const limit: i96 = @as(i96, ms) * std.time.ns_per_ms;
        while (true) {
            var avail: u32 = 0;
            if (win.PeekNamedPipe(file.handle, null, 0, null, &avail, null) == 0) return true;
            if (avail > 0) return true;
            if (std.Io.Clock.awake.now(io).nanoseconds - began >= limit) return false;
            const pause: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
            pause.sleep(io) catch {};
        }
    }
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, ms) catch |e| return e;
    return n > 0;
}

/// Starts `fugon --embed files...` and runs the steps against it, printing what `show` and `attrs` ask for.
fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    fugon: []const u8,
    files: []const []const u8,
    steps: []const Step,
    out: *std.Io.Writer,
) !void {
    var argv = try gpa.alloc([]const u8, 2 + files.len);
    defer gpa.free(argv);
    argv[0] = fugon;
    argv[1] = "--embed";
    @memcpy(argv[2..], files);

    // stderr goes where this program's stderr goes: the editor's own complaints are worth seeing beside the screen.
    const child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch |e| {
        note(io, "cannot start {s}: {s}", .{ fugon, @errorName(e) });
        return error.Reported;
    };
    var client: Client = .{
        .gpa = gpa,
        .io = io,
        .child = child,
        .w = .{ .gpa = gpa },
        .arena = .init(gpa),
        .screen = .init(gpa),
    };
    defer client.deinit();

    try client.handshake();
    for (steps) |step| try client.step(step, out);
    try client.finish();
}

const testing = std.testing;

fn picture(gpa: std.mem.Allocator, classes: []const protocol.ClassDef, lines: []const protocol.Row, cursor: ?protocol.Cursor) !protocol.screen.Screen {
    var s: protocol.screen.Screen = .init(gpa);
    errdefer s.deinit();
    _ = try s.apply(.{ .whole = .{ .seq = 1, .classes = classes, .lines = lines, .cursor = cursor } });
    return s;
}

test "steps: keys with modifiers in any order, text with colons, sizes, colours, show and attrs" {
    const k1 = (try parseStep("key:alt+k")).key;
    try testing.expectEqual(protocol.Key.k, k1.key);
    try testing.expect(k1.mods.alt and !k1.mods.ctrl and !k1.mods.shift);
    try testing.expectEqual(protocol.Action.press, k1.action);
    const k2 = (try parseStep("key:ctrl+shift+end")).key;
    try testing.expectEqual(protocol.Key.end, k2.key);
    try testing.expect(k2.mods.ctrl and k2.mods.shift and !k2.mods.alt);
    try testing.expectEqual(protocol.Key.enter, (try parseStep("key:enter")).key.key);
    try testing.expectEqual(protocol.Key.page_down, (try parseStep("key:page_down")).key.key);
    try testing.expectEqual(protocol.Key.n5, (try parseStep("key:alt+n5")).key.key);

    try testing.expectEqualStrings("hello: world", (try parseStep("text:hello: world")).text);
    try testing.expectEqualStrings("", (try parseStep("text:")).text);
    try testing.expectEqualStrings(" } ", (try parseStep("text: } ")).text);

    const sz = (try parseStep("size:12x60")).size;
    try testing.expectEqual(@as(u16, 12), sz.rows);
    try testing.expectEqual(@as(u16, 60), sz.cols);
    try testing.expectEqual(Colors.light, (try parseStep("colors:light")).colors);
    try testing.expectEqual(Colors.dark, (try parseStep("colors:dark")).colors);
    try testing.expectEqual(Colors.plain, (try parseStep("colors:plain")).colors);
    try testing.expect((try parseStep("show")) == .show);
    try testing.expect((try parseStep("attrs")) == .attrs);
}

test "steps that are not steps are errors, never a panic" {
    for ([_][]const u8{ "", "frob", "key:", "key:nope", "key:alt+", "key:alt+alt+k+", "size:24", "size:0x80", "size:24x0", "size:axb", "size:70000x80", "colors:purple", "colors:", "show:1", "attrs:x", "TEXT:x", "text" }) |bad| {
        try testing.expectError(error.BadStep, parseStep(bad));
    }
}

test "show prints the header, the rows with trailing blanks cut, and the cursor" {
    const row0 = [_]protocol.Run{.{ .text = "ab" }};
    const row1 = [_]protocol.Run{ .{ .text = "c " }, .{ .text = "d  " } };
    var s = try picture(testing.allocator, &.{}, &.{ &row0, &row1 }, .{ .row = 0, .offset = 1 });
    defer s.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeScreen(&w, &s);
    try testing.expectEqualStrings("screen rows=2 cursor=0:1\n|ab\n|c d\n", w.buffered());

    var none = try picture(testing.allocator, &.{}, &.{&row0}, null);
    defer none.deinit();
    var w2: std.Io.Writer = .fixed(&buf);
    try writeScreen(&w2, &none);
    try testing.expectEqualStrings("screen rows=1 cursor=none\n|ab\n", w2.buffered());
}

test "attrs prints only runs that have a look, with cell columns, in a fixed order of words" {
    const classes = [_]protocol.ClassDef{
        .{ .name = "mark", .look = .{ .bold = true, .underline = .single } },
        .{ .name = "named" }, // no look: not shown
        .{ .name = "bar", .look = .{ .fg = 0x112233, .bg_index = 4, .italic = true, .reverse = true, .dim = true, .underline = .curly } },
        .{ .name = "empty", .look = .{} },
    };
    const row0 = [_]protocol.Run{
        .{ .text = "fn f" },
        .{ .text = "()", .class = 1 },
        .{ .text = " void", .class = 3 },
        .{ .text = "!", .class = 2 },
    };
    const row1 = [_]protocol.Run{ .{ .text = "é世", .class = 4 }, .{ .text = "x", .class = 4 }, .{ .text = "z", .class = 2 } };
    var s = try picture(testing.allocator, &classes, &.{ &row0, &row1 }, null);
    defer s.deinit();
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeAttrs(&w, &s);
    try testing.expectEqualStrings(
        "0:4-6 \"()\" bold underline=single\n" ++
            "0:6-11 \" void\" fg=#112233 bg=i4 italic underline=curly reverse dim\n" ++
            "1:0-3 \"é世\" plain-look\n" ++
            "1:3-4 \"x\" plain-look\n",
        w.buffered(),
    );
}
