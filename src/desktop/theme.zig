//! The window editor's colours as one value, a `Palette`: every colour the draw code uses, and nothing else. `dark` is the look the window had before themes (the values moved here unchanged);
//! the themes to come (docs/ROADMAP.md, "Later: themes") build other palettes. Pure: no window, no font, no editor state except the syntax classes it colours.
const std = @import("std");
const gris = @import("gris");
const editor = @import("editor");

const color = @import("color.zig");

const Color = gris.Color;
pub const Rgb = color.Rgb;

pub const Palette = struct {
    bg: Color = Color.rgb(28, 30, 38),
    /// What shows between panes and round them.
    window: Color = Color.rgb(16, 18, 23),
    border: Color = Color.rgb(46, 50, 62),
    border_focus: Color = Color.rgb(86, 156, 214),
    /// The bar that shows at a pane's top to grab it, and the preview of where a dragged pane lands.
    grab: Color = Color.rgb(74, 80, 100),
    grab_dots: Color = Color.rgb(170, 176, 192),
    drop_preview: Color = Color.rgb(86, 156, 214),
    gutter: Color = Color.rgb(24, 26, 33),
    status: Color = Color.rgb(34, 36, 44),
    popup: Color = Color.rgb(20, 22, 28),
    current_line: Color = Color.rgb(36, 39, 49),
    text: Color = Color.rgb(200, 205, 215),
    /// The file's name and the caret line's number: brighter than `text`.
    text_bright: Color = Color.rgb(236, 239, 246),
    dim: Color = Color.rgb(110, 115, 128),
    caret: Color = Color.rgb(86, 156, 214),
    caret_extra: Color = Color.rgb(224, 146, 78),
    selection: Color = Color.rgb(52, 74, 120),
    warn: Color = Color.rgb(224, 146, 78),
    match: Color = Color.rgb(70, 66, 40),
    match_current: Color = Color.rgb(120, 104, 40),
    /// The bar under the delimiters of the bracket pair next to the caret.
    pair: Color = Color.rgb(130, 170, 220),
    diag_error: Color = Color.rgb(229, 83, 83),
    diag_warning: Color = Color.rgb(224, 190, 78),
    diag_info: Color = Color.rgb(86, 156, 214),
    /// The status bar's badges (SELECT, the carets, REC, LEADER): white on a colour.
    badge_text: Color = Color.rgb(255, 255, 255),
    badge_select: Color = Color.rgb(0, 95, 175),
    badge_rec: Color = Color.rgb(175, 40, 40),
    badge_leader: Color = Color.rgb(150, 100, 20),
    /// Debugging: the breakpoint's dot, the mark at the line the program is stopped at, and that line's background.
    breakpoint: Color = Color.rgb(219, 68, 68),
    execution_mark: Color = Color.rgb(240, 200, 60),
    execution_line: Color = Color.rgb(64, 60, 30),
    /// Version control: a bar beside a line that changed against the last commit, dimmer than `text` on `gutter`.
    vcs_added: Color = Color.rgb(106, 168, 110),
    vcs_modified: Color = Color.rgb(92, 146, 204),
    vcs_removed: Color = Color.rgb(200, 96, 96),
    syntax_keyword: Color = Color.rgb(198, 120, 221),
    syntax_string: Color = Color.rgb(152, 195, 121),
    syntax_number: Color = Color.rgb(209, 154, 102),
    syntax_function: Color = Color.rgb(97, 175, 239),
    syntax_type: Color = Color.rgb(86, 182, 194),
    syntax_operator: Color = Color.rgb(224, 108, 117),

    /// What a syntax class looks like: `text` for plain, variable and punctuation, `dim` for a comment, the `syntax_*` hue for the others.
    pub fn syntax(p: *const Palette, class: editor.SyntaxClass) Color {
        return switch (class) {
            .plain, .variable, .punctuation => p.text,
            .keyword => p.syntax_keyword,
            .string => p.syntax_string,
            .number => p.syntax_number,
            .comment => p.dim,
            .function => p.syntax_function,
            .type => p.syntax_type,
            .operator => p.syntax_operator,
        };
    }
};

