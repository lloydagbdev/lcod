//! The terminal editor's chrome colours (the status bar, the caret's line, the selection, search matches, line numbers, badges), derived from
//! what the terminal says its own background and foreground are, so the editor looks right on any theme and does not impose a look of its own.
//! Pure: no terminal and no vaxis here, only colour arithmetic. When the terminal does not say (no answer to the colour query) the host does
//! not tint anything and falls back to what plain vi does: reverse video, and the terminal's palette (`Look.tints` is null).
//!
//! Tinting is a blend of the terminal's background toward something, by a percentage: the foreground for quiet surfaces (the caret's line,
//! the status bar, the numbers) and an accent for the ones that mean something (blue for a selection, yellow for matches). The text on a
//! tint keeps its own colour, so a tint must lose little of the text's contrast.
const std = @import("std");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// A badge in the status bar (`SEL`, `REC`, a leader in progress, the caret count): a solid colour and the text colour on it.
pub const Badge = struct { bg: Rgb, fg: Rgb };

/// Every tinted colour of the chrome, for one terminal background and foreground.
pub const Tints = struct {
    /// Behind the caret's line, a shade off the terminal's background.
    current_line: Rgb,
    /// Behind the status bar.
    status: Rgb,
    /// Behind selected text (the text keeps its colour).
    selection: Rgb,
    /// Behind a search match, and behind the match the caret is on (stronger).
    match: Rgb,
    match_current: Rgb,
    /// The line numbers, and the number of the caret's line (brighter).
    number: Rgb,
    number_current: Rgb,
    /// The status bar's dim text.
    dim: Rgb,
    /// `SEL` and the caret count (blue), `REC` (red), the leader in progress (amber).
    badge_select: Badge,
    badge_rec: Badge,
    badge_leader: Badge,
};

/// How the chrome looks: `tints` when the terminal told us its colours (null: plain, like vi: reverse video, no tint on the caret's line,
/// the palette's own colours); `mono` when no colour may be sent at all (`NO_COLOR`), which wins over `tints`.
pub const Look = struct {
    tints: ?Tints = null,
    mono: bool = false,
};

/// `a` moved `percent` percent (0 to 100) of the way to `b`, per channel, rounded to the nearest.
pub fn blend(a: Rgb, b: Rgb, percent: u8) Rgb {
    _ = a;
    _ = b;
    _ = percent;
    @panic("TODO");
}

/// The WCAG contrast ratio of two colours: (lighter + 0.05) / (darker + 0.05) with the relative luminance of sRGB; 1 for equal colours,
/// 21 for black on white.
pub fn contrast(a: Rgb, b: Rgb) f64 {
    _ = a;
    _ = b;
    @panic("TODO");
}

/// The tints for a terminal whose background is `bg` and whose foreground is `fg`. The requirements are the tests below; the percentages
/// are the implementer's to tune within them.
pub fn derive(bg: Rgb, fg: Rgb) Tints {
    _ = bg;
    _ = fg;
    @panic("TODO");
}

const testing = std.testing;

const Theme = struct { name: []const u8, bg: Rgb, fg: Rgb };
const themes = [_]Theme{
    .{ .name = "dark", .bg = .{ .r = 30, .g = 30, .b = 30 }, .fg = .{ .r = 204, .g = 204, .b = 204 } },
    .{ .name = "black", .bg = .{ .r = 0, .g = 0, .b = 0 }, .fg = .{ .r = 229, .g = 229, .b = 229 } },
    .{ .name = "white", .bg = .{ .r = 255, .g = 255, .b = 255 }, .fg = .{ .r = 0, .g = 0, .b = 0 } },
    .{ .name = "solarized light", .bg = .{ .r = 253, .g = 246, .b = 227 }, .fg = .{ .r = 101, .g = 123, .b = 131 } },
    .{ .name = "solarized dark", .bg = .{ .r = 0, .g = 43, .b = 54 }, .fg = .{ .r = 131, .g = 148, .b = 150 } },
    .{ .name = "gruvbox light", .bg = .{ .r = 251, .g = 241, .b = 199 }, .fg = .{ .r = 60, .g = 56, .b = 54 } },
};

