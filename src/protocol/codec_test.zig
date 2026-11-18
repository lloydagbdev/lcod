//! The codec against typed messages: every kind goes out and comes back equal, and bytes that are not a
//! message are an error, never a crash.
const std = @import("std");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const frame = @import("frame.zig");
const input = @import("input.zig");
const codec = @import("codec.zig");

const Message = message.Message;

/// Out and back through the framing, with a bump allocator (nothing from the heap for the message's arrays).
fn roundTrip(m: Message) !void {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encode(.msgpack, &w, m);
    var scratch: [64 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const got = switch (codec.next(w.bytes())) {
        .frame => |f| blk: {
            try std.testing.expectEqual(w.bytes().len, f.used);
            break :blk try codec.decode(.msgpack, f.body, fba.allocator());
        },
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualDeep(m, got);
}

const runs_a = [_]frame.Run{
    .{ .text = "  1 ", .class = 1 },
    .{ .text = "const", .class = 2 },
    .{ .text = " x" },
};
const runs_b = [_]frame.Run{.{ .text = "#", .class = 3, .col = 40 }};
const lines = [_]frame.Row{ &runs_a, &.{}, &runs_b };
const classes = [_]frame.ClassDef{
    .{ .name = "dim" },
    .{ .name = "keyword" },
    .{ .name = "wall", .look = .{ .fg = 0x1f1fd1, .bg = 0x1f1fd1, .bold = true } },
};

test "requests round-trip" {
    const bodies = [_]message.Body{
        .{ .hello = .{ .client = "desktop", .codecs = &.{.wire} } },
        .open,
        .close,
        .{ .attach = .{ .surface = 2, .rows = 24, .cols = 60 } },
        .{ .detach = 2 },
        .{ .focus = .{ .surface = 1, .on = true } },
        .{ .open_file = "/abs/path/file.zig" },
        .{ .ext = .{ .op = "add", .payload = &.{ 0x92, 0x01, 0x02 } } }, // the msgpack array [1, 2]
        .{ .ext = .{ .op = "refresh" } },
        .{ .view = .{} },
        .{ .view = .{ .surface = 3, .look = .{ .rows = 24, .cols = 80, .ms = 1500, .have = 9 } } },
        .{ .view = .{ .input = .{ .key = .{ .key = .page_down } } } },
        .{ .view = .{ .input = .{ .key = .{
            .key = .a,
            .action = .release,
            .mods = .{ .ctrl = true, .shift = true, .alt = true, .super = true },
        } } } },
        .{ .view = .{ .input = .{ .text = .{ .utf8 = "héllo ✓" } } } },
        .{ .view = .{ .input = .{ .text = .{ .utf8 = "a", .from_key = true } } } },
        .{ .view = .{ .input = .{ .click = .{ .row = 3, .offset = 12, .col = 9 } } } },
        .{ .view = .{ .input = .{ .click = .{ .row = 0, .button = .right, .mods = .{ .ctrl = true } } } } },
        .{ .view = .{ .input = .{ .click = .{ .row = 2, .offset = 5, .col = 7, .phase = .drag } } } },
        .{ .view = .{ .input = .{ .click = .{
            .row = 4,
            .col = 1,
            .phase = .release,
            .mods = .{ .shift = true },
        } } } },
        .{ .view = .{ .input = .{ .scroll = -3 } } },
        .{ .view = .{ .input = .{ .scroll = 120 } } },
    };
    for (bodies, 0..) |b, i| try roundTrip(.{ .request = .{ .id = @intCast(i + 1), .body = b } });
}

test "replies round-trip, the hello reply with surfaces and layouts included" {
    const nodes_inner = [_]message.Node{ .{ .surface = 2 }, .{ .surface = 3 } };
    const nodes = [_]message.Node{ .{ .surface = 0 }, .{ .surface = 1 }, .{ .group = &nodes_inner } };
    const exts = [_][]const u8{ "zig", "md" };
    const surfaces = [_]message.SurfaceInfo{
        .{ .name = "backlog", .title = "Backlog", .min = .{ .rows = 6, .cols = 24 } },
        .{ .name = "board", .title = "Board", .max = .{ .rows = 0, .cols = 90 } },
        .{ .name = "detail", .placement = .dock },
        .{ .name = "activity", .placement = .tile },
    };
    const layouts = [_]message.Layout{
        .{ .name = "planning", .nodes = &nodes },
        .{ .name = "focus", .nodes = &.{.{ .surface = 1 }} },
    };
    const oks = [_]message.Ok{
        .{ .hello = .{ .tool = "echo", .caps = .{ .grid = true } } },
        .{ .hello = .{
            .server = "pland 1",
            .tool = "plan",
            .caps = .{ .grid = true, .surfaces = true, .dirty = true, .open_file = true, .recovery = true },
            .units = .{ .noun = "plan", .contents = .many, .instances = .one },
            .accepts = .{ .paths = true, .dirs = true, .extensions = &exts },
            .codec = .msgpack,
            .surfaces = &surfaces,
            .layouts = &layouts,
            .default_layout = 0,
        } },
        .{ .opened = 1 },
        .done,
        .{ .file_opened = 2000 },
        .{ .ext = .{ .op = "added", .payload = &.{ 0xcd, 0x01, 0x00 } } },
    };
    for (oks, 0..) |ok, i| try roundTrip(.{ .reply = .{ .id = @intCast(i), .result = .{ .ok = ok } } });
    try roundTrip(.{ .reply = .{
        .id = 9,
        .result = .{ .err = .{ .code = .no_such_object, .text = "no such file" } },
    } });
    for (std.enums.values(message.ErrorCode)) |code|
        try roundTrip(.{ .reply = .{ .id = 1, .result = .{ .err = .{ .code = code } } } });
}

test "pictures round-trip, whole and patch, in a reply and as a push" {
    const rowpatch = [_]frame.RowPatch{
        .{ .row = 1, .runs = &runs_a },
        .{ .row = 5, .runs = &runs_b, .placed = true },
    };
    const pictures = [_]frame.Picture{
        .{ .whole = .{ .seq = 1, .lines = &lines } },
        .{ .whole = .{
            .seq = 2,
            .classes = &classes,
            .lines = &lines,
            .cursor = .{ .row = 1, .offset = 4, .shape = .block },
            .wake = 140,
            .tick = 77,
        } },
        .{ .whole = .{ .seq = 3, .lines = &.{}, .cursor = .{ .row = 0, .offset = 0 } } },
        .{ .patch = .{ .seq = 4, .base = 3, .count = 24 } }, // nothing changed
        .{ .patch = .{ .seq = 5, .base = 4, .count = 24, .rows = &rowpatch, .new_classes = classes[2..] } },
        .{ .patch = .{
            .seq = 6,
            .base = 5,
            .count = 10,
            .cursor = .{ .set = null },
            .wake = .{ .set = null },
            .tick = 1,
        } },
        .{ .patch = .{
            .seq = 7,
            .base = 6,
            .count = 10,
            .cursor = .{ .set = .{ .row = 2, .offset = 9, .shape = .underline } },
            .wake = .{ .set = 25 },
        } },
    };
    for (pictures, 0..) |p, i| {
        const surface: u16 = @intCast(i % 3);
        try roundTrip(.{ .reply = .{
            .id = 4,
            .result = .{ .ok = .{ .picture = .{ .surface = surface, .picture = p } } },
        } });
        try roundTrip(.{ .event = .{ .frame = .{ .surface = surface, .picture = p } } });
    }
}

test "events round-trip" {
    const events = [_]message.Event{
        .{ .open = .{ .path = "/abs/file.zig" } },
        .{ .open = .{ .path = "/abs/dir", .with = true } },
        .{ .focus = 2 },
        .{ .title = .{ .title = "Board · 1 doing" } },
        .{ .title = .{ .surface = 1, .title = "Item" } },
        .{ .layout = 1 },
        .{ .dirty = 3 },
        .{ .ext = .{ .op = "badge", .payload = &.{0x05} } },
    };
    for (events) |e| try roundTrip(.{ .event = e });
}

test "open with only a path uses the default target; `with` asks for the chooser" {
    var scratch: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    // {event:"open", path:"/a"}: what a peer that has no `with` says
    try w.map(2);
    try w.str("event");
    try w.str("open");
    try w.str("path");
    try w.str("/a");
    var m = try codec.decode(.msgpack, w.bytes(), fba.allocator());
    try std.testing.expectEqualStrings("/a", m.event.open.path);
    try std.testing.expect(!m.event.open.with);
    // `with` is only written when it is true, so the plain form stays as small as it was
    w.clear();
    try codec.encode(.msgpack, &w, .{ .event = .{ .open = .{ .path = "/a" } } });
    const plain = w.bytes().len;
    w.clear();
    try codec.encode(.msgpack, &w, .{ .event = .{ .open = .{ .path = "/a", .with = true } } });
    try std.testing.expect(w.bytes().len > plain);
    fba.reset();
    m = try codec.decode(.msgpack, codec.next(w.bytes()).frame.body, fba.allocator());
    try std.testing.expect(m.event.open.with);
    // the accepts of a hello reply that does not say `dirs` takes no directories
    w.clear();
    try codec.encode(.msgpack, &w, .{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{ .tool = "t", .accepts = .{ .paths = true } } } },
    } });
    fba.reset();
    var d = try codec.decode(.msgpack, codec.next(w.bytes()).frame.body, fba.allocator());
    try std.testing.expect(d.reply.result.ok.hello.accepts.paths and !d.reply.result.ok.hello.accepts.dirs);
    w.clear();
    try codec.encode(.msgpack, &w, .{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{ .tool = "t", .accepts = .{ .paths = true, .dirs = true } } } },
    } });
    fba.reset();
    d = try codec.decode(.msgpack, codec.next(w.bytes()).frame.body, fba.allocator());
    try std.testing.expect(d.reply.result.ok.hello.accepts.dirs);
}

