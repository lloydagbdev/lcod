//! term: what a terminal pane needs from a terminal emulator, and nothing about
//! which one it is. An emulator takes the bytes a program wrote and keeps the
//! screen they describe (cells, colours, cursor); it never touches a window, a
//! PTY or a process. `Term` is a handle over any implementation (a context
//! pointer and a table of functions, as `projsearch` does for its text lookup);
//! this file imports no emulator. `term_ghostty.zig` is the libghostty-vt one,
//! and a libvterm or hand-written one would be a second file of that shape.
//!
//! `feed` bytes from the PTY, `resize` when the pane does, `refresh` once a
//! frame, then read the grid with `cell` and `cursor`. What the program asks of
//! the terminal (device attributes, size reports) is answered into the reply,
//! which the owner takes with `takeReply` and writes back to the PTY.
const std = @import("std");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// One cell as the drawing code wants it: colours already resolved (inverse
/// applied, palette looked up), no style ids or pointers left.
pub const Cell = struct {
    /// The first codepoint; 0 for an empty cell. Combining marks of a grapheme
    /// are in `marks` (valid until the next `refresh`).
    cp: u21 = 0,
    marks: []const u21 = &.{},
    fg: Rgb,
    /// null: the terminal's default background (nothing to paint).
    bg: ?Rgb = null,
    /// Two columns wide; the next cell is a spacer (`skip`).
    wide: bool = false,
    /// The right half of a wide character, or the filler at a wrapped line's end.
    skip: bool = false,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    faint: bool = false,
    blink: bool = false,
    hidden: bool = false,
};

pub const CursorShape = enum { block, bar, underline, hollow };

pub const Cursor = struct {
    x: u16,
    y: u16,
    shape: CursorShape,
    blinking: bool,
};

/// The input modes the program has switched on; they change what keys and pastes
/// must be sent as.
pub const Modes = struct {
    /// Arrow keys and Home/End are sent as `ESC O x`, not `ESC [ x` (DECCKM).
    cursor_keys_app: bool = false,
    /// A paste is wrapped in `ESC [200~` ... `ESC [201~`.
    bracketed_paste: bool = false,
    /// The program is on the alternate screen (a full-screen program: no scrollback).
    alt_screen: bool = false,
    /// What the program wants reported of the mouse (DECSET 9, 1000, 1002, 1003): nothing, presses only (x10),
    /// presses and releases (normal), plus motion while a button is down (button), or all motion (any).
    mouse_events: MouseEvents = .none,
    mouse_format: MouseFormat = .x10,
    /// The program wants `ESC [ I` and `ESC [ O` as the window gains and loses focus (DECSET 1004).
    focus_events: bool = false,
};

pub const MouseEvents = enum { none, x10, normal, button, any };
pub const MouseFormat = enum { x10, utf8, sgr, urxvt, sgr_pixels };

pub const Options = struct {
    cols: u16 = 80,
    rows: u16 = 24,
    /// How much history to keep, in bytes (an implementation may round it).
    scrollback_bytes: usize = 4 << 20,
};

/// What an implementation provides. Every function gets the `ctx` it was made with.
pub const VTable = struct {
    destroy: *const fn (ctx: *anyopaque) void,
    feed: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    resize: *const fn (ctx: *anyopaque, cols: u16, rows: u16) anyerror!void,
    size: *const fn (ctx: *anyopaque) [2]u16,
    refresh: *const fn (ctx: *anyopaque) anyerror!void,
    dirty: *const fn (ctx: *anyopaque) bool,
    clean: *const fn (ctx: *anyopaque) void,
    cell: *const fn (ctx: *anyopaque, x: u16, y: u16) ?Cell,
    cursor: *const fn (ctx: *anyopaque) ?Cursor,
    background: *const fn (ctx: *anyopaque) Rgb,
    foreground: *const fn (ctx: *anyopaque) Rgb,
    takeReply: *const fn (ctx: *anyopaque) []const u8,
    takeBell: *const fn (ctx: *anyopaque) u32,
    /// The title the program set (OSC 0 and 2), if any; valid until the next `feed`.
    title: *const fn (ctx: *anyopaque) ?[]const u8,
    /// The working folder the program reported (OSC 7), as the URL it sent; valid until the next `feed`.
    pwd: *const fn (ctx: *anyopaque) ?[]const u8,
    plainText: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) anyerror![]const u8,
    modes: *const fn (ctx: *anyopaque) Modes,
    /// How many rows the whole history holds, the screen included.
    totalRows: *const fn (ctx: *anyopaque) u32,
    /// The first codepoint of each column of a row of the whole history into `out` (0: empty, or the right half
    /// of a wide character); how many columns were written.
    rowCodepoints: *const fn (ctx: *anyopaque, row: u32, out: []u21) u16,
    /// The row of the whole history (0 is its oldest line) shown as the view's first row.
    viewTop: *const fn (ctx: *anyopaque) u32,
    /// The text between two cells, each `{column, row of the whole history}`, rows unwrapped and blanks trimmed;
    /// null when a cell is not there. Caller frees.
    selectionText: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, from: [2]u32, to: [2]u32) anyerror!?[]u8,
    /// Moves the view through the scrollback: negative is up, `std.math.minInt` is the top,
    /// `maxInt` returns to the live screen.
    scroll: *const fn (ctx: *anyopaque, lines: i32) void,
};

