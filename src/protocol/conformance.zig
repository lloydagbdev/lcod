//! The conformance suite: conversations written as lists of typed messages, run through a codec. A codec
//! passes when every message comes back from its bytes equal to what went in, and the pictures in the
//! conversation, applied to a `Screen` per surface, show the rows the conversation says they show. A new
//! codec runs this before anything uses it, and the pictures must be the same whichever codec carried them.
const std = @import("std");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const frame = @import("frame.zig");
const codec = @import("codec.zig");
const Screen = @import("screen.zig").Screen;
const channels = @import("channels.zig");

/// One step of a conformance conversation: a message, a channel override, or an expected screen.
pub const Step = union(enum) {
    /// A message the host sends.
    host: message.Message,
    /// A message the tool sends; a picture in it is applied to its surface's screen, and must apply.
    tool: message.Message,
    /// A message the tool sends whose picture is a patch against a frame the host does not hold: it must be
    /// refused as stale.
    tool_stale: message.Message,
    /// Like `host`, on a channel of its own instead of the conversation's.
    host_on: struct { channel: message.Channel, msg: message.Message },
    /// Like `tool`, on a channel of its own. The pictures of such steps are applied to the screens by
    /// surface, so a conversation with children uses a surface number once.
    tool_on: struct { channel: message.Channel, msg: message.Message },
    /// What the surface's screen shows now: the text of each row, runs joined.
    screen: struct { surface: message.SurfaceId = 0, rows: []const []const u8 },
};

fn pictureOf(m: message.Message) ?message.SurfacePicture {
    return switch (m) {
        .reply => |r| switch (r.result) {
            .ok => |o| switch (o) {
                .picture => |p| p,
                else => null,
            },
            .err => null,
        },
        .event => |e| switch (e) {
            .frame => |p| p,
            else => null,
        },
        .request => null,
    };
}

/// Runs a conversation through `c`, on channel 0.
pub fn check(gpa: std.mem.Allocator, c: message.Codec, steps: []const Step) !void {
    return checkOn(gpa, c, 0, steps);
}

/// Runs a conversation through `c` as the conversation of one channel. On channel 0 it is the service's own;
/// on another it is a child's: the service announces it and the host greets it first, as a service host
/// would, and then every message of the conversation crosses the table of channels (`channels.zig`), which
/// refuses what the ordering rules do not allow. The decoder gets a fresh bump allocator per message, as a
/// real host would.
pub fn checkOn(gpa: std.mem.Allocator, c: message.Codec, base: message.Channel, steps: []const Step) !void {
    var table: channels.Channels = .init;
    if (base != 0) {
        try table.fromService(0, .{ .event = .{ .child_added = .{ .child = base, .key = "conformance" } } });
        try table.toService(base, .{ .request = .{ .id = 0, .body = .{ .hello = .{ .channels = true } } } });
    }
    var screens: [4]Screen = undefined;
    for (&screens) |*s| s.* = Screen.init(gpa);
    defer for (&screens) |*s| s.deinit();
    var w: mp.Writer = .{ .gpa = gpa };
    defer w.deinit();
    var scratch: [64 * 1024]u8 = undefined;

    for (steps, 0..) |step, n| {
        errdefer std.debug.print("conformance: step {d} failed\n", .{n});
        switch (step) {
            .host, .tool, .tool_stale, .host_on, .tool_on => {
                // Which way it goes, on which channel, and whether it is the stale kind.
                const channel: message.Channel, const m: message.Message, const from_host: bool =
                    switch (step) {
                        .host => |x| .{ base, x, true },
                        .tool, .tool_stale => |x| .{ base, x, false },
                        .host_on => |x| .{ x.channel, x.msg, true },
                        .tool_on => |x| .{ x.channel, x.msg, false },
                        else => unreachable,
                    };
                if (from_host) try table.toService(channel, m) else try table.fromService(channel, m);
                w.clear();
                try codec.encodeOn(c, &w, channel, m);
                const f = switch (codec.next(w.bytes())) {
                    .frame => |f| f,
                    else => return error.TestUnexpectedResult,
                };
                try std.testing.expectEqual(w.bytes().len, f.used);
                try std.testing.expectEqual(channel, f.channel);
                var fba: std.heap.FixedBufferAllocator = .init(&scratch);
                const got = try codec.decode(c, f.body, fba.allocator());
                try std.testing.expectEqualDeep(m, got);
                if (pictureOf(got)) |sp| {
                    const result = try screens[sp.surface].apply(sp.picture);
                    switch (step) {
                        .tool_stale => try std.testing.expectEqual(.stale, result),
                        else => try std.testing.expectEqual(.ok, result),
                    }
                }
            },
            .screen => |s| {
                const sc = &screens[s.surface];
                try std.testing.expectEqual(s.rows.len, sc.rowCount());
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(gpa);
                for (s.rows, 0..) |want, i| {
                    text.clearRetainingCapacity();
                    try sc.rowText(i, &text, gpa);
                    try std.testing.expectEqualStrings(want, text.items);
                }
            },
        }
    }
}

