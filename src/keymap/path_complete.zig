//! Suggestions and `Tab` completion for a path being typed: the open-path prompt (`Alt+K f p`), save as (`f a`), change root (`f d`) and the file browser's filter (`f b`).
//! Shared code: both interfaces get it through `Ui` (`Ui.overlay` lists the suggestions under the prompt; `Tab` in the prompt completes). The directory listings are the
//! core's (`Runtime.listDir`, quietly: a directory that is not there is no message while typing); no `~` (the editor reads no environment: a path is absolute, or relative
//! to the root).
const std = @import("std");
const fold = @import("fold.zig");
const editor = @import("editor");
const keymap = @import("root.zig");

/// The entries that fit what was typed.
pub const Listing = struct {
    /// What was typed up to and including the last separator (`src/`, `/etc/`, `../`; empty for a bare name): what a completion keeps in front of the name.
    dir_text: []u8 = &.{},
    /// The names in that directory that start with the typed last component, ignoring case; a directory's name ends with `/`. Directories first, then files, each group sorted
    /// by name (bytes). Hidden names (a leading `.`) only when the typed component starts with `.`. At most `entries_max`.
    entries: [][]u8 = &.{},

    /// The most entries listed: a directory with more is cut (the typed text narrows it).
    pub const entries_max = 200;

    pub fn deinit(l: *Listing, gpa: std.mem.Allocator) void {
        gpa.free(l.dir_text);
        for (l.entries) |e| gpa.free(e);
        gpa.free(l.entries);
        l.* = .{};
    }
};

/// Whether a listing leaves files out (change root takes only directories).
pub const Only = enum { all, dirs };

/// The listing for the text `typed`: its directory part is resolved against the runtime's root when it is relative, the last component is the prefix the names must have. A
/// directory that does not exist (or cannot be read) is an empty listing, with no event and no error; only memory running out is an error. An empty `typed` lists the root.
pub fn list(gpa: std.mem.Allocator, rt: *const editor.Runtime, typed: []const u8) !Listing {
    return listIn(gpa, rt, rt.root, typed, .all);
}

/// The same, for a prompt that takes a directory (change root): only directories are suggested.
pub fn listDirs(gpa: std.mem.Allocator, rt: *const editor.Runtime, typed: []const u8) !Listing {
    return listIn(gpa, rt, rt.root, typed, .dirs);
}

/// The same, with the directory part resolved against `base` (absolute) instead of the runtime's root: the file picker completes
/// inside the directory it shows.
pub fn listAt(gpa: std.mem.Allocator, rt: *const editor.Runtime, base: []const u8, typed: []const u8) !Listing {
    return listIn(gpa, rt, base, typed, .all);
}

fn listIn(gpa: std.mem.Allocator, rt: *const editor.Runtime, base: []const u8, typed: []const u8, only: Only) !Listing {
    const dir_text, const component = split(typed);
    const dir_text_out = try gpa.dupe(u8, dir_text);
    errdefer gpa.free(dir_text_out);

    var entries: std.ArrayList([]u8) = .empty;
    errdefer {
        for (entries.items) |e| gpa.free(e);
        entries.deinit(gpa);
    }

    const dir_abs = try std.fs.path.resolveAlloc(gpa, &.{ base, dir_text });
    defer gpa.free(dir_abs);
    // Quietly: a path that is not there yet is what the user is typing, not an error.
    const listed = (try rt.listDirQuiet(dir_abs)) orelse return .{ .dir_text = dir_text_out };
    defer editor.Runtime.freeListing(rt.gpa, listed); // the listing is the runtime's, allocated with its allocator

    const want_hidden = component.len > 0 and component[0] == '.';
    for (listed) |e| {
        if (entries.items.len >= Listing.entries_max) break;
        if (only == .dirs and e.kind != .directory) continue;
        if (e.name.len == 0) continue;
        if (e.name[0] == '.' and !want_hidden) continue;
        if (!startsWithIgnoreCase(e.name, component)) continue;
        const name = if (e.kind == .directory)
            try std.fmt.allocPrint(gpa, "{s}/", .{e.name})
        else
            try gpa.dupe(u8, e.name);
        errdefer gpa.free(name);
        try entries.append(gpa, name);
    }
    return .{ .dir_text = dir_text_out, .entries = try entries.toOwnedSlice(gpa) };
}

/// The directory part of `typed`: everything up to and including the last separator (`src/`, `/etc/`, `../`; empty for a bare name),
/// and the last component after it.
fn split(typed: []const u8) struct { []const u8, []const u8 } {
    var i = typed.len;
    while (i > 0) {
        i -= 1;
        if (std.fs.path.isSep(typed[i])) return .{ typed[0 .. i + 1], typed[i + 1 ..] };
    }
    return .{ typed[0..0], typed };
}