test "an unknown key is skipped; an unknown op or event is `Unknown`, for newer peers" {
    var scratch: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    // {id:1, op:"open", future:[1,2,{a:3}]}
    try w.map(3);
    try w.str("id");
    try w.uint(1);
    try w.str("op");
    try w.str("open");
    try w.str("future");
    try w.array(3);
    try w.uint(1);
    try w.uint(2);
    try w.map(1);
    try w.str("a");
    try w.uint(3);
    const m = try codec.decode(.msgpack, w.bytes(), fba.allocator());
    try std.testing.expect(m.request.body == .open);

    w.clear();
    try w.map(2);
    try w.str("id");
    try w.uint(1);
    try w.str("op");
    try w.str("teleport");
    try std.testing.expectError(error.Unknown, codec.decode(.msgpack, w.bytes(), fba.allocator()));

    w.clear();
    try w.map(1);
    try w.str("event");
    try w.str("confetti");
    try std.testing.expectError(error.Unknown, codec.decode(.msgpack, w.bytes(), fba.allocator()));
}

test "framing: a partial frame waits, a whole one is cut exactly, a huge length ends the connection" {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encode(.msgpack, &w, .{ .request = .{ .id = 1, .body = .open } });
    try codec.encode(.msgpack, &w, .{ .request = .{ .id = 2, .body = .close } });
    const all = w.bytes();
    var at: usize = 0;
    var ids: [2]u32 = undefined;
    for (&ids) |*id| {
        // every proper prefix of this frame is `need_more`
        var scratch: [256]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        const rest = all[at..];
        const first = codec.next(rest).frame;
        for (0..first.used) |cut| try std.testing.expect(codec.next(rest[0..cut]) == .need_more);
        id.* = (try codec.decode(.msgpack, first.body, fba.allocator())).request.id;
        at += first.used;
    }
    try std.testing.expectEqual([2]u32{ 1, 2 }, ids);
    try std.testing.expectEqual(all.len, at);
    // 16 MiB + 1 is refused before a byte of it is read
    var big: [4]u8 = undefined;
    std.mem.writeInt(u32, &big, codec.max_frame + 1, .big);
    try std.testing.expect(codec.next(&big) == .too_large);
    std.mem.writeInt(u32, &big, codec.max_frame, .big);
    try std.testing.expect(codec.next(&big) == .need_more);
}

