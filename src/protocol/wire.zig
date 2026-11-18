//! `wire`: the codec made for speed, the default between the Desktop and a service on the same machine. It
//! carries the same typed messages as MessagePack and changes only how they are laid out. A picture is
//! columns of fixed-width integers and one text arena, validated in one pass and then read in place; every
//! other message is its type written by `tcodec`, behind a small head.
//!
//! Taken from fake-fugon-wire (`src/uiwire.zig`, `docs/UI_WIRE.md`) and reworked: the sender that diffs is
//! not here (the typed `Sender` diffs, and this writes what it produced), a surface is a `u16` index (not a
//! name in the arena), everything is written into the bounded `msgpack.Writer` every codec shares, and a
//! message that is not a picture has a 32-byte head, not 64.
//!
//! ```
//! head (32 bytes, little-endian)
//!   0  magic u16 "FW"   2  version u8   3  tag u8   4  len u32 (the whole message, a multiple of 16)
//!   8  flags u16        10 code u16 (0)  12 id u32 (0: a push)   16 seq u32   20 base u32
//!   24 rows u16  26 cols u16
//!   28 section_bytes u32 (what follows the head)
//! a message that is not a picture: the head, then the `tcodec` bytes of the Body / Result / Event,
//!   padded with zeros to 16;
//!   `base` is the length of those bytes
//! a picture (tag `frame`): the head, a 32-byte body, then the columns:
//!   body: n_runs u32, n_rows u16, n_classes u16, arena_len u32, count u16, cursor_row u16 (0xFFFF none),
//!         cursor_offset u32, cursor_shape u8, pad u8, surface u16, wake u32 (0xFFFFFFFF none), tick u32
//!   sections, each starting on 16 bytes (a column of 64 or more on 64), in this order, their sizes
//!   known from the counts alone:
//!     row_start (n_rows + 1 u32: where each row's runs start, the last is n_runs)
//!     row_id (patch: n_rows u16, the high bit is `placed`)
//!     col (n_runs u16, 0xFFFF none)   class (n_runs u16)   text_len (n_runs u16)
//!     arena (the runs' text in order, then the class names)   classes (n_classes records of 16 bytes:
//!     name_off u32, name_len u16, flags u16, fg u32, bg u32)
//! ```
//!
//! **Validate, don't parse.** `parseFrame` makes one pass of range checks over the columns (counts against
//! the length, row starts non-decreasing and ending at `n_runs`, the text lengths adding up to the text,
//! every run's text UTF-8, every class record inside the arena); after it a `FrameView` is read without
//! further checks, and `Screen.applyView` draws it into the host's copy without building a typed picture.
//! Reads never cast: a message is read where it landed, aligned or not.
//!
//! **Limits.** A row of a patch is numbered by 15 bits (the 16th is `placed`), so a surface has at most 32767
//! rows; a run's text is at most 65535 bytes; `seq` and `base` are 32 bits (a stream of 4 billion pictures is
//! not one the host holds); `tick` wraps at 2^32. A thing that cannot be said is `error.Unrepresentable`,
//! never cut silently. Same machine, same byte order: a host that is not little-endian refuses the codec
//! (`available`).
const std = @import("std");
const builtin = @import("builtin");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const frame = @import("frame.zig");
const tcodec = @import("tcodec.zig");

/// Whether this build can speak `wire`: it is native-endian little, so a big-endian host refuses it in
/// `hello`.
pub const available = builtin.cpu.arch.endian() == .little;

/// The two-byte magic that starts a wire frame ("WF").
pub const magic: u16 = 0x5746;
/// The wire codec version.
pub const version: u8 = 1;
/// The fixed head length of a non-picture message.
pub const head_len = 32;
/// The fixed head length of a picture message.
pub const frame_head_len = 64;
const unit = 16;
const line = 64;

/// Sentinel: no column placement.
pub const no_col: u16 = 0xFFFF;
/// Sentinel: no cursor row or column.
pub const no_cursor: u16 = 0xFFFF;
/// Sentinel: no wake time.
pub const no_wake: u32 = 0xFFFFFFFF;
const placed_bit: u16 = 0x8000;

/// The first byte of a wire body: frame, request, reply or event.
pub const Tag = enum(u8) {
    frame = 0x10,
    request = 0xE0,
    reply = 0xE1,
    event = 0xE2,
    _,
};

/// Flag bits in a frame head.
pub const flag = struct {
    pub const patch: u16 = 1;
    pub const cursor_changed: u16 = 2;
    pub const wake_changed: u16 = 4;
    pub const tick: u16 = 8;
    const known: u16 = 15;
};

const class_flag = struct {
    const has_fg: u16 = 1;
    const has_bg: u16 = 2;
    const bold: u16 = 4;
    const italic: u16 = 8;
    const known: u16 = 15;
};

/// Why a message could not be written.
pub const WriteError = mp.WriteError || error{
    /// A thing the layout cannot say (a row past 32767, a run longer than 65535 bytes, a `seq` past 32 bits):
    /// refused, not cut.
    Unrepresentable,
};

/// Why a message could not be read.
pub const ReadError = tcodec.Error || error{
    /// Not a message of this codec: the head, the counts or a column is not what the layout says.
    BadMessage,
    /// A tag this version does not have.
    UnknownTag,
};

// ---- little helpers: no casts, so nothing needs to be aligned ---------------------------------------------

fn rd16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
fn wr16(b: []u8, o: usize, v: u16) void {
    std.mem.writeInt(u16, b[o..][0..2], v, .little);
}
fn wr32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .little);
}

fn alignUp(n: usize) usize {
    return (n + unit - 1) & ~@as(usize, unit - 1);
}

// ---- the head ---------------------------------------------------------------------------------------------

