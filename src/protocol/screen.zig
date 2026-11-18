//! The host's picture of a surface: what a `Whole` replaces and a `Patch` changes, kept in buffers that are
//! reused, so applying a picture allocates nothing once the buffers have grown to the picture's size. A
//! drawing layer reads rows and runs from it; it knows nothing of seq, base or patches.
//!
//! Text is copied in: the picture it came from (and the bytes behind it) can go as soon as `apply` returns.
const std = @import("std");
const frame = @import("frame.zig");
const wire = @import("wire.zig");

/// What `apply` did with a picture.
pub const Applied = enum {
    ok,
    /// A patch against a frame this screen does not hold (its `base` is not `seq`). Nothing changed: ask
    /// again with no `have` and get a whole frame.
    stale,
};

const Stored = struct { off: u32, len: u32, class: frame.Class, col: i32 };

const RowBuf = struct {
    runs: std.ArrayList(Stored) = .empty,
    text: std.ArrayList(u8) = .empty,
};

/// The host's copy of one surface's picture: rows of runs, the class table, the cursor and the clock.
/// Applying copies the text in; reading borrows until the next `apply`.
pub const Screen = struct {
    gpa: std.mem.Allocator,
    /// The `seq` of the picture held; 0 before the first.
    seq: u64 = 0,
    rows: std.ArrayList(RowBuf) = .empty,
    /// Rows in use (`rows` may be longer: its buffers are kept for reuse).
    count: usize = 0,
    names: std.ArrayList(u8) = .empty,
    classes: std.ArrayList(struct { off: u32, len: u32, look: ?frame.ClassDef.Look }) = .empty,
    cursor: ?frame.Cursor = null,
    wake: ?u32 = null,
    tick: ?u64 = null,
    /// Scratch for merging placed runs.
    merge_runs: std.ArrayList(Stored) = .empty,
    merge_text: std.ArrayList(u8) = .empty,
    /// The placed runs of a patch row read from a view, as typed runs, for `mergeRow`.
    view_runs: std.ArrayList(frame.Run) = .empty,

    /// An empty screen holding no picture; its `seq` is 0 until the first whole frame.
    pub fn init(gpa: std.mem.Allocator) Screen {
        return .{ .gpa = gpa };
    }

    /// Frees every row buffer, the class table and the scratch used for merging.
    pub fn deinit(self: *Screen) void {
        for (self.rows.items) |*r| {
            r.runs.deinit(self.gpa);
            r.text.deinit(self.gpa);
        }
        self.rows.deinit(self.gpa);
        self.names.deinit(self.gpa);
        self.classes.deinit(self.gpa);
        self.merge_runs.deinit(self.gpa);
        self.merge_text.deinit(self.gpa);
        self.view_runs.deinit(self.gpa);
    }

    /// Replaces what is held (a whole frame) or patches it, copying all text in. A patch whose `base` is not
    /// the held `seq` is `.stale` and changes nothing; the only error is running out of memory.
    pub fn apply(self: *Screen, p: frame.Picture) error{OutOfMemory}!Applied {
        switch (p) {
            .whole => |w| {
                self.names.clearRetainingCapacity();
                self.classes.clearRetainingCapacity();
                try self.addClasses(w.classes);
                try self.setCount(w.lines.len);
                for (w.lines, 0..) |row, i| try self.setRow(i, row);
                self.cursor = w.cursor;
                self.wake = w.wake;
                self.tick = w.tick;
                self.seq = w.seq;
            },
            .patch => |x| {
                if (self.seq == 0 or x.base != self.seq) return .stale;
                try self.addClasses(x.new_classes);
                try self.setCount(x.count);
                for (x.rows) |rp| {
                    if (rp.row >= self.count) continue; // a row past the count is dropped
                    if (rp.placed) try self.mergeRow(rp.row, rp.runs) else try self.setRow(rp.row, rp.runs);
                }
                switch (x.cursor) {
                    .same => {},
                    .set => |c| self.cursor = c,
                }
                switch (x.wake) {
                    .same => {},
                    .set => |w| self.wake = w,
                }
                if (x.tick) |t| self.tick = t;
                self.seq = x.seq;
            },
        }
        return .ok;
    }

    /// Applies a picture that `wire.parseFrame` validated, in place: the columns are copied into the rows,
    /// with no typed picture made in between. Whatever `apply` would do with the same picture, this does (the
    /// cross-codec tests hold the two to it).
    pub fn applyView(self: *Screen, v: wire.FrameView) error{OutOfMemory}!Applied {
        var text_at: usize = 0;
        if (!v.isPatch()) {
            self.names.clearRetainingCapacity();
            self.classes.clearRetainingCapacity();
            try self.addViewClasses(v);
            try self.setCount(v.n_rows);
            for (0..v.n_rows) |i| try self.setRowFromView(i, v, i, &text_at);
            self.cursor = v.cursor();
            self.wake = v.wakeMs();
            self.tick = v.tickValue();
            self.seq = v.seq;
            return .ok;
        }
        if (self.seq == 0 or v.base != self.seq) return .stale;
        try self.addViewClasses(v);
        try self.setCount(v.count);
        for (0..v.n_rows) |i| {
            const row: usize = v.rowId(i);
            if (row >= self.count) { // a row past the count is dropped, but its text is still in the arena
                for (v.rowStart(i)..v.rowStart(i + 1)) |j| text_at += v.runLen(j);
                continue;
            }
            if (v.rowPlaced(i)) {
                self.view_runs.clearRetainingCapacity();
                for (v.rowStart(i)..v.rowStart(i + 1)) |j| {
                    const n = v.runLen(j);
                    try self.view_runs.append(self.gpa, .{
                        .text = v.text()[text_at..][0..n],
                        .class = v.runClass(j),
                        .col = v.runCol(j),
                    });
                    text_at += n;
                }
                try self.mergeRow(row, self.view_runs.items);
            } else try self.setRowFromView(row, v, i, &text_at);
        }
        if (v.flags & wire.flag.cursor_changed != 0) self.cursor = v.cursor();
        if (v.flags & wire.flag.wake_changed != 0) self.wake = v.wakeMs();
        if (v.tickValue()) |t| self.tick = t;
        self.seq = v.seq;
        return .ok;
    }

    fn addViewClasses(self: *Screen, v: wire.FrameView) !void {
        for (0..v.n_classes) |k| {
            const name = v.className(k);
            try self.classes.append(self.gpa, .{
                .off = @intCast(self.names.items.len),
                .len = @intCast(name.len),
                .look = v.classLook(k),
            });
            try self.names.appendSlice(self.gpa, name);
        }
    }

    fn setRowFromView(self: *Screen, row: usize, v: wire.FrameView, i: usize, text_at: *usize) !void {
        const r = &self.rows.items[row];
        r.runs.clearRetainingCapacity();
        r.text.clearRetainingCapacity();
        const first = v.rowStart(i);
        const last = v.rowStart(i + 1);
        // a row's text is contiguous in the arena: one copy for the row, and the runs only say where in it
        // they are
        var bytes: usize = 0;
        for (first..last) |j| bytes += v.runLen(j);
        try r.runs.ensureTotalCapacity(self.gpa, last - first);
        try r.text.appendSlice(self.gpa, v.text()[text_at.*..][0..bytes]);
        var off: u32 = 0;
        for (first..last) |j| {
            const n: u32 = @intCast(v.runLen(j));
            r.runs.appendAssumeCapacity(.{
                .off = off,
                .len = n,
                .class = v.runClass(j),
                .col = if (v.runCol(j)) |c| c else -1,
            });
            off += n;
        }
        text_at.* += bytes;
    }

    fn addClasses(self: *Screen, defs: []const frame.ClassDef) !void {
        for (defs) |d| {
            try self.classes.append(self.gpa, .{
                .off = @intCast(self.names.items.len),
                .len = @intCast(d.name.len),
                .look = d.look,
            });
            try self.names.appendSlice(self.gpa, d.name);
        }
    }

    /// `n` rows in use: the new ones blank, the ones past it kept for reuse but not shown.
    fn setCount(self: *Screen, n: usize) !void {
        while (self.rows.items.len < n) try self.rows.append(self.gpa, .{});
        if (n > self.count) for (self.rows.items[self.count..n]) |*r| {
            r.runs.clearRetainingCapacity();
            r.text.clearRetainingCapacity();
        };
        self.count = n;
    }

    fn setRow(self: *Screen, i: usize, runs: frame.Row) !void {
        const r = &self.rows.items[i];
        r.runs.clearRetainingCapacity();
        r.text.clearRetainingCapacity();
        for (runs) |in| {
            try r.runs.append(self.gpa, .{
                .off = @intCast(r.text.items.len),
                .len = @intCast(in.text.len),
                .class = in.class,
                .col = if (in.col) |c| c else -1,
            });
            try r.text.appendSlice(self.gpa, in.text);
        }
    }

    /// A placed patch: each run replaces the one that starts at its column, or joins the row there. A run
    /// without a column has no place to go and is ignored.
    fn mergeRow(self: *Screen, i: usize, runs: frame.Row) !void {
        const r = &self.rows.items[i];
        self.merge_runs.clearRetainingCapacity();
        self.merge_text.clearRetainingCapacity();
        // what the row has, each run replaced by the new one at its column if there is one
        for (r.runs.items) |old| {
            const col = old.col;
            var src_text: []const u8 = r.text.items[old.off..][0..old.len];
            var class = old.class;
            if (col >= 0) for (runs) |nr| if (nr.col != null and nr.col.? == col) {
                src_text = nr.text;
                class = nr.class;
            };
            try self.merge_runs.append(self.gpa, .{
                .off = @intCast(self.merge_text.items.len),
                .len = @intCast(src_text.len),
                .class = class,
                .col = col,
            });
            try self.merge_text.appendSlice(self.gpa, src_text);
        }
        // and the new runs that had no place to replace
        for (runs) |nr| {
            const col = nr.col orelse continue;
            const taken = for (r.runs.items) |old| {
                if (old.col == col) break true;
            } else false;
            if (taken) continue;
            try self.merge_runs.append(self.gpa, .{
                .off = @intCast(self.merge_text.items.len),
                .len = @intCast(nr.text.len),
                .class = nr.class,
                .col = col,
            });
            try self.merge_text.appendSlice(self.gpa, nr.text);
        }
        std.mem.swap(std.ArrayList(Stored), &r.runs, &self.merge_runs);
        std.mem.swap(std.ArrayList(u8), &r.text, &self.merge_text);
    }

    // ---- reading what is held ----

    /// How many rows the held picture has (blank rows past the last sent one are not counted).
    pub fn rowCount(self: *const Screen) usize {
        return self.count;
    }

    /// How many runs row `row` has; `row` must be below `rowCount`.
    pub fn runCount(self: *const Screen, row: usize) usize {
        return self.rows.items[row].runs.items.len;
    }

    /// Run `j` of a row. Its text borrows from the screen and is valid until the next `apply`.
    pub fn run(self: *const Screen, row: usize, j: usize) frame.Run {
        const r = &self.rows.items[row];
        const s = r.runs.items[j];
        return .{
            .text = r.text.items[s.off..][0..s.len],
            .class = s.class,
            .col = if (s.col >= 0) @intCast(s.col) else null,
        };
    }

    /// The text of a row: its runs joined.
    pub fn rowText(self: *const Screen, row: usize, out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
        const r = &self.rows.items[row];
        try out.appendSlice(gpa, r.text.items);
    }

    /// What a class looks like when the tool brought its own colours; null when the theme decides.
    pub fn classLook(self: *const Screen, class: frame.Class) ?frame.ClassDef.Look {
        if (class == frame.plain or class > self.classes.items.len) return null;
        return self.classes.items[class - 1].look;
    }

    /// A class's name; the empty string for plain and for a class this screen has no entry for.
    pub fn className(self: *const Screen, class: frame.Class) []const u8 {
        if (class == frame.plain or class > self.classes.items.len) return "";
        const c = self.classes.items[class - 1];
        return self.names.items[c.off..][0..c.len];
    }
};