/// The window's look before themes: the values of the old `colors` struct in `main.zig`, unchanged (golden test below).
pub const dark: Palette = .{};

// ---------------------------------------------------------------- a theme and the palette it makes

/// What a person (or a built-in) chooses: a base colour, an accent and a handful of numbers. `derive` makes the whole `Palette` from it: every surface a step in lightness from the base, every text colour made
/// readable on the surfaces it is drawn on. Steps are in OKLab lightness (0.01 is about a just-visible change) and signed: positive is **raised** (towards the foreground: lighter on a dark base, darker on a light one),
/// negative is **recessed** (away from it); a surface that cannot move the way its step says (a recessed surface on a base that is already near white) moves the other way instead, so it never ends up the base's own colour.
/// Fields have defaults so a theme file names only what differs (`theme file` step of docs/ROADMAP.md).
pub const Theme = struct {
    /// The pane's background: the base everything else is derived from; the palette's `bg` is exactly this.
    background: Rgb,
    /// The text colour, before the guard; null: derived from the base (a light grey-white on a dark base, a dark grey-black on a light one).
    foreground: ?Rgb = null,
    /// The colour of the caret, the focused border, the selection's hue and the drop preview.
    accent: Rgb,
    /// What shows between panes and round them.
    window_step: f32 = -0.07,
    gutter_step: f32 = -0.02,
    /// The pane bars.
    status_step: f32 = 0.03,
    /// Lists, prompts and popups.
    popup_step: f32 = -0.04,
    current_line_step: f32 = 0.03,
    border_step: f32 = 0.07,
    /// The grab bar at a pane's top.
    grab_step: f32 = 0.20,
    /// How far the selection (the accent's hue, kept dark enough to read text on) is from the base in lightness.
    selection_step: f32 = 0.08,
    /// The guard's minimums (WCAG contrast ratio): text, dim text (comments, line numbers, details) and marks (the caret, symbols in the gutter, diagnostics).
    min_text: f32 = 4.5,
    min_dim: f32 = 3.0,
    min_mark: f32 = 3.0,
};

/// The look the window had before themes, as a theme: `derive(dark_theme)` is close to `dark` (the test says how close, field by field). TODO: the steps and the accent fitted to do so.
pub const dark_theme: Theme = .{ .background = .{ .r = 28, .g = 30, .b = 38 }, .accent = .{ .r = 86, .g = 156, .b = 214 } };

/// The built-in light theme. TODO: its numbers.
pub const light_theme: Theme = .{ .background = .{ .r = 250, .g = 250, .b = 252 }, .accent = .{ .r = 0, .g = 95, .b = 175 } };

/// The palette a theme makes. Pure and deterministic. Rules: `bg` is `t.background`; each surface (`window`, `gutter`, `status`, `popup`, `current_line`, `border`, `grab`) is `color.elevate(background, its step)` (with the
/// flip described at `Theme`); `selection` has the accent's hue (and a part of its chroma) at the base's lightness plus `selection_step` towards the foreground; `match`, `match_current` and `execution_line` are tints of
/// the warning hue the same way; `text` is the foreground, `text_bright` a step brighter, `dim` a step towards the base; the accent colours (`caret`, `border_focus`, `drop_preview`, `pair`, `diag_info`, `vcs_modified`)
/// have the accent's hue; the status colours (`warn`, `caret_extra`, `diag_warning`, `diag_error`, `breakpoint`, `execution_mark`, `vcs_added`, `vcs_removed`, the badges) have fixed hues of their own (red, orange, yellow,
/// green, blue) at a lightness and chroma the guard then adjusts; the six `syntax_*` hues are spread round the hue wheel at one lightness and chroma, then adjusted. Last, **every pair of `pairs` is guarded**
/// (`color.ensureContrast`, lightness only, text against each surface it is drawn on, in the order of `pairs`, repeated until nothing changes or three passes), and every surface pair is kept `surface_min` apart: the result
/// meets each minimum or the best black or white can do. TODO.
pub fn derive(t: Theme) Palette {
    _ = t;
    @panic("TODO");
}

