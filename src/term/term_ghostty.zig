//! term_ghostty: `term.Term` over libghostty-vt (Ghostty's terminal core:
//! parser, screen, scrollback, reflow, the Kitty protocols). `create` returns
//! the handle; nothing else in lcod names libghostty-vt. Its Zig API is marked
//! unstable, which is why this file is the only place that knows it.
const std = @import("std");
const vt = @import("ghostty-vt");
const term = @import("term.zig");

const Stream = @typeInfo(@TypeOf(vt.Terminal.vtStream)).@"fn".return_type.?;

const Ghostty = struct {
    gpa: std.mem.Allocator,
    // `terminal` stays a field of this struct: the reply callbacks find it from
    // the terminal pointer they are given. It is created on the heap and never moved.
    terminal: vt.Terminal,
    stream: Stream,
    render: vt.RenderState = .empty,
    /// What the emulator wants written back to the program.
    reply: std.ArrayList(u8) = .empty,
    /// How much of `reply` has been handed out by `takeReply`.
    reply_taken: usize = 0,
    bell_count: u32 = 0,

    const table: term.VTable = .{
        .destroy = destroy,
        .feed = feed,
        .resize = resize,
        .size = size,
        .refresh = refresh,
        .dirty = dirty,
        .clean = clean,
        .cell = cell,
        .cursor = cursor,
        .background = background,
        .foreground = foreground,
        .takeReply = takeReply,
        .takeBell = takeBell,
        .totalRows = totalRows,
        .rowCodepoints = rowCodepoints,
        .viewTop = viewTop,
        .selectionText = selectionText,
        .title = title,
        .pwd = pwd,
        .plainText = plainText,
        .modes = modes,
        .scroll = scroll,
    };

    fn me(ctx: *anyopaque) *Ghostty {
        return @ptrCast(@alignCast(ctx));
    }

    fn fromTerminal(t: *vt.Terminal) *Ghostty {
        return @fieldParentPtr("terminal", t);
    }

    fn onWritePty(h: *Stream.Handler, bytes: []const u8) void {
        const self = fromTerminal(h.terminal);
        // A reply that cannot be stored is dropped: the program asked a
        // question nobody will answer, which is what a dumb terminal does.
        self.reply.appendSlice(self.gpa, bytes) catch {};
    }

    fn onDeviceAttributes(_: *Stream.Handler) vt.device_attributes.Attributes {
        return .{};
    }

    fn onBell(h: *Stream.Handler) void {
        fromTerminal(h.terminal).bell_count +%= 1;
    }

    fn destroy(ctx: *anyopaque) void {
        const self = me(ctx);
        const gpa = self.gpa;
        self.stream.deinit();
        self.render.deinit(gpa);
        self.reply.deinit(gpa);
        self.terminal.deinit(gpa);
        gpa.destroy(self);
    }

    fn feed(ctx: *anyopaque, bytes: []const u8) void {
        const self = me(ctx);
        self.dropTaken();
        self.stream.nextSlice(bytes);
    }

    fn resize(ctx: *anyopaque, cols: u16, rows: u16) anyerror!void {
        const self = me(ctx);
        try self.terminal.resize(self.gpa, .{ .cols = cols, .rows = rows });
    }

    fn size(ctx: *anyopaque) [2]u16 {
        const self = me(ctx);
        return .{ @intCast(self.terminal.cols), @intCast(self.terminal.rows) };
    }

    fn refresh(ctx: *anyopaque) anyerror!void {
        const self = me(ctx);
        try self.render.update(self.gpa, &self.terminal);
    }

    fn dirty(ctx: *anyopaque) bool {
        return me(ctx).render.dirty != .false;
    }

    fn clean(ctx: *anyopaque) void {
        me(ctx).render.dirty = .false;
    }

    fn background(ctx: *anyopaque) term.Rgb {
        return rgb(me(ctx).render.colors.background);
    }

    fn foreground(ctx: *anyopaque) term.Rgb {
        return rgb(me(ctx).render.colors.foreground);
    }

    fn cursor(ctx: *anyopaque) ?term.Cursor {
        const c = me(ctx).render.cursor;
        if (!c.visible) return null;
        const at = c.viewport orelse return null;
        return .{
            .x = at.x,
            .y = at.y,
            .shape = switch (c.visual_style) {
                .block => .block,
                .bar => .bar,
                .underline => .underline,
                .block_hollow => .hollow,
            },
            .blinking = c.blinking,
        };
    }

    fn cell(ctx: *anyopaque, x: u16, y: u16) ?term.Cell {
        const self = me(ctx);
        if (x >= self.render.cols or y >= self.render.rows) return null;
        const range = self.render.rowDataRange();
        const index = range.start + y;
        if (index >= range.end) return null;
        const cells = self.render.row_data.items(.cells)[index];
        const raw = cells.items(.raw)[x];
        const colors = &self.render.colors;
        const style: vt.Style = if (raw.style_id == 0) .{} else cells.items(.style)[x];

        var fg = rgb(style.fg(.{ .default = colors.foreground, .palette = &colors.palette }));
        var bg: ?term.Rgb = if (style.bg(&raw, &colors.palette)) |c| rgb(c) else null;
        if (style.flags.inverse) {
            const was_fg = fg;
            fg = if (bg) |b| b else rgb(colors.background);
            bg = was_fg;
        }

        var out: term.Cell = .{
            .fg = fg,
            .bg = bg,
            .wide = raw.wide == .wide,
            .skip = raw.wide == .spacer_tail or raw.wide == .spacer_head,
            .bold = style.flags.bold,
            .italic = style.flags.italic,
            .faint = style.flags.faint,
            .blink = style.flags.blink,
            .hidden = style.flags.invisible,
            .strike = style.flags.strikethrough,
            .underline = style.flags.underline != .none,
        };
        switch (raw.content_tag) {
            .codepoint => out.cp = raw.content.codepoint.data,
            .codepoint_grapheme => {
                out.cp = raw.content.codepoint.data;
                out.marks = cells.items(.grapheme)[x];
            },
            else => {},
        }
        return out;
    }

    fn takeReply(ctx: *anyopaque) []const u8 {
        const self = me(ctx);
        self.dropTaken();
        self.reply_taken = self.reply.items.len;
        return self.reply.items;
    }

    // Forgets the replies already handed out. Done late, not in `takeReply`:
    // clearing poisons the memory in safe builds, under the slice just returned.
    fn dropTaken(self: *Ghostty) void {
        if (self.reply_taken == 0) return;
        const left = self.reply.items.len - self.reply_taken;
        std.mem.copyForwards(u8, self.reply.items[0..left], self.reply.items[self.reply_taken..]);
        self.reply.shrinkRetainingCapacity(left);
        self.reply_taken = 0;
    }

    fn takeBell(ctx: *anyopaque) u32 {
        const self = me(ctx);
        defer self.bell_count = 0;
        return self.bell_count;
    }

    fn totalRows(ctx: *anyopaque) u32 {
        return @intCast(me(ctx).terminal.screens.active.pages.total_rows);
    }

    fn rowCodepoints(ctx: *anyopaque, row: u32, out: []u21) u16 {
        const pages = &me(ctx).terminal.screens.active.pages;
        const pin = pages.pin(.{ .screen = .{ .x = 0, .y = row } }) orelse return 0;
        const cells = pin.cells(.all);
        const n = @min(cells.len, out.len);
        for (cells[0..n], out[0..n]) |c, *o| {
            o.* = switch (c.content_tag) {
                .codepoint, .codepoint_grapheme => if (c.wide == .spacer_tail or c.wide == .spacer_head) 0 else c.content.codepoint.data,
                else => 0,
            };
        }
        return @intCast(n);
    }

    fn viewTop(ctx: *anyopaque) u32 {
        const pages = &me(ctx).terminal.screens.active.pages;
        const pt = pages.pointFromPin(.screen, pages.getTopLeft(.viewport)) orelse return 0;
        return pt.screen.y;
    }

    fn selectionText(ctx: *anyopaque, gpa: std.mem.Allocator, from: [2]u32, to: [2]u32) anyerror!?[]u8 {
        // A column is a cell count; a value that cannot be one has no cell.
        if (from[0] > std.math.maxInt(u16) or to[0] > std.math.maxInt(u16)) return null;
        const screen = me(ctx).terminal.screens.active;
        const a = screen.pages.pin(.{ .screen = .{ .x = @intCast(from[0]), .y = from[1] } }) orelse return null;
        const b = screen.pages.pin(.{ .screen = .{ .x = @intCast(to[0]), .y = to[1] } }) orelse return null;
        const text = try screen.selectionString(gpa, .{ .sel = vt.Selection.init(a, b, false) });
        defer gpa.free(text);
        return try gpa.dupe(u8, text);
    }

    fn title(ctx: *anyopaque) ?[]const u8 {
        return me(ctx).terminal.getTitle();
    }

    fn pwd(ctx: *anyopaque) ?[]const u8 {
        return me(ctx).terminal.getPwd();
    }

    fn plainText(ctx: *anyopaque, gpa: std.mem.Allocator) anyerror![]const u8 {
        return me(ctx).terminal.plainString(gpa);
    }

    fn modes(ctx: *anyopaque) term.Modes {
        const t = &me(ctx).terminal;
        return .{
            .cursor_keys_app = t.modes.get(.cursor_keys),
            .bracketed_paste = t.modes.get(.bracketed_paste),
            .alt_screen = t.screens.active_key == .alternate,
            .mouse_events = switch (t.flags.mouse_event) {
                .none => .none,
                .x10 => .x10,
                .normal => .normal,
                .button => .button,
                .any => .any,
            },
            .mouse_format = switch (t.flags.mouse_format) {
                .x10 => .x10,
                .utf8 => .utf8,
                .sgr => .sgr,
                .urxvt => .urxvt,
                .sgr_pixels => .sgr_pixels,
            },
            .focus_events = t.modes.get(.focus_event),
        };
    }

    fn scroll(ctx: *anyopaque, lines: i32) void {
        const t = &me(ctx).terminal;
        if (lines == std.math.maxInt(i32)) return t.scrollViewport(.bottom);
        if (lines == std.math.minInt(i32)) return t.scrollViewport(.top);
        t.scrollViewport(.{ .delta = lines });
    }
};

