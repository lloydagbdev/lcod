//! The colours. A tool never names a colour: it asks the theme for a role, so a theme switch needs no tool.
const Color = @import("color.zig").Color;

/// The colour roles a tool draws with; a theme switch changes them without any tool naming a colour.
pub const Theme = struct {
    // surfaces, lowest to highest
    background: Color,
    sidebar: Color,
    sidebar_hover: Color,
    panel: Color,
    panel_hover: Color,
    /// Where text is typed or read.
    field: Color,
    // lines
    border: Color,
    border_subtle: Color,
    /// The focus ring and other "this is active" outlines.
    border_focus: Color,
    // text
    text: Color,
    text_dim: Color,
    // emphasis
    accent: Color,
    danger: Color,
    warning: Color,
    success: Color,
    /// A translucent tint laid under selected text.
    selection: Color,

    /// The built-in dark theme.
    pub const dark: Theme = .{
        .background = Color.rgb(28, 30, 38),
        .sidebar = Color.rgb(28, 30, 38),
        .sidebar_hover = Color.rgb(40, 42, 50),
        .panel = Color.rgb(34, 36, 44),
        .panel_hover = Color.rgb(46, 48, 57),
        .field = Color.rgb(20, 21, 27),
        .border = Color.rgb(69, 72, 80),
        .border_subtle = Color.rgb(59, 61, 70),
        .border_focus = Color.rgb(86, 156, 214),
        .text = Color.rgb(200, 205, 215),
        .text_dim = Color.rgb(131, 135, 144),
        .accent = Color.rgb(224, 146, 78),
        .danger = Color.rgb(228, 98, 98),
        .warning = Color.rgb(226, 178, 84),
        .success = Color.rgb(110, 196, 130),
        .selection = .{ .r = 86, .g = 156, .b = 214, .a = 110 },
    };
};