/// How different two surfaces must be to be told apart (WCAG ratio): small, because the surfaces are meant to be quiet.
pub const surface_min: f32 = 1.03;

/// Which minimum a pair has.
pub const Min = enum { text, dim, mark, surface };

/// A colour that is read on a surface: the names of two `Palette` fields and how readable it must be.
pub const Pair = struct { fg: []const u8, bg: []const u8, min: Min };

/// Every pair the guard keeps: text on the surfaces it is drawn on, marks on the gutter and the pane, the badges' words on the badges, the surfaces apart from the base.
pub const pairs = [_]Pair{
    .{ .fg = "text", .bg = "bg", .min = .text },
    .{ .fg = "text_bright", .bg = "bg", .min = .text },
    .{ .fg = "text", .bg = "current_line", .min = .text },
    .{ .fg = "text", .bg = "selection", .min = .text },
    .{ .fg = "text", .bg = "match", .min = .text },
    .{ .fg = "text", .bg = "match_current", .min = .text },
    .{ .fg = "text", .bg = "popup", .min = .text },
    .{ .fg = "text", .bg = "status", .min = .text },
    .{ .fg = "text_bright", .bg = "status", .min = .text },
    .{ .fg = "text_bright", .bg = "gutter", .min = .text },
    .{ .fg = "dim", .bg = "bg", .min = .dim },
    .{ .fg = "dim", .bg = "gutter", .min = .dim },
    .{ .fg = "dim", .bg = "popup", .min = .dim },
    .{ .fg = "dim", .bg = "status", .min = .dim },
    .{ .fg = "syntax_keyword", .bg = "bg", .min = .text },
    .{ .fg = "syntax_string", .bg = "bg", .min = .text },
    .{ .fg = "syntax_number", .bg = "bg", .min = .text },
    .{ .fg = "syntax_function", .bg = "bg", .min = .text },
    .{ .fg = "syntax_type", .bg = "bg", .min = .text },
    .{ .fg = "syntax_operator", .bg = "bg", .min = .text },
    .{ .fg = "syntax_keyword", .bg = "current_line", .min = .text },
    .{ .fg = "syntax_string", .bg = "current_line", .min = .text },
    .{ .fg = "syntax_number", .bg = "current_line", .min = .text },
    .{ .fg = "syntax_function", .bg = "current_line", .min = .text },
    .{ .fg = "syntax_type", .bg = "current_line", .min = .text },
    .{ .fg = "syntax_operator", .bg = "current_line", .min = .text },
    .{ .fg = "syntax_keyword", .bg = "selection", .min = .dim },
    .{ .fg = "syntax_string", .bg = "selection", .min = .dim },
    .{ .fg = "syntax_number", .bg = "selection", .min = .dim },
    .{ .fg = "syntax_function", .bg = "selection", .min = .dim },
    .{ .fg = "syntax_type", .bg = "selection", .min = .dim },
    .{ .fg = "syntax_operator", .bg = "selection", .min = .dim },
    .{ .fg = "badge_text", .bg = "badge_select", .min = .text },
    .{ .fg = "badge_text", .bg = "badge_rec", .min = .text },
    .{ .fg = "badge_text", .bg = "badge_leader", .min = .text },
    .{ .fg = "diag_error", .bg = "bg", .min = .mark },
    .{ .fg = "diag_warning", .bg = "bg", .min = .mark },
    .{ .fg = "diag_info", .bg = "bg", .min = .mark },
    .{ .fg = "warn", .bg = "status", .min = .mark },
    .{ .fg = "vcs_added", .bg = "gutter", .min = .mark },
    .{ .fg = "vcs_modified", .bg = "gutter", .min = .mark },
    .{ .fg = "vcs_removed", .bg = "gutter", .min = .mark },
    .{ .fg = "breakpoint", .bg = "gutter", .min = .mark },
    .{ .fg = "execution_mark", .bg = "gutter", .min = .mark },
    .{ .fg = "caret", .bg = "bg", .min = .mark },
    .{ .fg = "caret_extra", .bg = "bg", .min = .mark },
    .{ .fg = "pair", .bg = "bg", .min = .mark },
    .{ .fg = "border_focus", .bg = "bg", .min = .mark },
    .{ .fg = "border", .bg = "bg", .min = .surface },
    .{ .fg = "window", .bg = "bg", .min = .surface },
    .{ .fg = "gutter", .bg = "bg", .min = .surface },
    .{ .fg = "status", .bg = "bg", .min = .surface },
    .{ .fg = "popup", .bg = "bg", .min = .surface },
    .{ .fg = "current_line", .bg = "bg", .min = .surface },
    .{ .fg = "selection", .bg = "bg", .min = .surface },
};

