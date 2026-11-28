//! The lists a host draws at the bottom of the text area: the which-key list, the buffer picker, the file picker and the fuzzy
//! list (palette, quick open). They all have one shape: a header, rows (a text, maybe a dimmed detail after it, a style), the selected
//! row, a note for when there is none, and a window of rows that scrolls so the selected one is shown. This module builds that shape from
//! the shared state, so a host has one function that draws an `Overlay` instead of one per list, and the two hosts cannot disagree on
//! what a list says. Pure: strings are allocated from the `frame` allocator the host resets after each render.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const guards = @import("guards.zig");
const file_info = @import("file_info.zig");

pub const Style = enum {
    normal,
    /// Does not apply right now (an action the buffer cannot run).
    dim,
    /// Stands out: a directory in the file picker.
    emphasis,
};

pub const Row = struct {
    /// Shown as is, with its leading space.
    text: []const u8,
    /// Shown after the text, two spaces on, dimmed. Empty for none.
    detail: []const u8 = "",
    style: Style = .normal,
};

/// How many rows the fuzzy list (palette, quick open) is tall, however many match: the height does not change as the query narrows it.
pub const finder_rows = 12;

pub const Overlay = struct {
    /// The title bar, with its leading space.
    header: []const u8,
    rows: []const Row,
    /// The index into `rows` of the selected row, if the list has a selection.
    selected: ?usize = null,
    /// Shown dimmed in place of the rows when there are none.
    empty: []const u8 = "",
    /// The list is exactly this many rows tall (blank rows below the real ones or the note; the rows scroll when there are more), so it
    /// does not jump about as typing narrows it. 0 for a list that is as tall as its rows.
    fixed_rows: usize = 0,

    /// How many lines the list takes (the header and the rows, or the note) in a text area that fits `fit` lines. 0 when `fit` is 0:
    /// there is no room even for the header.
    pub fn height(ov: Overlay, fit: usize) usize {
        const body = if (ov.fixed_rows > 0) ov.fixed_rows else if (ov.rows.len == 0 and ov.empty.len == 0) 0 else @max(ov.rows.len, 1);
        return @min(body + 1, fit);
    }

    /// The first row shown when `visible` rows are: the window scrolls just far enough to show the selected row. A selection past the
    /// end is clamped to the last row, so the result is always a valid start for `rows[first..]` (0 for an empty list).
    pub fn first(ov: Overlay, visible: usize) usize {
        if (ov.rows.len == 0) return 0;
        const s = @min(ov.selected orelse return 0, ov.rows.len -| 1);
        return if (s >= visible) s + 1 - visible else 0;
    }
};

/// The which-key list for the chord in progress: the header is ` Alt+K` and the names of the menus entered so far, each after ` › `; a row is `  {key}  {label}`
/// and ` >` after it for a menu; a row whose action does not apply now (`rt.available`) is `.dim`. The selection is `chord.selection()`; the header
/// ends `   Up/Down, Enter, Esc`, as the buffer picker's does.
///
/// A row's `detail` says what pressing it does: an editor action's catalog description, a shell action's
/// `keymap.shellDescription`, and for a menu the labels of its entries, in order, joined with `, ` (what is in it). An action
/// with a direct key (`lookup` in `shortcuts`) shows it before the description: `{keys}  {description}`. The
/// text of every row of a menu is padded to the width of the longest, so the detail column starts in one place; the
/// marker and the label stay at the start of the row.
pub fn whichKey(frame: std.mem.Allocator, rt: *const editor.Runtime, chord: *const keymap.Chord, shortcuts: []const keymap.Shortcut) !Overlay {
    var header: std.ArrayList(u8) = .empty;
    try header.appendSlice(frame, " Alt+K");
    for (0..chord.path().len) |level| {
        try header.appendSlice(frame, " › ");
        try header.appendSlice(frame, keymap.labelOf(chord.entered(level)));
    }
    try header.appendSlice(frame, "   Up/Down, Enter, Esc");
    const entries = chord.entries();
    const rows = try frame.alloc(Row, entries.len);
    var width: usize = 0;
    for (entries) |e| width = @max(width, rowTextLen(e));
    for (entries, rows) |e, *row| {
        row.* = .{
            .text = try rowText(frame, e, width),
            .detail = switch (e.node) {
                .menu => |sub| try menuDetail(frame, sub),
                .run => |b| blk: {
                    const description = switch (b) {
                        .editor => |id| if (editor.actions.byId(id)) |a| a.description else "",
                        .shell => |s| keymap.shellDescription(s),
                    };
                    const keys = keymap.shortcuts.lookup(shortcuts, b) orelse break :blk description;
                    break :blk try std.fmt.allocPrint(frame, "{s}  {s}", .{ keys, description });
                },
            },
            .style = if (keymap.actionOf(e)) |a| (if (guards.applies(rt, a)) .normal else .dim) else .normal,
        };
    }
    return .{ .header = header.items, .rows = rows, .selected = chord.selection() };
}