const Head = struct {
    tag: u8,
    len: u32,
    flags: u16 = 0,
    id: u32 = 0,
    seq: u32 = 0,
    base: u32 = 0,
    section_bytes: u32,

    fn put(self: Head, b: []u8) void {
        wr16(b, 0, magic);
        b[2] = version;
        b[3] = self.tag;
        wr32(b, 4, self.len);
        wr16(b, 8, self.flags);
        wr16(b, 10, 0); // code: errors travel as typed replies
        wr32(b, 12, self.id);
        wr32(b, 16, self.seq);
        wr32(b, 20, self.base);
        wr16(b, 24, 0); // rows, cols: the size of the grid is in the typed `view` request
        wr16(b, 26, 0);
        wr32(b, 28, self.section_bytes);
    }

    /// The head of `b`, which is the whole message: the magic, the version, the length (which is `b.len`, a
    /// multiple of 16), the section bytes (which are what follows the head) and the fields that are always
    /// zero.
    fn get(b: []const u8) ReadError!Head {
        if (b.len < head_len or b.len % unit != 0) return error.BadMessage;
        if (rd16(b, 0) != magic or b[2] != version) return error.BadMessage;
        const h: Head = .{
            .tag = b[3],
            .len = rd32(b, 4),
            .flags = rd16(b, 8),
            .id = rd32(b, 12),
            .seq = rd32(b, 16),
            .base = rd32(b, 20),
            .section_bytes = rd32(b, 28),
        };
        if (h.len != b.len) return error.BadMessage;
        if (rd16(b, 10) != 0 or rd16(b, 24) != 0 or rd16(b, 26) != 0) return error.BadMessage;
        return h;
    }
};

// ---- writing ----------------------------------------------------------------------------------------------

/// Appends `m`, in this codec's form, to `w`. On an error `w` is left as it was.
pub fn write(w: *mp.Writer, m: message.Message) WriteError!void {
    const start = w.bytes().len;
    errdefer w.shrink(start);
    switch (m) {
        .request => |r| try writeTyped(w, .request, r.id, message.Body, r.body),
        .reply => |r| switch (r.result) {
            .ok => |ok| switch (ok) {
                .picture => |p| try writeFrame(w, r.id, p),
                else => try writeTyped(w, .reply, r.id, message.Result, r.result),
            },
            .err => try writeTyped(w, .reply, r.id, message.Result, r.result),
        },
        .event => |e| switch (e) {
            .frame => |p| try writeFrame(w, 0, p),
            else => try writeTyped(w, .event, 0, message.Event, e),
        },
    }
}

fn writeTyped(w: *mp.Writer, tag: Tag, id: u32, comptime T: type, v: T) WriteError!void {
    const start = w.bytes().len;
    _ = try w.extend(head_len);
    try tcodec.encode(T, w, v);
    const payload = w.bytes().len - start - head_len;
    const padded = alignUp(payload);
    _ = try w.extend(padded - payload);
    // the lengths are u32 on the wire: a message past 4 GiB is far past the writer's limit, but the cast is
    // checked all the same
    const len = std.math.cast(u32, head_len + padded) orelse return error.Unrepresentable;
    const head: Head = .{
        .tag = @backingInt(tag),
        .len = len,
        .id = id,
        .base = @intCast(payload),
        .section_bytes = @intCast(padded),
    };
    head.put(w.tail(start)[0..head_len]);
}

/// Where each section of a picture starts, from the counts alone.
pub const Layout = struct {
    row_start: usize,
    row_id: usize,
    col: usize,
    class: usize,
    text_len: usize,
    arena: usize,
    classes: usize,
    total: usize,

    pub fn of(patch: bool, n_runs: usize, n_rows: usize, n_classes: usize, arena_len: usize) Layout {
        var at: usize = frame_head_len;
        const row_start = column(&at, 4 * (n_rows + 1));
        const row_id = column(&at, if (patch) 2 * n_rows else 0);
        const col = column(&at, 2 * n_runs);
        const class = column(&at, 2 * n_runs);
        const text_len = column(&at, 2 * n_runs);
        const arena = place(&at, arena_len, unit);
        const classes = place(&at, 16 * n_classes, unit);
        return .{
            .row_start = row_start,
            .row_id = row_id,
            .col = col,
            .class = class,
            .text_len = text_len,
            .arena = arena,
            .classes = classes,
            .total = alignUp(at),
        };
    }

    /// A column of a cache line or more starts on one (a vector load never straddles two); a smaller one only
    /// on `unit`.
    fn column(at: *usize, bytes: usize) usize {
        return place(at, bytes, if (bytes >= line) line else unit);
    }

    fn place(at: *usize, bytes: usize, al: usize) usize {
        const o = (at.* + al - 1) & ~(al - 1);
        at.* = o + bytes;
        return o;
    }
};

