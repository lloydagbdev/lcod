//! What the status bar says, as styled parts, for both hosts: the text and which tone each piece has. A host maps a tone to its own
//! colours (a terminal style, a window colour) and draws the parts one after another, so the two editors say the same words in the same
//! places and cannot drift apart. The pane's bar and the window's bar are two functions here (`pane`, `global`).
const std = @import("std");
const editor = @import("editor");

/// How a piece of the bar is to look. `plain` is the bar's ordinary text; the badges are small labels that say a state is on.
pub const Tone = enum {
    plain,
    /// The file's name.
    name,
    /// Quiet: the branch, the buffer's number, the place in the file.
    dim,
    /// The modified mark and the search count: something to notice, not a problem.
    notice,
    /// The conflict flag, and an error.
    bad,
    /// A warning.
    warn,
    /// An information or a hint.
    info,
    badge_select,
    badge_rec,
    badge_leader,
    badge_carets,
    /// Programs are attached to the editor through its listener (`--listen`): the one thing in the bar a user must not miss.
    badge_listen,
    /// A message of the editor's own (saved, not found, ...), shown instead of the place.
    message,
};

pub const Part = struct {
    text: []const u8,
    tone: Tone,
};

/// The first line of `s`.
pub fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

/// The strongest diagnostic on a line: errors before warnings before info and hints, `null` when there is none. Both hosts mark such a line
/// in the gutter.
pub fn strongestDiagnostic(decorations: []const editor.Decoration) ?editor.DecorationKind {
    var best: ?editor.DecorationKind = null;
    var best_rank: u8 = 0;
    for (decorations) |d| {
        const rank: u8 = switch (d.kind) {
            .diagnostic_error => 4,
            .diagnostic_warning => 3,
            .diagnostic_info => 2,
            .diagnostic_hint => 1,
            else => 0,
        };
        if (rank > best_rank) {
            best_rank = rank;
            best = d.kind;
        }
    }
    return best;
}

/// The word for a diagnostic's kind.
pub fn diagnosticWord(kind: editor.DecorationKind) []const u8 {
    return switch (kind) {
        .diagnostic_error => "error",
        .diagnostic_warning => "warning",
        .diagnostic_info => "info",
        else => "hint",
    };
}

/// What the bar says of the editor's listener (`lcod --listen`). The host fills it from what it listens with; the default is a host that does not.
pub const Listener = struct {
    listening: bool = false,
    /// It listens and turns every new connection away (the user disconnected the agents): `Alt+K i r` lets them in again.
    paused: bool = false,
    /// How many programs are attached, and their names joined with ", " (for display only: a program names itself).
    peers: usize = 0,
    names: []const u8 = "",
    /// Proposals of agents waiting for the user (`Alt+K i v` shows the oldest).
    proposals: usize = 0,
};

/// The most of the peers' names the bar shows: the rest is left out, not cut in the middle of a name.
pub const max_names_shown: usize = 40;

/// Who is attached, first among the global bar's states (a long message, or a narrow window, must not push it out of sight): nothing for a host that
/// does not listen, `listening`, `listening (paused)`, or `AGENTS {n}: {names}` in a tone that is noticed, since attached programs read the buffers.
fn listening(frame: std.mem.Allocator, right: *std.ArrayList(Part), listener: Listener) !void {
    if (!listener.listening) return;
    if (listener.proposals > 0) {
        try state(frame, right, .notice, try std.fmt.allocPrint(frame, "{d} proposal{s}: Alt+K i v", .{ listener.proposals, if (listener.proposals == 1) "" else "s" }));
    }
    if (listener.paused) return state(frame, right, .notice, "listening (paused)");
    if (listener.peers == 0) return state(frame, right, .dim, "listening");
    const names = shown(listener.names);
    try state(frame, right, .badge_listen, try std.fmt.allocPrint(frame, "AGENTS {d}: {s}{s}", .{ listener.peers, names, if (names.len < listener.names.len) ", ..." else "" }));
}