// ---- the conversations ----

fn req(id: message.Id, body: message.Body) message.Message {
    return .{ .request = .{ .id = id, .body = body } };
}

fn ok(id: message.Id, o: message.Ok) message.Message {
    return .{ .reply = .{ .id = id, .result = .{ .ok = o } } };
}

fn pic(id: message.Id, surface: message.SurfaceId, p: frame.Picture) message.Message {
    return ok(id, .{ .picture = .{ .surface = surface, .picture = p } });
}

fn push(surface: message.SurfaceId, p: frame.Picture) message.Message {
    return .{ .event = .{ .frame = .{ .surface = surface, .picture = p } } };
}

/// A prompt that echoes typing: the simplest tool. A whole frame, then patches of one row, a patch that says
/// nothing changed.
pub const echo = blk: {
    const dim = [_]frame.ClassDef{.{ .name = "dim" }};
    const r0 = [_]frame.Run{.{ .text = "echo", .class = 1 }};
    const r1a = [_]frame.Run{.{ .text = "> " }};
    const r1b = [_]frame.Run{.{ .text = "> h" }};
    const r1c = [_]frame.Run{.{ .text = "> hi" }};
    const lines = [_]frame.Row{ &r0, &r1a };
    const p1 = [_]frame.RowPatch{.{ .row = 1, .runs = &r1b }};
    const p2 = [_]frame.RowPatch{.{ .row = 1, .runs = &r1c }};
    break :blk [_]Step{
        .{ .host = req(1, .{ .hello = .{ .client = "conformance" } }) },
        .{ .tool = ok(1, .{ .hello = .{ .tool = "echo", .caps = .{ .grid = true } } }) },
        .{ .host = req(2, .open) },
        .{ .tool = ok(2, .{ .opened = 1 }) },
        .{ .host = req(3, .{ .view = .{ .look = .{ .rows = 24, .cols = 80 } } }) },
        .{ .tool = pic(3, 0, .{ .whole = .{
            .seq = 1,
            .classes = &dim,
            .lines = &lines,
            .cursor = .{ .row = 1, .offset = 2 },
        } }) },
        .{ .screen = .{ .rows = &.{ "echo", "> " } } },
        .{ .host = req(4, .{ .view = .{ .look = .{ .have = 1 }, .input = .{ .key = .{ .key = .h } } } }) },
        .{ .host = req(5, .{ .view = .{
            .look = .{ .have = 1 },
            .input = .{ .text = .{ .utf8 = "h", .from_key = true } },
        } }) },
        .{ .tool = pic(5, 0, .{ .patch = .{
            .seq = 2,
            .base = 1,
            .count = 2,
            .rows = &p1,
            .cursor = .{ .set = .{ .row = 1, .offset = 3 } },
        } }) },
        .{ .screen = .{ .rows = &.{ "echo", "> h" } } },
        .{ .host = req(6, .{ .view = .{ .look = .{ .have = 2 }, .input = .{ .text = .{ .utf8 = "i" } } } }) },
        .{ .tool = pic(6, 0, .{ .patch = .{
            .seq = 3,
            .base = 2,
            .count = 2,
            .rows = &p2,
            .cursor = .{ .set = .{ .row = 1, .offset = 4 } },
        } }) },
        .{ .screen = .{ .rows = &.{ "echo", "> hi" } } },
        .{ .host = req(7, .{ .view = .{ .look = .{ .have = 3 }, .input = .{ .scroll = 1 } } }) },
        .{ .tool = pic(7, 0, .{ .patch = .{ .seq = 4, .base = 3, .count = 2 } }) }, // nothing changed
        .{ .screen = .{ .rows = &.{ "echo", "> hi" } } },
        // a patch against a frame the host does not hold is refused, and the screen is as it was
        .{ .tool_stale = push(0, .{ .patch = .{ .seq = 9, .base = 8, .count = 2, .rows = &p1 } }) },
        .{ .screen = .{ .rows = &.{ "echo", "> hi" } } },
        .{ .host = req(8, .close) },
        .{ .tool = ok(8, .done) },
    };
};