fn writeFrame(w: *mp.Writer, id: u32, sp: message.SurfacePicture) WriteError!void {
    const patch = sp.picture == .patch;
    const rows_n: usize = switch (sp.picture) {
        .whole => |x| x.lines.len,
        .patch => |x| x.rows.len,
    };
    const defs: []const frame.ClassDef = switch (sp.picture) {
        .whole => |x| x.classes,
        .patch => |x| x.new_classes,
    };
    if (rows_n > 0xFFFF or defs.len > 0xFFFF) return error.Unrepresentable;

    var n_runs: usize = 0;
    var text: usize = 0;
    for (0..rows_n) |i| {
        const runs = switch (sp.picture) {
            .whole => |x| x.lines[i],
            .patch => |x| x.rows[i].runs,
        };
        if (patch and sp.picture.patch.rows[i].row >= placed_bit) return error.Unrepresentable;
        n_runs += runs.len;
        for (runs) |r| {
            if (r.text.len > 0xFFFF) return error.Unrepresentable;
            text += r.text.len;
        }
    }
    if (n_runs > std.math.maxInt(u32)) return error.Unrepresentable;
    var names: usize = 0;
    for (defs) |d| {
        if (d.name.len > 0xFFFF) return error.Unrepresentable;
        names += d.name.len;
    }
    const arena_len = text + names;
    const layout = Layout.of(patch, n_runs, rows_n, defs.len, arena_len);
    const total = std.math.cast(u32, layout.total) orelse return error.Unrepresentable;

    const seq, const base = switch (sp.picture) {
        .whole => |x| .{ std.math.cast(u32, x.seq) orelse return error.Unrepresentable, @as(u32, 0) },
        .patch => |x| .{
            std.math.cast(u32, x.seq) orelse return error.Unrepresentable,
            std.math.cast(u32, x.base) orelse return error.Unrepresentable,
        },
    };

    var flags: u16 = if (patch) flag.patch else 0;
    var cursor: ?frame.Cursor = null;
    var wake: ?u32 = null;
    var tick: ?u64 = null;
    var count: usize = 0;
    switch (sp.picture) {
        .whole => |x| {
            cursor = x.cursor;
            wake = x.wake;
            tick = x.tick;
            count = x.lines.len;
        },
        .patch => |x| {
            count = x.count;
            switch (x.cursor) {
                .same => {},
                .set => |c| {
                    flags |= flag.cursor_changed;
                    cursor = c;
                },
            }
            switch (x.wake) {
                .same => {},
                .set => |v| {
                    flags |= flag.wake_changed;
                    wake = v;
                },
            }
            tick = x.tick;
        },
    }
    if (tick != null) flags |= flag.tick;
    if (cursor) |c| if (c.row == no_cursor) return error.Unrepresentable;
    if (wake) |v| if (v == no_wake) return error.Unrepresentable;
    if (count > 0xFFFF) return error.Unrepresentable;

    const start = w.bytes().len;
    _ = try w.extend(layout.total);
    const b = w.tail(start);
    const head: Head = .{
        .tag = @backingInt(Tag.frame),
        .len = total,
        .flags = flags,
        .id = id,
        .seq = seq,
        .base = base,
        .section_bytes = total - frame_head_len + (frame_head_len - head_len),
    };
    head.put(b[0..head_len]);
    // the body
    wr32(b, 32, @intCast(n_runs));
    wr16(b, 36, @intCast(rows_n));
    wr16(b, 38, @intCast(defs.len));
    wr32(b, 40, @intCast(arena_len));
    wr16(b, 44, @intCast(count));
    wr16(b, 46, if (cursor) |c| c.row else no_cursor);
    wr32(b, 48, if (cursor) |c| c.offset else 0);
    b[52] = if (cursor) |c| @backingInt(c.shape) else 0;
    b[53] = 0;
    wr16(b, 54, sp.surface);
    wr32(b, 56, wake orelse no_wake);
    wr32(b, 60, if (tick) |t| @truncate(t) else 0);

    // the columns
    var run: usize = 0;
    var at: usize = layout.arena;
    for (0..rows_n) |i| {
        const runs = switch (sp.picture) {
            .whole => |x| x.lines[i],
            .patch => |x| x.rows[i].runs,
        };
        wr32(b, layout.row_start + 4 * i, @intCast(run));
        if (patch) {
            const rp = sp.picture.patch.rows[i];
            wr16(b, layout.row_id + 2 * i, rp.row | if (rp.placed) placed_bit else 0);
        }
        for (runs) |r| {
            wr16(b, layout.col + 2 * run, r.col orelse no_col);
            wr16(b, layout.class + 2 * run, r.class);
            wr16(b, layout.text_len + 2 * run, @intCast(r.text.len));
            @memcpy(b[at..][0..r.text.len], r.text);
            at += r.text.len;
            run += 1;
        }
    }
    wr32(b, layout.row_start + 4 * rows_n, @intCast(run));
    // the class names follow the text, and their records say where
    var name_off: usize = text;
    for (defs, 0..) |d, k| {
        @memcpy(b[at..][0..d.name.len], d.name);
        at += d.name.len;
        const rec = layout.classes + 16 * k;
        wr32(b, rec, @intCast(name_off));
        wr16(b, rec + 4, @intCast(d.name.len));
        var cf: u16 = 0;
        var fg: u32 = 0;
        var bg: u32 = 0;
        if (d.look) |l| {
            if (l.fg) |c| {
                cf |= class_flag.has_fg;
                fg = c;
            }
            if (l.bg) |c| {
                cf |= class_flag.has_bg;
                bg = c;
            }
            if (l.bold) cf |= class_flag.bold;
            if (l.italic) cf |= class_flag.italic;
        }
        wr16(b, rec + 6, cf);
        wr32(b, rec + 8, fg);
        wr32(b, rec + 12, bg);
        name_off += d.name.len;
    }
}

// ---- reading a picture in place ---------------------------------------------------------------------------