/// The names that fit `max_names_shown`, whole names only.
fn shown(names: []const u8) []const u8 {
    if (names.len <= max_names_shown) return names;
    const cut = std.mem.lastIndexOf(u8, names[0..max_names_shown], ", ") orelse return names[0..0];
    return names[0..cut];
}

/// A bar with a left side and a right side: the host draws `left` from the left edge and `right` ending at the right edge (the parts carry their own margins: a space first on the
/// left, a space last on the right), and cuts the left side when the two do not fit, never the right.
pub const Bar = struct {
    left: []const Part,
    right: []const Part,
};

/// Where the view is: `All` when every line is in it, `Top` and `Bot` at the ends, else the share of the lines outside the view that are above.
/// Always three cells (` 7%`, `45%`), so what is left of it on the bar does not shift while the view scrolls.
pub fn scrollPlace(frame: std.mem.Allocator, top: usize, visible: usize, total: usize) ![]const u8 {
    const above = top == 0;
    const below = top +| visible >= total;
    if (above) return if (below) "All" else "Top";
    if (below) return "Bot";
    // not at either end, so there are lines outside the view: `total - visible` is above zero and `top` below it
    return std.fmt.allocPrint(frame, "{d:>2}%", .{@as(u128, top) * 100 / (total - visible)});
}

/// The bar of one pane, which says only what the pane owns: on the left the file's name (`snap.name`: the path relative to the root), the modified mark and the changed-on-disk flag;
/// on the right the caret's place and the number of lines, then what seldom changes, so that only the place moves as its digits do: `not UTF-8` (only then), the language,
/// the line ending and the tab width; last `scrollPlace`. `{line}:{col}  {total} lines  {language}  {LF|CRLF}  Tab {n}  {where}` (1-based). A host never cuts the right side, so when the two sides do not fit `width`
/// cells the tab width is left out, then the language, then the line ending; `not UTF-8` and the place stay. What is left out is decided with room kept for the modified mark and
/// for a place at any line and a three-digit column, so that typing and moving do not make a field come and go. Allocated from `frame`.
pub fn pane(frame: std.mem.Allocator, snap: *const editor.Snapshot, width: usize) !Bar {
    var left: std.ArrayList(Part) = .empty;
    try left.append(frame, .{ .text = " ", .tone = .plain });
    try left.append(frame, .{ .text = snap.name, .tone = .name });
    if (snap.dirty) try left.append(frame, .{ .text = "*", .tone = .notice });
    if (snap.conflict) try left.append(frame, .{ .text = " [CHANGED ON DISK]", .tone = .bad });

    const pos = snap.position;
    const place = try std.fmt.allocPrint(frame, "{d}:{d}  {d} lines", .{ pos.line + 1, pos.col + 1, snap.total_lines });
    const where = try scrollPlace(frame, snap.top, snap.visible, snap.total_lines);
    const eol: []const u8 = if (snap.crlf) "CRLF" else "LF";
    const tab = try std.fmt.allocPrint(frame, "Tab {d}", .{snap.tab_width});

    // the cells the fit counts beyond what is on the bar now: the `*`, and the digits the place can still grow by
    const longest = 2 * std.fmt.count("{d}", .{snap.total_lines}) + std.fmt.count(":999  {s}", .{" lines"});
    const spare = @intFromBool(!snap.dirty) + (longest -| place.len);

    // What may be left out, and in which order: each step also leaves out what the steps before it did.
    var language = snap.language.len > 0;
    var ending = true;
    var tabs = true;
    var right: std.ArrayList(Part) = .empty;
    while (true) {
        right.clearRetainingCapacity();
        try fact(frame, &right, .dim, place);
        if (!snap.utf8) try fact(frame, &right, .warn, "not UTF-8");
        if (language) try fact(frame, &right, .dim, snap.language);
        if (ending) try fact(frame, &right, .dim, eol);
        if (tabs) try fact(frame, &right, .dim, tab);
        try fact(frame, &right, .dim, where);
        try right.append(frame, .{ .text = " ", .tone = .plain });
        if (cells(left.items) + cells(right.items) + spare <= width) break;
        if (tabs) {
            tabs = false;
        } else if (language) {
            language = false;
        } else if (ending) {
            ending = false;
        } else break;
    }
    return .{ .left = left.items, .right = right.items };
}