/// A game: a class that brings its own colours, sprites on placed runs, a clock the tool keeps (`wake`),
/// pushes nobody asked for, and the clock stopping.
pub const game = blk: {
    const classes = [_]frame.ClassDef{
        .{ .name = "wall", .look = .{ .fg = 0x1f1fd1, .bg = 0x1f1fd1 } },
        .{ .name = "ghost", .look = .{ .fg = 0xff0000, .bold = true } },
    };
    const wall = [_]frame.Run{.{ .text = "##########", .class = 1 }};
    const lane0 = [_]frame.Run{ .{ .text = "G", .class = 2, .col = 2 }, .{ .text = " ", .col = 9 } };
    const lane1 = [_]frame.Run{.{ .text = "G", .class = 2, .col = 3 }};
    const lane2 = [_]frame.Run{.{ .text = "G", .class = 2, .col = 4 }};
    const lines = [_]frame.Row{ &wall, &lane0, &wall };
    const step1 = [_]frame.RowPatch{.{ .row = 1, .runs = &lane1, .placed = true }};
    const step2 = [_]frame.RowPatch{.{ .row = 1, .runs = &lane2, .placed = true }};
    const hush = [_]frame.RowPatch{};
    _ = hush;
    break :blk [_]Step{
        .{ .tool = pic(1, 0, .{ .whole = .{
            .seq = 1,
            .classes = &classes,
            .lines = &lines,
            .wake = 140,
            .tick = 0,
        } }) },
        .{ .screen = .{ .rows = &.{ "##########", "G ", "##########" } } },
        // 140 ms later, nobody asked: a run at a column the row has not got joins the row (the text is the
        // runs in order)
        .{ .tool = push(0, .{ .patch = .{
            .seq = 2,
            .base = 1,
            .count = 3,
            .rows = &step1,
            .tick = 1,
        } }) },
        .{ .tool = push(0, .{ .patch = .{
            .seq = 3,
            .base = 2,
            .count = 3,
            .rows = &step2,
            .tick = 2,
            .wake = .{ .set = null },
        } }) },
        .{ .screen = .{ .rows = &.{ "##########", "G GG", "##########" } } },
    };
};