const golden = [_]struct { []const u8, u8, u8, u8 }{
    .{ "bg", 28, 30, 38 },
    .{ "window", 16, 18, 23 },
    .{ "border", 46, 50, 62 },
    .{ "border_focus", 86, 156, 214 },
    .{ "grab", 74, 80, 100 },
    .{ "grab_dots", 170, 176, 192 },
    .{ "drop_preview", 86, 156, 214 },
    .{ "gutter", 24, 26, 33 },
    .{ "status", 34, 36, 44 },
    .{ "popup", 20, 22, 28 },
    .{ "current_line", 36, 39, 49 },
    .{ "text", 200, 205, 215 },
    .{ "text_bright", 236, 239, 246 },
    .{ "dim", 110, 115, 128 },
    .{ "caret", 86, 156, 214 },
    .{ "caret_extra", 224, 146, 78 },
    .{ "selection", 52, 74, 120 },
    .{ "warn", 224, 146, 78 },
    .{ "match", 70, 66, 40 },
    .{ "match_current", 120, 104, 40 },
    .{ "pair", 130, 170, 220 },
    .{ "diag_error", 229, 83, 83 },
    .{ "diag_warning", 224, 190, 78 },
    .{ "diag_info", 86, 156, 214 },
    .{ "badge_text", 255, 255, 255 },
    .{ "badge_select", 0, 95, 175 },
    .{ "badge_rec", 175, 40, 40 },
    .{ "badge_leader", 150, 100, 20 },
    .{ "breakpoint", 219, 68, 68 },
    .{ "execution_mark", 240, 200, 60 },
    .{ "execution_line", 64, 60, 30 },
    .{ "vcs_added", 106, 168, 110 },
    .{ "vcs_modified", 92, 146, 204 },
    .{ "vcs_removed", 200, 96, 96 },
    .{ "syntax_keyword", 198, 120, 221 },
    .{ "syntax_string", 152, 195, 121 },
    .{ "syntax_number", 209, 154, 102 },
    .{ "syntax_function", 97, 175, 239 },
    .{ "syntax_type", 86, 182, 194 },
    .{ "syntax_operator", 224, 108, 117 },
};

test "dark is the look the window had: every colour, unchanged" {
    const fields = @typeInfo(Palette).@"struct".field_names;
    try std.testing.expectEqual(golden.len, fields.len); // a new colour is a new row of `golden`, on purpose
    inline for (fields) |name| {
        const c: Color = @field(dark, name);
        var found = false;
        for (golden) |g| {
            if (!std.mem.eql(u8, g[0], name)) continue;
            found = true;
            try std.testing.expectEqual(@as(u8, g[1]), c.r);
            try std.testing.expectEqual(@as(u8, g[2]), c.g);
            try std.testing.expectEqual(@as(u8, g[3]), c.b);
            try std.testing.expectEqual(@as(u8, 255), c.a);
        }
        try std.testing.expect(found);
    }
}