/// Two spaces (none before the first), then a fact about the pane's file.
fn fact(frame: std.mem.Allocator, parts: *std.ArrayList(Part), tone: Tone, text: []const u8) !void {
    if (parts.items.len > 0) try parts.append(frame, .{ .text = "  ", .tone = .plain });
    try parts.append(frame, .{ .text = text, .tone = tone });
}

/// The cells the parts take, one for each character (a wide character in a file's name counts short, which only means the name is cut a little).
fn cells(parts: []const Part) usize {
    var n: usize = 0;
    for (parts) |p| n += std.unicode.utf8CountCodepoints(p.text) catch p.text.len;
    return n;
}

/// `path` with the home folder written as `~`: `~` for the folder itself and `~/rest` under it; anything else, and any path when `home` is
/// empty or `/` (or ends in a separator that is not the whole of it), comes back as it is. Only whole path parts count (`/home/lloydx` is not
/// under `/home/lloyd`); `\` also separates on Windows paths. Allocated from `frame` (or `path` itself).
pub fn homeRelative(frame: std.mem.Allocator, path: []const u8, home: []const u8) ![]const u8 {
    // The home without its trailing separators, unless it is nothing but separators.
    var base = home;
    while (base.len > 0 and isSep(base[base.len - 1])) base = base[0 .. base.len - 1];
    if (base.len == 0) return path; // no home, or a home of `/` (`C:\` is `C:`, which still separates)
    if (!std.mem.startsWith(u8, path, base)) return path;
    const rest = path[base.len..];
    if (rest.len == 0) return try frame.dupe(u8, "~");
    if (!isSep(rest[0])) return path;
    const inner = std.mem.trimStart(u8, rest, "/\\");
    if (inner.len == 0) return try frame.dupe(u8, "~");
    return try std.fmt.allocPrint(frame, "~{s}", .{rest});
}

/// Whether `c` separates the parts of a path (`/`, and `\` on Windows paths; taking both everywhere keeps the two hosts' bars alike).
fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// The one bar of the window, for the focused pane's state and the editor as a whole: no name and no place (the pane's bar has them).
/// Left: the editor's own `message` when there is one, else the root folder with `home` as `~` and the branch after a colon (`~/code/lcod:dev`; the
/// folder alone when there is no branch, nothing when the snapshot has no root yet), the diagnostic under the caret (`error: ...`), and the debugger's line, each after four spaces.
/// Right, in this order, each after two spaces: `{n} carets`, `SELECT`, `REC`, `find {i}/{n}`, `[{i}/{n}]` (the buffer, when there are several), and `LEADER` while a chord is in
/// progress. Allocated from `frame`.
pub fn global(frame: std.mem.Allocator, snap: *const editor.Snapshot, message: []const u8, leader: bool, home: []const u8) !Bar {
    return globalWith(frame, snap, message, leader, home, .{});
}