/// A tool with surfaces: a hello that lists them and suggests layouts, a surface attached and focused, its
/// own stream, a title, a push for a surface that was not asked, a refusal, a file opened.
pub const surfaces = blk: {
    const nodes_inner = [_]message.Node{.{ .surface = 2 }};
    const nodes = [_]message.Node{ .{ .surface = 0 }, .{ .surface = 1 }, .{ .group = &nodes_inner } };
    const info = [_]message.SurfaceInfo{
        .{ .name = "backlog", .title = "Backlog", .min = .{ .rows = 6, .cols = 24 } },
        .{ .name = "board", .title = "Board" },
        .{ .name = "detail", .title = "Item" },
    };
    const layouts = [_]message.Layout{.{ .name = "planning", .nodes = &nodes }};
    const b0 = [_]frame.Run{.{ .text = "board" }};
    const b1 = [_]frame.Run{.{ .text = "todo | doing" }};
    const b1b = [_]frame.Run{.{ .text = "todo | done" }};
    const d0 = [_]frame.Run{.{ .text = "item 1" }};
    const board_lines = [_]frame.Row{ &b0, &b1 };
    const board_patch = [_]frame.RowPatch{.{ .row = 1, .runs = &b1b }};
    const detail_lines = [_]frame.Row{&d0};
    const exts = [_][]const u8{"plan"};
    break :blk [_]Step{
        .{ .host = req(1, .{ .hello = .{ .client = "conformance" } }) },
        .{ .tool = ok(1, .{ .hello = .{
            .server = "pland",
            .tool = "plan",
            .caps = .{ .grid = true, .surfaces = true, .open_file = true },
            .units = .{ .noun = "plan", .contents = .many, .instances = .one },
            .accepts = .{ .paths = true, .dirs = true, .extensions = &exts },
            .surfaces = &info,
            .layouts = &layouts,
            .default_layout = 0,
        } }) },
        .{ .host = req(2, .open) },
        .{ .tool = ok(2, .{ .opened = 7 }) },
        .{ .host = req(3, .{ .attach = .{ .surface = 1, .rows = 24, .cols = 60 } }) },
        .{ .tool = pic(3, 1, .{ .whole = .{ .seq = 1, .lines = &board_lines } }) },
        .{ .host = req(4, .{ .attach = .{ .surface = 2, .rows = 8, .cols = 30 } }) },
        .{ .tool = pic(4, 2, .{ .whole = .{ .seq = 1, .lines = &detail_lines } }) },
        .{ .host = req(5, .{ .focus = .{ .surface = 1, .on = true } }) },
        .{ .tool = ok(5, .done) },
        // a key on the board changes the board (the reply) and the detail (a push for a surface nobody asked)
        .{ .host = req(6, .{ .view = .{
            .surface = 1,
            .look = .{ .have = 1 },
            .input = .{ .key = .{ .key = .space } },
        } }) },
        .{ .tool = pic(6, 1, .{ .patch = .{ .seq = 2, .base = 1, .count = 2, .rows = &board_patch } }) },
        .{ .tool = push(2, .{ .patch = .{ .seq = 2, .base = 1, .count = 1 } }) },
        .{ .tool = .{ .event = .{ .title = .{ .surface = 1, .title = "Board · 1 done" } } } },
        .{ .tool = .{ .event = .{ .focus = 2 } } },
        .{ .screen = .{ .surface = 1, .rows = &.{ "board", "todo | done" } } },
        .{ .screen = .{ .surface = 2, .rows = &.{"item 1"} } },
        // a surface that was never attached is refused
        .{ .host = req(7, .{ .view = .{ .surface = 0 } }) },
        .{ .tool = .{ .reply = .{
            .id = 7,
            .result = .{ .err = .{ .code = .bad_request, .text = "surface not attached" } },
        } } },
        // a file chosen elsewhere
        .{ .host = req(8, .{ .open_file = "/abs/plan.plan" }) },
        .{ .tool = ok(8, .{ .file_opened = 12 }) },
        .{ .tool = .{ .event = .{ .open = .{ .path = "/abs/other.zig" } } } },
        .{ .tool = .{ .event = .{ .ext = .{ .op = "badge", .payload = &.{0x03} } } } },
    };
};