/// The text of a which-key row without its padding: `  {key}  {label}` and ` >` for a menu.
fn rowTextLen(e: keymap.Entry) usize {
    const marker: usize = if (e.node == .menu) 2 else 0;
    return 2 + 1 + 2 + keymap.labelOf(e).len + marker;
}

/// The text of a which-key row, padded with spaces to `width` so the detail column lines up.
fn rowText(frame: std.mem.Allocator, e: keymap.Entry, width: usize) ![]const u8 {
    const text = try frame.alloc(u8, width);
    const shown = try std.fmt.bufPrint(text, "  {c}  {s}{s}", .{ e.key, keymap.labelOf(e), if (e.node == .menu) " >" else "" });
    @memset(text[shown.len..], ' ');
    return text;
}

/// What a menu holds: the labels of its entries, in order, joined with `, `.
fn menuDetail(frame: std.mem.Allocator, menu: []const keymap.Entry) ![]const u8 {
    var detail: std.ArrayList(u8) = .empty;
    for (menu, 0..) |e, i| {
        if (i > 0) try detail.appendSlice(frame, ", ");
        try detail.appendSlice(frame, keymap.labelOf(e));
    }
    return detail.items;
}

/// The buffer picker: the header ` Buffers   Up/Down, Enter, Esc`; a row is ` {name}`, ` *` after it when modified, then `  {n} lines`, then
/// `  (current)` for the current buffer. The selection is `p.selected`.
pub fn picker(frame: std.mem.Allocator, p: *const keymap.Picker) !Overlay {
    const rows = try frame.alloc(Row, p.items.len);
    for (p.items, rows) |item, *row| {
        row.* = .{ .text = try std.fmt.allocPrint(frame, " {s}{s}  {d} lines{s}", .{
            item.name,
            if (item.dirty) " *" else "",
            item.lines,
            if (item.current) "  (current)" else "",
        }) };
    }
    return .{ .header = " Buffers   Up/Down, Enter, Esc", .rows = rows, .selected = p.selected };
}

/// The fuzzy list. The header is ` {title}  {query}   {shown}/{all}   Up/Down, Enter, Esc` (how many of all the items match). A row is
/// ` {label}`; with no match `empty` is ` nothing matches`. The list is `finder_rows` tall (`fixed_rows`), so its height does not change as
/// the query narrows it; all the matching rows are handed out and the host scrolls to the selected one.
///
/// When any item has keys the list has a keys column: every row's text is padded with spaces to the width of the longest label of *all*
/// the items (not just the shown ones, so the columns do not move as the query narrows the list), and a row's `detail` is its keys padded
/// to the width of the longest keys, then two spaces, then the item's detail (nothing after the keys when it has none; no trailing
/// spaces). When no item has keys (quick open) nothing is padded and the detail is the item's.
pub fn finder(frame: std.mem.Allocator, f: *const keymap.Finder) !Overlay {
    var width: usize = 0; // the longest label of all the items
    var keys_width: usize = 0; // the longest keys of all the items
    var keys_column = false;
    for (f.items.items) |item| {
        width = @max(width, item.label.len);
        keys_width = @max(keys_width, item.keys.len);
        if (item.keys.len > 0) keys_column = true;
    }

    const rows = try frame.alloc(Row, f.count());
    for (rows, 0..) |*row, i| {
        const item = f.at(i) orelse unreachable; // cannot happen: `count` is `shown`'s length
        row.* = .{
            .text = try finderText(frame, item.label, width, keys_column),
            .detail = try finderDetail(frame, item, keys_width, keys_column),
        };
    }
    return .{
        .header = try std.fmt.allocPrint(frame, " {s}  {s}   {d}/{d}   Up/Down, Enter, Esc", .{
            f.title,
            f.query.items,
            f.count(),
            f.items.items.len,
        }),
        .rows = rows,
        .selected = f.selected,
        .empty = " nothing matches",
        .fixed_rows = finder_rows,
    };
}