/// `global` with what the editor's listener is doing (`Listener`).
pub fn globalWith(frame: std.mem.Allocator, snap: *const editor.Snapshot, message: []const u8, leader: bool, home: []const u8, listener: Listener) !Bar {
    var left: std.ArrayList(Part) = .empty;
    try left.append(frame, .{ .text = " ", .tone = .plain });
    if (message.len > 0) {
        try left.append(frame, .{ .text = message, .tone = .message });
    } else {
        if (snap.root.len > 0) {
            try left.append(frame, .{ .text = try homeRelative(frame, snap.root, home), .tone = .dim });
            if (snap.branch.len > 0) {
                try left.append(frame, .{ .text = ":", .tone = .dim });
                try left.append(frame, .{ .text = snap.branch, .tone = .dim });
            }
        } else if (snap.branch.len > 0) try left.append(frame, .{ .text = snap.branch, .tone = .dim });
        if (snap.diagnostic_kind) |kind| {
            if (left.items.len > 1) try left.append(frame, .{ .text = "    ", .tone = .plain });
            try left.append(frame, .{
                .text = try std.fmt.allocPrint(frame, "{s}: {s}", .{ diagnosticWord(kind), firstLine(snap.diagnostic_message) }),
                .tone = switch (kind) {
                    .diagnostic_error => .bad,
                    .diagnostic_warning => .warn,
                    else => .info,
                },
            });
        }
        if (snap.debug_message.len > 0) {
            if (left.items.len > 1) try left.append(frame, .{ .text = "    ", .tone = .plain });
            try left.append(frame, .{ .text = firstLine(snap.debug_message), .tone = .plain });
        }
    }
    var right: std.ArrayList(Part) = .empty;
    try listening(frame, &right, listener);
    if (snap.selection_count > 1) try state(frame, &right, .badge_carets, try std.fmt.allocPrint(frame, "{d} carets", .{snap.selection_count}));
    if (snap.selecting) try state(frame, &right, .badge_select, "SELECT");
    if (snap.recording) try state(frame, &right, .badge_rec, "REC");
    if (snap.search.active) try state(frame, &right, .notice, try std.fmt.allocPrint(frame, "find {d}/{d}", .{ snap.search.index, snap.search.count }));
    if (snap.buffer_count > 1) try state(frame, &right, .dim, try std.fmt.allocPrint(frame, "[{d}/{d}]", .{ snap.buffer_index + 1, snap.buffer_count }));
    if (leader) try state(frame, &right, .badge_leader, "LEADER");
    // The disk checks: a filled dot while the editor looks at the open files on disk, a hollow one while it does not.
    try state(frame, &right, .dim, if (snap.disk_checks) "●" else "○");
    try right.append(frame, .{ .text = " ", .tone = .plain });
    return .{ .left = left.items, .right = right.items };
}

/// Two spaces (none first on the bar), then a state's label.
fn state(frame: std.mem.Allocator, parts: *std.ArrayList(Part), tone: Tone, label: []const u8) !void {
    if (parts.items.len > 0) try parts.append(frame, .{ .text = "  ", .tone = .plain });
    try parts.append(frame, .{ .text = label, .tone = tone });
}

fn joined(a: std.mem.Allocator, parts: []const Part) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| try out.appendSlice(a, p.text);
    return out.toOwnedSlice(a);
}

fn hasTone(parts: []const Part, tone: Tone, text: []const u8) bool {
    for (parts) |p| if (p.tone == tone and std.mem.eql(u8, p.text, text)) return true;
    return false;
}

test "a gutter mark for a line with a diagnostic: the strongest one" {
    const none: []const editor.Decoration = &.{};
    try std.testing.expectEqual(@as(?editor.DecorationKind, null), strongestDiagnostic(none));
    const syntax_only: []const editor.Decoration = &.{.{ .start = 0, .end = 1, .kind = .syntax }};
    try std.testing.expectEqual(@as(?editor.DecorationKind, null), strongestDiagnostic(syntax_only));
    const mixed: []const editor.Decoration = &.{
        .{ .start = 0, .end = 1, .kind = .diagnostic_hint },
        .{ .start = 2, .end = 3, .kind = .diagnostic_error },
        .{ .start = 4, .end = 5, .kind = .diagnostic_warning },
    };
    try std.testing.expectEqual(@as(?editor.DecorationKind, .diagnostic_error), strongestDiagnostic(mixed));
    const weak: []const editor.Decoration = &.{ .{ .start = 0, .end = 1, .kind = .diagnostic_hint }, .{ .start = 2, .end = 3, .kind = .diagnostic_warning } };
    try std.testing.expectEqual(@as(?editor.DecorationKind, .diagnostic_warning), strongestDiagnostic(weak));
}