/// A service that hosts two children: the control plane on channel 0 (the hello that understands channels,
/// the list, starting, stopping, a child that changes and ends), and a child's own conversation on the
/// channel it was given. Only the child on channel 1 draws, on surface 0.
pub const service = blk: {
    const b0 = [_]frame.Run{.{ .text = "notes" }};
    const lines = [_]frame.Row{&b0};
    const one = [_]message.ChildInfo{.{
        .child = 1,
        .key = "notes",
        .name = "Notes",
        .kind = "wasm",
        .state = .running,
        .source = "notes.wasm",
        .hash = "9f2c",
    }};
    const args = [_][]const u8{"--fast"};
    break :blk [_]Step{
        .{ .host = req(1, .{ .hello = .{ .client = "conformance", .channels = true } }) },
        .{ .tool = ok(1, .{ .hello = .{
            .server = "wasmd",
            .tool = "wasm host",
            .caps = .{ .grid = true, .children = true },
        } }) },
        .{ .host = req(2, .children) },
        .{ .tool = ok(2, .{ .children = &.{} }) },
        .{ .host = req(3, .{ .start_child = .{ .source = "notes.wasm" } }) },
        .{ .tool = ok(3, .{ .child_started = 1 }) },
        .{ .tool = .{ .event = .{ .child_added = .{
            .child = 1,
            .key = "notes",
            .name = "Notes",
            .kind = "wasm",
            .source = "notes.wasm",
            .hash = "9f2c",
        } } } },
        // the child's own conversation: a hello answered on its channel, a session, a picture
        .{ .host_on = .{
            .channel = 1,
            .msg = req(1, .{ .hello = .{ .client = "conformance", .channels = false } }),
        } },
        .{ .tool_on = .{
            .channel = 1,
            .msg = ok(1, .{ .hello = .{ .tool = "notes", .caps = .{ .grid = true } } }),
        } },
        .{ .host_on = .{ .channel = 1, .msg = req(2, .open) } },
        .{ .tool_on = .{ .channel = 1, .msg = ok(2, .{ .opened = 1 }) } },
        .{ .host_on = .{
            .channel = 1,
            .msg = req(3, .{ .view = .{ .look = .{ .rows = 24, .cols = 80 } } }),
        } },
        .{ .tool_on = .{ .channel = 1, .msg = pic(3, 0, .{ .whole = .{ .seq = 1, .lines = &lines } }) } },
        .{ .screen = .{ .rows = &.{"notes"} } },
        // request ids are per channel: the service's request 3 and the child's request 3 are not the same
        // request
        .{ .host = req(4, .children) },
        .{ .tool = ok(4, .{ .children = &one }) },
        // the child is running; the service says so, then starts another with arguments, which names its
        // parent
        .{ .tool = .{ .event = .{ .child_changed = .{
            .child = 1,
            .key = "notes",
            .name = "Notes",
            .kind = "wasm",
            .state = .running,
            .generation = 1,
            .source = "notes.wasm",
            .hash = "9f2c",
        } } } },
        .{ .host = req(5, .{ .start_child = .{ .source = "helper.js", .args = &args } }) },
        .{ .tool = ok(5, .{ .child_started = 2 }) },
        .{ .tool = .{ .event = .{ .child_added = .{
            .child = 2,
            .key = "helper",
            .kind = "script",
            .parent = 1,
            .source = "helper.js",
        } } } },
        // a refusal on the control plane
        .{ .host = req(6, .{ .stop_child = 99 }) },
        .{ .tool = .{ .reply = .{
            .id = 6,
            .result = .{ .err = .{ .code = .no_such_object, .text = "no child 99" } },
        } } },
        // stopping: answered, then the child ends, last for its channel; the other child goes on
        .{ .host = req(7, .{ .stop_child = 1 }) },
        .{ .tool = ok(7, .done) },
        .{ .tool = .{ .event = .{ .child_ended = .{ .child = 1, .reason = .stopped } } } },
        .{ .host_on = .{ .channel = 2, .msg = req(1, .{ .hello = .{ .client = "conformance" } }) } },
        .{ .tool_on = .{
            .channel = 2,
            .msg = ok(1, .{ .hello = .{ .tool = "helper", .caps = .{ .grid = true } } }),
        } },
        .{ .tool = .{ .event = .{ .child_ended = .{
            .child = 2,
            .reason = .trapped,
            .code = 1,
            .text = "unreachable executed",
        } } } },
    };
};