/// A picture that has been validated and is read where it landed. Valid while the bytes are.
pub const FrameView = struct {
    bytes: []const u8,
    id: u32,
    flags: u16,
    seq: u32,
    base: u32,
    n_runs: usize,
    n_rows: usize,
    n_classes: usize,
    arena_len: usize,
    count: usize,
    cursor_row: u16,
    cursor_offset: u32,
    cursor_shape: frame.Shape,
    surface: message.SurfaceId,
    wake: u32,
    tick: u32,
    layout: Layout,
    /// Bytes of run text in the arena (the class names follow).
    text_bytes: usize,

    pub fn isPatch(self: FrameView) bool {
        return self.flags & flag.patch != 0;
    }

    /// Where row `i`'s runs start in the run columns (`n_rows + 1` of these; the last is `n_runs`).
    pub fn rowStart(self: FrameView, i: usize) usize {
        return rd32(self.bytes, self.layout.row_start + 4 * i);
    }

    /// A patch's row number for its `i`th row.
    pub fn rowId(self: FrameView, i: usize) u16 {
        return rd16(self.bytes, self.layout.row_id + 2 * i) & ~placed_bit;
    }

    /// Whether a patch's `i`th row is made of placed runs that replace the ones at their columns.
    pub fn rowPlaced(self: FrameView, i: usize) bool {
        return rd16(self.bytes, self.layout.row_id + 2 * i) & placed_bit != 0;
    }

    pub fn runCol(self: FrameView, j: usize) ?u16 {
        const c = rd16(self.bytes, self.layout.col + 2 * j);
        return if (c == no_col) null else c;
    }

    pub fn runClass(self: FrameView, j: usize) frame.Class {
        return rd16(self.bytes, self.layout.class + 2 * j);
    }

    pub fn runLen(self: FrameView, j: usize) usize {
        return rd16(self.bytes, self.layout.text_len + 2 * j);
    }

    /// The text of the runs, joined, in run order: a run's text is the next `runLen` bytes after the runs
    /// before it.
    pub fn text(self: FrameView) []const u8 {
        return self.bytes[self.layout.arena..][0..self.text_bytes];
    }

    pub fn className(self: FrameView, k: usize) []const u8 {
        const rec = self.layout.classes + 16 * k;
        return self.bytes[self.layout.arena + rd32(self.bytes, rec) ..][0..rd16(self.bytes, rec + 4)];
    }

    /// The look class `k` brings, if it brings one.
    pub fn classLook(self: FrameView, k: usize) ?frame.ClassDef.Look {
        const rec = self.layout.classes + 16 * k;
        const f = rd16(self.bytes, rec + 6);
        if (f == 0) return null;
        return .{
            // `parseFrame` checked that these fit 24 bits
            .fg = if (f & class_flag.has_fg != 0) @intCast(rd32(self.bytes, rec + 8)) else null,
            .bg = if (f & class_flag.has_bg != 0) @intCast(rd32(self.bytes, rec + 12)) else null,
            .bold = f & class_flag.bold != 0,
            .italic = f & class_flag.italic != 0,
        };
    }

    pub fn cursor(self: FrameView) ?frame.Cursor {
        if (self.cursor_row == no_cursor) return null;
        return .{ .row = self.cursor_row, .offset = self.cursor_offset, .shape = self.cursor_shape };
    }

    pub fn wakeMs(self: FrameView) ?u32 {
        return if (self.wake == no_wake) null else self.wake;
    }

    pub fn tickValue(self: FrameView) ?u64 {
        return if (self.flags & flag.tick != 0) self.tick else null;
    }

    /// The picture as a typed one: rows and runs are made in `alloc`, text and class names borrow the bytes.
    pub fn toPicture(self: FrameView, alloc: std.mem.Allocator) std.mem.Allocator.Error!frame.Picture {
        const runs = try alloc.alloc(frame.Run, self.n_runs);
        var at: usize = 0;
        for (runs, 0..) |*r, j| {
            const n = self.runLen(j);
            r.* = .{ .text = self.text()[at..][0..n], .class = self.runClass(j), .col = self.runCol(j) };
            at += n;
        }
        const defs = try alloc.alloc(frame.ClassDef, self.n_classes);
        for (defs, 0..) |*d, k| d.* = .{ .name = self.className(k), .look = self.classLook(k) };
        if (!self.isPatch()) {
            const lines = try alloc.alloc(frame.Row, self.n_rows);
            for (lines, 0..) |*row, i| row.* = runs[self.rowStart(i)..self.rowStart(i + 1)];
            return .{ .whole = .{
                .seq = self.seq,
                .classes = defs,
                .lines = lines,
                .cursor = self.cursor(),
                .wake = self.wakeMs(),
                .tick = self.tickValue(),
            } };
        }
        const rows = try alloc.alloc(frame.RowPatch, self.n_rows);
        for (rows, 0..) |*row, i| row.* = .{
            .row = self.rowId(i),
            .runs = runs[self.rowStart(i)..self.rowStart(i + 1)],
            .placed = self.rowPlaced(i),
        };
        return .{ .patch = .{
            .seq = self.seq,
            .base = self.base,
            .count = @intCast(self.count),
            .rows = rows,
            .new_classes = defs,
            .cursor = if (self.flags & flag.cursor_changed != 0) .{ .set = self.cursor() } else .same,
            .wake = if (self.flags & flag.wake_changed != 0) .{ .set = self.wakeMs() } else .same,
            .tick = self.tickValue(),
        } };
    }
};

/// Whether `body` (a frame's body) is a picture, which a host may apply in place with `parseFrame` and
/// `Screen.applyView`.
pub fn isFrame(body: []const u8) bool {
    return body.len >= head_len and rd16(body, 0) == magic and body[3] == @backingInt(Tag.frame);
}