test "the pane's bar: the name and its marks on the left, the place and the lines on the right, and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "src/main.zig";
    snap.total_lines = 59;
    snap.visible = 59;
    snap.position = .{ .line = 11, .col = 5, .cell = 5, .byte_in_line = 5 };
    snap.branch = "dev";
    snap.selecting = true;
    snap.recording = true;
    snap.buffer_count = 3;
    snap.crlf = true;
    snap.diagnostic_kind = .diagnostic_error;
    snap.diagnostic_message = "boom";

    const wide = 200;
    const bar = try pane(a, &snap, wide);
    try std.testing.expectEqualStrings(" src/main.zig", try joined(a, bar.left)); // no branch, no badges, no diagnostic
    try std.testing.expectEqualStrings("12:6  59 lines  CRLF  Tab 4  All ", try joined(a, bar.right));
    try std.testing.expect(hasTone(bar.left, .name, "src/main.zig"));
    try std.testing.expect(hasTone(bar.right, .dim, "12:6  59 lines"));

    snap.dirty = true;
    snap.conflict = true;
    const marked = try pane(a, &snap, wide);
    try std.testing.expectEqualStrings(" src/main.zig* [CHANGED ON DISK]", try joined(a, marked.left));
    try std.testing.expect(hasTone(marked.left, .notice, "*") and hasTone(marked.left, .bad, " [CHANGED ON DISK]"));
}

test "the pane's bar: the file's facts, and what a narrow pane leaves out first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "a.zig"; // 6 cells with its margin
    snap.language = "Zig";
    snap.tab_width = 2;
    snap.total_lines = 3;
    snap.visible = 3;

    const spare = 3; // room kept for the `*` and for a longer column than `1`
    const all = "1:1  3 lines  Zig  LF  Tab 2  All ";
    try std.testing.expectEqualStrings(all, try joined(a, (try pane(a, &snap, 6 + all.len + spare)).right));
    const no_tab = "1:1  3 lines  Zig  LF  All ";
    try std.testing.expectEqualStrings(no_tab, try joined(a, (try pane(a, &snap, 6 + all.len + spare - 1)).right));
    const no_language = "1:1  3 lines  LF  All ";
    try std.testing.expectEqualStrings(no_language, try joined(a, (try pane(a, &snap, 6 + no_tab.len + spare - 1)).right));
    try std.testing.expectEqualStrings("1:1  3 lines  All ", try joined(a, (try pane(a, &snap, 0)).right));

    // at the width where everything just fits, neither a longer place nor the first edit makes a field go
    snap.total_lines = 3000;
    snap.visible = 3000;
    const fit = 6 + "1:1  3000 lines  Zig  LF  Tab 2  All ".len + 8; // `*`, three digits of the line, two of the column, and two to spare
    for ([_]usize{ 0, 8, 9, 2999 }) |line| {
        for ([_]bool{ false, true }) |dirty| {
            snap.position.line = line;
            snap.position.col = 120;
            snap.dirty = dirty;
            try std.testing.expect(std.mem.endsWith(u8, try joined(a, (try pane(a, &snap, fit)).right), "Zig  LF  Tab 2  All "));
        }
    }
    snap.position = .{ .line = 0, .col = 0, .cell = 0, .byte_in_line = 0 };
    snap.dirty = false;
    snap.total_lines = 3;
    snap.visible = 3;

    snap.utf8 = false;
    const bad = try pane(a, &snap, 0);
    try std.testing.expectEqualStrings("1:1  3 lines  not UTF-8  All ", try joined(a, bad.right)); // the warning stays
    try std.testing.expect(hasTone(bad.right, .warn, "not UTF-8"));
}