fn rgb(c: vt.color.RGB) term.Rgb {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

/// A new emulator. `io` is the process's `std.Io` (it is for the emulator's
/// file-backed features). Free it with `Term.destroy`.
pub fn create(gpa: std.mem.Allocator, io: std.Io, opts: term.Options) !term.Term {
    const self = try gpa.create(Ghostty);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .terminal = try vt.Terminal.init(io, gpa, .{
            .cols = opts.cols,
            .rows = opts.rows,
            .max_scrollback_bytes = opts.scrollback_bytes,
        }),
        .stream = undefined,
    };
    self.stream = self.terminal.vtStream();
    self.stream.handler.effects.write_pty = &Ghostty.onWritePty;
    self.stream.handler.effects.bell = &Ghostty.onBell;
    self.stream.handler.effects.device_attributes = &Ghostty.onDeviceAttributes;
    return .{ .ctx = self, .vtable = &Ghostty.table };
}

test "text, colour and cursor reach the grid" {
    var tiny: vt.TinyIo = .init;
    const t = try create(std.testing.allocator, tiny.io(), .{ .cols = 10, .rows = 3 });
    defer t.destroy();

    t.feed("hi \x1b[1;31mred\x1b[0m\r\nx");
    try t.refresh();

    try std.testing.expectEqual(@as(u21, 'h'), t.cell(0, 0).?.cp);
    try std.testing.expectEqual(@as(u21, 'i'), t.cell(1, 0).?.cp);
    const r = t.cell(3, 0).?;
    try std.testing.expectEqual(@as(u21, 'r'), r.cp);
    try std.testing.expect(r.bold);
    try std.testing.expect(r.fg.r > r.fg.g);
    try std.testing.expect(!t.cell(0, 0).?.bold);
    try std.testing.expectEqual(@as(u21, 'x'), t.cell(0, 1).?.cp);

    const c = t.cursor().?;
    try std.testing.expectEqual(@as(u16, 1), c.x);
    try std.testing.expectEqual(@as(u16, 1), c.y);
    try std.testing.expect(t.cell(10, 0) == null);
}

