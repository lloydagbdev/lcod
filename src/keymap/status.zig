//! What the status bar says, as styled parts, for both hosts: the text and which tone each piece has. A host maps a tone to its own
//! colours (a terminal style, a window colour) and draws the parts one after another, so the two editors say the same words in the same
//! places and cannot drift apart. The concatenated text is exactly what the bar always said.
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

/// What the bar says of the editor's listener (`fugon --listen`). The host fills it from what it listens with; the default is a host that does not.
pub const Listener = struct {
    listening: bool = false,
    /// It listens and turns every new connection away (the user disconnected the agents): `Alt+K a r` lets them in again.
    paused: bool = false,
    /// How many programs are attached, and their names joined with ", " (for display only: a program names itself).
    peers: usize = 0,
    names: []const u8 = "",
};

/// The most of the peers' names the bar shows: the rest is left out, not cut in the middle of a name.
pub const max_names_shown: usize = 40;

/// The bar as parts, with nothing of a listener. See `buildWith`.
pub fn build(frame: std.mem.Allocator, snap: *const editor.Snapshot, message: []const u8, leader: bool) ![]const Part {
    return buildWith(frame, snap, message, leader, .{});
}

/// The bar as parts. `message` is the editor's own message (empty when there is none), which replaces the place and the states;
/// `leader` is a chord in progress. Everything allocated is from `frame` (the host's per-frame arena), so nothing is freed here.
pub fn buildWith(frame: std.mem.Allocator, snap: *const editor.Snapshot, message: []const u8, leader: bool, listener: Listener) ![]const Part {
    var parts: std.ArrayList(Part) = .empty;
    try parts.append(frame, .{ .text = " ", .tone = .plain });
    try parts.append(frame, .{ .text = snap.name, .tone = .name });
    if (snap.branch.len > 0) try parts.append(frame, .{ .text = try std.fmt.allocPrint(frame, " ({s})", .{snap.branch}), .tone = .dim });
    if (snap.dirty) try parts.append(frame, .{ .text = "*", .tone = .notice });
    if (snap.conflict) try parts.append(frame, .{ .text = " [CHANGED ON DISK]", .tone = .bad });
    if (snap.crlf) try parts.append(frame, .{ .text = " CRLF", .tone = .dim });
    if (snap.buffer_count > 1) {
        try parts.append(frame, .{ .text = try std.fmt.allocPrint(frame, "  [{d}/{d}]", .{ snap.buffer_index + 1, snap.buffer_count }), .tone = .dim });
    }
    // who is attached comes first, before the message and the place: a long message, or a narrow window, must not push it out of sight
    try listening(frame, &parts, listener);
    try parts.append(frame, .{ .text = "  ", .tone = .plain });
    if (message.len > 0) {
        try parts.append(frame, .{ .text = message, .tone = .message });
        return parts.items;
    }
    const pos = snap.position;
    try parts.append(frame, .{
        .text = try std.fmt.allocPrint(frame, "Ln {d}, Col {d}    {d} lines", .{ pos.line + 1, pos.col + 1, snap.total_lines }),
        .tone = .dim,
    });
    if (snap.selection_count > 1) try badge(frame, &parts, .badge_carets, try std.fmt.allocPrint(frame, "{d} carets", .{snap.selection_count}));
    if (snap.selecting) try badge(frame, &parts, .badge_select, "SELECT");
    if (snap.recording) try badge(frame, &parts, .badge_rec, "REC");
    if (snap.search.active) {
        try parts.append(frame, .{ .text = "    ", .tone = .plain });
        try parts.append(frame, .{ .text = try std.fmt.allocPrint(frame, "find {d}/{d}", .{ snap.search.index, snap.search.count }), .tone = .notice });
    }
    if (snap.diagnostic_kind) |kind| {
        try parts.append(frame, .{ .text = "    ", .tone = .plain });
        try parts.append(frame, .{
            .text = try std.fmt.allocPrint(frame, "{s}: {s}", .{ diagnosticWord(kind), firstLine(snap.diagnostic_message) }),
            .tone = switch (kind) {
                .diagnostic_error => .bad,
                .diagnostic_warning => .warn,
                else => .info,
            },
        });
    }
    if (snap.debug_message.len > 0) try parts.append(frame, .{ .text = try std.fmt.allocPrint(frame, "    {s}", .{firstLine(snap.debug_message)}), .tone = .plain });
    if (leader) try badge(frame, &parts, .badge_leader, "LEADER");
    return parts.items;
}

