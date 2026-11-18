//! The sender: turns the frames of a presenter into pictures for the seam. It numbers the classes, remembers
//! what the host holds (a hash of each row, the cursor, the clock) and sends only the difference. This is the
//! diff, and it is above every codec: a codec only encodes the `frame.Picture` it is given.
//!
//! One `Sender` per surface of a connection: each surface has its own stream (its own `seq`, class table,
//! rows).
//!
//! `next(scratch, frame, have)` answers a request that says the host holds frame `have`. The stream is
//! ordered and reliable, so the host will have applied everything sent before this answer by the time it
//! reads it: a `have` that is behind `seq` only means pictures are in flight (a request sent before the host
//! read the last reply), and the answer is still a patch against the picture sent last. Only a host that
//! holds nothing (`have` is 0) or something from another stream (`have` ahead of `seq`: the sender was reset)
//! is sent the whole frame. A host that does not hold the patch's `base` refuses it (`Screen.apply` says
//! `stale`) and asks again with nothing. A patch that changes nothing is an empty patch; `last_empty` says
//! so, for a push that should not be sent.
//!
//! **A failed `next` changes nothing** (the class table may have grown, which `told` makes harmless). A
//! picture that `next` made but that could not be sent (too large, a broken pipe) is another matter: the
//! sender believes the host holds it. Call `reset()` then.
//!
//! **Limits.** A row is numbered by a `u16`, so a frame is cut at `max_rows` rows, and a stream has
//! `max_classes` classes: a class beyond that is sent as plain.
//!
//! The picture's arrays are allocated in `scratch` and its strings borrow from the draft and from the
//! sender's class table, so it is valid until the next call to `next` and until the draft is freed. Give it a
//! bump allocator, reset per message.
//!
//! A row is compared by a 64-bit hash of its runs. Two different rows with the same hash would leave the host
//! showing the old one; that is the price of not keeping the rows (and `clean` is a promise of the same kind,
//! but the presenter's).
const std = @import("std");
const frame = @import("frame.zig");
const draft = @import("draft.zig");

/// Rows past this are not sent (a row number is a `u16`).
pub const max_rows: usize = std.math.maxInt(u16);
/// Classes past this are sent as plain (a class number is a `u16`).
pub const max_classes: usize = std.math.maxInt(u16);

