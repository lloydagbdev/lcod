//! The window editor's colours as one value, a `Palette`: every colour the draw code uses, and nothing else. `dark` is the look the window had before themes (the values moved here unchanged);
//! the themes to come (docs/ROADMAP.md, "Later: themes") build other palettes. Pure: no window, no font, no editor state except the syntax classes it colours.
const std = @import("std");
const gris = @import("gris");
const editor = @import("editor");

const Color = gris.Color;

pub const Palette = struct {
    bg: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// What shows between panes and round them.
    window: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    border: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    border_focus: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// The bar that shows at a pane's top to grab it, and the preview of where a dragged pane lands.
    grab: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    grab_dots: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    drop_preview: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    gutter: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    status: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    popup: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    current_line: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    text: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// The file's name and the caret line's number: brighter than `text`.
    text_bright: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    dim: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    caret: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    caret_extra: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    selection: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    warn: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    match: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    match_current: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// The bar under the delimiters of the bracket pair next to the caret.
    pair: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    diag_error: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    diag_warning: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    diag_info: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// The status bar's badges (SELECT, the carets, REC, LEADER): white on a colour.
    badge_text: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    badge_select: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    badge_rec: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    badge_leader: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// Debugging: the breakpoint's dot, the mark at the line the program is stopped at, and that line's background.
    breakpoint: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    execution_mark: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    execution_line: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    /// Version control: a bar beside a line that changed against the last commit, dimmer than `text` on `gutter`.
    vcs_added: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    vcs_modified: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    vcs_removed: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO: the value of `dark`
    syntax_keyword: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO
    syntax_string: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO
    syntax_number: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO
    syntax_function: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO
    syntax_type: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO
    syntax_operator: Color = .{ .r = 0, .g = 0, .b = 0 }, // TODO

    /// What a syntax class looks like: `text` for plain, variable and punctuation, `dim` for a comment, the `syntax_*` hue for the others. TODO.
    pub fn syntax(p: *const Palette, class: editor.SyntaxClass) Color {
        _ = p;
        _ = class;
        @panic("TODO");
    }
};

/// The window's look before themes. TODO: the values of the old `colors` struct in `main.zig` (golden test below).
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