fn listening(frame: std.mem.Allocator, parts: *std.ArrayList(Part), listener: Listener) !void {
    if (!listener.listening) return;
    try parts.append(frame, .{ .text = "  ", .tone = .plain });
    if (listener.paused) {
        try parts.append(frame, .{ .text = "listening (paused)", .tone = .notice });
        return;
    }
    if (listener.peers == 0) {
        try parts.append(frame, .{ .text = "listening", .tone = .dim });
        return;
    }
    // attached programs read the buffers: always in the bar, in a colour that is noticed, with who they say they are
    const names = shown(listener.names);
    try parts.append(frame, .{ .text = try std.fmt.allocPrint(frame, "AGENTS {d}: {s}{s}", .{ listener.peers, names, if (names.len < listener.names.len) ", ..." else "" }), .tone = .badge_listen });
}

/// The names that fit `max_names_shown`, whole names only.
fn shown(names: []const u8) []const u8 {
    if (names.len <= max_names_shown) return names;
    const cut = std.mem.lastIndexOf(u8, names[0..max_names_shown], ", ") orelse return names[0..0];
    return names[0..cut];
}

/// Four spaces, then a label that says a state is on.
fn badge(frame: std.mem.Allocator, parts: *std.ArrayList(Part), tone: Tone, label: []const u8) !void {
    try parts.append(frame, .{ .text = "    ", .tone = .plain });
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

test "the bar says what it always said, in parts with tones" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "main.zig";
    snap.total_lines = 59;
    snap.position = .{ .line = 11, .col = 5, .cell = 5, .byte_in_line = 5 };

    const plain = try build(a, &snap, "", false);
    try std.testing.expectEqualStrings(" main.zig  Ln 12, Col 6    59 lines", try joined(a, plain));
    try std.testing.expect(hasTone(plain, .name, "main.zig"));
    try std.testing.expect(hasTone(plain, .dim, "Ln 12, Col 6    59 lines"));

    snap.dirty = true;
    snap.conflict = true;
    snap.selecting = true;
    snap.recording = true;
    snap.selection_count = 3;
    snap.buffer_count = 2;
    snap.buffer_index = 1;
    snap.search = .{ .active = true, .count = 13, .index = 2 };
    const full = try build(a, &snap, "", true);
    try std.testing.expectEqualStrings(
        " main.zig* [CHANGED ON DISK]  [2/2]  Ln 12, Col 6    59 lines    3 carets    SELECT    REC    find 2/13    LEADER",
        try joined(a, full),
    );
    try std.testing.expect(hasTone(full, .notice, "*") and hasTone(full, .bad, " [CHANGED ON DISK]"));
    try std.testing.expect(hasTone(full, .badge_select, "SELECT") and hasTone(full, .badge_rec, "REC"));
    try std.testing.expect(hasTone(full, .badge_leader, "LEADER") and hasTone(full, .badge_carets, "3 carets"));
    try std.testing.expect(hasTone(full, .notice, "find 2/13"));
}

test "a message replaces the place and the states; a diagnostic is toned by how serious it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "a.zig";
    snap.branch = "dev";
    snap.selecting = true;
    const said = try build(a, &snap, "saved", false);
    try std.testing.expectEqualStrings(" a.zig (dev)  saved", try joined(a, said));
    try std.testing.expect(hasTone(said, .dim, " (dev)") and hasTone(said, .message, "saved"));

    snap.selecting = false;
    snap.diagnostic_kind = .diagnostic_error;
    snap.diagnostic_message = "expected ';'\nsecond line";
    snap.debug_message = "stopped at main\nmore";
    const bad = try build(a, &snap, "", false);
    try std.testing.expect(hasTone(bad, .bad, "error: expected ';'"));
    try std.testing.expect(hasTone(bad, .plain, "    stopped at main"));
    snap.diagnostic_kind = .diagnostic_warning;
    try std.testing.expect(hasTone(try build(a, &snap, "", false), .warn, "warning: expected ';'"));
    snap.diagnostic_kind = .diagnostic_hint;
    try std.testing.expect(hasTone(try build(a, &snap, "", false), .info, "hint: expected ';'"));
}