/// A fuzzy list row's text: ` {label}`, padded with spaces to `width` when the list has a keys column (so the detail column starts in one
/// place); nothing is padded otherwise (quick open).
fn finderText(frame: std.mem.Allocator, label: []const u8, width: usize, keys_column: bool) ![]const u8 {
    if (!keys_column) return std.fmt.allocPrint(frame, " {s}", .{label});
    const text = try frame.alloc(u8, 1 + width);
    text[0] = ' ';
    @memcpy(text[1..][0..label.len], label);
    @memset(text[1 + label.len ..], ' ');
    return text;
}

/// A fuzzy list row's detail: with a keys column, the keys padded to `keys_width`, two spaces, then the item's detail; the keys alone when
/// the item has no detail (nothing after the keys, no trailing spaces). Without a keys column, the item's detail as it is.
fn finderDetail(frame: std.mem.Allocator, item: keymap.FinderItem, keys_width: usize, keys_column: bool) ![]const u8 {
    if (!keys_column) return item.detail;
    if (item.detail.len == 0) return item.keys;
    const detail = try frame.alloc(u8, keys_width + 2 + item.detail.len);
    @memset(detail[0..keys_width], ' ');
    @memcpy(detail[0..item.keys.len], item.keys);
    detail[keys_width] = ' ';
    detail[keys_width + 1] = ' ';
    @memcpy(detail[keys_width + 2 ..], item.detail);
    return detail;
}

/// The longest name the file picker's columns make room for.
const name_column_max = 40;

/// The characters of a file picker row's name, the `/` of a directory included.
fn shownLen(item: keymap.FilePicker.Item) usize {
    return (std.unicode.utf8CountCodepoints(item.name) catch item.name.len) + @intFromBool(item.kind == .directory);
}

/// The file picker: the header ` Open  {dir}/  {filter}` where `{dir}` is `.` for the root and else `rt.nameFor(fp.dir)`; a row is ` {name}`
/// with `/` after a directory's, `.emphasis` for a directory, and as its detail the size (`-` for a directory, right aligned) and the time of
/// the last change in `fp.zone` (UTC without one); the names are padded so the column starts in one place (a name longer than
/// `name_column_max` characters pushes its own). `..` has no detail. The selection is `fp.selected`. With nothing shown `empty` is
/// ` nothing matches: Enter makes a new file with this name` when something is typed and ` empty` when not.
pub fn filePicker(frame: std.mem.Allocator, rt: *const editor.Runtime, fp: *const keymap.FilePicker) !Overlay {
    const shown_dir = if (std.mem.eql(u8, fp.dir, rt.root)) "." else rt.nameFor(fp.dir);
    const rows = try frame.alloc(Row, fp.shown.items.len);
    var width: usize = 0;
    for (fp.shown.items) |item| width = @max(width, @min(shownLen(item), name_column_max));
    for (fp.shown.items, rows) |item, *row| {
        const directory = item.kind == .directory;
        var text: std.ArrayList(u8) = .empty;
        try text.append(frame, ' ');
        try text.appendSlice(frame, item.name);
        if (directory) try text.append(frame, '/');
        var detail: []const u8 = "";
        if (item.modified) |modified| {
            try text.appendNTimes(frame, ' ', width -| shownLen(item));
            const size = if (directory or item.size == null) "-" else try file_info.formatSize(frame, item.size.?);
            detail = try std.fmt.allocPrint(frame, "{s: >8}  {s}", .{ size, try file_info.formatTime(frame, modified, fp.zone) });
        }
        row.* = .{ .text = text.items, .detail = detail, .style = if (directory) .emphasis else .normal };
    }
    return .{
        .header = try std.fmt.allocPrint(frame, " Open  {s}/  {s}", .{ shown_dir, fp.filter.items }),
        .rows = rows,
        .selected = fp.selected,
        .empty = if (fp.filter.items.len > 0)
            " nothing matches: Enter makes a new file with this name"
        else
            " empty",
    };
}