test "a syntax class takes its colour from the palette" {
    const c = dark.syntax(.keyword);
    try std.testing.expectEqual(dark.syntax_keyword, c);
    try std.testing.expectEqual(dark.text, dark.syntax(.plain));
    try std.testing.expectEqual(dark.text, dark.syntax(.variable));
    try std.testing.expectEqual(dark.text, dark.syntax(.punctuation));
    try std.testing.expectEqual(dark.dim, dark.syntax(.comment));
    try std.testing.expectEqual(dark.syntax_string, dark.syntax(.string));
    try std.testing.expectEqual(dark.syntax_number, dark.syntax(.number));
    try std.testing.expectEqual(dark.syntax_function, dark.syntax(.function));
    try std.testing.expectEqual(dark.syntax_type, dark.syntax(.type));
    try std.testing.expectEqual(dark.syntax_operator, dark.syntax(.operator));
    var other = dark;
    other.syntax_keyword = Color.rgb(1, 2, 3);
    other.text = Color.rgb(4, 5, 6);
    try std.testing.expectEqual(Color.rgb(1, 2, 3), other.syntax(.keyword));
    try std.testing.expectEqual(Color.rgb(4, 5, 6), other.syntax(.plain));
}

// ---------------------------------------------------------------- tests of the derivation

const testing = std.testing;

fn colourNamed(p: Palette, name: []const u8) Rgb {
    inline for (@typeInfo(Palette).@"struct".field_names) |field| {
        if (std.mem.eql(u8, field, name)) {
            const c: Color = @field(p, field);
            return .{ .r = c.r, .g = c.g, .b = c.b };
        }
    }
    @panic("no such palette field");
}

fn minOf(t: Theme, m: Min) f32 {
    return switch (m) {
        .text => t.min_text,
        .dim => t.min_dim,
        .mark => t.min_mark,
        .surface => surface_min,
    };
}

/// The distance of two colours in OKLab.
fn labDistance(a: Rgb, b: Rgb) f32 {
    const x = color.toOklch(a);
    const y = color.toOklch(b);
    const xa = x.c * @cos(std.math.degreesToRadians(x.h));
    const xb = x.c * @sin(std.math.degreesToRadians(x.h));
    const ya = y.c * @cos(std.math.degreesToRadians(y.h));
    const yb = y.c * @sin(std.math.degreesToRadians(y.h));
    return std.math.sqrt((x.l - y.l) * (x.l - y.l) + (xa - ya) * (xa - ya) + (xb - yb) * (xb - yb));
}

fn hueDist(a: f32, b: f32) f32 {
    const d = @abs(a - b);
    return @min(d, 360 - d);
}

/// Fails with the names when a pair of the palette is below its minimum and could have been better (black or white on the pair's background gets more).
fn expectPairs(t: Theme, p: Palette, what: []const u8) !void {
    for (pairs) |pair| {
        const fg = colourNamed(p, pair.fg);
        const bg = colourNamed(p, pair.bg);
        const got = color.contrast(fg, bg);
        const want = minOf(t, pair.min);
        const best = @max(color.contrast(.{ .r = 0, .g = 0, .b = 0 }, bg), color.contrast(.{ .r = 255, .g = 255, .b = 255 }, bg));
        if (pair.min == .surface) {
            // two surfaces: just apart (they have no better to be: a surface is not black or white)
            if (got < want - 0.005) {
                std.debug.print("{s}: {s} on {s} is {d:.3}, a surface pair needs {d:.3}\n", .{ what, pair.fg, pair.bg, got, want });
                return error.SurfacesNotApart;
            }
        } else if (got < want - 0.05 and got < best - 0.05) {
            std.debug.print("{s}: {s} on {s} is {d:.3}, wanted {d:.2} (black or white would give {d:.2})\n", .{ what, pair.fg, pair.bg, got, want, best });
            return error.NotReadable;
        }
    }
}