test "a crlf file says CRLF after the marks and before the buffer count" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "a.txt";
    snap.dirty = true;
    snap.crlf = true;
    snap.buffer_count = 3;
    snap.buffer_index = 1;

    const parts = try build(a, &snap, "", false);
    try std.testing.expectEqualStrings(" a.txt* CRLF  [2/3]  Ln 1, Col 1    0 lines", try joined(a, parts));
    try std.testing.expect(hasTone(parts, .dim, " CRLF"));

    snap.crlf = false;
    const lf = try build(a, &snap, "", false);
    try std.testing.expectEqualStrings(" a.txt*  [2/3]  Ln 1, Col 1    0 lines", try joined(a, lf));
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

test "the bar says that the editor listens, and who is attached, and clips a long list at a whole name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    snap.name = "main.zig";
    snap.total_lines = 5;
    snap.position = .{ .line = 0, .col = 0, .cell = 0, .byte_in_line = 0 };

    // a host that does not listen: the bar is as it was
    const plain = try build(a, &snap, "", false);
    try std.testing.expectEqualStrings(" main.zig  Ln 1, Col 1    5 lines", try joined(a, plain));

    const idle = try buildWith(a, &snap, "", false, .{ .listening = true });
    try std.testing.expectEqualStrings(" main.zig  listening  Ln 1, Col 1    5 lines", try joined(a, idle));
    try std.testing.expect(hasTone(idle, .dim, "listening"));

    const two = try buildWith(a, &snap, "", false, .{ .listening = true, .peers = 2, .names = "claude-code, opencode" });
    try std.testing.expect(hasTone(two, .badge_listen, "AGENTS 2: claude-code, opencode"));

    const many = try buildWith(a, &snap, "", false, .{ .listening = true, .peers = 5, .names = "claude-code, opencode, a-long-name-one, a-long-name-two" });
    try std.testing.expect(hasTone(many, .badge_listen, "AGENTS 5: claude-code, opencode, a-long-name-one, ..."));
    // a single name longer than the room is left out and the count is still told
    const long_name: [60]u8 = @splat('x');
    const huge = try buildWith(a, &snap, "", false, .{ .listening = true, .peers = 1, .names = &long_name });
    try std.testing.expect(hasTone(huge, .badge_listen, "AGENTS 1: , ..."));

    // paused: it listens, and refuses; the bar says so, in a tone that is noticed, since agents that want in are being turned away
    const paused = try buildWith(a, &snap, "", false, .{ .listening = true, .paused = true });
    try std.testing.expectEqualStrings(" main.zig  listening (paused)  Ln 1, Col 1    5 lines", try joined(a, paused));
    try std.testing.expect(hasTone(paused, .notice, "listening (paused)"));

    // a message of the editor's own takes the place of the position, and does not hide who is attached (who is attached comes first, so a long message cannot push it out)
    const said = try buildWith(a, &snap, "saved", false, .{ .listening = true, .peers = 1, .names = "a" });
    try std.testing.expect(hasTone(said, .message, "saved"));
    try std.testing.expect(hasTone(said, .badge_listen, "AGENTS 1: a"));
    try std.testing.expectEqualStrings(" main.zig  AGENTS 1: a  saved", try joined(a, said));
    const lead = try buildWith(a, &snap, "", true, .{ .listening = true, .peers = 1, .names = "a" });
    try std.testing.expect(hasTone(lead, .badge_listen, "AGENTS 1: a"));
    try std.testing.expect(hasTone(lead, .badge_leader, "LEADER"));
}