pub const Term = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    /// Frees the emulator; the handle is dead afterwards.
    pub fn destroy(self: Term) void {
        self.vtable.destroy(self.ctx);
    }

    /// Bytes from the program. Escape sequences may be split across calls.
    pub fn feed(self: Term, bytes: []const u8) void {
        self.vtable.feed(self.ctx, bytes);
    }

    /// A zero dimension is ignored.
    pub fn resize(self: Term, cols_: u16, rows_: u16) !void {
        if (cols_ == 0 or rows_ == 0) return;
        try self.vtable.resize(self.ctx, cols_, rows_);
    }

    pub fn cols(self: Term) u16 {
        return self.vtable.size(self.ctx)[0];
    }

    pub fn rows(self: Term) u16 {
        return self.vtable.size(self.ctx)[1];
    }

    /// Captures the current screen. Call once a frame, before reading cells.
    pub fn refresh(self: Term) !void {
        try self.vtable.refresh(self.ctx);
    }

    /// True when the screen changed since `clean`.
    pub fn dirty(self: Term) bool {
        return self.vtable.dirty(self.ctx);
    }

    pub fn clean(self: Term) void {
        self.vtable.clean(self.ctx);
    }

    /// The cell at column `x`, row `y` of the last `refresh`; null outside it.
    pub fn cell(self: Term, x: u16, y: u16) ?Cell {
        return self.vtable.cell(self.ctx, x, y);
    }

    pub fn cursor(self: Term) ?Cursor {
        return self.vtable.cursor(self.ctx);
    }

    pub fn background(self: Term) Rgb {
        return self.vtable.background(self.ctx);
    }

    pub fn foreground(self: Term) Rgb {
        return self.vtable.foreground(self.ctx);
    }

    /// The bytes to write back to the program. The slice is valid until the
    /// next `feed` or `takeReply`; what was handed out is not handed out again.
    pub fn takeReply(self: Term) []const u8 {
        return self.vtable.takeReply(self.ctx);
    }

    /// How many times the bell rang since the last call.
    pub fn takeBell(self: Term) u32 {
        return self.vtable.takeBell(self.ctx);
    }

    pub fn title(self: Term) ?[]const u8 {
        return self.vtable.title(self.ctx);
    }

    pub fn pwd(self: Term) ?[]const u8 {
        return self.vtable.pwd(self.ctx);
    }

    pub fn modes(self: Term) Modes {
        return self.vtable.modes(self.ctx);
    }

    pub fn totalRows(self: Term) u32 {
        return self.vtable.totalRows(self.ctx);
    }

    pub fn rowCodepoints(self: Term, row: u32, out: []u21) u16 {
        return self.vtable.rowCodepoints(self.ctx, row, out);
    }

    pub fn viewTop(self: Term) u32 {
        return self.vtable.viewTop(self.ctx);
    }

    pub fn selectionText(self: Term, gpa: std.mem.Allocator, from: [2]u32, to: [2]u32) !?[]u8 {
        return self.vtable.selectionText(self.ctx, gpa, from, to);
    }

    pub fn scroll(self: Term, lines: i32) void {
        self.vtable.scroll(self.ctx, lines);
    }

    /// The visible screen as plain text, for tests and "copy screen". Caller frees.
    pub fn plainText(self: Term, gpa: std.mem.Allocator) ![]const u8 {
        return self.vtable.plainText(self.ctx, gpa);
    }
};

