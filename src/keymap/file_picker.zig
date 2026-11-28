//! The state of the file picker: a directory listing you walk, with a filter you type. Host code both hosts share, each
//! draws it. The listing, and what a path means, are the core's runtime (`Runtime.listDir`, `Runtime.resolve`); this
//! only keeps which directory is shown, what has been typed, which row is selected, and decides what Enter does.
//!
//! Enter on a directory goes into it, on `..` goes up, on a file returns its path for the host to run `.file = .{ .open }`
//! with. When nothing matches what was typed, Enter returns that name inside this directory: how a new file is made.
//! Backspace on an empty filter goes up a directory, selecting the one it came from. Names that start with a dot are hidden until the filter does.
const std = @import("std");
const editor = @import("editor");
const path_complete = @import("path_complete.zig");
const fold = @import("fold.zig");

pub const FilePicker = struct {
    open: bool = false,
    /// The directory shown, absolute.
    dir: []u8 = &.{},
    listing: []editor.DirEntry = &.{},
    /// What is shown now: `..` first, then the entries that match the filter.
    shown: std.ArrayList(Item) = .empty,
    filter: std.ArrayList(u8) = .empty,
    selected: usize = 0,
    /// The time zone the times are shown in (the host's, kept by `Ui`); UTC without one.
    zone: ?*const std.tz.Tz = null,

    pub const Item = struct {
        /// Borrowed from `listing`, or `..`.
        name: []const u8,
        kind: editor.DirEntry.Kind,
        is_parent: bool = false,
        size: ?u64 = null,
        modified: ?i64 = null,
    };

    /// Opens on `dir` (absolute, or relative to the runtime's root). False if it could not be listed: the runtime has put
    /// the reason in its events and the picker stays as it was.
    pub fn show(p: *FilePicker, gpa: std.mem.Allocator, rt: *editor.Runtime, dir: []const u8) !bool {
        if (!try p.load(gpa, rt, dir)) return false;
        p.filter.clearRetainingCapacity();
        p.rebuild(gpa) catch |err| {
            p.hide(gpa);
            return err;
        };
        p.open = true;
        return true;
    }

    fn load(p: *FilePicker, gpa: std.mem.Allocator, rt: *editor.Runtime, dir: []const u8) !bool {
        const abs = try rt.resolve(dir);
        errdefer gpa.free(abs);
        const list = (try rt.listDir(abs)) orelse {
            gpa.free(abs);
            return false;
        };
        rt.describeEntries(abs, list) catch |err| {
            editor.Runtime.freeListing(gpa, list);
            return err;
        };
        p.shown.clearRetainingCapacity(); // it points into the old listing
        if (p.listing.len > 0 or p.dir.len > 0) editor.Runtime.freeListing(gpa, p.listing);
        gpa.free(p.dir);
        p.listing = list;
        p.dir = abs;
        return true;
    }

    pub fn hide(p: *FilePicker, gpa: std.mem.Allocator) void {
        p.shown.deinit(gpa);
        p.shown = .empty;
        p.filter.deinit(gpa);
        p.filter = .empty;
        if (p.listing.len > 0) editor.Runtime.freeListing(gpa, p.listing);
        p.listing = &.{};
        gpa.free(p.dir);
        p.dir = &.{};
        p.selected = 0;
        p.open = false;
    }

    fn rebuild(p: *FilePicker, gpa: std.mem.Allocator) !void {
        p.shown.clearRetainingCapacity();
        const show_hidden = p.filter.items.len > 0 and p.filter.items[0] == '.';
        if (p.filter.items.len == 0) try p.shown.append(gpa, .{ .name = "..", .kind = .directory, .is_parent = true });
        for (p.listing) |e| {
            if (e.name[0] == '.' and !show_hidden) continue;
            if (!matches(p.filter.items, e.name)) continue;
            try p.shown.append(gpa, .{ .name = e.name, .kind = e.kind, .size = e.size, .modified = e.modified });
        }
        p.selected = 0;
        // with a filter, start on the first real match
    }

    /// Selects the entry called `name`. A name that starts with a dot is shown by typing it into the filter. Nothing happens to the
    /// selection when there is no such entry.
    pub fn select(p: *FilePicker, gpa: std.mem.Allocator, name: []const u8) !void {
        if (name.len > 0 and name[0] == '.') {
            p.filter.clearRetainingCapacity();
            try p.filter.appendSlice(gpa, name);
            try p.rebuild(gpa);
        }
        for (p.shown.items, 0..) |item, i| {
            if (!item.is_parent and std.mem.eql(u8, item.name, name)) p.selected = i;
        }
    }

    /// Types into the filter.
    pub fn type_(p: *FilePicker, gpa: std.mem.Allocator, text: []const u8) !void {
        try p.filter.appendSlice(gpa, text);
        try p.rebuild(gpa);
    }

    /// Backspace: a letter off the filter, or up a directory when there is none.
    pub fn backspace(p: *FilePicker, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (p.filter.items.len == 0) return p.goUp(gpa, rt);
        var n = p.filter.items.len - 1;
        while (n > 0 and p.filter.items[n] & 0xC0 == 0x80) n -= 1;
        p.filter.shrinkRetainingCapacity(n);
        try p.rebuild(gpa);
    }

    pub fn move(p: *FilePicker, delta: isize) void {
        if (p.shown.items.len == 0) return;
        const next = std.math.clamp(@as(isize, @intCast(p.selected)) + delta, 0, @as(isize, @intCast(p.shown.items.len - 1)));
        p.selected = @intCast(next);
    }

    /// Tab: completes the filter from what is in the directory shown (`path_complete`). One entry fills the filter, a directory is
    /// entered (its filter starts over). Several extend the filter to what they share; when there is nothing to add the selection
    /// steps to the next row instead. A directory part of the filter is entered first, so completing inside a subdirectory works.
    pub fn tab(p: *FilePicker, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        var l = try path_complete.listAt(gpa, rt, p.dir, p.filter.items);
        defer l.deinit(gpa);
        if (l.entries.len == 0) return;
        const component_len = p.filter.items.len -| l.dir_text.len;
        if (l.dir_text.len > 0) {
            // the filter names a path inside the directory shown: go there, and complete the last component there
            const base = try std.fs.path.resolveAlloc(gpa, &.{ p.dir, l.dir_text });
            defer gpa.free(base);
            if (!try p.load(gpa, rt, base)) return;
            p.filter.clearRetainingCapacity();
            try p.rebuild(gpa);
        }
        if (l.entries.len == 1) {
            const entry = l.entries[0];
            if (path_complete.isDirName(entry)) {
                const name = entry[0 .. entry.len - 1];
                const path = try std.fs.path.join(gpa, &.{ p.dir, name });
                defer gpa.free(path);
                if (try p.load(gpa, rt, path)) {
                    p.filter.clearRetainingCapacity();
                    try p.rebuild(gpa);
                }
            } else {
                p.filter.clearRetainingCapacity();
                try p.filter.appendSlice(gpa, entry);
                try p.rebuild(gpa);
            }
            return;
        }
        const common = path_complete.commonPrefix(l.entries);
        if (common.len > component_len) {
            p.filter.clearRetainingCapacity();
            try p.filter.appendSlice(gpa, common);
            try p.rebuild(gpa);
        } else p.move(1); // nothing to add: the next row
    }

    fn goUp(p: *FilePicker, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const parent = std.fs.path.dirname(p.dir) orelse return;
        const copy = try gpa.dupe(u8, parent);
        defer gpa.free(copy);
        const from = try gpa.dupe(u8, std.fs.path.basename(p.dir));
        defer gpa.free(from);
        if (try p.load(gpa, rt, copy)) {
            p.filter.clearRetainingCapacity();
            try p.rebuild(gpa);
            // the folder it came from, unless that is a hidden one (showing it would take typing into the filter)
            if (from.len > 0 and from[0] != '.') try p.select(gpa, from);
        }
    }

    /// Enter. A path means "open this" (the caller frees it); null means the picker went into a directory, or has nothing
    /// to pick.
    pub fn enter(p: *FilePicker, gpa: std.mem.Allocator, rt: *editor.Runtime) !?[]u8 {
        if (p.selected < p.shown.items.len) {
            const item = p.shown.items[p.selected];
            if (item.is_parent) {
                try p.goUp(gpa, rt);
                return null;
            }
            const path = try std.fs.path.join(gpa, &.{ p.dir, item.name });
            if (item.kind == .directory) {
                defer gpa.free(path);
                if (try p.load(gpa, rt, path)) {
                    p.filter.clearRetainingCapacity();
                    try p.rebuild(gpa);
                }
                return null;
            }
            return path;
        }
        // nothing matches: what was typed names a new file here
        if (p.filter.items.len == 0) return null;
        return try std.fs.path.join(gpa, &.{ p.dir, p.filter.items });
    }
};