test "height and first: the header and the rows, at most what fits, and the window follows the selection" {
    const rows = [_]Row{ .{ .text = " a" }, .{ .text = " b" }, .{ .text = " c" }, .{ .text = " d" } };
    var ov: Overlay = .{ .header = " H", .rows = &rows, .selected = 0 };
    try std.testing.expectEqual(@as(usize, 5), ov.height(20));
    try std.testing.expectEqual(@as(usize, 3), ov.height(3));
    try std.testing.expectEqual(@as(usize, 0), ov.first(2));
    ov.selected = 3;
    try std.testing.expectEqual(@as(usize, 2), ov.first(2)); // rows 2 and 3 are shown
    try std.testing.expectEqual(@as(usize, 0), ov.first(4));
    ov.selected = 9; // past the end: clamped to the last row
    try std.testing.expectEqual(@as(usize, 2), ov.first(2));
    try std.testing.expectEqual(@as(usize, 0), ov.first(4));
    ov.selected = null;
    try std.testing.expectEqual(@as(usize, 0), ov.first(1));
    const none: Overlay = .{ .header = " H", .rows = &.{}, .empty = " nothing" };
    try std.testing.expectEqual(@as(usize, 2), none.height(20)); // the header and the note
    try std.testing.expectEqual(@as(usize, 0), none.height(0)); // no room at all
    const empty_selected: Overlay = .{ .header = " H", .rows = &.{}, .selected = 5 };
    try std.testing.expectEqual(@as(usize, 0), empty_selected.first(0));
}

fn arenaFor(gpa: std.mem.Allocator) std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(gpa);
}

test "which-key: the keys so far in the header, a row per key, a menu marked, what does not apply dimmed" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var chord: keymap.Chord = .{};
    chord.begin();
    const top = try whichKey(arena.allocator(), &rt, &chord, &.{});
    try std.testing.expectEqualStrings(" Alt+K   Up/Down, Enter, Esc", top.header);
    try std.testing.expectEqual(@as(?usize, 0), top.selected); // the first row, until an arrow moves it
    var found_menu = false;
    for (top.rows) |r| {
        if (std.mem.startsWith(u8, r.text, "  t  text >")) found_menu = true; // padded after the marker
    }
    try std.testing.expect(found_menu);
    try std.testing.expectEqual(@as(usize, keymap.root.len), top.rows.len);

    _ = chord.press('t');
    const text = try whichKey(arena.allocator(), &rt, &chord, &.{});
    try std.testing.expectEqualStrings(" Alt+K › text   Up/Down, Enter, Esc", text.header);
    try std.testing.expectEqual(@as(usize, 7), text.rows.len);
    try std.testing.expect(std.mem.startsWith(u8, text.rows[0].text, "  c  case >"));

    _ = chord.press('c');
    const sub = try whichKey(arena.allocator(), &rt, &chord, &.{});
    try std.testing.expectEqualStrings(" Alt+K › text › case   Up/Down, Enter, Esc", sub.header);
    try std.testing.expectEqual(@as(usize, 3), sub.rows.len);
    try std.testing.expect(std.mem.startsWith(u8, sub.rows[0].text, "  u  "));
    for (sub.rows) |r| try std.testing.expectEqual(Style.dim, r.style); // changing case needs a selection, and there is none
}