/// Whether `name` starts with `prefix`, ignoring ASCII case (other bytes are compared as they are: a name is bytes, not UTF-8).
fn startsWithIgnoreCase(name: []const u8, prefix: []const u8) bool {
    return fold.startsWith(name, prefix);
}

/// The longest prefix all `names` share, compared byte by byte and cut back to a codepoint boundary. A slice into `names[0]`;
/// empty when there are none (or nothing is shared).
pub fn commonPrefix(names: []const []const u8) []const u8 {
    if (names.len == 0) return &.{};
    const first = names[0];
    var k: usize = 0;
    outer: while (k < first.len) {
        for (names[1..]) |name| {
            if (k >= name.len or name[k] != first[k]) break :outer;
        }
        k += 1;
    }
    var end = k;
    while (end > 0 and end < first.len and (first[end] & 0xC0) == 0x80) end -= 1;
    return first[0..end];
}

/// Whether a listed name is a directory: it ends with a separator (`list` puts it there).
pub fn isDirName(name: []const u8) bool {
    return name.len > 0 and name[name.len - 1] == '/';
}

/// What `typed` becomes when Tab is pressed for the `press`th time in a row (0 for the first) with this listing (made from the text before the first Tab):
/// - no entries: null (nothing changes);
/// - one entry: `dir_text` and that entry (a directory ends with `/`, so the next Tab goes into it);
/// - several: the first press extends the text to `dir_text` and the longest prefix the names share (compared exactly, byte by byte, cut at a codepoint boundary) when that is
///   longer than the last component typed; when it is not (nothing to add) it takes the first name; each press after that takes the next name, round.
/// Owned by the caller.
pub fn tab(gpa: std.mem.Allocator, l: *const Listing, typed: []const u8, press: usize) !?[]u8 {
    if (l.entries.len == 0) return null;
    if (l.entries.len == 1) return try std.fmt.allocPrint(gpa, "{s}{s}", .{ l.dir_text, l.entries[0] });
    const component = if (typed.len >= l.dir_text.len) typed[l.dir_text.len..] else typed;
    const common = commonPrefix(l.entries);
    if (common.len > component.len) {
        if (press == 0) return try std.fmt.allocPrint(gpa, "{s}{s}", .{ l.dir_text, common });
        const i = (press - 1) % l.entries.len;
        return try std.fmt.allocPrint(gpa, "{s}{s}", .{ l.dir_text, l.entries[i] });
    }
    const i = press % l.entries.len;
    return try std.fmt.allocPrint(gpa, "{s}{s}", .{ l.dir_text, l.entries[i] });
}

const Fx = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,

    fn init(fx: *Fx) !void {
        const gpa = std.testing.allocator;
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        for ([_][]const u8{ "alpha.txt", "beta.txt", ".hidden", "Apple.md" }) |n| try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = n, .data = "x\n" });
        try fx.tmp.dir.createDir(std.testing.io, "alpine", .default_dir);
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpine/inner.txt", .data = "x\n" });
        try fx.tmp.dir.createDir(std.testing.io, "zeta", .default_dir);
        fx.rt = try editor.Runtime.init(gpa, std.testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        std.testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn expectEntries(l: Listing, want: []const []const u8) !void {
        try std.testing.expectEqual(want.len, l.entries.len);
        for (want, l.entries) |w, got| try std.testing.expectEqualStrings(w, got);
    }
};

test "a bare name lists the root: directories first, then files by name; hidden names only when asked for with a dot" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var all = try list(gpa, &fx.rt, "");
    defer all.deinit(gpa);
    try std.testing.expectEqualStrings("", all.dir_text);
    try Fx.expectEntries(all, &.{ "alpine/", "zeta/", "Apple.md", "alpha.txt", "beta.txt" });

    var a = try list(gpa, &fx.rt, "al"); // ignoring case: `Apple.md` starts with `A`, not `al`; `alpha.txt` and `alpine/` do
    defer a.deinit(gpa);
    try Fx.expectEntries(a, &.{ "alpine/", "alpha.txt" });

    var cap = try list(gpa, &fx.rt, "A"); // case does not matter
    defer cap.deinit(gpa);
    try Fx.expectEntries(cap, &.{ "alpine/", "Apple.md", "alpha.txt" });

    var dot = try list(gpa, &fx.rt, ".");
    defer dot.deinit(gpa);
    try Fx.expectEntries(dot, &.{".hidden"});
}