test "each codec says whether this machine can speak it, and a body of one is not a message of the other" {
    try std.testing.expect(codec.available(.msgpack));
    try std.testing.expectEqual(@import("builtin").cpu.arch.endian() == .little, codec.available(.wire));
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    var scratch: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const m: message.Message = .{ .request = .{ .id = 1, .body = .open } };
    try codec.encode(.msgpack, &w, m);
    const as_msgpack = codec.next(w.bytes()).frame.body;
    try std.testing.expectError(error.Malformed, codec.decode(.wire, as_msgpack, fba.allocator()));
    w.clear();
    try codec.encode(.wire, &w, m);
    const as_wire = codec.next(w.bytes()).frame.body;
    try std.testing.expect(std.meta.isError(codec.decode(.msgpack, as_wire, fba.allocator())));
    // a thing the layout cannot say is `Unrepresentable`, and the buffer is as it was
    w.clear();
    const huge = [_]frame.RowPatch{.{ .row = 0x8000, .runs = &.{} }};
    const bad: message.Message = .{
        .event = .{ .frame = .{ .picture = .{
            .patch = .{ .seq = 2, .base = 1, .count = 1, .rows = &huge },
        } } },
    };
    try std.testing.expectError(error.Unrepresentable, codec.encode(.wire, &w, bad));
    try std.testing.expectEqual(@as(usize, 0), w.bytes().len);
    // the msgpack form of the same patch is fine: the limit is the wire layout's
    try codec.encode(.msgpack, &w, bad);
}

test "damaged and hostile bytes are an error, never a crash or a huge allocation" {
    var scratch: [8192]u8 = undefined;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    // a real picture, cut at every length and with every byte changed in turn
    const classes_ = [_]frame.ClassDef{.{ .name = "dim" }};
    try codec.encode(.msgpack, &w, .{ .reply = .{
        .id = 3,
        .result = .{ .ok = .{ .picture = .{ .picture = .{
            .whole = .{
                .seq = 1,
                .classes = &classes_,
                .lines = &lines,
                .cursor = .{ .row = 0, .offset = 1 },
            },
        } } } },
    } });
    const body = w.bytes()[codec.header_len..];
    for (0..body.len) |cut| {
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = codec.decode(.msgpack, body[0..cut], fba.allocator()) catch continue;
    }
    var copy: [512]u8 = undefined;
    for (0..body.len) |i| for ([_]u8{ 0x00, 0xff, 0xc1, 0xdd, 0x91 }) |b| {
        @memcpy(copy[0..body.len], body);
        copy[i] = b;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = codec.decode(.msgpack, copy[0..body.len], fba.allocator()) catch continue;
    };
    // an array that claims four billion elements has not got them
    const huge = [_]u8{
        0x82, 0xa2, 'i', 'd', 0x01, 0xa5, 'l', 'i', 'n', 'e', 's', 0xdd, 0xff, 0xff, 0xff, 0xff,
    };
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, &huge, fba.allocator()));
    // two messages in one body, and a body that is not a map
    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(std.testing.allocator);
    try two.appendSlice(std.testing.allocator, body);
    try two.appendSlice(std.testing.allocator, body);
    var fba2: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, two.items, fba2.allocator()));
    try std.testing.expectError(error.Type, codec.decode(.msgpack, &[_]u8{0x05}, fba2.allocator()));
}