test "the global bar: the branch, the diagnostic and the debugger on the left; the states on the right; a message replaces the left" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "a.zig";

    const empty = try global(a, &snap, "", false, "");
    try std.testing.expectEqualStrings(" ", try joined(a, empty.left)); // nothing to say: no name, no place here
    try std.testing.expectEqualStrings("● ", try joined(a, empty.right)); // only the disk checks' dot

    snap.branch = "dev";
    snap.diagnostic_kind = .diagnostic_warning;
    snap.diagnostic_message = "unused\nsecond";
    snap.debug_message = "stopped at main\nmore";
    const left = try global(a, &snap, "", false, "");
    try std.testing.expectEqualStrings(" dev    warning: unused    stopped at main", try joined(a, left.left));
    try std.testing.expect(hasTone(left.left, .dim, "dev") and hasTone(left.left, .warn, "warning: unused"));

    snap.selection_count = 3;
    snap.selecting = true;
    snap.recording = true;
    snap.search = .{ .active = true, .count = 13, .index = 2 };
    snap.crlf = true; // the pane's bar says that, not this one
    snap.buffer_count = 2;
    snap.buffer_index = 1;
    const full = try global(a, &snap, "", true, "");
    try std.testing.expectEqualStrings("3 carets  SELECT  REC  find 2/13  [2/2]  LEADER  ● ", try joined(a, full.right));
    try std.testing.expect(hasTone(full.right, .badge_carets, "3 carets") and hasTone(full.right, .badge_leader, "LEADER"));
    try std.testing.expect(hasTone(full.right, .notice, "find 2/13"));

    const said = try global(a, &snap, "saved", false, "");
    try std.testing.expectEqualStrings(" saved", try joined(a, said.left)); // the message replaces the branch, the diagnostic and the debugger line
    try std.testing.expect(hasTone(said.left, .message, "saved"));
    try std.testing.expectEqualStrings("3 carets  SELECT  REC  find 2/13  [2/2]  ● ", try joined(a, said.right)); // and the states stay
}

test "homeRelative: the home folder is ~, only whole parts count, and without a home the path is as it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("~", try homeRelative(a, "/home/lloyd", "/home/lloyd"));
    try std.testing.expectEqualStrings("~/code/lcod", try homeRelative(a, "/home/lloyd/code/lcod", "/home/lloyd"));
    try std.testing.expectEqualStrings("~/code", try homeRelative(a, "/home/lloyd/code", "/home/lloyd/")); // a home with a trailing separator
    try std.testing.expectEqualStrings("/home/lloydx/code", try homeRelative(a, "/home/lloydx/code", "/home/lloyd")); // not a whole part
    try std.testing.expectEqualStrings("/home", try homeRelative(a, "/home", "/home/lloyd")); // above home
    try std.testing.expectEqualStrings("/srv/www", try homeRelative(a, "/srv/www", "/home/lloyd"));
    try std.testing.expectEqualStrings("/home/lloyd/code", try homeRelative(a, "/home/lloyd/code", "")); // no home known
    try std.testing.expectEqualStrings("/etc/x", try homeRelative(a, "/etc/x", "/")); // a home of `/` would make every path `~/...`
    try std.testing.expectEqualStrings("", try homeRelative(a, "", "/home/lloyd"));
    try std.testing.expectEqualStrings("C:\\Users\\me\\code", try homeRelative(a, "C:\\Users\\me\\code", "")); // any bytes in
    try std.testing.expectEqualStrings("~\\code", try homeRelative(a, "C:\\Users\\me\\code", "C:\\Users\\me"));
}

test "the global bar starts with the root folder, home as ~, then a colon and the branch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    _ = try snap.setRoot("/home/lloyd/code/lcod");
    _ = try snap.setBranch("dev");

    const bar = try global(a, &snap, "", false, "/home/lloyd");
    try std.testing.expectEqualStrings(" ~/code/lcod:dev", try joined(a, bar.left));
    try std.testing.expect(hasTone(bar.left, .dim, "~/code/lcod") and hasTone(bar.left, .dim, "dev"));

    const far = try global(a, &snap, "", false, ""); // no home known: the whole path
    try std.testing.expectEqualStrings(" /home/lloyd/code/lcod:dev", try joined(a, far.left));

    _ = try snap.setBranch(""); // not in a repository: the folder alone, no colon
    const plain = try global(a, &snap, "", false, "/home/lloyd");
    try std.testing.expectEqualStrings(" ~/code/lcod", try joined(a, plain.left));

    _ = try snap.setBranch("dev");
    snap.diagnostic_kind = .diagnostic_error;
    snap.diagnostic_message = "boom";
    const diag = try global(a, &snap, "", false, "/home/lloyd");
    try std.testing.expectEqualStrings(" ~/code/lcod:dev    error: boom", try joined(a, diag.left));

    const said = try global(a, &snap, "saved", false, "/home/lloyd"); // a message still replaces the whole left
    try std.testing.expectEqualStrings(" saved", try joined(a, said.left));
}