/// A headless service: no picture, only capabilities (docs/design/services.md, section 7.2). The host asks it
/// to watch a path and subscribes; it publishes; then it is the one that asks (a request travelling to the
/// host), and the host refuses.
pub const watcher = blk: {
    const names = [_][]const u8{"fs.watch/1"};
    const dot: []const u8 = &.{ 0xa1, '.' }; // the msgpack string "."
    break :blk [_]Step{
        .{ .host = req(1, .{ .hello = .{ .client = "conformance" } }) },
        .{ .tool = ok(1, .{ .hello = .{ .server = "watchd", .tool = "watcher", .provides = &names } }) },
        .{ .host = req(2, .{ .call = .{
            .capability = "fs.watch/1",
            .op = "watch",
            .payload = dot,
            .from = "files-2",
        } }) },
        .{ .tool = ok(2, .{ .ext = .{ .op = "watch", .payload = &.{0xc3} } }) },
        .{ .host = req(3, .{ .subscribe = .{ .capability = "fs.watch/1", .topic = "." } }) },
        .{ .tool = ok(3, .done) },
        .{ .tool = .{ .event = .{ .publish = .{
            .capability = "fs.watch/1",
            .topic = ".",
            .payload = &.{ 0x81, 0xa1, 'n', 0x02 },
        } } } },
        .{ .host = req(4, .{ .unsubscribe = .{ .capability = "fs.watch/1", .topic = "." } }) },
        .{ .tool = ok(4, .done) },
        // the service asks the host: the ids are the service's own, and the host answers on the same channel
        .{ .tool = req(1, .{ .call = .{ .capability = "index.search/1", .op = "query", .payload = dot } }) },
        .{ .host = .{ .reply = .{
            .id = 1,
            .result = .{ .err = .{ .code = .denied, .text = "the watcher may not search" } },
        } } },
    };
};