/// Validates a picture and returns it to be read in place. Nothing in the result is checked again.
pub fn parseFrame(b: []const u8) ReadError!FrameView {
    const h = try Head.get(b);
    if (h.tag != @backingInt(Tag.frame) or b.len < frame_head_len) return error.BadMessage;
    if (h.section_bytes != b.len - head_len) return error.BadMessage;
    if (h.flags & ~flag.known != 0) return error.BadMessage;
    if (b[53] != 0) return error.BadMessage;

    const n_runs: usize = rd32(b, 32);
    const n_rows: usize = rd16(b, 36);
    const n_classes: usize = rd16(b, 38);
    const arena_len: usize = rd32(b, 40);
    const count: usize = rd16(b, 44);
    const patch = h.flags & flag.patch != 0;
    // the counts say how long the message is; refuse one whose claims do not add up to it before anything is
    // read at an offset
    if (n_runs > b.len / 6 or arena_len > b.len or n_classes > b.len / 16) return error.BadMessage;
    const layout = Layout.of(patch, n_runs, n_rows, n_classes, arena_len);
    if (layout.total != b.len) return error.BadMessage;
    const shape = std.enums.fromInt(frame.Shape, b[52]) orelse return error.BadMessage;
    if (!patch and
        (h.flags & (flag.cursor_changed | flag.wake_changed) != 0 or h.base != 0)) return error.BadMessage;
    if (h.flags & flag.tick == 0 and rd32(b, 60) != 0) return error.BadMessage;

    var v: FrameView = .{
        .bytes = b,
        .id = h.id,
        .flags = h.flags,
        .seq = h.seq,
        .base = h.base,
        .n_runs = n_runs,
        .n_rows = n_rows,
        .n_classes = n_classes,
        .arena_len = arena_len,
        .count = count,
        .cursor_row = rd16(b, 46),
        .cursor_offset = rd32(b, 48),
        .cursor_shape = shape,
        .surface = rd16(b, 54),
        .wake = rd32(b, 56),
        .tick = rd32(b, 60),
        .layout = layout,
        .text_bytes = 0,
    };

    // rows: the starts begin at 0, never go back, and end at the number of runs
    var prev: usize = 0;
    for (0..n_rows + 1) |i| {
        const s = v.rowStart(i);
        if (s < prev or s > n_runs) return error.BadMessage;
        prev = s;
    }
    if (v.rowStart(0) != 0 or prev != n_runs) return error.BadMessage;
    if (patch) for (0..n_rows) |i| {
        if (v.rowId(i) == 0xFFFF or false) return error.BadMessage;
    };
    // the text: the lengths add up to what the arena holds before the names, and every run is UTF-8 by itself
    var text_total: usize = 0;
    for (0..n_runs) |j| text_total += v.runLen(j);
    if (text_total > arena_len) return error.BadMessage;
    v.text_bytes = text_total;
    // the text is UTF-8 as a whole, and no run starts inside a character (a continuation byte): then each run
    // is UTF-8 by itself. One validation of the arena is much cheaper than one per run.
    if (!std.unicode.utf8ValidateSlice(v.text())) return error.BadMessage;
    var at: usize = 0;
    for (0..n_runs) |j| {
        const n = v.runLen(j);
        if (n > 0 and v.text()[at] & 0xC0 == 0x80) return error.BadMessage;
        at += n;
    }
    // the class names follow the text in the order of the records, with nothing between and nothing after
    var name_at: usize = text_total;
    for (0..n_classes) |k| {
        const rec = layout.classes + 16 * k;
        const off: usize = rd32(b, rec);
        const len: usize = rd16(b, rec + 4);
        if (off != name_at or len > arena_len - off) return error.BadMessage;
        const cf = rd16(b, rec + 6);
        if (cf & ~class_flag.known != 0) return error.BadMessage;
        // a colour is 24 bits and is zero when the class does not bring one: `classLook` narrows it without a
        // check
        const fg = rd32(b, rec + 8);
        const bg = rd32(b, rec + 12);
        if (fg > 0xFFFFFF or
            bg > 0xFFFFFF or
            (cf & class_flag.has_fg == 0 and fg != 0) or
            (cf & class_flag.has_bg == 0 and bg != 0)) return error.BadMessage;
        if (!std.unicode.utf8ValidateSlice(b[layout.arena + off ..][0..len])) return error.BadMessage;
        name_at += len;
    }
    if (name_at != arena_len) return error.BadMessage;
    return v;
}

// ---- reading any message ----------------------------------------------------------------------------------

/// The id of the request or reply in `body`, if the head is readable: what an error answer to a message that
/// did not read needs.
pub fn peekId(body: []const u8) ?message.Id {
    if (body.len < head_len or rd16(body, 0) != magic) return null;
    return switch (body[3]) {
        @backingInt(Tag.request) => rd32(body, 12),
        else => null,
    };
}

/// One message from a frame's body. Strings and class names borrow `body`; the arrays are made in `alloc` (a
/// bump allocator, reset per message, which bounds what a message may ask for).
pub fn read(body: []const u8, alloc: std.mem.Allocator) ReadError!message.Message {
    const h = try Head.get(body);
    switch (@as(Tag, @fromBackingInt(@intCast(h.tag)))) {
        .frame => {
            const v = try parseFrame(body);
            const pic = try v.toPicture(alloc);
            const sp: message.SurfacePicture = .{ .surface = v.surface, .picture = pic };
            if (v.id != 0) return .{ .reply = .{ .id = v.id, .result = .{ .ok = .{ .picture = sp } } } };
            return .{ .event = .{ .frame = sp } };
        },
        .request, .reply, .event => |tag| {
            if (h.section_bytes != body.len - head_len or
                h.base > h.section_bytes or
                alignUp(h.base) != h.section_bytes) return error.BadMessage;
            if (h.flags != 0 or h.seq != 0) return error.BadMessage;
            const payload = body[head_len..][0..h.base];
            for (body[head_len + h.base ..]) |z| if (z != 0) return error.BadMessage; // the padding is zeros
            switch (tag) {
                .request => return .{ .request = .{
                    .id = h.id,
                    .body = try tcodec.decode(message.Body, payload, alloc),
                } },
                .reply => {
                    const result = try tcodec.decode(message.Result, payload, alloc);
                    // a picture has one form: the columns. The typed form of one is not accepted from a peer.
                    if (result == .ok and result.ok == .picture) return error.BadMessage;
                    return .{ .reply = .{ .id = h.id, .result = result } };
                },
                .event => {
                    if (h.id != 0) return error.BadMessage;
                    const ev = try tcodec.decode(message.Event, payload, alloc);
                    if (ev == .frame) return error.BadMessage;
                    return .{ .event = ev };
                },
                else => unreachable, // the arm above lists exactly these three
            }
        },
        _ => return error.UnknownTag,
    }
}

// ---- tests ------------------------------------------------------------------------------------------------

const testing = std.testing;

fn encodeOne(w: *mp.Writer, m: message.Message) ![]const u8 {
    w.clear();
    try write(w, m);
    return w.bytes();
}

fn sampleWhole() frame.Picture {
    const S = struct {
        const runs0 = [_]frame.Run{
            .{ .text = "const", .class = 1 },
            .{ .text = " x = " },
            .{ .text = "42", .class = 2, .col = 9 },
        };
        const runs1 = [_]frame.Run{};
        const runs2 = [_]frame.Run{.{ .text = "héllo", .class = 1 }};
        const lines = [_]frame.Row{ &runs0, &runs1, &runs2 };
        const classes = [_]frame.ClassDef{
            .{ .name = "keyword" },
            .{ .name = "number", .look = .{ .fg = 0x112233, .bold = true } },
        };
    };
    return .{ .whole = .{
        .seq = 7,
        .classes = &S.classes,
        .lines = &S.lines,
        .cursor = .{ .row = 2, .offset = 3, .shape = .block },
        .wake = 140,
        .tick = 9,
    } };
}