test "the global bar ends with a dot: filled while disk checks are on, hollow when off" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    const on = try global(a, &snap, "", false, "");
    try std.testing.expect(hasTone(on.right, .dim, "●"));
    snap.disk_checks = false;
    const off = try global(a, &snap, "", false, "");
    try std.testing.expect(hasTone(off.right, .dim, "○"));
    try std.testing.expect(!hasTone(off.right, .dim, "●"));
}

test "where the view is in the text: All, Top, Bot, or how much of the rest is above" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { top: usize, visible: usize, total: usize, want: []const u8 }{
        .{ .top = 0, .visible = 10, .total = 1, .want = "All" },
        .{ .top = 0, .visible = 10, .total = 10, .want = "All" },
        .{ .top = 0, .visible = 10, .total = 11, .want = "Top" },
        .{ .top = 90, .visible = 10, .total = 100, .want = "Bot" },
        .{ .top = 99, .visible = 10, .total = 100, .want = "Bot" },
        .{ .top = 45, .visible = 10, .total = 100, .want = "50%" },
        .{ .top = 1, .visible = 10, .total = 1000, .want = " 0%" },
        .{ .top = 89, .visible = 10, .total = 100, .want = "98%" },
        .{ .top = 0, .visible = 0, .total = 5, .want = "Top" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.want, try scrollPlace(a, c.top, c.visible, c.total));
}

test "the global bar says that the editor listens, and who is attached, and clips a long list at a whole name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "main.zig";

    // a host that does not listen: the bar is as it was
    const plain = try global(a, &snap, "", false, "");
    try std.testing.expectEqualStrings("● ", try joined(a, plain.right));

    const idle = try globalWith(a, &snap, "", false, "", .{ .listening = true });
    try std.testing.expectEqualStrings("listening  ● ", try joined(a, idle.right));
    try std.testing.expect(hasTone(idle.right, .dim, "listening"));

    const two = try globalWith(a, &snap, "", false, "", .{ .listening = true, .peers = 2, .names = "claude-code, opencode" });
    try std.testing.expect(hasTone(two.right, .badge_listen, "AGENTS 2: claude-code, opencode"));

    const many = try globalWith(a, &snap, "", false, "", .{ .listening = true, .peers = 5, .names = "claude-code, opencode, a-long-name-one, a-long-name-two" });
    try std.testing.expect(hasTone(many.right, .badge_listen, "AGENTS 5: claude-code, opencode, a-long-name-one, ..."));
    // a single name longer than the room is left out and the count is still told
    const long_name: [60]u8 = @splat('x');
    const huge = try globalWith(a, &snap, "", false, "", .{ .listening = true, .peers = 1, .names = &long_name });
    try std.testing.expect(hasTone(huge.right, .badge_listen, "AGENTS 1: , ..."));

    // paused: it listens, and refuses; the bar says so, in a tone that is noticed, since agents that want in are being turned away
    const paused = try globalWith(a, &snap, "", false, "", .{ .listening = true, .paused = true });
    try std.testing.expectEqualStrings("listening (paused)  ● ", try joined(a, paused.right));
    try std.testing.expect(hasTone(paused.right, .notice, "listening (paused)"));

    // a message of the editor's own replaces the left side and does not hide who is attached
    const said = try globalWith(a, &snap, "saved", false, "", .{ .listening = true, .peers = 1, .names = "a" });
    try std.testing.expect(hasTone(said.left, .message, "saved"));
    try std.testing.expect(hasTone(said.right, .badge_listen, "AGENTS 1: a"));
    const lead = try globalWith(a, &snap, "", true, "", .{ .listening = true, .peers = 1, .names = "a" });
    try std.testing.expect(hasTone(lead.right, .badge_listen, "AGENTS 1: a"));
    try std.testing.expect(hasTone(lead.right, .badge_leader, "LEADER"));
}
