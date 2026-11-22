//! A theme file: `themes/<name>.zon`, read into a `theme.Theme`. The built-in themes (`dark`, `light`) are `Theme` values; a file names one as its `.base` (dark when it says nothing) and gives only what differs:
//! `.{ .base = "dark", .background = "#101820", .accent = "#ff8800", .status_step = 0.05, .min_text = 5.0 }`. Colours are `"#rrggbb"` or `"#rgb"` strings. Pure: the caller reads the file (`Runtime.readTheme`).
//! A file is read with the settings file's care (`dap.zon_guard`: a size and a nesting bound; unknown fields are ignored); a bad one is one line, `themes/<name>.zon:3:5: ...`, never a half-applied theme.
const std = @import("std");
const dap = @import("dap");
const theme = @import("theme.zig");

pub const Parsed = union(enum) {
    ok: theme.Theme,
    /// One line, owned by the caller's allocator.
    bad: []u8,
};

/// The built-in theme of that name (`dark`, `light`), or null.
pub fn builtin(name: []const u8) ?theme.Theme {
    if (std.mem.eql(u8, name, "dark")) return theme.dark_theme;
    if (std.mem.eql(u8, name, "light")) return theme.light_theme;
    return null;
}

/// The names of the built-in themes, in the order a switcher lists them.
pub const builtin_names = [_][]const u8{ "dark", "light" };

/// `#rrggbb` or `#rgb` (each digit doubled: `#f80` is `#ff8800`), upper or lower case; null for anything else (no `#`, a wrong length, a non-hex digit, trailing bytes).
pub fn parseHex(text: []const u8) ?theme.Rgb {
    if (text.len != 7 and text.len != 4) return null;
    if (text[0] != '#') return null;
    if (text.len == 7) {
        return .{
            .r = hexByte(text[1], text[2]) orelse return null,
            .g = hexByte(text[3], text[4]) orelse return null,
            .b = hexByte(text[5], text[6]) orelse return null,
        };
    }
    const r = hexDigit(text[1]) orelse return null;
    const g = hexDigit(text[2]) orelse return null;
    const b = hexDigit(text[3]) orelse return null;
    return .{ .r = r * 17, .g = g * 17, .b = b * 17 };
}