test "derive is deterministic, and bg is the base exactly" {
    const a = derive(dark_theme);
    const b = derive(dark_theme);
    try testing.expectEqualDeep(a, b);
    try testing.expectEqual(Color.rgb(28, 30, 38), a.bg);
    try testing.expectEqual(Color.rgb(250, 250, 252), derive(light_theme).bg);
}

test "the dark theme derives to the look the window had, field by field, within a tolerance" {
    const p = derive(dark_theme);
    // (field, the largest OKLab distance allowed): quiet surfaces are held closely, hues that the guard and the hue table choose are given more room
    const tol = [_]struct { []const u8, f32 }{
        .{ "bg", 0.001 },           .{ "window", 0.03 },          .{ "gutter", 0.03 },         .{ "status", 0.03 },          .{ "popup", 0.03 },
        .{ "current_line", 0.03 },  .{ "border", 0.03 },          .{ "grab", 0.05 },           .{ "text", 0.05 },            .{ "text_bright", 0.05 },
        .{ "dim", 0.06 },           .{ "caret", 0.05 },           .{ "border_focus", 0.05 },   .{ "drop_preview", 0.05 },    .{ "selection", 0.06 },
        .{ "match", 0.07 },         .{ "match_current", 0.07 },   .{ "execution_line", 0.07 }, .{ "diag_error", 0.08 },      .{ "diag_warning", 0.08 },
        .{ "diag_info", 0.08 },     .{ "warn", 0.08 },            .{ "caret_extra", 0.08 },    .{ "breakpoint", 0.08 },      .{ "execution_mark", 0.08 },
        .{ "vcs_added", 0.08 },     .{ "vcs_modified", 0.08 },    .{ "vcs_removed", 0.08 },    .{ "badge_select", 0.08 },    .{ "badge_rec", 0.08 },
        .{ "badge_leader", 0.08 },  .{ "badge_text", 0.02 },      .{ "pair", 0.08 },           .{ "syntax_keyword", 0.09 },  .{ "syntax_string", 0.09 },
        .{ "syntax_number", 0.09 }, .{ "syntax_function", 0.09 }, .{ "syntax_type", 0.09 },    .{ "syntax_operator", 0.09 },
    };
    for (tol) |row| {
        const got = colourNamed(p, row[0]);
        const was = colourNamed(dark, row[0]);
        const d = labDistance(got, was);
        if (d > row[1]) {
            std.debug.print("{s}: ({d}, {d}, {d}) is {d:.3} from the old ({d}, {d}, {d}), allowed {d:.3}\n", .{ row[0], got.r, got.g, got.b, d, was.r, was.g, was.b, row[1] });
            return error.TooFarFromTheOldLook;
        }
    }
}

test "the built-in themes meet every pair: readable text on its surfaces, marks seen, surfaces apart" {
    try expectPairs(dark_theme, derive(dark_theme), "dark");
    try expectPairs(light_theme, derive(light_theme), "light");
    const light = derive(light_theme);
    try testing.expect(color.toOklch(colourNamed(light, "bg")).l > 0.9);
    try testing.expect(color.toOklch(colourNamed(light, "text")).l < 0.45); // dark text on a light base
    try testing.expect(color.toOklch(colourNamed(derive(dark_theme), "text")).l > 0.75);
}

test "surfaces are raised towards the foreground and recessed away from it, on a dark base and on a light one" {
    const dk = derive(dark_theme);
    const bg_l = color.toOklch(colourNamed(dk, "bg")).l;
    for ([_][]const u8{ "status", "current_line", "border", "grab" }) |n| try testing.expect(color.toOklch(colourNamed(dk, n)).l > bg_l + 0.005);
    for ([_][]const u8{ "window", "gutter", "popup" }) |n| try testing.expect(color.toOklch(colourNamed(dk, n)).l < bg_l - 0.005);
    const lt = derive(light_theme);
    const lbg = color.toOklch(colourNamed(lt, "bg")).l;
    for ([_][]const u8{ "status", "current_line", "border", "grab" }) |n| try testing.expect(color.toOklch(colourNamed(lt, n)).l < lbg - 0.005); // raised is darker on a light base
    // a recessed surface that has no room (the base is almost white) goes the other way rather than being the base's colour
    for ([_][]const u8{ "window", "gutter", "popup" }) |n| try testing.expect(labDistance(colourNamed(lt, n), colourNamed(lt, "bg")) > 0.005);
}