fn picturesEqual(a: frame.Picture, b: frame.Picture) !void {
    switch (a) {
        .whole => |x| {
            const y = b.whole;
            try testing.expectEqual(x.seq, y.seq);
            try testing.expectEqual(x.cursor, y.cursor);
            try testing.expectEqual(x.wake, y.wake);
            try testing.expectEqual(x.tick, y.tick);
            try testing.expectEqual(x.classes.len, y.classes.len);
            for (x.classes, y.classes) |c, d| {
                try testing.expectEqualStrings(c.name, d.name);
                try testing.expectEqualDeep(c.look, d.look);
            }
            try testing.expectEqual(x.lines.len, y.lines.len);
            for (x.lines, y.lines) |r, s| try runsEqual(r, s);
        },
        .patch => |x| {
            const y = b.patch;
            try testing.expectEqual(x.seq, y.seq);
            try testing.expectEqual(x.base, y.base);
            try testing.expectEqual(x.count, y.count);
            try testing.expectEqualDeep(x.cursor, y.cursor);
            try testing.expectEqualDeep(x.wake, y.wake);
            try testing.expectEqual(x.tick, y.tick);
            try testing.expectEqual(x.rows.len, y.rows.len);
            for (x.rows, y.rows) |r, s| {
                try testing.expectEqual(r.row, s.row);
                try testing.expectEqual(r.placed, s.placed);
                try runsEqual(r.runs, s.runs);
            }
            try testing.expectEqual(x.new_classes.len, y.new_classes.len);
        },
    }
}

fn runsEqual(a: frame.Row, b: frame.Row) !void {
    try testing.expectEqual(a.len, b.len);
    for (a, b) |r, s| {
        try testing.expectEqualStrings(r.text, s.text);
        try testing.expectEqual(r.class, s.class);
        try testing.expectEqual(r.col, s.col);
    }
}

test "a whole picture is columns, validated, and comes back as the picture it was" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const sp: message.SurfacePicture = .{ .surface = 3, .picture = sampleWhole() };
    const bytes = try encodeOne(&w, .{ .reply = .{ .id = 5, .result = .{ .ok = .{ .picture = sp } } } });
    try testing.expectEqual(@as(usize, 0), bytes.len % 16);
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const got = try read(bytes, fba.allocator());
    try testing.expectEqual(@as(u32, 5), got.reply.id);
    try testing.expectEqual(@as(message.SurfaceId, 3), got.reply.result.ok.picture.surface);
    try picturesEqual(sp.picture, got.reply.result.ok.picture.picture);
    // the same picture as a push is an event with no id
    const pushed = try encodeOne(&w, .{ .event = .{ .frame = sp } });
    fba.reset();
    const ev = try read(pushed, fba.allocator());
    try picturesEqual(sp.picture, ev.event.frame.picture);
    // and in place, without making a typed one
    const view = try parseFrame(pushed);
    try testing.expectEqual(@as(usize, 4), view.n_runs);
    try testing.expectEqualStrings("keyword", view.className(0));
    try testing.expectEqual(@as(?frame.ClassDef.Look, .{ .fg = 0x112233, .bold = true }), view.classLook(1));
    try testing.expectEqual(@as(?u16, 9), view.runCol(2));
}

test "a patch with changed rows, a placed row, new classes and a cleared cursor goes through" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const r1 = [_]frame.Run{.{ .text = "x", .class = 3, .col = 4 }};
    const r2 = [_]frame.Run{ .{ .text = "ab" }, .{ .text = "cd", .class = 1 } };
    const rows = [_]frame.RowPatch{
        .{ .row = 1, .runs = &r1, .placed = true },
        .{ .row = 30000, .runs = &r2 },
    };
    const defs = [_]frame.ClassDef{
        .{ .name = "ghost", .look = .{ .fg = 0xff0000, .bg = 0x000011, .italic = true } },
    };
    const pic: frame.Picture = .{ .patch = .{
        .seq = 8,
        .base = 7,
        .count = 24,
        .rows = &rows,
        .new_classes = &defs,
        .cursor = .{ .set = null },
        .wake = .{ .set = 25 },
        .tick = 100,
    } };
    const bytes = try encodeOne(&w, .{ .event = .{ .frame = .{ .surface = 1, .picture = pic } } });
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const got = try read(bytes, fba.allocator());
    try picturesEqual(pic, got.event.frame.picture);
    try testing.expect(got.event.frame.picture.patch.cursor == .set);
    try testing.expect(got.event.frame.picture.patch.cursor.set == null);
    // a patch that changes nothing says so with `same`
    const quiet: frame.Picture = .{ .patch = .{ .seq = 9, .base = 8, .count = 24 } };
    fba.reset();
    const q = try read(try encodeOne(&w, .{ .event = .{ .frame = .{ .picture = quiet } } }), fba.allocator());
    try testing.expect(q.event.frame.picture.patch.cursor == .same and
        q.event.frame.picture.patch.wake == .same);
}