test "a request that cannot be read still says whose it was; newer values do not drop it" {
    var scratch: [4096]u8 = undefined;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    // an op this version does not know: Unknown, and the id is still there to answer
    try w.map(3);
    try w.str("future");
    try w.str("x");
    try w.str("id");
    try w.uint(77);
    try w.str("op");
    try w.str("teleport");
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Unknown, codec.decode(.msgpack, w.bytes(), fba.allocator()));
    try std.testing.expectEqual(@as(?message.Id, 77), codec.peekId(.msgpack, w.bytes()));

    // an action or a button of a newer peer is Unknown too (a key name it does not know already was
    // `.unknown`)
    w.clear();
    try w.map(4);
    try w.str("id");
    try w.uint(5);
    try w.str("op");
    try w.str("key");
    try w.str("name");
    try w.str("a");
    try w.str("action");
    try w.str("hover");
    fba = .init(&scratch);
    try std.testing.expectError(error.Unknown, codec.decode(.msgpack, w.bytes(), fba.allocator()));
    try std.testing.expectEqual(@as(?message.Id, 5), codec.peekId(.msgpack, w.bytes()));

    // an error code of a newer tool: the reply arrives, as a failure
    w.clear();
    try w.map(4);
    try w.str("id");
    try w.uint(9);
    try w.str("ok");
    try w.boolean(false);
    try w.str("code");
    try w.str("rate_limited");
    try w.str("error");
    try w.str("slow down");
    fba = .init(&scratch);
    const m = try codec.decode(.msgpack, w.bytes(), fba.allocator());
    try std.testing.expectEqual(message.ErrorCode.failed, m.reply.result.err.code);
    try std.testing.expectEqualStrings("slow down", m.reply.result.err.text);

    // no id, or bytes that are not a map: nothing to answer
    w.clear();
    try w.map(1);
    try w.str("op");
    try w.str("open");
    try std.testing.expectEqual(@as(?message.Id, null), codec.peekId(.msgpack, w.bytes()));
    try std.testing.expectEqual(@as(?message.Id, null), codec.peekId(.msgpack, &.{ 0x05, 0x06 }));
    try std.testing.expectEqual(@as(?message.Id, null), codec.peekId(.msgpack, &.{}));
}

test "a body that asks for more than the scratch allows is a message that could not be read, not a gigabyte" {
    const Scratch = @import("scratch.zig").Scratch;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    // {lines: [ 200 rows of 65535 empty runs ]}: about 13 MB of bytes that would make 300 MB of runs
    try w.map(1);
    try w.str("lines");
    try w.array(200);
    for (0..200) |_| {
        try w.array(65535);
        try w.buf.appendNTimes(std.testing.allocator, 0xa0, 65535);
    }
    var s: Scratch = .init(std.testing.allocator, 8 * 1024 * 1024);
    defer s.deinit();
    try std.testing.expectError(error.OutOfMemory, codec.decode(.msgpack, w.bytes(), s.allocator()));
    try std.testing.expect(s.used <= s.limit);

    // more rows than a u16 numbers is not a frame at all
    w.clear();
    try w.map(1);
    try w.str("lines");
    try w.array(70_000);
    try w.buf.appendNTimes(std.testing.allocator, 0x90, 70_000);
    s.reset();
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), s.allocator()));
}

test "the frame header is the length of the body, then the channel, both big-endian, then the body" {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encodeOn(.msgpack, &w, 0x01020304, .{ .request = .{ .id = 1, .body = .open } });
    const b = w.bytes();
    try std.testing.expect(b.len > codec.header_len);
    try std.testing.expectEqual(
        @as(u32, @intCast(b.len - codec.header_len)),
        std.mem.readInt(u32, b[0..4], .big),
    );
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, b[4..8]);
    const f = codec.next(b).frame;
    try std.testing.expectEqual(@as(message.Channel, 0x01020304), f.channel);
    try std.testing.expectEqual(b.len, f.used);
    try std.testing.expectEqual(b.len - codec.header_len, f.body.len);
    // `encode` is channel 0
    var w0: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w0.deinit();
    try codec.encode(.msgpack, &w0, .{ .request = .{ .id = 1, .body = .open } });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, w0.bytes()[4..8]);
    try std.testing.expectEqual(codec.next(w0.bytes()).frame.channel, message.own_channel);
}

test "frames of different channels come out in the order they went in, each with its channel" {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    const channels = [_]message.Channel{ 0, 5, 0, 4_000_000_000, 5 };
    for (channels, 0..) |ch, i|
        try codec.encodeOn(.msgpack, &w, ch, .{ .request = .{ .id = @intCast(i + 1), .body = .open } });
    var at: usize = 0;
    var scratch: [256]u8 = undefined;
    for (channels, 0..) |ch, i| {
        const f = codec.next(w.bytes()[at..]).frame;
        try std.testing.expectEqual(ch, f.channel);
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        try std.testing.expectEqual(
            @as(message.Id, @intCast(i + 1)),
            (try codec.decode(.msgpack, f.body, fba.allocator())).request.id,
        );
        at += f.used;
    }
    try std.testing.expectEqual(w.bytes().len, at);
}

