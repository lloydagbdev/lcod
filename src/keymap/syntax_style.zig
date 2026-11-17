//! Which syntax colours a terminal editor uses, as two small choices: how much is coloured (the density) and which hues it uses (the variant,
//! a number). This file is only the choice and its text form; which palette colour a variant gives a class is the terminal editor's
//! (`src/tui/syntax_style.zig`), because a palette index is a terminal idea. The window editor has no use for it.
const std = @import("std");

/// How many variants there are, numbered from 1.
pub const variants: u8 = 6;

/// How much is coloured: `quiet` the keyword, string, number and comment; `rich` those and the function, type and operator; `none` only the comment.
pub const Density = enum { quiet, rich, none };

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