/// The characters of `needle` appear in `name`, in order, ignoring case.
pub fn matches(needle: []const u8, name: []const u8) bool {
    var i: usize = 0;
    var want = fold.next(needle, &i);
    var at: usize = 0;
    while (want != null) {
        const c = fold.next(name, &at) orelse return false;
        if (c == want.?) want = fold.next(needle, &i);
    }
    return true;
}

test "matching is a case-insensitive subsequence" {
    try std.testing.expect(matches("", "anything"));
    try std.testing.expect(matches("rtz", "runtime.zig"));
    try std.testing.expect(matches("RT", "runtime.zig"));
    try std.testing.expect(!matches("zr", "runtime.zig"));
}

test "matching ignores case beyond ASCII" {
    try std.testing.expect(matches("año", "AÑO.txt"));
    try std.testing.expect(matches("ÑD", "ñandú.md"));
    try std.testing.expect(!matches("ñ", "n.txt"));
}

test "walking a directory: filter, go into a directory, go up, and name a new file" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/inner.txt", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpha.txt", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".hidden", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "scratch", "");
    defer rt.deinit();

    var p: FilePicker = .{};
    defer p.hide(gpa);
    try std.testing.expect(try p.show(gpa, &rt, ""));
    // "..", the directory, the file; the dot file is hidden
    try std.testing.expectEqual(@as(usize, 3), p.shown.items.len);
    try std.testing.expect(p.shown.items[0].is_parent);
    try std.testing.expectEqualStrings("sub", p.shown.items[1].name);
    try std.testing.expectEqualStrings("alpha.txt", p.shown.items[2].name);

    try p.type_(gpa, ".h");
    try std.testing.expectEqual(@as(usize, 1), p.shown.items.len);
    try p.backspace(gpa, &rt);
    try p.backspace(gpa, &rt);
    try std.testing.expectEqual(@as(usize, 3), p.shown.items.len);

    p.move(1); // sub
    try std.testing.expectEqual(@as(?[]u8, null), try p.enter(gpa, &rt));
    try std.testing.expect(std.mem.endsWith(u8, p.dir, "sub"));
    try std.testing.expectEqualStrings("inner.txt", p.shown.items[1].name);
    p.move(1);
    const opened = (try p.enter(gpa, &rt)).?;
    defer gpa.free(opened);
    try std.testing.expect(std.mem.endsWith(u8, opened, "sub" ++ std.fs.path.sep_str ++ "inner.txt"));

    try p.backspace(gpa, &rt); // up, on an empty filter
    try std.testing.expectEqualStrings(root, p.dir);

    try p.type_(gpa, "zzz");
    try std.testing.expectEqual(@as(usize, 0), p.shown.items.len);
    const fresh = (try p.enter(gpa, &rt)).?;
    defer gpa.free(fresh);
    try std.testing.expect(std.mem.endsWith(u8, fresh, std.fs.path.sep_str ++ "zzz"));
}

test "going up selects the folder it came from; entries carry their size and time" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "aaa", "mmm", "zzz" }) |name| try tmp.dir.createDir(std.testing.io, name, .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "five", .data = "12345" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var p: FilePicker = .{};
    defer p.hide(gpa);
    try std.testing.expect(try p.show(gpa, &rt, "mmm"));
    try p.backspace(gpa, &rt);
    try std.testing.expectEqualStrings("mmm", p.shown.items[p.selected].name);
    try std.testing.expectEqualStrings("five", p.shown.items[4].name);
    try std.testing.expectEqual(@as(?u64, 5), p.shown.items[4].size);
    try std.testing.expect(p.shown.items[4].modified != null);

    p.selected = 1; // into aaa, and up through `..`
    _ = try p.enter(gpa, &rt);
    p.selected = 0;
    _ = try p.enter(gpa, &rt);
    try std.testing.expectEqualStrings("aaa", p.shown.items[p.selected].name);
}