/// One surface's sender: the class table, the hashes of the rows the host holds, the cursor and the clock,
/// and the diff that turns a `draft.Frame` into a whole picture or a patch.
pub const Sender = struct {
    gpa: std.mem.Allocator,
    /// The `seq` of the last picture sent; 0 before the first.
    seq: u64 = 0,
    /// The class table: entry `i` is class `i + 1`. Names are owned.
    classes: std.ArrayList(frame.ClassDef) = .empty,
    /// How many of `classes` the host has been told.
    told: usize = 0,
    /// The hash of each row the host holds (up to the last non-blank row).
    hashes: std.ArrayList(u64) = .empty,
    cursor: ?frame.Cursor = null,
    wake: ?u32 = null,
    /// The last picture said nothing changed (a patch with no rows, classes, cursor, clock or row count to
    /// tell). A tool that pushes on a timer sends nothing in that case.
    last_empty: bool = false,
    /// A guess at a class's number from its name (length and ends), checked against the table before it is
    /// trusted: most runs of a frame are in a few classes, and this keeps the lookup off the table.
    guess: [32]frame.Class = @splat(0),

    /// A sender that has told the host nothing: the first picture it makes is whole.
    pub fn init(gpa: std.mem.Allocator) Sender {
        return .{ .gpa = gpa };
    }

    /// Frees the owned class names and the row hashes.
    pub fn deinit(self: *Sender) void {
        for (self.classes.items) |c| self.gpa.free(c.name);
        self.classes.deinit(self.gpa);
        self.hashes.deinit(self.gpa);
    }

    /// Forgets what the host holds (it reconnected): the next picture is whole, with the whole class table.
    pub fn reset(self: *Sender) void {
        self.seq = 0;
        self.told = 0;
        self.hashes.clearRetainingCapacity();
        self.cursor = null;
        self.wake = null;
    }

    fn classId(self: *Sender, name: []const u8, styles: []const draft.Style) !frame.Class {
        if (name.len == 0) return frame.plain;
        const slot = (name.len *% 31 +% name[0] *% 7 +% name[name.len - 1]) & (self.guess.len - 1);
        const g = self.guess[slot];
        if (g != 0 and std.mem.eql(u8, self.classes.items[g - 1].name, name)) return g;
        for (self.classes.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name)) {
                self.guess[slot] = @intCast(i + 1);
                return @intCast(i + 1);
            }
        }
        if (self.classes.items.len >= max_classes) return frame.plain;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        var look: ?frame.ClassDef.Look = null;
        for (styles) |s| if (std.mem.eql(u8, s.name, name)) {
            look = s.look;
        };
        try self.classes.append(self.gpa, .{ .name = owned, .look = look });
        const id: frame.Class = @intCast(self.classes.items.len);
        self.guess[slot] = id;
        return id;
    }

    fn rowHash(self: *Sender, row: []const draft.Run, styles: []const draft.Style) !u64 {
        var h = std.hash.Wyhash.init(0);
        for (row) |run| {
            const class = try self.classId(run.class, styles);
            h.update(run.text);
            h.update(std.mem.asBytes(&class));
            const col: u16 = run.col orelse std.math.maxInt(u16);
            h.update(std.mem.asBytes(&col));
            h.update("\x00"); // a boundary between runs, so "ab","c" is not "a","bc"
        }
        return h.final();
    }

    fn isBlank(row: []const draft.Run) bool {
        for (row) |r| if (r.text.len > 0) return false;
        return true;
    }

    /// The picture answering a request that says the host holds frame `have`: the whole frame when it holds
    /// nothing or a frame from another stream, else a patch against the last one sent. Allocates the arrays
    /// in `scratch`, borrows the strings, and records that the host now holds the result; a failure changes
    /// nothing.
    pub fn next(self: *Sender, scratch: std.mem.Allocator, f: draft.Frame, have: u64) !frame.Picture {
        var count = @min(f.lines.len, max_rows);
        while (count > 0 and isBlank(f.lines[count - 1])) count -= 1;

        const whole = have == 0 or self.seq == 0 or have > self.seq;
        const base = self.seq;
        const seq = self.seq + 1;
        const held = self.hashes.items.len;
        const old_rows = if (whole) 0 else held;

        // which rows differ from what the host holds; the new hashes wait in `hashes` until the picture is
        // made
        const changed = try scratch.alloc(bool, count);
        const hashes = try scratch.alloc(u64, count);
        var n_changed: usize = 0;
        for (0..count) |i| {
            const known = i < old_rows;
            if (known and i < f.clean.len and f.clean[i]) {
                changed[i] = false;
                hashes[i] = self.hashes.items[i];
                continue;
            }
            const h = try self.rowHash(f.lines[i], f.styles);
            changed[i] = !known or h != self.hashes.items[i];
            hashes[i] = h;
            n_changed += @intFromBool(changed[i]);
        }
        // a row the host holds that this frame drops is dropped by `count`
        try self.hashes.ensureTotalCapacity(self.gpa, count); // so that the commit below cannot fail

        const cursor_changed = !std.meta.eql(self.cursor, f.cursor);
        const wake_changed = self.wake != f.wake;
        const empty = !whole and n_changed == 0 and !cursor_changed and !wake_changed and
            count == held and self.told == self.classes.items.len;

        var picture: frame.Picture = undefined;
        if (whole) {
            const lines = try scratch.alloc(frame.Row, count);
            for (lines, 0..) |*out, i| out.* = try self.convert(scratch, f.lines[i], f.styles);
            picture = .{ .whole = .{
                .seq = seq,
                .classes = self.classes.items,
                .lines = lines,
                .cursor = f.cursor,
                .wake = f.wake,
                .tick = f.tick,
            } };
        } else {
            const rows = try scratch.alloc(frame.RowPatch, n_changed);
            var k: usize = 0;
            for (0..count) |i| if (changed[i]) {
                rows[k] = .{ .row = @intCast(i), .runs = try self.convert(scratch, f.lines[i], f.styles) };
                k += 1;
            };
            picture = .{ .patch = .{
                .seq = seq,
                .base = base,
                .count = @intCast(count),
                .rows = rows,
                .new_classes = self.classes.items[self.told..],
                .cursor = if (cursor_changed) .{ .set = f.cursor } else .same,
                .wake = if (wake_changed) .{ .set = f.wake } else .same,
                .tick = f.tick,
            } };
        }

        // the picture is made: now the host is taken to hold it
        self.hashes.clearRetainingCapacity();
        self.hashes.appendSliceAssumeCapacity(hashes);
        self.seq = seq;
        self.told = self.classes.items.len;
        self.cursor = f.cursor;
        self.wake = f.wake;
        self.last_empty = empty;
        return picture;
    }

    /// For a picture nobody asked for: the patch against what the host holds (`have` is the last `seq` sent),
    /// or null when nothing changed. Nothing is sent for null, so `seq` does not move: the host's `base`
    /// check keeps holding.
    pub fn nextPush(self: *Sender, scratch: std.mem.Allocator, f: draft.Frame) !?frame.Picture {
        if (self.seq == 0) return null; // nothing was ever sent: the host has not attached
        const p = try self.next(scratch, f, self.seq);
        if (!self.last_empty) return p;
        self.seq -= 1;
        return null;
    }

    fn convert(
        self: *Sender,
        scratch: std.mem.Allocator,
        row: []const draft.Run,
        styles: []const draft.Style,
    ) !frame.Row {
        const out = try scratch.alloc(frame.Run, row.len);
        for (row, out) |run, *o| o.* = .{
            .text = run.text,
            .class = try self.classId(run.class, styles),
            .col = run.col,
        };
        return out;
    }
};