test "a header that is not all there waits, and a huge length is refused before the channel arrives" {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encodeOn(.msgpack, &w, 3, .{ .request = .{ .id = 1, .body = .close } });
    for (0..codec.header_len) |cut| try std.testing.expect(codec.next(w.bytes()[0..cut]) == .need_more);
    var hdr: [7]u8 = undefined; // 4 length bytes saying "too big", then only 3 of the channel's
    std.mem.writeInt(u32, hdr[0..4], codec.max_frame + 1, .big);
    @memset(hdr[4..], 0);
    try std.testing.expect(codec.next(hdr[0..4]) == .too_large);
    try std.testing.expect(codec.next(&hdr) == .too_large);
    // at exactly max_frame the body is awaited, not refused
    std.mem.writeInt(u32, hdr[0..4], codec.max_frame, .big);
    try std.testing.expect(codec.next(&hdr) == .need_more);
}

test "encodeOn leaves the writer as it was when it fails, on any channel" {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encodeOn(.msgpack, &w, 2, .{ .request = .{ .id = 1, .body = .open } });
    const before = try std.testing.allocator.dupe(u8, w.bytes());
    defer std.testing.allocator.free(before);
    // a message the wire layout cannot say (a patch row past 32767) fails after the header was written, on a
    // channel that is not 0
    const rows = [_]frame.RowPatch{.{ .row = 0x8000, .runs = &.{} }};
    const unsayable: message.Message = .{
        .event = .{ .frame = .{ .picture = .{
            .patch = .{ .seq = 2, .base = 1, .count = 1, .rows = &rows },
        } } },
    };
    try std.testing.expectError(error.Unrepresentable, codec.encodeOn(.wire, &w, 9, unsayable));
    try std.testing.expectEqualSlices(u8, before, w.bytes());
    // and one past the writer's limit
    w.limit = before.len + 4;
    try std.testing.expectError(
        error.FrameTooLarge,
        codec.encodeOn(.wire, &w, 9, .{ .request = .{ .id = 2, .body = .open } }),
    );
    try std.testing.expectEqualSlices(u8, before, w.bytes());
}

test "a placement this version does not know (version 2's `either`, say) is a tile" {
    const surfaces = [_]message.SurfaceInfo{.{ .name = "s", .placement = .dock }};
    const m: Message = .{ .reply = .{ .id = 1, .result = .{ .ok = .{ .hello = .{ .tool = "t", .surfaces = &surfaces } } } } };
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encode(.msgpack, &w, m);
    const bytes = try std.testing.allocator.dupe(u8, w.bytes());
    defer std.testing.allocator.free(bytes);
    const at = std.mem.indexOf(u8, bytes, "dock").?;
    @memcpy(bytes[at..][0..4], "ther"); // the same length, a word no version has
    var scratch: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const f = codec.next(bytes).frame;
    const got = try codec.decode(.msgpack, f.body, fba.allocator());
    try std.testing.expectEqual(message.Placement.tile, got.reply.result.ok.hello.surfaces[0].placement);
}

test "the protocol's version is 3: a surface is a tile or a dock" {
    try std.testing.expectEqual(@as(u16, 3), message.version);
}

// ---- the control plane: channels and children (docs/design/services.md, section 4.2) ----

const kids = [_]message.ChildInfo{
    .{
        .child = 1,
        .key = "notes",
        .name = "Notes",
        .kind = "wasm",
        .state = .running,
        .source = "notes.wasm",
        .hash = "9f2c",
    },
    .{ .child = 2, .key = "scratch", .state = .starting },
    .{
        .child = 9,
        .key = "helper",
        .kind = "script",
        .state = .ending,
        .generation = 3,
        .parent = 1,
        .source = "helper.js",
    },
};

test "a hello says whether it understands channels, and a caps list says whether the tool hosts children" {
    try roundTrip(.{ .request = .{
        .id = 1,
        .body = .{ .hello = .{ .client = "desktop", .channels = true } },
    } });
    try roundTrip(.{ .request = .{
        .id = 1,
        .body = .{ .hello = .{ .client = "desktop" } },
    } }); // false is the default: not sent
    try roundTrip(.{ .request = .{
        .id = 1,
        .body = .{ .hello = .{ .client = "desktop", .channels = true, .capabilities = true } },
    } });
    try roundTrip(.{ .request = .{ .id = 1, .body = .{ .hello = .{ .capabilities = true } } } });
    try roundTrip(.{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{ .tool = "svc", .caps = .{ .grid = true, .children = true } } } },
    } });
}

test "the control plane's requests round-trip" {
    const args = [_][]const u8{ "--fast", "", "a b" };
    const bodies = [_]message.Body{
        .children,
        .{ .start_child = .{ .source = "notes.wasm" } },
        .{ .start_child = .{ .source = "run.js", .args = &args } },
        .{ .stop_child = 7 },
    };
    for (bodies, 0..) |b, i| try roundTrip(.{ .request = .{ .id = @intCast(i + 1), .body = b } });
}