test "a split escape sequence and a resize" {
    var tiny: vt.TinyIo = .init;
    const t = try create(std.testing.allocator, tiny.io(), .{ .cols = 10, .rows = 3 });
    defer t.destroy();

    t.feed("\x1b[3");
    t.feed("2mG");
    try t.refresh();
    const g = t.cell(0, 0).?;
    try std.testing.expectEqual(@as(u21, 'G'), g.cp);
    try std.testing.expect(g.fg.g > g.fg.r);

    try t.resize(20, 5);
    try std.testing.expectEqual(@as(u16, 20), t.cols());
    try std.testing.expectEqual(@as(u16, 5), t.rows());
    try t.resize(0, 5); // ignored
    try std.testing.expectEqual(@as(u16, 20), t.cols());
}

test "queries are answered into the reply" {
    var tiny: vt.TinyIo = .init;
    const t = try create(std.testing.allocator, tiny.io(), .{});
    defer t.destroy();

    t.feed("\x1b[c"); // primary device attributes
    const r = t.takeReply();
    try std.testing.expect(r.len > 0);
    try std.testing.expectEqual(@as(u8, 0x1b), r[0]);
    try std.testing.expectEqual(@as(usize, 0), t.takeReply().len);

    t.feed("\x07\x07");
    try std.testing.expectEqual(@as(u32, 2), t.takeBell());
    try std.testing.expectEqual(@as(u32, 0), t.takeBell());

    try std.testing.expect(t.title() == null and t.pwd() == null);
    t.feed("\x1b]2;my title\x07\x1b]7;file://host/home/me/a%20b\x07");
    try std.testing.expectEqualStrings("my title", t.title().?);
    try std.testing.expectEqualStrings("file://host/home/me/a%20b", t.pwd().?);
}

