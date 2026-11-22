//! A theme file: `themes/<name>.zon`, read into a `theme.Theme`. The built-in themes (`dark`, `light`) are `Theme` values; a file names one as its `.base` (dark when it says nothing) and gives only what differs:
//! `.{ .base = "dark", .background = "#101820", .accent = "#ff8800", .status_step = 0.05, .min_text = 5.0 }`. Colours are `"#rrggbb"` or `"#rgb"` strings. Pure: the caller reads the file (`Runtime.readTheme`).
//! A file is read with the settings file's care (`dap.zon_guard`: a size and a nesting bound; unknown fields are ignored); a bad one is one line, `themes/<name>.zon:3:5: ...`, never a half-applied theme.
const std = @import("std");
const theme = @import("theme.zig");

pub const Parsed = union(enum) {
    ok: theme.Theme,
    /// One line, owned by the caller's allocator.
    bad: []u8,
};

/// The built-in theme of that name (`dark`, `light`), or null.
pub fn builtin(name: []const u8) ?theme.Theme {
    _ = name;
    @panic("TODO");
}

/// The names of the built-in themes, in the order a switcher lists them.
pub const builtin_names = [_][]const u8{ "dark", "light" };

/// `#rrggbb` or `#rgb` (each digit doubled: `#f80` is `#ff8800`), upper or lower case; null for anything else (no `#`, a wrong length, a non-hex digit, trailing bytes). TODO.
pub fn parseHex(text: []const u8) ?theme.Rgb {
    _ = text;
    @panic("TODO");
}

/// `#rrggbb`, lower case. TODO.
pub fn renderHex(c: theme.Rgb) [7]u8 {
    _ = c;
    @panic("TODO");
}

/// Reads a theme file. `file_name` is how a message names it (`themes/night.zon`). Start from the `.base` built-in (`dark` when none) and apply each field the file gives (`.background`, `.foreground`, `.accent` as hex strings;
/// every `Theme` number by its own name as a number). Bad (one line starting with `file_name:` and, when the parser knows it, the line and column): not valid `.zon` or not this shape, a colour that is not hex (the message
/// names the field and the text), a `.base` that is not a built-in, a step outside -0.5 to 0.5, a minimum outside 1 to 21, text over `max_bytes`, nested deeper than `zon_guard` allows, not UTF-8. Any bytes are fine. TODO.
pub fn parse(gpa: std.mem.Allocator, file_name: []const u8, text: []const u8) error{OutOfMemory}!Parsed {
    _ = gpa;
    _ = file_name;
    _ = text;
    @panic("TODO");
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