test "the control plane's replies round-trip" {
    try roundTrip(.{ .reply = .{ .id = 4, .result = .{ .ok = .{ .children = &.{} } } } });
    try roundTrip(.{ .reply = .{ .id = 4, .result = .{ .ok = .{ .children = &kids } } } });
    try roundTrip(.{ .reply = .{ .id = 5, .result = .{ .ok = .{ .child_started = 12 } } } });
    try roundTrip(.{ .reply = .{
        .id = 6,
        .result = .{ .err = .{ .code = .no_such_object, .text = "no child 99" } },
    } });
}

test "the control plane's events round-trip" {
    for (kids) |k| {
        try roundTrip(.{ .event = .{ .child_added = k } });
        try roundTrip(.{ .event = .{ .child_changed = k } });
    }
    try roundTrip(.{ .event = .{ .child_ended = .{ .child = 1, .reason = .stopped } } });
    try roundTrip(.{ .event = .{ .child_ended = .{
        .child = 2,
        .reason = .trapped,
        .code = 3,
        .text = "unreachable executed\nat main",
    } } });
    for (std.enums.values(message.EndReason)) |r|
        try roundTrip(.{ .event = .{ .child_ended = .{ .child = 4, .reason = r } } });
}

// ---- objects and the kinds of surface (a service lists what it holds apart from what shows it) ----

const objs = [_]message.ObjectInfo{
    .{
        .key = "/home/me/src/main.zig",
        .name = "main.zig",
        .kind = "buffer",
        .dirty = true,
        .views = &.{ 1, 4 },
    },
    .{ .key = "untitled-1", .kind = "buffer" },
    .{ .key = "notes.md", .name = "notes.md" },
};

test "a hello says whether the service lists objects, and which kinds of surface a person may ask for" {
    const kinds = [_]message.SurfaceKind{
        .{ .name = "buffer", .label = "Text buffer", .limit = .many, .max = 32 },
        .{ .name = "outline", .limit = .one },
        .{ .name = "picker", .label = "Picker", .limit = .per_view },
    };
    try roundTrip(.{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{
            .tool = "editor",
            .caps = .{ .grid = true, .children = true, .objects = true },
            .kinds = &kinds,
        } } },
    } });
    try roundTrip(.{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{ .tool = "editor", .caps = .{ .objects = true } } } },
    } }); // no kinds: not sent
    for (std.enums.values(message.KindLimit)) |l| {
        const one = [_]message.SurfaceKind{.{ .name = "k", .limit = l }};
        try roundTrip(.{ .reply = .{
            .id = 2,
            .result = .{ .ok = .{ .hello = .{ .tool = "t", .kinds = &one } } },
        } });
    }
}

test "the objects request and its answer round-trip, an empty list too" {
    try roundTrip(.{ .request = .{ .id = 7, .body = .objects } });
    try roundTrip(.{ .reply = .{ .id = 7, .result = .{ .ok = .{ .objects = &.{} } } } });
    try roundTrip(.{ .reply = .{ .id = 7, .result = .{ .ok = .{ .objects = &objs } } } });
}

test "the object events round-trip" {
    for (objs) |o| {
        try roundTrip(.{ .event = .{ .object_added = o } });
        try roundTrip(.{ .event = .{ .object_changed = o } });
    }
    try roundTrip(.{ .event = .{ .object_ended = .{ .key = "untitled-1" } } });
}

test "a list that claims more than the bytes can hold is refused before allocating" {
    // {id: 1, ok: true, objects: [four billion]}
    const huge = [_]u8{
        0x83, 0xa2, 'i',  'd',  0x01, 0xa2, 'o', 'k', 0xc3, 0xa7, 'o', 'b', 'j', 'e', 'c', 't', 's', 0xdd,
        0xff, 0xff, 0xff, 0xff,
    };
    var scratch: [512]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, &huge, fba.allocator()));
    // {id: 1, ok: true, tool: "x", kinds: [four billion]}
    const kinds = [_]u8{
        0x84, 0xa2, 'i', 'd', 0x01, 0xa2, 'o',  'k',  0xc3, 0xa4, 't', 'o', 'o', 'l', 0xa1, 'x', 0xa5,
        'k',  'i',  'n', 'd', 's',  0xdd, 0xff, 0xff, 0xff, 0xff,
    };
    var fba2: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, &kinds, fba2.allocator()));
}