test "which-key: the columns line up, an action shows its description, a menu what is in it" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var chord: keymap.Chord = .{};
    chord.begin();
    const top = try whichKey(arena.allocator(), &rt, &chord, &.{});

    // one width for the text of every row of a menu, so the detail column starts in one place (the hosts put it two cells after the text)
    for (top.rows) |r| try std.testing.expectEqual(top.rows[0].text.len, r.text.len);
    // the marker and the label come first, the padding after: a row still starts `  k  label` (and ` >` for a menu)
    var seen_text = false;
    var seen_goto = false;
    var seen_select = false;
    var seen_quit = false;
    for (top.rows, 0..) |r, i| {
        const key = keymap.root[i].key;
        if (key == 't') {
            seen_text = true;
            try std.testing.expect(std.mem.startsWith(u8, r.text, "  t  text >"));
            try std.testing.expect(std.mem.startsWith(u8, r.detail, "case, sort lines, sequence")); // what is in it, by label
        }
        if (key == 'g') {
            seen_goto = true;
            try std.testing.expectEqualStrings(keymap.shellDescription(.goto_line), r.detail); // a shell action's
        }
        if (key == 'v') {
            seen_select = true;
            try std.testing.expectEqualStrings(editor.actions.byId("select.toggle_mode").?.description, r.detail); // an editor action's
        }
        if (key == 'q') {
            seen_quit = true;
            try std.testing.expectEqualStrings(keymap.shellDescription(.quit), r.detail);
        }
    }
    try std.testing.expect(seen_text and seen_goto and seen_select and seen_quit);

    // inside a menu too: the case menu's rows have descriptions and line up
    _ = chord.press('t');
    _ = chord.press('c');
    const sub = try whichKey(arena.allocator(), &rt, &chord, &.{});
    for (sub.rows) |r| {
        try std.testing.expectEqual(sub.rows[0].text.len, r.text.len);
        try std.testing.expect(r.detail.len > 0);
    }
    try std.testing.expectEqualStrings(editor.actions.byId("text.upper").?.description, sub.rows[0].detail);
}

test "which-key: an action that has a direct key shows it before its description" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    const table = [_]keymap.Shortcut{
        .{ .binding = .{ .editor = "history.undo" }, .keys = "Ctrl+Z" },
        .{ .binding = .{ .shell = .quit }, .keys = "Ctrl+Q" },
    };
    var chord: keymap.Chord = .{};
    chord.begin();
    const top = try whichKey(arena.allocator(), &rt, &chord, &table);
    for (top.rows, chord.entries()) |r, e| {
        if (e.key == 'q') try std.testing.expectEqualStrings("Ctrl+Q  Quit; asks about each unsaved buffer first.", r.detail);
        if (e.key == 't') try std.testing.expect(std.mem.startsWith(u8, r.detail, "case, sort lines")); // a menu has no key of its own
    }

    _ = chord.press('e');
    const edit = try whichKey(arena.allocator(), &rt, &chord, &table);
    var seen_undo = false;
    for (edit.rows, chord.entries()) |r, e| {
        if (e.key == 'u') {
            seen_undo = true;
            const undo = editor.actions.byId("history.undo").?;
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena.allocator(), "Ctrl+Z  {s}", .{undo.description}), r.detail);
        }
        if (e.key == 'c') try std.testing.expectEqualStrings(keymap.shellDescription(.copy), r.detail); // no shortcut in this table: as it was
    }
    try std.testing.expect(seen_undo);
}

test "buffer picker: name, modified mark, lines, current" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello\nworld");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var p: keymap.Picker = .{};
    defer p.hide(gpa);
    p.show(gpa, try rt.buffers(gpa));
    const ov = try picker(arena.allocator(), &p);
    try std.testing.expectEqualStrings(" Buffers   Up/Down, Enter, Esc", ov.header);
    try std.testing.expectEqual(@as(usize, 1), ov.rows.len);
    try std.testing.expectEqualStrings(" t  2 lines  (current)", ov.rows[0].text);
    try std.testing.expectEqual(@as(?usize, 0), ov.selected);
    try rt.run(.{ .insert = "x" });
    p.hide(gpa);
    p.show(gpa, try rt.buffers(gpa));
    const dirty = try picker(arena.allocator(), &p);
    try std.testing.expectEqualStrings(" t *  2 lines  (current)", dirty.rows[0].text);
}