test "messages that are not pictures go through tcodec behind a 32-byte head, padded to 16" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const msgs = [_]message.Message{
        .{ .request = .{ .id = 1, .body = .{ .hello = .{ .client = "desktop" } } } },
        .{ .request = .{ .id = 2, .body = .open } },
        .{ .request = .{ .id = 3, .body = .{ .view = .{
            .surface = 1,
            .look = .{ .rows = 24, .cols = 80, .have = 4 },
            .input = .{ .key = .{ .key = .left, .mods = .{ .ctrl = true } } },
        } } } },
        .{ .reply = .{ .id = 2, .result = .{ .ok = .{ .opened = 12 } } } },
        .{ .reply = .{ .id = 4, .result = .{ .err = .{ .code = .stale, .text = "no such frame" } } } },
        .{ .event = .{ .open = .{ .path = "/a/b.zig", .with = true } } },
        .{ .event = .{ .title = .{ .surface = 2, .title = "Board · 1 doing" } } },
    };
    for (msgs) |m| {
        const bytes = try encodeOne(&w, m);
        try testing.expectEqual(@as(usize, 0), bytes.len % 16);
        try testing.expect(bytes.len < 160); // a small message is a small message
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const got = try read(bytes, fba.allocator());
        var wa: std.Io.Writer.Allocating = .init(testing.allocator);
        defer wa.deinit();
        var wb: std.Io.Writer.Allocating = .init(testing.allocator);
        defer wb.deinit();
        try tcodec.format(message.Message, &wa.writer, m);
        try tcodec.format(message.Message, &wb.writer, got);
        try testing.expectEqualStrings(wa.written(), wb.written());
    }
}

test "the layout is the one written down" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const bytes = try encodeOne(&w, .{ .request = .{ .id = 9, .body = .open } });
    // head: "FW", version 1, tag 0xE0, len 48, flags 0, code 0, id 9, seq 0, base 2 (the payload), rows 0,
    // cols 0, section_bytes 16
    try testing.expectEqualSlices(
        u8,
        &.{
            'F', 'W', 1, 0xE0, 48, 0, 0, 0, 0, 0, 0, 0, 9, 0,
            0,   0,   0, 0,    0,  0, 2, 0, 0, 0, 0, 0, 0, 0,
            16,  0,   0, 0,
        },
        bytes[0..32],
    );
    // the payload: the tag of `open` in the Body union (2 bytes), then zeros
    try testing.expectEqual(@as(usize, 48), bytes.len);
    try testing.expect(bytes[32] == 1 and bytes[33] == 0); // `open` is the second variant of Body
    for (bytes[34..]) |z| try testing.expectEqual(@as(u8, 0), z);
    // a picture: columns in the order the layout names, sizes from the counts alone
    const l = Layout.of(false, 4, 3, 2, 20);
    try testing.expectEqual(@as(usize, 64), l.row_start);
    try testing.expectEqual(@as(usize, 0), l.total % 16);
    try testing.expect(l.col >= l.row_start + 16 and
        l.class >= l.col + 8 and
        l.arena >= l.text_len + 8 and
        l.classes >= l.arena + 20);
}

test "a message is refused when any part of its head or its claims is wrong" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const good = try testing.allocator.dupe(u8, try encodeOne(&w, .{
        .event = .{ .frame = .{ .picture = sampleWhole() } },
    }));
    defer testing.allocator.free(good);
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    _ = try read(good, fba.allocator());
    const Edit = struct { at: usize, val: u8 };
    const edits = [_]Edit{
        .{ .at = 0, .val = 0xFF }, // magic
        .{ .at = 2, .val = 9 }, // version
        .{ .at = 3, .val = 0x77 }, // tag
        .{ .at = 4, .val = 0x10 }, // len
        .{ .at = 8, .val = 0x80 }, // an unknown flag
        .{ .at = 10, .val = 1 }, // code
        .{ .at = 24, .val = 1 }, // rows
        .{ .at = 28, .val = 3 }, // section_bytes
        .{ .at = 32, .val = 0xFF }, // n_runs
        .{ .at = 36, .val = 0xFF }, // n_rows
        .{ .at = 40, .val = 0x01 }, // arena_len
        .{ .at = 52, .val = 9 }, // cursor shape
        .{ .at = 53, .val = 1 }, // the pad byte
    };
    for (edits) |e| {
        const bad = try testing.allocator.dupe(u8, good);
        defer testing.allocator.free(bad);
        bad[e.at] ^= e.val;
        fba.reset();
        if (read(bad, fba.allocator())) |_| {
            std.debug.print("an edit at byte {d} was accepted\n", .{e.at});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    // the length is the message's own: a shorter or longer slice is not it
    fba.reset();
    try testing.expectError(error.BadMessage, read(good[0 .. good.len - 16], fba.allocator()));
    try testing.expectError(error.BadMessage, read(good[0..20], fba.allocator()));
    try testing.expectError(error.BadMessage, read(&.{}, fba.allocator()));
}

test "a lying column is refused: row starts going back, text that does not add up, bad UTF-8" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const good = try testing.allocator.dupe(u8, try encodeOne(&w, .{
        .event = .{ .frame = .{ .picture = sampleWhole() } },
    }));
    defer testing.allocator.free(good);
    const view = try parseFrame(good);
    const l = view.layout;
    var buf: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const cases = [_]struct { at: usize, val: u8, what: []const u8 }{
        .{ .at = l.row_start + 4, .val = 9, .what = "a row start past the runs" },
        .{ .at = l.row_start, .val = 1, .what = "the first row not starting at 0" },
        .{ .at = l.text_len, .val = 0xFF, .what = "a run longer than the arena" },
        .{ .at = l.arena + 0, .val = 0xFF, .what = "text that is not UTF-8" },
        .{ .at = l.classes, .val = 5, .what = "a class name that does not follow the text" },
        .{ .at = l.classes + 4, .val = 0xFF, .what = "a class name longer than the arena" },
        .{ .at = l.classes + 6, .val = 0x80, .what = "a class flag that is not one" },
        .{ .at = l.classes + 16 + 4, .val = 0x03, .what = "class names that do not fill the arena's end" },
        .{ .at = l.classes + 11, .val = 0x01, .what = "a colour wider than 24 bits" },
        .{ .at = l.classes + 12, .val = 0x01, .what = "a colour on a class that has none" },
    };
    for (cases) |c| {
        const bad = try testing.allocator.dupe(u8, good);
        defer testing.allocator.free(bad);
        bad[c.at] ^= c.val;
        fba.reset();
        if (read(bad, fba.allocator())) |_| {
            std.debug.print("accepted: {s}\n", .{c.what});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "the padding after a typed payload must be zeros" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const good = try testing.allocator.dupe(u8, try encodeOne(&w, .{
        .request = .{ .id = 1, .body = .open },
    }));
    defer testing.allocator.free(good);
    var buf: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    _ = try read(good, fba.allocator());
    good[good.len - 1] = 1;
    try testing.expectError(error.BadMessage, read(good, fba.allocator()));
}

test "a run may not start inside a character, even when the arena as a whole is UTF-8" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const runs = [_]frame.Run{ .{ .text = "a" }, .{ .text = "é" } }; // 'a', then the two bytes C3 A9
    const lines = [_]frame.Row{&runs};
    const good = try testing.allocator.dupe(u8, try encodeOne(&w, .{
        .event = .{ .frame = .{ .picture = .{ .whole = .{ .seq = 1, .lines = &lines } } } },
    }));
    defer testing.allocator.free(good);
    const l = (try parseFrame(good)).layout;
    wr16(good, l.text_len, 2); // the first run now takes 'a' and C3 ...
    wr16(good, l.text_len + 2, 1); // ... and the second starts at A9, a continuation byte
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    try testing.expectError(error.BadMessage, read(good, fba.allocator()));
}

test "what the layout cannot say is refused, never cut" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const long = try testing.allocator.alloc(u8, 70000);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    const runs = [_]frame.Run{.{ .text = long }};
    const lines = [_]frame.Row{&runs};
    try testing.expectError(error.Unrepresentable, write(&w, .{
        .event = .{ .frame = .{ .picture = .{ .whole = .{ .seq = 1, .lines = &lines } } } },
    }));
    try testing.expectEqual(@as(usize, 0), w.bytes().len); // nothing of it stayed
    const short = [_]frame.Run{.{ .text = "x" }};
    const one = [_]frame.RowPatch{.{ .row = 0x8000, .runs = &short }};
    try testing.expectError(error.Unrepresentable, write(&w, .{
        .event = .{ .frame = .{ .picture = .{ .patch = .{
            .seq = 2,
            .base = 1,
            .count = 1,
            .rows = &one,
        } } } },
    }));
    try testing.expectError(error.Unrepresentable, write(&w, .{
        .event = .{ .frame = .{ .picture = .{ .whole = .{ .seq = 1 << 33, .lines = &.{} } } } },
    }));
    try testing.expectError(error.Unrepresentable, write(&w, .{
        .event = .{ .frame = .{ .picture = .{ .whole = .{
            .seq = 1,
            .lines = &.{},
            .wake = no_wake,
        } } } },
    }));
    try testing.expectEqual(@as(usize, 0), w.bytes().len);
}