test "blend moves a colour part of the way to another, per channel, rounded" {
    const black: Rgb = .{ .r = 0, .g = 0, .b = 0 };
    const white: Rgb = .{ .r = 255, .g = 255, .b = 255 };
    try testing.expectEqual(black, blend(black, white, 0));
    try testing.expectEqual(white, blend(black, white, 100));
    try testing.expectEqual(Rgb{ .r = 128, .g = 128, .b = 128 }, blend(black, white, 50)); // 127.5 rounds up
    try testing.expectEqual(Rgb{ .r = 26, .g = 26, .b = 26 }, blend(black, white, 10)); // 25.5 rounds up
    try testing.expectEqual(Rgb{ .r = 100, .g = 150, .b = 200 }, blend(.{ .r = 100, .g = 150, .b = 200 }, .{ .r = 100, .g = 150, .b = 200 }, 37));
    try testing.expectEqual(Rgb{ .r = 55, .g = 0, .b = 255 }, blend(.{ .r = 255, .g = 0, .b = 255 }, .{ .r = 0, .g = 0, .b = 255 }, 78)); // downwards too
}

test "contrast is the WCAG ratio" {
    const black: Rgb = .{ .r = 0, .g = 0, .b = 0 };
    const white: Rgb = .{ .r = 255, .g = 255, .b = 255 };
    try testing.expectApproxEqAbs(@as(f64, 21), contrast(black, white), 0.01);
    try testing.expectApproxEqAbs(@as(f64, 21), contrast(white, black), 0.01); // either order
    try testing.expectApproxEqAbs(@as(f64, 1), contrast(white, white), 0.0001);
    try testing.expectApproxEqAbs(@as(f64, 4.48), contrast(.{ .r = 119, .g = 119, .b = 119 }, white), 0.02); // #777 on white
}

test "every tint stays readable under the text and is told from the background, on dark and light themes" {
    for (themes) |t| {
        const k = derive(t.bg, t.fg);
        const base = contrast(t.fg, t.bg);
        errdefer std.debug.print("theme: {s}\n", .{t.name});
        // quiet surfaces lose little of the text's contrast, and are still a visible step off the background
        try testing.expect(contrast(t.fg, k.current_line) >= 0.8 * base);
        try testing.expect(contrast(t.fg, k.status) >= 0.75 * base);
        try testing.expect(contrast(k.current_line, t.bg) >= 1.03);
        try testing.expect(contrast(k.status, t.bg) >= 1.06);
        // a selection and matches are more visible, and the text on them is still readable
        try testing.expect(contrast(t.fg, k.selection) >= 0.6 * base);
        try testing.expect(contrast(k.selection, t.bg) >= 1.2);
        try testing.expect(contrast(t.fg, k.match) >= 0.6 * base);
        try testing.expect(contrast(k.match, t.bg) >= 1.2);
        try testing.expect(contrast(t.fg, k.match_current) >= 0.45 * base);
        try testing.expect(contrast(k.match_current, t.bg) >= contrast(k.match, t.bg)); // the current one stands out more
        // numbers are dim but readable; the caret line's is brighter
        try testing.expect(contrast(k.number, t.bg) >= 1.6);
        try testing.expect(contrast(k.number_current, t.bg) > contrast(k.number, t.bg));
        try testing.expect(contrast(k.number, t.bg) < base);
        // dim text on the status bar
        try testing.expect(contrast(k.dim, k.status) >= 1.6);
    }
}

test "badges are solid colours with text that reads on them" {
    for (themes) |t| {
        const k = derive(t.bg, t.fg);
        errdefer std.debug.print("theme: {s}\n", .{t.name});
        for ([_]Badge{ k.badge_select, k.badge_rec, k.badge_leader }) |b| {
            try testing.expect(contrast(b.fg, b.bg) >= 3.5);
            try testing.expect(contrast(b.bg, k.status) >= 1.3); // it stands out from the bar it sits on
        }
        // told apart: blue, red and amber are three different colours
        try testing.expect(!std.meta.eql(k.badge_select.bg, k.badge_rec.bg));
        try testing.expect(!std.meta.eql(k.badge_rec.bg, k.badge_leader.bg));
    }
}

test "the same background and foreground always give the same tints, and a dark theme tints toward light and a light one toward dark" {
    const a = derive(themes[0].bg, themes[0].fg);
    try testing.expectEqual(a, derive(themes[0].bg, themes[0].fg));
    // quiet surfaces move toward the foreground: lighter than a dark background, darker than a light one
    const dark = derive(themes[0].bg, themes[0].fg);
    try testing.expect(dark.current_line.r > themes[0].bg.r);
    const light = derive(themes[2].bg, themes[2].fg);
    try testing.expect(light.current_line.r < themes[2].bg.r);
}
