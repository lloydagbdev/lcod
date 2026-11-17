//! Which syntax colours a terminal editor uses, as two small choices: how much is coloured (the density) and which hues it uses (the variant,
//! a number). This file is only the choice and its text form; which palette colour a variant gives a class is the terminal editor's
//! (`src/tui/syntax_style.zig`), because a palette index is a terminal idea. The window editor has no use for it.
const std = @import("std");

/// How many variants there are, numbered from 1.
pub const variants: u8 = 6;

/// How much is coloured: `quiet` the keyword, string, number and comment; `rich` those and the function, type and operator; `none` only the comment.
pub const Density = enum { quiet, rich, none };

/// The palette colour (1 red, 2 green, 3 yellow, 4 blue, 5 magenta, 6 cyan) of keyword, string, number, function, type and operator, one row per variant
/// (variant 1 is row 0). The terminal editor draws with it (`src/tui/syntax_style.zig`), and the picker names the hues from it.
pub const table = [variants][6]u8{
    .{ 5, 2, 3, 4, 6, 1 },
    .{ 4, 2, 5, 3, 6, 1 },
    .{ 3, 2, 5, 4, 6, 1 },
    .{ 6, 3, 5, 2, 4, 1 },
    .{ 1, 2, 3, 4, 5, 6 },
    .{ 2, 3, 1, 5, 4, 6 },
};

/// The names of palette colours 1 to 6, by their index (index 0 is not a hue and has none).
pub const hue_names = [7][]const u8{ "", "red", "green", "yellow", "blue", "magenta", "cyan" };

/// Every style there is, in the order a picker lists them: quiet 1 to `variants`, rich 1 to `variants`, then none.
pub const choices: [2 * variants + 1]Style = blk: {
    var all: [2 * variants + 1]Style = undefined;
    for (0..variants) |i| {
        all[i] = .{ .density = .quiet, .variant = @intCast(i + 1) };
        all[variants + i] = .{ .density = .rich, .variant = @intCast(i + 1) };
    }
    all[2 * variants] = .{ .density = .none, .variant = 1 };
    break :blk all;
};