fn expectDecodeError(want: anyerror, m: Message) !void {
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encode(.msgpack, &w, m);
    var scratch: [64 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const f = switch (codec.next(w.bytes())) {
        .frame => |f| f,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectError(want, codec.decode(.msgpack, f.body, fba.allocator()));
}

test "a child's end text over the limit is a message that cannot be read; at the limit it is fine" {
    const at: [message.max_child_text]u8 = @splat('x');
    try roundTrip(.{ .event = .{ .child_ended = .{ .child = 1, .reason = .failed, .text = &at } } });
    const over: [message.max_child_text + 1]u8 = @splat('x');
    try expectDecodeError(
        error.Malformed,
        .{ .event = .{ .child_ended = .{ .child = 1, .reason = .failed, .text = &over } } },
    );
}

test "control-plane messages missing a required field, or naming an unknown state or reason, are Malformed" {
    var scratch: [4096]u8 = undefined;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    // {event: "child_ended", child: 1} has no reason
    try w.map(2);
    try w.str("event");
    try w.str("child_ended");
    try w.str("child");
    try w.uint(1);
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), fba.allocator()));
    // {id: 1, op: "stop_child"} has no child
    w.clear();
    try w.map(2);
    try w.str("id");
    try w.uint(1);
    try w.str("op");
    try w.str("stop_child");
    var fba2: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), fba2.allocator()));
    // {id: 1, op: "start_child"} has no source
    w.clear();
    try w.map(2);
    try w.str("id");
    try w.uint(1);
    try w.str("op");
    try w.str("start_child");
    var fba3: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), fba3.allocator()));
    // a reason no version of this protocol has
    w.clear();
    try w.map(3);
    try w.str("event");
    try w.str("child_ended");
    try w.str("child");
    try w.uint(1);
    try w.str("reason");
    try w.str("vanished");
    var fba4: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), fba4.allocator()));
}

test "a list of children that claims more than the bytes can hold is refused before anything is allocated" {
    // {id: 1, ok: true, children: [four billion]}
    const huge = [_]u8{
        0x83, 0xa2, 'i',  'd',  0x01, 0xa2, 'o', 'k', 0xc3, 0xa8, 'c', 'h', 'i', 'l', 'd', 'r', 'e',
        'n',  0xdd, 0xff, 0xff, 0xff, 0xff,
    };
    var scratch: [512]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, &huge, fba.allocator()));
}

test "damaged control-plane bytes are an error, never a crash" {
    var scratch: [8192]u8 = undefined;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    try codec.encode(.msgpack, &w, .{ .reply = .{ .id = 4, .result = .{ .ok = .{ .children = &kids } } } });
    const body = w.bytes()[codec.header_len..];
    for (0..body.len) |cut| {
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = codec.decode(.msgpack, body[0..cut], fba.allocator()) catch continue;
    }
    var copy: [1024]u8 = undefined;
    for (0..body.len) |i| for ([_]u8{ 0x00, 0xff, 0xc1, 0xdd, 0x91 }) |b| {
        @memcpy(copy[0..body.len], body);
        copy[i] = b;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = codec.decode(.msgpack, copy[0..body.len], fba.allocator()) catch continue;
    };
}

// ---- capabilities (docs/design/services.md, section 7.2) ----

test "a hello reply lists what the service provides, and a service may provide without showing anything" {
    const names = [_][]const u8{ "fs.watch/1", "index.search/2" };
    try roundTrip(.{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{ .tool = "indexer", .provides = &names } } },
    } });
    try roundTrip(.{ .reply = .{
        .id = 1,
        .result = .{ .ok = .{ .hello = .{
            .tool = "editor",
            .caps = .{ .grid = true },
            .provides = &.{},
        } } },
    } });
}

test "capability requests round-trip, in both directions" {
    const bodies = [_]message.Body{
        .{ .call = .{ .capability = "fs.watch/1", .op = "watch" } },
        .{ .call = .{
            .capability = "fs.watch/1",
            .op = "watch",
            .payload = &.{ 0xa1, '.' },
        } }, // the msgpack string "."
        .{ .call = .{
            .capability = "index.search/1",
            .op = "query",
            .payload = &.{ 0x92, 0x01, 0x02 },
            .from = "files-2",
        } },
        .{ .subscribe = .{ .capability = "fs.watch/1" } },
        .{ .subscribe = .{ .capability = "fs.watch/1", .topic = "/home/u/src" } },
        .{ .unsubscribe = .{ .capability = "fs.watch/1", .topic = "/home/u/src" } },
    };
    for (bodies, 0..) |b, i| try roundTrip(.{ .request = .{ .id = @intCast(i + 1), .body = b } });
}

test "a call is answered by an ext reply or by a refusal, and a provider's news is a publish event" {
    try roundTrip(.{ .reply = .{
        .id = 2,
        .result = .{ .ok = .{ .ext = .{ .op = "watch", .payload = &.{0xc3} } } },
    } });
    try roundTrip(.{ .reply = .{
        .id = 2,
        .result = .{ .err = .{ .code = .denied, .text = "files may not search" } },
    } });
    try roundTrip(.{ .reply = .{
        .id = 2,
        .result = .{ .err = .{ .code = .unavailable, .text = "nobody provides that" } },
    } });
    try roundTrip(.{ .event = .{ .publish = .{ .capability = "fs.watch/1" } } });
    try roundTrip(.{ .event = .{ .publish = .{
        .capability = "fs.watch/1",
        .topic = "/home/u/src",
        .payload = &.{ 0x81, 0xa1, 'n', 0x01 },
    } } });
}