// A stand-in emulator: every byte fed becomes the next cell of row 0. It exists
// to show the handle needs nothing from libghostty-vt, and to test `Term` itself.
const Fake = struct {
    n: u16 = 0,
    letters: [8]u8 = undefined,
    width: u16 = 8,
    destroyed: *bool,

    const table: VTable = .{
        .destroy = destroy,
        .feed = feed,
        .resize = resize,
        .size = size,
        .refresh = refresh,
        .dirty = dirty,
        .clean = clean,
        .cell = cell,
        .cursor = cursor,
        .background = color,
        .foreground = color,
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

    fn me(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn destroy(ctx: *anyopaque) void {
        me(ctx).destroyed.* = true;
    }
    fn feed(ctx: *anyopaque, bytes: []const u8) void {
        const f = me(ctx);
        for (bytes) |b| {
            if (f.n < f.letters.len) f.letters[f.n] = b;
            f.n +|= 1;
        }
    }
    fn resize(ctx: *anyopaque, cols_: u16, _: u16) anyerror!void {
        me(ctx).width = cols_;
    }
    fn size(ctx: *anyopaque) [2]u16 {
        return .{ me(ctx).width, 1 };
    }
    fn refresh(_: *anyopaque) anyerror!void {}
    fn dirty(ctx: *anyopaque) bool {
        return me(ctx).n != 0;
    }
    fn clean(ctx: *anyopaque) void {
        me(ctx).n = 0;
    }
    fn cell(ctx: *anyopaque, x: u16, y: u16) ?Cell {
        const f = me(ctx);
        if (y != 0 or x >= f.width or x >= f.n) return null;
        return .{ .cp = f.letters[x], .fg = .{ .r = 1, .g = 2, .b = 3 } };
    }
    fn cursor(_: *anyopaque) ?Cursor {
        return null;
    }
    fn color(_: *anyopaque) Rgb {
        return .{ .r = 0, .g = 0, .b = 0 };
    }
    fn takeReply(_: *anyopaque) []const u8 {
        return "";
    }
    fn totalRows(_: *anyopaque) u32 {
        return 0;
    }
    fn rowCodepoints(_: *anyopaque, _: u32, _: []u21) u16 {
        return 0;
    }
    fn viewTop(_: *anyopaque) u32 {
        return 0;
    }
    fn selectionText(_: *anyopaque, _: std.mem.Allocator, _: [2]u32, _: [2]u32) anyerror!?[]u8 {
        return null;
    }
    fn takeBell(_: *anyopaque) u32 {
        return 0;
    }
    fn title(_: *anyopaque) ?[]const u8 {
        return null;
    }
    fn pwd(_: *anyopaque) ?[]const u8 {
        return null;
    }
    fn plainText(_: *anyopaque, gpa: std.mem.Allocator) anyerror![]const u8 {
        return gpa.dupe(u8, "fake");
    }
    fn modes(_: *anyopaque) Modes {
        return .{ .bracketed_paste = true };
    }
    fn scroll(ctx: *anyopaque, lines: i32) void {
        me(ctx).n = @intCast(@max(0, lines));
    }
};

test "the handle forwards to whatever implementation it holds" {
    var destroyed = false;
    var fake: Fake = .{ .destroyed = &destroyed };
    const t: Term = .{ .ctx = &fake, .vtable = &Fake.table };

    t.feed("ab");
    try std.testing.expect(t.dirty());
    try std.testing.expectEqual(@as(u21, 'b'), t.cell(1, 0).?.cp);
    try std.testing.expect(t.cell(2, 0) == null);
    t.clean();
    try std.testing.expect(!t.dirty());

    try t.resize(0, 5); // ignored by the handle, never reaches the implementation
    try std.testing.expectEqual(@as(u16, 8), t.cols());
    try t.resize(4, 5);
    try std.testing.expectEqual(@as(u16, 4), t.cols());

    const text = try t.plainText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("fake", text);

    t.destroy();
    try std.testing.expect(destroyed);
}