/// `#rrggbb`, lower case.
pub fn renderHex(c: theme.Rgb) [7]u8 {
    const digits = "0123456789abcdef";
    return .{
        '#',
        digits[@as(usize, c.r >> 4)],
        digits[@as(usize, c.r & 0x0f)],
        digits[@as(usize, c.g >> 4)],
        digits[@as(usize, c.g & 0x0f)],
        digits[@as(usize, c.b >> 4)],
        digits[@as(usize, c.b & 0x0f)],
    };
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn hexByte(hi: u8, lo: u8) ?u8 {
    return (hexDigit(hi) orelse return null) * 16 + (hexDigit(lo) orelse return null);
}

/// The shape the parser reads: every field optional, so a file gives only what differs. `Theme`'s field names are the
/// rows the apply step walks, at comptime, so a new field of `Theme` that is not here fails to compile.
const Shape = struct {
    base: ?[]const u8 = null,
    background: ?[]const u8 = null,
    foreground: ?[]const u8 = null,
    accent: ?[]const u8 = null,
    window_step: ?f32 = null,
    gutter_step: ?f32 = null,
    status_step: ?f32 = null,
    popup_step: ?f32 = null,
    current_line_step: ?f32 = null,
    border_step: ?f32 = null,
    grab_step: ?f32 = null,
    grab_dots_step: ?f32 = null,
    selection_step: ?f32 = null,
    match_step: ?f32 = null,
    match_current_step: ?f32 = null,
    execution_line_step: ?f32 = null,
    selection_chroma: ?f32 = null,
    match_chroma: ?f32 = null,
    match_current_chroma: ?f32 = null,
    execution_line_chroma: ?f32 = null,
    syntax_keyword: ?[]const u8 = null,
    syntax_string: ?[]const u8 = null,
    syntax_number: ?[]const u8 = null,
    syntax_function: ?[]const u8 = null,
    syntax_type: ?[]const u8 = null,
    syntax_operator: ?[]const u8 = null,
    comment: ?[]const u8 = null,
    pair_step: ?f32 = null,
    pair_chroma: ?f32 = null,
    vcs_modified_step: ?f32 = null,
    text_bright_step: ?f32 = null,
    dim_step: ?f32 = null,
    badge_step: ?f32 = null,
    badge_leader_step: ?f32 = null,
    min_text: ?f32 = null,
    min_dim: ?f32 = null,
    min_mark: ?f32 = null,
};

/// Reads a theme file. `file_name` is how a message names it (`themes/night.zon`). Start from the `.base` built-in (`dark` when none) and apply each field the file gives (`.background`, `.foreground`, `.accent` as hex strings;
/// every `Theme` number by its own name as a number). Bad (one line starting with `file_name:` and, when the parser knows it, the line and column): not valid `.zon` or not this shape, a colour that is not hex (the message
/// names the field and the text), a `.base` that is not a built-in, a step outside -0.5 to 0.5, a chroma share outside 0 to 1, a minimum outside 1 to 21, text over `max_bytes`, nested deeper than `zon_guard` allows, not UTF-8. Any bytes are fine.
pub fn parse(gpa: std.mem.Allocator, file_name: []const u8, text: []const u8) error{OutOfMemory}!Parsed {
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}:1:1: the file is not UTF-8 text", .{file_name}) };
    if (text.len > max_bytes) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}: the file is longer than {d} bytes", .{ file_name, max_bytes }) };
    if (dap.zon_guard.nestsTooDeep(text)) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}: the file nests deeper than {d}", .{ file_name, dap.zon_guard.max_nesting }) };
    // The ZON parser wants a sentinel after the source; the arena holds the values it builds (and the strings in them).
    const z = try gpa.dupeSentinel(u8, text, 0);
    defer gpa.free(z);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const shape = std.zon.parse.fromSlice(Shape, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            // The messages live in the arena, so format ours first, then let the half-built values go.
            const problem = try firstProblem(gpa, file_name, text, &diag);
            arena.deinit();
            return .{ .bad = problem };
        },
    };

    const base_name = shape.base orelse "dark";
    const base = builtin(base_name) orelse {
        var shown_buf: [24]u8 = undefined;
        const shown = displayText(&shown_buf, base_name);
        const problem = try std.fmt.allocPrint(gpa, "{s}: base \"{s}\" is not a built-in theme", .{ file_name, shown });
        arena.deinit();
        return .{ .bad = problem };
    };

    var t = base;
    inline for (@typeInfo(theme.Theme).@"struct".field_names) |name| {
        const value = @field(shape, name);
        const Raw = @TypeOf(value);
        if (Raw == ?[]const u8) {
            if (value) |text_value| {
                const colour = parseHex(text_value) orelse {
                    var shown_buf: [20]u8 = undefined;
                    const shown = displayText(&shown_buf, text_value);
                    const problem = try std.fmt.allocPrint(gpa, "{s}: {s} \"{s}\" is not a #rrggbb or #rgb colour", .{ file_name, name, shown });
                    arena.deinit();
                    return .{ .bad = problem };
                };
                @field(t, name) = colour;
            }
        } else if (Raw == ?f32) {
            if (value) |number| {
                const is_min = comptime std.mem.startsWith(u8, name, "min_");
                const is_share = comptime std.mem.endsWith(u8, name, "_chroma"); // a share of the accent's or the warning's chroma: 0 to 1
                const lo: f32 = if (is_min) 1.0 else if (is_share) 0.0 else -0.5;
                const hi: f32 = if (is_min) 21.0 else if (is_share) 1.0 else 0.5;
                if (!std.math.isFinite(number) or number < lo or number > hi) {
                    const problem = try std.fmt.allocPrint(gpa, "{s}: {s} {d} is outside {d} to {d}", .{ file_name, name, number, lo, hi });
                    arena.deinit();
                    return .{ .bad = problem };
                }
                @field(t, name) = number;
            }
        } else {
            @compileError("theme file: a new Theme field needs a row in Shape and a case here");
        }
    }
    arena.deinit();
    return .{ .ok = t };
}

/// `text` cut to the buffer's length, with control bytes (a line break, a tab) shown as `?`, so a message stays one line.
fn displayText(buf: []u8, text: []const u8) []const u8 {
    const n = @min(buf.len, text.len);
    for (text[0..n], 0..) |b, i| buf[i] = if (b < 0x20 or b == 0x7f) '?' else b;
    return buf[0..n];
}

/// The first diagnostic error as one line, "themes/t.zon:3:5: ...". A wrong value is named by its field, since the parser's message
/// does not say which field it was about. The parser's `msg` strings live in the arena given to it, so this must run before that arena is freed.
fn firstProblem(gpa: std.mem.Allocator, file_name: []const u8, source: []const u8, diag: *const std.zon.parse.Diagnostics) error{OutOfMemory}![]u8 {
    if (diag.errors.len == 0) return std.fmt.allocPrint(gpa, "{s}: cannot parse the file", .{file_name});
    const e = diag.errors[0];
    if (fieldBefore(source, e.loc.line, e.loc.column)) |field| {
        if (std.mem.indexOf(u8, e.msg, field) == null)
            return std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}: {s}", .{ file_name, e.loc.line + 1, e.loc.column + 1, field, e.msg });
    }
    return std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}", .{ file_name, e.loc.line + 1, e.loc.column + 1, e.msg });
}