test "the numbers move the colours as their names say" {
    var t = dark_theme;
    const base = derive(t);
    t.status_step += 0.02;
    const more = derive(t);
    try testing.expectApproxEqAbs(color.toOklch(colourNamed(base, "status")).l + 0.02, color.toOklch(colourNamed(more, "status")).l, 0.006);
    try testing.expectEqual(base.gutter, more.gutter); // the others stay

    t = dark_theme;
    t.accent = .{ .r = 60, .g = 170, .b = 80 }; // green
    const green = derive(t);
    const ah = color.toOklch(t.accent).h;
    try testing.expect(hueDist(color.toOklch(colourNamed(green, "caret")).h, ah) < 10);
    try testing.expect(hueDist(color.toOklch(colourNamed(green, "border_focus")).h, ah) < 10);
    try testing.expect(hueDist(color.toOklch(colourNamed(green, "selection")).h, ah) < 12);
    try testing.expectEqual(base.warn, green.warn); // the status colours do not follow the accent

    t = dark_theme;
    t.min_text = 7.0;
    const strict = derive(t);
    try testing.expect(color.contrast(colourNamed(strict, "text"), colourNamed(strict, "bg")) >= 6.9);
    try expectPairs(t, strict, "min_text 7");

    t = dark_theme;
    t.foreground = .{ .r = 255, .g = 200, .b = 120 }; // a warm text
    const warm = derive(t);
    try testing.expect(hueDist(color.toOklch(colourNamed(warm, "text")).h, color.toOklch(t.foreground.?).h) < 12);
}

test "the guard holds for any base and accent: pairs met or the best possible, all colours valid, no panic" {
    var prng = std.Random.DefaultPrng.init(31);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var t = dark_theme;
        t.background = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
        t.accent = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
        const p = derive(t);
        try testing.expectEqual(Color.rgb(t.background.r, t.background.g, t.background.b), p.bg);
        try expectPairs(t, p, "random");
    }
}

test "the extremes derive: the corners of the colour cube, a ramp of greys, and a theme with silly numbers" {
    var v: u16 = 0;
    while (v <= 255) : (v += 15) {
        var t = dark_theme;
        t.background = .{ .r = @intCast(v), .g = @intCast(v), .b = @intCast(v) };
        const p = derive(t);
        try expectPairs(t, p, "grey ramp");
    }
    for ([_]u8{ 0, 255 }) |r| for ([_]u8{ 0, 255 }) |g| for ([_]u8{ 0, 255 }) |b| {
        var t = dark_theme;
        t.background = .{ .r = r, .g = g, .b = b };
        t.accent = .{ .r = b, .g = r, .b = g };
        _ = derive(t);
    };
    var wild = dark_theme;
    wild.window_step = 9;
    wild.gutter_step = -9;
    wild.selection_step = std.math.inf(f32);
    wild.min_text = 100;
    wild.min_dim = -3;
    wild.min_mark = std.math.nan(f32);
    _ = derive(wild); // clamped or ignored, never a panic
}

test "the six syntax hues are told apart on both built-in themes" {
    for ([_]Theme{ dark_theme, light_theme }) |t| {
        const p = derive(t);
        const names = [_][]const u8{ "syntax_keyword", "syntax_string", "syntax_number", "syntax_function", "syntax_type", "syntax_operator" };
        for (names, 0..) |a, i| for (names[i + 1 ..]) |b| try testing.expect(labDistance(colourNamed(p, a), colourNamed(p, b)) > 0.04);
    }
}