/// The parts of the vocabulary the others leave out: every kind of input with its modifiers, a block cursor, a cursor
/// and a clock cleared by a patch, new classes in a patch, a tool's own op and event, the dirty count, a layout, an
/// object list and the object events, detach, and replies that fail.
pub const controls = blk: {
    const classes = [_]frame.ClassDef{.{ .name = "ok", .look = .{ .fg = 0x00ff00, .bold = true } }};
    const new_classes = [_]frame.ClassDef{.{ .name = "warn", .look = .{ .bg = 0x202020, .italic = true } }};
    const fancy = [_]frame.ClassDef{.{ .name = "fancy", .look = .{
        .underline = .curly,
        .reverse = true,
        .dim = true,
        .fg_index = 4,
        .bg_index = 0,
    } }};
    const r0 = [_]frame.Run{.{ .text = "ready", .class = 1 }};
    const r1 = [_]frame.Run{.{ .text = "> " }};
    const r1x = [_]frame.Run{.{ .text = "> x", .class = 2 }};
    const r1y = [_]frame.Run{.{ .text = "> x", .class = 3 }};
    const lines = [_]frame.Row{ &r0, &r1 };
    const rows = [_]frame.RowPatch{.{ .row = 1, .runs = &r1x }};
    const rows_fancy = [_]frame.RowPatch{.{ .row = 1, .runs = &r1y }};
    const views = [_]message.ChildId{ 1, 2 };
    const objects = [_]message.ObjectInfo{
        .{ .key = "notes.txt", .name = "notes.txt", .kind = "buffer", .dirty = true, .views = &views },
        .{ .key = "untitled-1" },
    };
    break :blk [_]Step{
        .{ .host = req(1, .{ .hello = .{ .client = "conformance", .codecs = &.{.msgpack} } }) },
        .{ .tool = ok(1, .{ .hello = .{
            .server = "ctl",
            .tool = "controls",
            .caps = .{ .grid = true, .dirty = true, .objects = true },
        } }) },
        .{ .host = req(2, .open) },
        .{ .tool = ok(2, .{ .opened = 3 }) },
        .{ .host = req(3, .{ .view = .{ .look = .{ .rows = 24, .cols = 80, .ms = 1000 } } }) },
        .{ .tool = pic(3, 0, .{ .whole = .{
            .seq = 1,
            .classes = &classes,
            .lines = &lines,
            .cursor = .{ .row = 1, .offset = 2, .shape = .block },
            .wake = 500,
            .tick = 0,
        } }) },
        .{ .screen = .{ .rows = &.{ "ready", "> " } } },
        // input: a click that is a right-button drag with modifiers, a key release with modifiers, scroll back
        .{ .host = req(4, .{ .view = .{ .look = .{ .have = 1 }, .input = .{ .click = .{
            .row = 1,
            .offset = 2,
            .col = 2,
            .button = .right,
            .mods = .{ .ctrl = true, .alt = true },
            .phase = .drag,
        } } } }) },
        .{ .tool = pic(4, 0, .{ .patch = .{ .seq = 2, .base = 1, .count = 2 } }) },
        .{ .host = req(5, .{ .view = .{ .look = .{ .have = 2 }, .input = .{ .key = .{
            .key = .enter,
            .action = .release,
            .mods = .{ .shift = true, .super = true },
        } } } }) },
        .{ .host = req(6, .{ .view = .{ .look = .{ .have = 2 }, .input = .{ .scroll = -3 } } }) },
        // a patch with a new class, the cursor and the clock cleared, and a tick
        .{ .tool = pic(6, 0, .{ .patch = .{
            .seq = 3,
            .base = 2,
            .count = 2,
            .rows = &rows,
            .new_classes = &new_classes,
            .cursor = .{ .set = null },
            .wake = .{ .set = null },
            .tick = 7,
        } }) },
        .{ .screen = .{ .rows = &.{ "ready", "> x" } } },
        // a class that brings the rest of the look: an underline, reverse, dim and palette colours
        .{ .tool = push(0, .{ .patch = .{
            .seq = 4,
            .base = 3,
            .count = 2,
            .rows = &rows_fancy,
            .new_classes = &fancy,
        } }) },
        .{ .screen = .{ .rows = &.{ "ready", "> x" } } },
        // a tool's own op and event, which the protocol carries and does not read
        .{ .host = req(7, .{ .ext = .{ .op = "ping", .payload = &.{0x01} } }) },
        .{ .tool = ok(7, .{ .ext = .{ .op = "ping", .payload = &.{0x02} } }) },
        .{ .tool = .{ .event = .{ .ext = .{ .op = "tock", .payload = &.{0x05} } } } },
        .{ .host = req(8, .{ .ext = .{ .op = "nope" } }) },
        .{ .tool = .{ .reply = .{ .id = 8, .result = .{ .err = .{ .code = .unsupported, .text = "no such op" } } } } },
        // the dirty count, and a layout the tool suggests
        .{ .tool = .{ .event = .{ .dirty = 2 } } },
        .{ .tool = .{ .event = .{ .layout = 1 } } },
        // the objects the service holds, and the events about them
        .{ .host = req(9, .objects) },
        .{ .tool = ok(9, .{ .objects = &objects }) },
        .{ .tool = .{ .event = .{ .object_added = .{ .key = "todo.md", .name = "todo.md", .kind = "buffer" } } } },
        .{ .tool = .{ .event = .{ .object_changed = .{ .key = "todo.md", .name = "todo.md", .dirty = true } } } },
        .{ .tool = .{ .event = .{ .object_ended = .{ .key = "todo.md" } } } },
        // a surface that is gone, and a reply that fails because the request was about something that changed
        .{ .host = req(10, .{ .detach = 0 }) },
        .{ .tool = ok(10, .done) },
        .{ .host = req(11, .{ .view = .{} }) },
        .{ .tool = .{ .reply = .{ .id = 11, .result = .{ .err = .{ .code = .stale, .text = "detached" } } } } },
        .{ .host = req(12, .close) },
        .{ .tool = ok(12, .done) },
    };
};