/// How far back from a bad value the field it belongs to is looked for; a theme is a short list of `.name = value`.
const field_scan_limit = 4096;

/// The name of the field whose `=` is before the byte at `line`/`column` (the parser's 0-based position), if any:
/// `.accent` for the `3` in `.{ .accent = 3 }`. Null when there is no such field on the way back.
fn fieldBefore(source: []const u8, line: usize, column: usize) ?[]const u8 {
    var start: usize = 0;
    var l: usize = 0;
    while (l < line) : (l += 1) {
        const nl = std.mem.indexOfScalar(u8, source[start..], '\n') orelse return null;
        start += nl + 1;
    }
    const end = @min(start + column, source.len);
    const from = if (end > field_scan_limit) @max(end - field_scan_limit, start) else start;
    var i = end;
    while (i > from) {
        i -= 1;
        if (source[i] != '.') continue;
        const name_start = i + 1;
        var j = name_start;
        while (j < end and (std.ascii.isAlphanumeric(source[j]) or source[j] == '_')) j += 1;
        if (j == name_start) continue;
        var k = j;
        while (k < end and (source[k] == ' ' or source[k] == '\t')) k += 1;
        if (k < end and source[k] == '=' and (k + 1 >= end or source[k + 1] != '=')) return source[name_start..j];
    }
    return null;
}

/// The longest theme file read (see `Runtime.max_theme_bytes`).
pub const max_bytes: usize = 64 * 1024;

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "hex colours: six digits or three, any case, nothing else" {
    try testing.expectEqual(theme.Rgb{ .r = 0x10, .g = 0x18, .b = 0x20 }, parseHex("#101820").?);
    try testing.expectEqual(theme.Rgb{ .r = 0xff, .g = 0x88, .b = 0x00 }, parseHex("#FF8800").?);
    try testing.expectEqual(theme.Rgb{ .r = 0xff, .g = 0x88, .b = 0x00 }, parseHex("#f80").?);
    try testing.expectEqual(theme.Rgb{ .r = 0, .g = 0, .b = 0 }, parseHex("#000").?);
    for ([_][]const u8{ "", "#", "101820", "#10182", "#1018200", "#12", "#ggg", "#10182z", "# 101820", "#101820 ", "#+01820", "#1018 0", "rgb(1,2,3)" }) |bad| {
        try testing.expect(parseHex(bad) == null);
    }
    try testing.expectEqualStrings("#101820", &renderHex(.{ .r = 0x10, .g = 0x18, .b = 0x20 }));
    try testing.expectEqualStrings("#ff8800", &renderHex(.{ .r = 255, .g = 136, .b = 0 }));
    var v: u16 = 0;
    while (v <= 255) : (v += 17) {
        const c: theme.Rgb = .{ .r = @intCast(v), .g = @intCast(255 - v), .b = @intCast((v * 7) % 256) };
        try testing.expectEqual(c, parseHex(&renderHex(c)).?);
    }
}

test "the built-in themes by name" {
    try testing.expectEqual(theme.dark_theme, builtin("dark").?);
    try testing.expectEqual(theme.light_theme, builtin("light").?);
    try testing.expect(builtin("Dark") == null);
    try testing.expect(builtin("") == null);
    try testing.expect(builtin("solarized") == null);
    for (builtin_names) |n| try testing.expect(builtin(n) != null);
}