test "capability messages missing a required field are Malformed" {
    var scratch: [4096]u8 = undefined;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    const Case = struct { op: []const u8, keys: []const []const u8 };
    // each is {id: 1, op: <op>} plus the listed string fields, minus one that is required
    const cases = [_]Case{
        .{ .op = "call", .keys = &.{"name"} }, // no capability
        .{ .op = "call", .keys = &.{"capability"} }, // no op name
        .{ .op = "subscribe", .keys = &.{} },
        .{ .op = "unsubscribe", .keys = &.{"topic"} },
    };
    for (cases) |c| {
        w.clear();
        try w.map(2 + c.keys.len);
        try w.str("id");
        try w.uint(1);
        try w.str("op");
        try w.str(c.op);
        for (c.keys) |k| {
            try w.str(k);
            try w.str("x");
        }
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), fba.allocator()));
    }
    // {event: "publish"} has no capability
    w.clear();
    try w.map(1);
    try w.str("event");
    try w.str("publish");
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, w.bytes(), fba.allocator()));
}

test "a provides list that claims more than the bytes can hold is refused before anything is allocated" {
    // {id: 1, ok: true, tool: "x", provides: [four billion]}
    const huge = [_]u8{
        0x84, 0xa2, 'i', 'd', 0x01, 0xa2, 'o', 'k', 0xc3, 0xa4, 't',  'o',  'o',  'l', 0xa1, 'x', 0xa8,
        'p',  'r',  'o', 'v', 'i',  'd',  'e', 's', 0xdd, 0xff, 0xff, 0xff, 0xff,
    };
    var scratch: [512]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try std.testing.expectError(error.Malformed, codec.decode(.msgpack, &huge, fba.allocator()));
}

test "damaged capability bytes are an error, never a crash" {
    var scratch: [8192]u8 = undefined;
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    const names = [_][]const u8{ "fs.watch/1", "index.search/2" };
    const msgs = [_]Message{
        .{ .reply = .{
            .id = 1,
            .result = .{ .ok = .{ .hello = .{ .tool = "indexer", .provides = &names } } },
        } },
        .{ .request = .{
            .id = 2,
            .body = .{ .call = .{
                .capability = "fs.watch/1",
                .op = "watch",
                .payload = &.{ 0xa1, '.' },
                .from = "files-2",
            } },
        } },
        .{ .event = .{ .publish = .{ .capability = "fs.watch/1", .topic = "t", .payload = &.{0x01} } } },
    };
    for (msgs) |m| {
        w.clear();
        try codec.encode(.msgpack, &w, m);
        const body = w.bytes()[codec.header_len..];
        for (0..body.len) |cut| {
            var fba: std.heap.FixedBufferAllocator = .init(&scratch);
            _ = codec.decode(.msgpack, body[0..cut], fba.allocator()) catch continue;
        }
        var copy: [512]u8 = undefined;
        for (0..body.len) |i| for ([_]u8{ 0x00, 0xff, 0xc1, 0xdd, 0x91 }) |b| {
            @memcpy(copy[0..body.len], body);
            copy[i] = b;
            var fba: std.heap.FixedBufferAllocator = .init(&scratch);
            _ = codec.decode(.msgpack, copy[0..body.len], fba.allocator()) catch continue;
        };
    }
}

test "the service picks the first codec the host offered that it can speak, and none when there is none" {
    const both = [_]message.Codec{ .wire, .msgpack };
    const only_mp = [_]message.Codec{.msgpack};
    const only_wire = [_]message.Codec{.wire};
    try std.testing.expectEqual(@as(?message.Codec, .wire), codec.negotiateWith(&both, &both, true));
    try std.testing.expectEqual(
        @as(?message.Codec, .msgpack),
        codec.negotiateWith(&both, &only_mp, true),
    ); // the service has no wire
    try std.testing.expectEqual(
        @as(?message.Codec, .msgpack),
        codec.negotiateWith(&both, &both, false),
    ); // this machine cannot
    try std.testing.expectEqual(@as(?message.Codec, null), codec.negotiateWith(&only_wire, &only_mp, true));
    try std.testing.expectEqual(@as(?message.Codec, null), codec.negotiateWith(&only_wire, &both, false));
    try std.testing.expectEqual(
        @as(?message.Codec, .msgpack),
        codec.negotiateWith(&.{ .msgpack, .wire }, &both, true),
    ); // the host's order rules
    try std.testing.expectEqual(@as(?message.Codec, null), codec.negotiateWith(&.{}, &both, true));
    // the default hello offers wire first and msgpack after
    const h: message.Hello = .{};
    try std.testing.expectEqual(message.Codec.wire, h.codecs[0]);
    try std.testing.expectEqual(message.Codec.msgpack, h.codecs[1]);
    // and the list crosses the wire as it was
    var w: mp.Writer = .{ .gpa = std.testing.allocator };
    defer w.deinit();
    var scratch: [512]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    try codec.encode(.msgpack, &w, .{ .request = .{
        .id = 1,
        .body = .{ .hello = .{ .codecs = &.{ .msgpack, .wire } } },
    } });
    const got = try codec.decode(.msgpack, codec.next(w.bytes()).frame.body, fba.allocator());
    try std.testing.expectEqual(@as(usize, 2), got.request.body.hello.codecs.len);
    try std.testing.expectEqual(message.Codec.msgpack, got.request.body.hello.codecs[0]);
}