test "modes follow the program, and the view scrolls through history" {
    var tiny: vt.TinyIo = .init;
    const t = try create(std.testing.allocator, tiny.io(), .{ .cols = 10, .rows = 3 });
    defer t.destroy();

    try std.testing.expect(!t.modes().cursor_keys_app);
    t.feed("\x1b[?1h\x1b[?2004h");
    try std.testing.expect(t.modes().cursor_keys_app);
    try std.testing.expect(t.modes().bracketed_paste);
    try std.testing.expect(!t.modes().alt_screen);
    try std.testing.expect(t.modes().mouse_events == .none and !t.modes().focus_events);
    t.feed("\x1b[?1002h\x1b[?1006h\x1b[?1004h");
    try std.testing.expect(t.modes().mouse_events == .button and t.modes().mouse_format == .sgr and t.modes().focus_events);
    t.feed("\x1b[?1002l\x1b[?1006l\x1b[?1004l");
    try std.testing.expect(t.modes().mouse_events == .none and t.modes().mouse_format == .x10);
    t.feed("\x1b[?1049h");
    try std.testing.expect(t.modes().alt_screen);
    t.feed("\x1b[?1049l");

    t.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive");
    try t.refresh();
    try std.testing.expectEqual(@as(u32, 2), t.viewTop()); // two lines went into the history
    try std.testing.expectEqual(@as(u32, 5), t.totalRows());
    var cps: [10]u21 = undefined;
    try std.testing.expectEqual(@as(u16, 10), t.rowCodepoints(0, &cps)); // "one" is in the history
    try std.testing.expectEqualSlices(u21, &.{ 'o', 'n', 'e', 0 }, cps[0..4]);
    const sel = (try t.selectionText(std.testing.allocator, .{ 0, 0 }, .{ 2, 3 })).?; // from the history through the screen
    defer std.testing.allocator.free(sel);
    try std.testing.expectEqualStrings("one\ntwo\nthree\nfou", sel);
    try std.testing.expectEqual(@as(u21, 't'), t.cell(0, 0).?.cp); // "three" is at the top of the live screen
    t.scroll(-2);
    try t.refresh();
    try std.testing.expectEqual(@as(u21, 'o'), t.cell(0, 0).?.cp); // "one"
    t.scroll(std.math.maxInt(i32));
    try t.refresh();
    try std.testing.expectEqual(@as(u21, 't'), t.cell(0, 0).?.cp);
}

test "wide characters take two cells" {
    var tiny: vt.TinyIo = .init;
    const t = try create(std.testing.allocator, tiny.io(), .{ .cols = 10, .rows = 2 });
    defer t.destroy();

    t.feed("a\u{4e2d}b");
    try t.refresh();
    try std.testing.expect(t.cell(1, 0).?.wide);
    try std.testing.expect(t.cell(2, 0).?.skip);
    try std.testing.expectEqual(@as(u21, 'b'), t.cell(3, 0).?.cp);
}