fn expectTheme(text: []const u8) !theme.Theme {
    switch (try parse(testing.allocator, "themes/t.zon", text)) {
        .ok => |t| return t,
        .bad => |m| {
            defer testing.allocator.free(m);
            std.debug.print("bad: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectBad(text: []const u8, in_message: []const u8) !void {
    switch (try parse(testing.allocator, "themes/t.zon", text)) {
        .ok => {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
        .bad => |m| {
            defer testing.allocator.free(m);
            if (!std.mem.startsWith(u8, m, "themes/t.zon") or std.mem.indexOf(u8, m, in_message) == null or std.mem.indexOfScalar(u8, m, '\n') != null) {
                std.debug.print("message: {s}\n", .{m});
                return error.TestUnexpectedResult;
            }
        },
    }
}

test "a file starts from dark and gives only what differs" {
    const empty = try expectTheme(".{}");
    try testing.expectEqual(theme.dark_theme, empty);
    const t = try expectTheme(
        \\// a night theme
        \\.{
        \\    .background = "#101820",
        \\    .accent = "#f80",
        \\    .status_step = 0.05,
        \\    .min_text = 5.5,
        \\    .type = "ignored",
        \\}
    );
    try testing.expectEqual(theme.Rgb{ .r = 0x10, .g = 0x18, .b = 0x20 }, t.background);
    try testing.expectEqual(theme.Rgb{ .r = 0xff, .g = 0x88, .b = 0x00 }, t.accent);
    try testing.expectEqual(@as(f32, 0.05), t.status_step);
    try testing.expectEqual(@as(f32, 5.5), t.min_text);
    try testing.expectEqual(theme.dark_theme.gutter_step, t.gutter_step); // not named: the base's
    try testing.expectEqual(theme.dark_theme.foreground, t.foreground);
}

test "every derived number can be named by a file: the chroma shares are 0 to 1, the steps -0.5 to 0.5" {
    const t = try expectTheme(".{ .selection_chroma = 0.73, .grab_dots_step = 0.32, .dim_step = 0.29, .badge_leader_step = 0.05 }");
    try testing.expectEqual(@as(f32, 0.73), t.selection_chroma);
    try testing.expectEqual(@as(f32, 0.32), t.grab_dots_step);
    try expectBad(".{ .match_chroma = 1.5 }", "match_chroma");
    try expectBad(".{ .pair_chroma = -0.1 }", "pair_chroma");
    try expectBad(".{ .badge_step = 0.9 }", "badge_step");
}

test "a file names the colours of the syntax and of comments" {
    const t = try expectTheme(".{ .syntax_keyword = \"#ff8f40\", .syntax_string = \"#AAD94C\", .syntax_number = \"#d2a\", .syntax_function = \"#ffb454\", .syntax_type = \"#59c2ff\", .syntax_operator = \"#f29668\", .comment = \"#626a73\" }");
    try testing.expectEqual(theme.Rgb{ .r = 0xff, .g = 0x8f, .b = 0x40 }, t.syntax_keyword.?);
    try testing.expectEqual(theme.Rgb{ .r = 0xdd, .g = 0x22, .b = 0xaa }, t.syntax_number.?);
    try testing.expectEqual(theme.Rgb{ .r = 0x62, .g = 0x6a, .b = 0x73 }, t.comment.?);
    try testing.expect(theme.dark_theme.syntax_keyword == null); // the base has none: a file that names none keeps the hue table
    try expectBad(".{ .syntax_type = \"teal\" }", "syntax_type");
    try expectBad(".{ .comment = \"#12\" }", "comment");
}

test "a file may start from the light theme, and name a foreground" {
    const t = try expectTheme(".{ .base = \"light\", .foreground = \"#222222\", .min_dim = 3.5 }");
    try testing.expectEqual(theme.light_theme.background, t.background);
    try testing.expectEqual(theme.light_theme.accent, t.accent);
    try testing.expectEqual(theme.Rgb{ .r = 0x22, .g = 0x22, .b = 0x22 }, t.foreground.?);
    try testing.expectEqual(@as(f32, 3.5), t.min_dim);
}

test "a bad file is one line that names the file and what is wrong" {
    try expectBad("", "themes/t.zon");
    try expectBad("{ \"background\": \"#000\" }", "themes/t.zon"); // JSON is not .zon
    try expectBad(".{ .background = \"#12\" }", "background");
    try expectBad(".{ .accent = \"orange\" }", "accent");
    try expectBad(".{ .foreground = 3 }", "themes/t.zon:1:");
    try expectBad(".{ .base = \"nope\" }", "base");
    try expectBad(".{ .status_step = 0.9 }", "status_step");
    try expectBad(".{ .window_step = -0.9 }", "window_step");
    try expectBad(".{ .min_text = 0.5 }", "min_text");
    try expectBad(".{ .min_mark = 30 }", "min_mark");
    try expectBad(".{\n    .background = \"#000\",\n    .accent = ,\n}", "themes/t.zon:3:");
    try expectBad(".{ .base = \"dark\" ", "themes/t.zon:"); // never closed
}

test "any bytes: a long file, a deep one, invalid UTF-8 and random bytes are a bad file, never a crash" {
    const gpa = testing.allocator;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, ".{ .background = \"");
    try big.appendNTimes(gpa, 'a', max_bytes);
    try big.appendSlice(gpa, "\" }");
    try expectBad(big.items, "themes/t.zon");
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendNTimes(gpa, '{', 100_000);
    try expectBad(deep.items, "themes/t.zon");
    try expectBad(".{ .background = \"\xff\xfe\" }", "themes/t.zon");
    var prng = std.Random.DefaultPrng.init(5);
    var junk: [300]u8 = undefined;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        prng.random().bytes(&junk);
        switch (try parse(gpa, "themes/j.zon", junk[0..prng.random().uintAtMost(usize, junk.len)])) {
            .ok => {},
            .bad => |m| gpa.free(m),
        }
    }
}