test "the directory part is resolved: a subdirectory, the parent, an absolute path; one that is not there is an empty listing and no event" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var sub = try list(gpa, &fx.rt, "alpine/in");
    defer sub.deinit(gpa);
    try std.testing.expectEqualStrings("alpine/", sub.dir_text);
    try Fx.expectEntries(sub, &.{"inner.txt"});

    const abs = try std.fmt.allocPrint(gpa, "{s}/be", .{fx.root});
    defer gpa.free(abs);
    var a = try list(gpa, &fx.rt, abs);
    defer a.deinit(gpa);
    try std.testing.expectEqualStrings(abs[0 .. abs.len - 2], a.dir_text);
    try Fx.expectEntries(a, &.{"beta.txt"});

    try fx.rt.run(.{ .file = .{ .set_root = "alpine" } });
    var up = try list(gpa, &fx.rt, "../zeta");
    defer up.deinit(gpa);
    try std.testing.expectEqualStrings("../", up.dir_text);
    try Fx.expectEntries(up, &.{"zeta/"});

    var none = try list(gpa, &fx.rt, "no/such/dir/x");
    defer none.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), none.entries.len);
    try std.testing.expectEqual(@as(usize, 0), fx.rt.events().len); // typing a path that is not there is not an error
}

fn expectTab(l: *const Listing, typed: []const u8, press: usize, want: ?[]const u8) !void {
    const got = try tab(std.testing.allocator, l, typed, press);
    defer if (got) |g| std.testing.allocator.free(g);
    if (want) |w| {
        try std.testing.expectEqualStrings(w, got orelse return error.TestUnexpectedResult);
    } else try std.testing.expect(got == null);
}

test "Tab: one entry completes it (a directory gets its slash), several extend to what they share, then cycle round" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();

    var one = try list(gpa, &fx.rt, "be");
    defer one.deinit(gpa);
    try expectTab(&one, "be", 0, "beta.txt");

    var dir = try list(gpa, &fx.rt, "ze");
    defer dir.deinit(gpa);
    try expectTab(&dir, "ze", 0, "zeta/");

    var sub = try list(gpa, &fx.rt, "alpine/i");
    defer sub.deinit(gpa);
    try expectTab(&sub, "alpine/i", 0, "alpine/inner.txt"); // the directory part stays in front

    var many = try list(gpa, &fx.rt, "a"); // alpine/, Apple.md, alpha.txt: they share `a` ignoring case only, nothing exact beyond what is typed
    defer many.deinit(gpa);
    try expectTab(&many, "a", 0, "alpine/"); // no progress: the first name
    try expectTab(&many, "a", 1, "Apple.md");
    try expectTab(&many, "a", 2, "alpha.txt");
    try expectTab(&many, "a", 3, "alpine/"); // round

    var common = try list(gpa, &fx.rt, "al"); // alpine/, alpha.txt: `alp` is shared
    defer common.deinit(gpa);
    try expectTab(&common, "al", 0, "alp");
    try expectTab(&common, "al", 1, "alpine/"); // the next press cycles the same listing

    var empty = try list(gpa, &fx.rt, "qq");
    defer empty.deinit(gpa);
    try expectTab(&empty, "qq", 0, null);
}

const UiFx = struct {
    fx: Fx,
    ui: keymap.Ui = .{},

    fn init(u: *UiFx) !void {
        try u.fx.init();
        u.ui = .{};
    }

    fn deinit(u: *UiFx) void {
        u.ui.deinit(std.testing.allocator);
        u.fx.deinit();
    }

    fn key(u: *UiFx, nav: keymap.Ui.Nav) !void {
        _ = try u.ui.modalKey(std.testing.allocator, &u.fx.rt, nav);
    }

    /// The rows of the list under the prompt, as text, joined with `|` ("" when there is no list).
    fn rows(u: *UiFx, arena: std.mem.Allocator) ![]const u8 {
        const ov = (try u.ui.overlay(arena, &u.fx.rt)) orelse return "";
        var out: std.ArrayList(u8) = .empty;
        for (ov.rows, 0..) |r, i| {
            if (i > 0) try out.append(arena, '|');
            try out.appendSlice(arena, std.mem.trim(u8, r.text, " "));
        }
        return out.items;
    }
};