/// Wide glyphs: columns count cells (`width.zig`), so a click on the second cell of a wide glyph carries `col` 2 and the
/// offset of the glyph, and the cursor after it is at byte offset 4 while its cell column is 3.
pub const wide = blk: {
    const r0 = [_]frame.Run{.{ .text = "a日b" }};
    const lines = [_]frame.Row{&r0};
    break :blk [_]Step{
        .{ .host = req(1, .{ .hello = .{ .client = "conformance", .codecs = &.{.msgpack} } }) },
        .{ .tool = ok(1, .{ .hello = .{ .tool = "wide", .caps = .{ .grid = true } } }) },
        .{ .host = req(2, .open) },
        .{ .tool = ok(2, .{ .opened = 1 }) },
        .{ .host = req(3, .{ .view = .{ .look = .{ .rows = 4, .cols = 20 } } }) },
        .{ .tool = pic(3, 0, .{ .whole = .{ .seq = 1, .lines = &lines, .cursor = .{ .row = 0, .offset = 4 } } }) },
        .{ .screen = .{ .rows = &.{"a日b"} } },
        .{ .host = req(4, .{ .view = .{ .look = .{ .have = 1 }, .input = .{ .click = .{ .row = 0, .offset = 1, .col = 2 } } } }) },
        .{ .tool = pic(4, 0, .{ .patch = .{ .seq = 2, .base = 1, .count = 1 } }) },
    };
};

/// Every built-in conversation the conformance test runs.
pub const conversations = .{ echo, game, surfaces, service, watcher, controls, wide };

/// The conversations of one tool, which can be replayed as a child's: they do not use the control plane
/// themselves.
const replayable = .{ echo, game, surfaces, watcher };

const msgpack_codec: message.Codec = .msgpack;

test "every conversation passes through the codec" {
    inline for (conversations) |convo| {
        try check(std.testing.allocator, msgpack_codec, &convo);
    }
}

test "a tool's conversation is the same on a child channel; the frame names the channel" {
    inline for (replayable) |convo| {
        for ([_]message.Channel{ 1, 7, 0x0100_0000, 0xffff_ffff }) |k| {
            try checkOn(std.testing.allocator, msgpack_codec, k, &convo);
        }
    }
}

test "a message on a channel nobody announced, or after the child ended, is refused by the table" {
    const hello_on_9 = [_]Step{.{ .host_on = .{ .channel = 9, .msg = req(1, .{ .hello = .{} }) } }};
    try std.testing.expectError(error.NotAnnounced, check(std.testing.allocator, .msgpack, &hello_on_9));
    const after_end = [_]Step{
        .{ .tool = .{ .event = .{ .child_added = .{ .child = 1, .key = "k" } } } },
        .{ .host_on = .{ .channel = 1, .msg = req(1, .{ .hello = .{} }) } },
        .{ .tool = .{ .event = .{ .child_ended = .{ .child = 1, .reason = .exited } } } },
        .{ .tool_on = .{ .channel = 1, .msg = ok(1, .done) } },
    };
    try std.testing.expectError(error.Ended, check(std.testing.allocator, .msgpack, &after_end));
    const unannounced_speech = [_]Step{
        .{ .tool = .{ .event = .{ .child_added = .{ .child = 1, .key = "k" } } } },
        .{ .tool_on = .{ .channel = 1, .msg = ok(1, .done) } }, // the host has not said hello on it
    };
    try std.testing.expectError(
        error.NotGreeted,
        check(std.testing.allocator, .msgpack, &unannounced_speech),
    );
}

test "a conversation whose screen is wrong fails" {
    const r0 = [_]frame.Run{.{ .text = "x" }};
    const steps = [_]Step{
        .{ .tool = pic(1, 0, .{ .whole = .{ .seq = 1, .lines = &.{&r0} } }) },
        .{ .screen = .{ .rows = &.{"y"} } },
    };
    try std.testing.expectError(error.TestExpectedEqual, check(std.testing.allocator, .msgpack, &steps));
}