test "fuzzy list: the title, the query and the count in the header, the label and the detail in a row, a note when nothing matches" {
    const gpa = std.testing.allocator;
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var f: keymap.Finder = .{};
    defer f.hide(gpa);
    try f.show(gpa, "Commands", &.{
        .{ .label = "Select all", .keys = "Ctrl+A, Alt+K e a", .detail = "Select the whole text." },
        .{ .label = "Undo", .keys = "Ctrl+Z", .detail = "Undo." },
        .{ .label = "Quit", .detail = "Leave." },
    });
    const all = try finder(arena.allocator(), &f);
    try std.testing.expectEqualStrings(" Commands     3/3   Up/Down, Enter, Esc", all.header);
    try std.testing.expectEqual(@as(usize, 3), all.rows.len);
    // the label column and the keys column are as wide as the longest of all the items
    try std.testing.expectEqualStrings(" Select all", all.rows[0].text);
    try std.testing.expectEqualStrings("Ctrl+A, Alt+K e a  Select the whole text.", all.rows[0].detail);
    try std.testing.expectEqualStrings(" Undo      ", all.rows[1].text);
    try std.testing.expectEqualStrings("Ctrl+Z             Undo.", all.rows[1].detail);
    try std.testing.expectEqualStrings(" Quit      ", all.rows[2].text);
    try std.testing.expectEqualStrings("                   Leave.", all.rows[2].detail);
    try std.testing.expectEqual(@as(?usize, 0), all.selected);
    try std.testing.expectEqual(@as(usize, keymap.overlay.finder_rows), all.fixed_rows);

    try f.typeText(gpa, "und");
    const one = try finder(arena.allocator(), &f);
    try std.testing.expectEqualStrings(" Commands  und   1/3   Up/Down, Enter, Esc", one.header);
    try std.testing.expectEqual(@as(usize, 1), one.rows.len);
    try std.testing.expectEqualStrings(" Undo      ", one.rows[0].text); // still padded to the same width
    try std.testing.expectEqualStrings("Ctrl+Z             Undo.", one.rows[0].detail);

    try f.typeText(gpa, "zzz");
    const none = try finder(arena.allocator(), &f);
    try std.testing.expectEqual(@as(usize, 0), none.rows.len);
    try std.testing.expectEqualStrings(" nothing matches", none.empty);
    try std.testing.expectEqualStrings(" Commands  undzzz   0/3   Up/Down, Enter, Esc", none.header);
}

test "fuzzy list without keys (quick open): nothing is padded and the detail is the item's" {
    const gpa = std.testing.allocator;
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var f: keymap.Finder = .{};
    defer f.hide(gpa);
    try f.show(gpa, "Open", &.{ .{ .label = "src/main.zig" }, .{ .label = "a.zig", .detail = "x" } });
    const ov = try finder(arena.allocator(), &f);
    try std.testing.expectEqualStrings(" src/main.zig", ov.rows[0].text);
    try std.testing.expectEqualStrings(" a.zig", ov.rows[1].text);
    try std.testing.expectEqualStrings("x", ov.rows[1].detail);
}

test "a fuzzy list keeps its height as the query narrows it" {
    const rows = [_]Row{ .{ .text = " a" }, .{ .text = " b" } };
    const ov: Overlay = .{ .header = " H", .rows = &rows, .fixed_rows = 5 };
    try std.testing.expectEqual(@as(usize, 6), ov.height(30)); // the header and five rows, two of them real
    try std.testing.expectEqual(@as(usize, 4), ov.height(4)); // never more than fits
    const many = [_]Row{ .{ .text = " a" }, .{ .text = " b" }, .{ .text = " c" } };
    const big: Overlay = .{ .header = " H", .rows = &many, .fixed_rows = 2 };
    try std.testing.expectEqual(@as(usize, 3), big.height(30)); // more rows than that: the list scrolls, it does not grow
    const none: Overlay = .{ .header = " H", .rows = &.{}, .empty = " no", .fixed_rows = 5 };
    try std.testing.expectEqual(@as(usize, 6), none.height(30)); // the note is in a list of the same height
}