test "a write past the writer's limit is refused and leaves nothing" {
    var w: mp.Writer = .{ .gpa = testing.allocator, .limit = 100 };
    defer w.deinit();
    try testing.expectError(error.TooLarge, write(&w, .{
        .event = .{ .frame = .{ .picture = sampleWhole() } },
    }));
    try testing.expectEqual(@as(usize, 0), w.bytes().len);
    try write(&w, .{ .request = .{ .id = 1, .body = .open } });
    try testing.expectEqual(@as(usize, 48), w.bytes().len);
}

test "a picture in the typed form is not accepted from a peer, and an event with an id is not one" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    // a reply whose result is a picture, written the way tcodec would write it, behind a reply head
    const start = w.bytes().len;
    _ = try w.extend(head_len);
    try tcodec.encode(message.Result, &w, .{
        .ok = .{ .picture = .{ .picture = .{ .whole = .{ .seq = 1, .lines = &.{} } } } },
    });
    const payload = w.bytes().len - start - head_len;
    _ = try w.extend(alignUp(payload) - payload);
    const head: Head = .{
        .tag = @backingInt(Tag.reply),
        .len = @intCast(w.bytes().len - start),
        .id = 1,
        .base = @intCast(payload),
        .section_bytes = @intCast(w.bytes().len - start - head_len),
    };
    head.put(w.tail(start)[0..head_len]);
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    try testing.expectError(error.BadMessage, read(w.bytes(), fba.allocator()));
}

test "every byte of every kind of message flipped, and every prefix, never crashes the reader" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(0xbeef);
    const rnd = prng.random();
    const kinds = [_]message.Message{
        .{ .event = .{ .frame = .{ .surface = 2, .picture = sampleWhole() } } },
        .{ .request = .{ .id = 3, .body = .{ .view = .{ .input = .{ .text = .{ .utf8 = "é" } } } } } },
        .{ .reply = .{ .id = 1, .result = .{ .err = .{ .code = .failed, .text = "x" } } } },
    };
    for (kinds) |m| {
        const good = try testing.allocator.dupe(u8, try encodeOne(&w, m));
        defer testing.allocator.free(good);
        for (0..good.len) |i| for ([_]u8{ 0x00, 0xFF, 0x80, 0x01 }) |val| {
            const bad = try testing.allocator.dupe(u8, good);
            defer testing.allocator.free(bad);
            bad[i] = val;
            var buf: [4096]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            _ = read(bad, fba.allocator()) catch continue;
        };
        for (0..good.len) |n| {
            var buf: [4096]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            try testing.expect(std.meta.isError(read(good[0..n], fba.allocator())));
        }
        for (0..200) |_| {
            const bad = try testing.allocator.dupe(u8, good);
            defer testing.allocator.free(bad);
            for (0..4) |_| bad[rnd.uintLessThan(usize, bad.len)] = rnd.int(u8);
            var buf: [4096]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            _ = read(bad, fba.allocator()) catch continue;
        }
    }
}

test "a decode that needs more room than the bump buffer has is out of memory" {
    var w: mp.Writer = .{ .gpa = testing.allocator };
    defer w.deinit();
    const bytes = try encodeOne(&w, .{ .event = .{ .frame = .{ .picture = sampleWhole() } } });
    var tiny: [32]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&tiny);
    try testing.expectError(error.OutOfMemory, read(bytes, fba.allocator()));
}
