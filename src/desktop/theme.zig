//! The window editor's colours as one value, a `Palette`: every colour the draw code uses, and nothing else. `dark` is the look the window had before themes (the values moved here unchanged);
//! the themes to come (docs/ROADMAP.md, "Later: themes") build other palettes. Pure: no window, no font, no editor state except the syntax classes it colours.
const std = @import("std");
const gris = @import("gris");
const editor = @import("editor");

const Color = gris.Color;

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