test "the open-path prompt lists what fits under it as it is typed, and Tab completes; any other key starts over" {
    const gpa = std.testing.allocator;
    var u: UiFx = undefined;
    try u.init();
    defer u.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try u.ui.prompt.show(gpa, .open_path, "");
    try std.testing.expectEqualStrings("alpine/|zeta/|Apple.md|alpha.txt|beta.txt", try u.rows(arena)); // the root, before anything is typed
    try u.key(.{ .text = "al" });
    try std.testing.expectEqualStrings("alpine/|alpha.txt", try u.rows(arena));
    try u.key(.tab);
    try std.testing.expectEqualStrings("alp", u.ui.prompt.text()); // what the two share
    try u.key(.tab);
    try std.testing.expectEqualStrings("alpine/", u.ui.prompt.text()); // then the names, round
    try u.key(.tab);
    try std.testing.expectEqualStrings("alpha.txt", u.ui.prompt.text());
    try std.testing.expectEqualStrings("alpine/|alpha.txt", try u.rows(arena)); // the same listing all through the cycle
    try u.key(.tab);
    try std.testing.expectEqualStrings("alpine/", u.ui.prompt.text());

    try u.key(.{ .text = "in" }); // typing starts over: the listing of the new text
    try std.testing.expectEqualStrings("inner.txt", try u.rows(arena));
    try u.key(.tab);
    try std.testing.expectEqualStrings("alpine/inner.txt", u.ui.prompt.text());
    try u.key(.enter); // the completed path is opened
    try std.testing.expect(!u.ui.prompt.open);
    try std.testing.expect(std.mem.endsWith(u8, u.fx.rt.currentPath().?, "/alpine/inner.txt"));
}

test "the list takes rows from the text area, and it is gone with the prompt, and the prompts that are not paths have none" {
    const gpa = std.testing.allocator;
    var u: UiFx = undefined;
    try u.init();
    defer u.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try u.ui.prompt.show(gpa, .open_path, "al");
    try std.testing.expect(try u.ui.overlayRows(arena, &u.fx.rt, 20) > 0); // hosts keep the caret's line above it
    try u.key(.escape);
    try std.testing.expect(!u.ui.prompt.open);
    try std.testing.expectEqual(@as(usize, 0), try u.ui.overlayRows(arena, &u.fx.rt, 20));

    try u.ui.prompt.show(gpa, .find, "al"); // not a path
    try std.testing.expectEqualStrings("", try u.rows(arena));
    try std.testing.expectEqual(@as(usize, 0), try u.ui.overlayRows(arena, &u.fx.rt, 20));
    try u.key(.tab); // and Tab does nothing there
    try std.testing.expectEqualStrings("al", u.ui.prompt.text());
}

test "change root and save as: change root suggests directories only; save as suggests files and directories" {
    const gpa = std.testing.allocator;
    var u: UiFx = undefined;
    try u.init();
    defer u.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try u.ui.prompt.show(gpa, .set_root, "");
    try std.testing.expectEqualStrings("alpine/|zeta/", try u.rows(arena));
    try u.key(.{ .text = "ze" });
    try u.key(.tab);
    try std.testing.expectEqualStrings("zeta/", u.ui.prompt.text());
    try u.key(.escape);

    try u.ui.prompt.show(gpa, .save_as, "be");
    try std.testing.expectEqualStrings("beta.txt", try u.rows(arena));
    try u.key(.tab);
    try std.testing.expectEqualStrings("beta.txt", u.ui.prompt.text());
}

test "the file browser's filter completes with Tab: a file fills the filter, a directory is entered, several extend to what they share and then cycle the selection" {
    const gpa = std.testing.allocator;
    var u: UiFx = undefined;
    try u.init();
    defer u.deinit();
    try u.ui.openFilePicker(gpa, &u.fx.rt);
    try u.key(.{ .text = "be" });
    try u.key(.tab);
    try std.testing.expectEqualStrings("beta.txt", u.ui.files.filter.items);

    u.ui.files.hide(gpa);
    try u.ui.openFilePicker(gpa, &u.fx.rt);
    try u.key(.{ .text = "al" });
    try u.key(.tab);
    try std.testing.expectEqualStrings("alp", u.ui.files.filter.items); // what alpine/ and alpha.txt share
    try u.key(.tab); // nothing to add: the selection moves on to the next row instead
    try std.testing.expectEqualStrings("alp", u.ui.files.filter.items);
    try std.testing.expectEqual(@as(usize, 1), u.ui.files.selected);

    u.ui.files.hide(gpa);
    try u.ui.openFilePicker(gpa, &u.fx.rt);
    try u.key(.{ .text = "ze" });
    try u.key(.tab); // a single directory: it is entered, and the filter starts over
    try std.testing.expect(std.mem.endsWith(u8, u.ui.files.dir, "/zeta"));
    try std.testing.expectEqualStrings("", u.ui.files.filter.items);
}

test "a completion's prefix ignores case beyond ASCII" {
    try std.testing.expect(startsWithIgnoreCase("Ñandú", "ñan"));
    try std.testing.expect(!startsWithIgnoreCase("n", "ñ"));
}