pub const Style = struct {
    density: Density = .quiet,
    /// 1 to `variants`. It has no effect with `none`.
    variant: u8 = 1,

    /// The style a setting such as `FUGON_SYNTAX` names: `quiet`, `rich`, `none`, or one of the first two with a variant, `rich:3`. Case does not
    /// matter. Anything else (null, empty, an unknown word, a variant that is not a number from 1 to `variants`, any bytes at all) is the default,
    /// `quiet:1`. `none` takes no variant: `none:2` is the default too.
    pub fn parse(text: ?[]const u8) Style {
        const all = text orelse return .{};
        const colon = std.mem.indexOfScalar(u8, all, ':');
        const word = if (colon) |i| all[0..i] else all;
        const density: Density = if (std.ascii.eqlIgnoreCase(word, "quiet"))
            .quiet
        else if (std.ascii.eqlIgnoreCase(word, "rich"))
            .rich
        else if (std.ascii.eqlIgnoreCase(word, "none"))
            .none
        else
            return .{};

        // No variant named: the density alone, which is always a valid style.
        const digits = if (colon) |i| all[i + 1 ..] else return .{ .density = density, .variant = 1 };
        // `none` takes no variant, and a colon must be followed by one.
        if (density == .none or digits.len == 0) return .{};
        for (digits) |c| if (!std.ascii.isDigit(c)) return .{};
        const n = std.fmt.parseInt(u8, digits, 10) catch return .{};
        if (n < 1 or n > variants) return .{};
        return .{ .density = density, .variant = n };
    }

    /// The next density, quiet, rich, none, then quiet again; the variant is kept.
    pub fn nextDensity(s: Style) Style {
        const density: Density = switch (s.density) {
            .quiet => .rich,
            .rich => .none,
            .none => .quiet,
        };
        return .{ .density = density, .variant = s.variant };
    }

    /// The next variant, 1 up to `variants` and then 1 again; unchanged with `none`, which has no variant.
    pub fn nextVariant(s: Style) Style {
        if (s.density == .none) return s;
        const variant: u8 = if (s.variant >= variants) 1 else s.variant + 1;
        return .{ .density = s.density, .variant = variant };
    }

    /// What the style colours, in words, for a picker: `keyword magenta, string green, number yellow` for quiet, the same and
    /// `, function blue, type cyan, operator red` for rich (the hues are the variant's row of `table`), and `comments only` for none. Written into
    /// `buf` (128 bytes always fit).
    pub fn describe(s: Style, buf: []u8) []const u8 {
        if (s.density == .none) return std.fmt.bufPrint(buf, "comments only", .{}) catch buf[0..0];
        // a variant outside the table names the first row: `describe` never fails over a style
        const variant: u8 = if (s.variant == 0 or s.variant > variants) 1 else s.variant;
        const row = table[variant - 1];
        const written = switch (s.density) {
            .quiet => std.fmt.bufPrint(buf, "keyword {s}, string {s}, number {s}", .{
                hue_names[row[0]], hue_names[row[1]], hue_names[row[2]],
            }),
            .rich => std.fmt.bufPrint(buf, "keyword {s}, string {s}, number {s}, function {s}, type {s}, operator {s}", .{
                hue_names[row[0]], hue_names[row[1]], hue_names[row[2]], hue_names[row[3]], hue_names[row[4]], hue_names[row[5]],
            }),
            .none => unreachable,
        };
        return written catch buf[0..0];
    }

    /// The text form `parse` reads: `quiet:1`, `rich:3`, `none`. Written into `buf` (16 bytes always fit).
    pub fn format(s: Style, buf: []u8) []const u8 {
        const written = switch (s.density) {
            .none => std.fmt.bufPrint(buf, "none", .{}),
            .quiet, .rich => std.fmt.bufPrint(buf, "{s}:{d}", .{ @tagName(s.density), s.variant }),
        };
        return written catch buf[0..0];
    }
};

test "the default is quiet, variant 1" {
    try std.testing.expectEqual(Style{ .density = .quiet, .variant = 1 }, Style{});
    try std.testing.expectEqual(Style{}, Style.parse(null));
    try std.testing.expectEqual(Style{}, Style.parse(""));
}

test "parse: a density, with or without a variant, in any case" {
    try std.testing.expectEqual(Style{ .density = .quiet, .variant = 1 }, Style.parse("quiet"));
    try std.testing.expectEqual(Style{ .density = .rich, .variant = 1 }, Style.parse("rich"));
    try std.testing.expectEqual(Style{ .density = .rich, .variant = 3 }, Style.parse("rich:3"));
    try std.testing.expectEqual(Style{ .density = .quiet, .variant = 6 }, Style.parse("QUIET:6"));
    try std.testing.expectEqual(Style{ .density = .rich, .variant = 2 }, Style.parse("Rich:2"));
    try std.testing.expectEqual(Style{ .density = .none, .variant = 1 }, Style.parse("none"));
    try std.testing.expectEqual(Style{ .density = .none, .variant = 1 }, Style.parse("NONE"));
}

test "parse: anything else is the default" {
    const bad = [_][]const u8{ "loud", "rich:", "rich:0", "rich:7", "rich:10", "rich:-1", "rich:x", "rich:2:3", ":2", "rich 2", " rich", "rich ", "none:2", "none:", "2" };
    for (bad) |text| try std.testing.expectEqual(Style{}, Style.parse(text));
}

test "parse: any bytes in, the default out, no panic" {
    var bytes: [64]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x5717);
    for (0..200) |_| {
        const n = prng.random().uintAtMost(usize, bytes.len);
        prng.random().bytes(bytes[0..n]);
        const s = Style.parse(bytes[0..n]);
        try std.testing.expect(s.variant >= 1 and s.variant <= variants);
    }
    try std.testing.expectEqual(Style{}, Style.parse("\xff\xfe\x00quiet"));
}