test "the palette is as tall with no match as with every action" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);
    try ui.openPalette(gpa, &rt);
    const full = try ui.overlay(arena.allocator(), &rt);
    try std.testing.expectEqual(@as(usize, keymap.overlay.finder_rows + 1), full.?.height(50));
    try ui.finder.typeText(gpa, "zzzzz");
    const none = try ui.overlay(arena.allocator(), &rt);
    try std.testing.expectEqual(@as(usize, keymap.overlay.finder_rows + 1), none.?.height(50));
    try ui.finder.clearQuery(gpa);
    try ui.finder.typeText(gpa, "select all");
    const one = try ui.overlay(arena.allocator(), &rt);
    try std.testing.expectEqual(@as(usize, keymap.overlay.finder_rows + 1), one.?.height(50));
}

test "file picker: the directory and the filter in the header, a slash after a directory, the notes for no rows" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var fp: keymap.FilePicker = .{};
    defer fp.hide(gpa);
    try std.testing.expect(try fp.show(gpa, &rt, "."));
    const ov = try filePicker(arena.allocator(), &rt, &fp);
    try std.testing.expectEqualStrings(" Open  ./  ", ov.header);
    var saw_dir = false;
    var saw_file = false;
    for (ov.rows) |r| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, r.text, " "), " sub/")) {
            saw_dir = true;
            try std.testing.expectEqual(Style.emphasis, r.style);
        }
        if (std.mem.eql(u8, std.mem.trimEnd(u8, r.text, " "), " a.txt")) {
            saw_file = true;
            try std.testing.expectEqual(Style.normal, r.style);
        }
    }
    try std.testing.expect(saw_dir and saw_file);
    try std.testing.expectEqual(@as(?usize, fp.selected), ov.selected);

    try fp.type_(gpa, "zzz");
    const none = try filePicker(arena.allocator(), &rt, &fp);
    try std.testing.expectEqual(@as(usize, 0), none.rows.len);
    try std.testing.expectEqualStrings(" nothing matches: Enter makes a new file with this name", none.empty);
}

test "the Ui hands out the list that is open: files, then the fuzzy list, then the buffers, then the chord; none otherwise" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);
    try std.testing.expect((try ui.overlay(arena.allocator(), &rt)) == null);
    ui.chord.begin();
    try std.testing.expectEqualStrings(" Alt+K   Up/Down, Enter, Esc", (try ui.overlay(arena.allocator(), &rt)).?.header);
    try ui.openPalette(gpa, &rt);
    try std.testing.expect(std.mem.startsWith(u8, (try ui.overlay(arena.allocator(), &rt)).?.header, " "));
    try std.testing.expect(!std.mem.startsWith(u8, (try ui.overlay(arena.allocator(), &rt)).?.header, " Alt+K"));
}

test "file picker rows: the size and the time of change in a column, a dash for a folder's size, nothing for `..`" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "año-long-name.txt", .data = "12345" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var arena = arenaFor(gpa);
    defer arena.deinit();
    var fp: keymap.FilePicker = .{};
    defer fp.hide(gpa);
    try std.testing.expect(try fp.show(gpa, &rt, "."));
    const ov = try filePicker(arena.allocator(), &rt, &fp);
    try std.testing.expectEqualStrings("", ov.rows[0].detail);
    try std.testing.expect(std.mem.startsWith(u8, ov.rows[1].detail, "       -  ")); // right aligned in eight
    try std.testing.expect(std.mem.startsWith(u8, ov.rows[2].detail, "     5 B  "));
    try std.testing.expectEqual(@as(usize, 8 + 2 + 16), ov.rows[2].detail.len);
    // the column starts in one place: equal widths in characters
    const wide = try std.unicode.utf8CountCodepoints(ov.rows[2].text);
    try std.testing.expectEqual(wide, try std.unicode.utf8CountCodepoints(ov.rows[1].text));
}