test "nextDensity goes round quiet, rich, none and keeps the variant" {
    var s: Style = .{ .density = .quiet, .variant = 4 };
    s = s.nextDensity();
    try std.testing.expectEqual(Style{ .density = .rich, .variant = 4 }, s);
    s = s.nextDensity();
    try std.testing.expectEqual(Style{ .density = .none, .variant = 4 }, s);
    s = s.nextDensity();
    try std.testing.expectEqual(Style{ .density = .quiet, .variant = 4 }, s);
}

test "nextVariant goes 1 to the last and round, and does nothing with none" {
    var s: Style = .{ .density = .rich, .variant = 1 };
    for (2..variants + 1) |want| {
        s = s.nextVariant();
        try std.testing.expectEqual(@as(u8, @intCast(want)), s.variant);
        try std.testing.expectEqual(Density.rich, s.density);
    }
    s = s.nextVariant();
    try std.testing.expectEqual(@as(u8, 1), s.variant);
    const none: Style = .{ .density = .none, .variant = 3 };
    try std.testing.expectEqual(none, none.nextVariant());
}

test "format writes what parse reads, for every style" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("quiet:1", (Style{}).format(&buf));
    try std.testing.expectEqualStrings("rich:3", (Style{ .density = .rich, .variant = 3 }).format(&buf));
    try std.testing.expectEqualStrings("none", (Style{ .density = .none, .variant = 1 }).format(&buf));
    for ([_]Density{ .quiet, .rich, .none }) |d| {
        for (1..variants + 1) |v| {
            const s: Style = .{ .density = d, .variant = if (d == .none) 1 else @intCast(v) };
            try std.testing.expectEqual(s, Style.parse(s.format(&buf)));
        }
    }
}

test "describe names the hues of the variant's row, and what each density leaves out" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("keyword magenta, string green, number yellow", (Style{}).describe(&buf));
    try std.testing.expectEqualStrings(
        "keyword magenta, string green, number yellow, function blue, type cyan, operator red",
        (Style{ .density = .rich, .variant = 1 }).describe(&buf),
    );
    try std.testing.expectEqualStrings(
        "keyword blue, string green, number magenta, function yellow, type cyan, operator red",
        (Style{ .density = .rich, .variant = 2 }).describe(&buf),
    );
    try std.testing.expectEqualStrings("comments only", (Style{ .density = .none }).describe(&buf));
}

test "describe agrees with the table for every choice, and always fits 128 bytes" {
    var buf: [128]u8 = undefined;
    for (choices) |c| {
        const text = c.describe(&buf);
        if (c.density == .none) continue;
        const row = table[c.variant - 1];
        var want: [128]u8 = undefined;
        const first = std.fmt.bufPrint(&want, "keyword {s}, string {s}, number {s}", .{ hue_names[row[0]], hue_names[row[1]], hue_names[row[2]] }) catch unreachable;
        try std.testing.expect(std.mem.startsWith(u8, text, first));
        if (c.density == .rich) try std.testing.expect(std.mem.indexOf(u8, text, hue_names[row[5]]) != null);
    }
}

test "the choices are quiet 1 to the last, rich 1 to the last, then none, and each reads back" {
    try std.testing.expectEqual(@as(usize, 2 * variants + 1), choices.len);
    try std.testing.expectEqual(Style{ .density = .quiet, .variant = 1 }, choices[0]);
    try std.testing.expectEqual(Style{ .density = .quiet, .variant = variants }, choices[variants - 1]);
    try std.testing.expectEqual(Style{ .density = .rich, .variant = 1 }, choices[variants]);
    try std.testing.expectEqual(Style{ .density = .none, .variant = 1 }, choices[choices.len - 1]);
    var buf: [16]u8 = undefined;
    for (choices) |c| try std.testing.expectEqual(c, Style.parse(c.format(&buf)));
}
