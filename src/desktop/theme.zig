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
    /// The colours of the syntax classes and of comments, when the theme has its own (Ayu, Nord, GitHub and the Visual Studio themes each do); null for each: the hue table (`syntax_hue_base`, one lightness and chroma
    /// for all six) that every theme without them shares. A colour named here is the one **before the guard**: if it already reads on every surface it is drawn on (`pairs`) it is used exactly; if not, only its lightness
    /// moves, as little as it takes (its hue stays), exactly as for the derived colours. `comment` is the palette's `dim` (comments, line numbers, details).
    syntax_keyword: ?Rgb = null,
    syntax_string: ?Rgb = null,
    syntax_number: ?Rgb = null,
    syntax_function: ?Rgb = null,
    syntax_type: ?Rgb = null,
    syntax_operator: ?Rgb = null,
    comment: ?Rgb = null,
    /// What shows between panes and round them.
    window_step: f32 = -0.054,
    gutter_step: f32 = -0.018,
    /// The pane bars.
    status_step: f32 = 0.025,
    /// Lists, prompts and popups.
    popup_step: f32 = -0.036,
    current_line_step: f32 = 0.038,
    border_step: f32 = 0.082,
    /// The grab bar at a pane's top, and the dots on it a further step so they read there.
    grab_step: f32 = 0.197,
    grab_dots_step: f32 = 0.32,
    /// How far the selection (the accent's hue, kept dark enough to read text on) is from the base in lightness.
    selection_step: f32 = 0.18,
    /// The same for the search matches (the warning hue): a quiet tint for a match and a stronger one for the current match, and the
    /// tinted line the debugger stops at.
    match_step: f32 = 0.14,
    match_current_step: f32 = 0.23,
    execution_line_step: f32 = 0.116,
    /// How much of the accent's (or the warning's) chroma a tint keeps: the matches stay pale, the selection carries more of the accent.
    selection_chroma: f32 = 0.73,
    match_chroma: f32 = 0.32,
    match_current_chroma: f32 = 0.55,
    execution_line_chroma: f32 = 0.36,
    /// The bracket-pair mark: the accent raised by this much (and a little less chroma), so it reads on the pane.
    pair_step: f32 = 0.056,
    pair_chroma: f32 = 0.76,
    /// The version-control mark for a modified line: the accent a touch nearer the base.
    vcs_modified_step: f32 = -0.024,
    /// `text_bright` is a step away from the base and `dim` a step towards it; a `dim` that would land nearer the base than the text flips
    /// away from it (a mid-lightness grey cannot be read on any of the surfaces).
    text_bright_step: f32 = 0.105,
    dim_step: f32 = 0.29,
    /// The status badges sit this far from the base towards the foreground, and the leader badge this much further.
    badge_step: f32 = 0.25,
    badge_leader_step: f32 = 0.05,
    /// The guard's minimums (WCAG contrast ratio): text, dim text (comments, line numbers, details) and marks (the caret, symbols in the gutter, diagnostics).
    min_text: f32 = 4.5,
    min_dim: f32 = 3.0,
    min_mark: f32 = 3.0,
};

/// The look the window had before themes, as a theme: `derive(dark_theme)` is close to `dark` (the test says how close, field by field); the steps above are fitted to it.
pub const dark_theme: Theme = .{ .background = .{ .r = 28, .g = 30, .b = 38 }, .accent = .{ .r = 86, .g = 156, .b = 214 } };

/// The built-in light theme: a near-white base, the same blue accent family at a lower lightness (where dark text reads on it), and the same
/// steps: the surfaces that cannot go lighter than a near-white base flip and come out slightly darker instead.
pub const light_theme: Theme = .{ .background = .{ .r = 250, .g = 250, .b = 252 }, .accent = .{ .r = 0, .g = 95, .b = 175 } };

/// The largest step a theme may ask for: half the lightness axis. Past that the colour is black or white whichever way it goes, so the request
/// says nothing the clamp below does not; any value is accepted, none of them can trap or loop.
const max_step: f32 = 0.5;

/// The range the guard's minimums are clamped to: a ratio of 1 is "any two colours" and 21 is black on white, the most WCAG contrast there is.
const min_contrast: f32 = 1.0;
const max_contrast: f32 = 21.0;

/// Bisection steps for the safety clamp and the surface pair. The interval is at most 1 of lightness, so after 24 the error is below 1 / 2^24,
/// far below one 8-bit channel.
const safety_steps: u8 = 24;

/// How far past the point where black and white reach a minimum a text background is kept, as a luminance. Without it a background can sit on the
/// tie, where `ensureContrast` is free to move a colour towards black on one surface and towards white on the next; 0.02 keeps a clear margin (the
/// tie's own luminance slope is about 2 to 3 per unit of lightness, so this is a few 8-bit steps).
const tint_margin: f32 = 0.02;

/// How many times the pair guard runs: the pairs that share a colour (text on the pane, then on the selection) can move each other, and three
/// passes settle what one pass cannot; stopping early when nothing changes is the common case.
const guard_passes: u8 = 3;

/// The derived text of a base with no foreground: a light grey-white (the old window's text colour) and a dark grey-black, with a barely
/// blue-grey tint. The base's luminance picks between them (see `derive`), not its OKLab lightness: that is what WCAG sees.
const text_light_lightness: f32 = 0.847;
const text_dark_lightness: f32 = 0.22;
const text_chroma: f32 = 0.015;
const text_hue: f32 = 265;

/// The fixed hue of each status colour, in OKLCH degrees: red, orange, yellow, green, blue. Six syntax hues are spread round the wheel from
/// `syntax_hue_base` by `syntax_hue_step`; six steps of 60 degrees, and the base hue 15 lands within a few degrees of the old window's syntax
/// colours (17, 64, 133, 206, 245, 318).
const hue_red: f32 = 25;
const hue_orange: f32 = 60;
/// The leader badge was a yellow-orange in the old look: 12 degrees past the orange.
const hue_leader: f32 = 72;
const hue_yellow: f32 = 92;
const hue_green: f32 = 146;
const hue_blue: f32 = 255;
const syntax_hue_base: f32 = 15;
const syntax_hue_step: f32 = 60;

/// The status colours' lightness and chroma, fitted to the old look: the warning orange, the error and breakpoint reds, the warning yellow and the
/// execution mark (brighter, it is a line mark), the version-control green and red, and the badges' chroma (a blue, a red and a yellow-orange).
const warn_lightness: f32 = 0.726;
const warn_chroma: f32 = 0.126;
const error_lightness: f32 = 0.62;
const breakpoint_lightness: f32 = 0.60;
const error_chroma: f32 = 0.18;
const warning_lightness: f32 = 0.81;
const warning_chroma: f32 = 0.135;
const execution_mark_lightness: f32 = 0.845;
const execution_mark_chroma: f32 = 0.155;
const added_lightness: f32 = 0.674;
const added_chroma: f32 = 0.106;
const removed_lightness: f32 = 0.615;
const removed_chroma: f32 = 0.133;
const badge_select_chroma: f32 = 0.148;
const badge_rec_chroma: f32 = 0.172;
const badge_leader_chroma: f32 = 0.109;

/// The six syntax hues: one lightness and chroma for all, so the six read as one family (the old window's varied lightness a little; the
/// guard adjusts each one against the surface it lands on anyway).
const syntax_lightness: f32 = 0.72;
const syntax_chroma: f32 = 0.13;

/// An sRGB colour for a non-finite or out-of-range lightness: clamped, never a NaN (a NaN would reach `fromOklch`, which handles it, but a NaN
/// lightness would make every comparison below false and the bisection meaningless).
fn clampLightness(v: f32) f32 {
    if (std.math.isNan(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// A theme's step as it is used: finite and within `max_step`. A NaN is no request at all (0), and an infinity is as far as a step can go.
fn clampStep(v: f32) f32 {
    if (std.math.isNan(v)) return 0.0;
    return std.math.clamp(v, -max_step, max_step);
}

/// A guard minimum as it is used: within the range a WCAG ratio can have; a NaN keeps the built-in default.
fn clampMinimum(v: f32, fallback: f32) f32 {
    if (std.math.isNan(v)) return fallback;
    return std.math.clamp(v, min_contrast, max_contrast);
}

/// A fraction (how much chroma a tint keeps): finite, 0 to 1. A NaN keeps none, which is a grey, still a valid colour.
fn clampFraction(v: f32) f32 {
    if (std.math.isNan(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// A palette colour (which carries alpha) from an opaque `Rgb`.
fn colorOf(c: Rgb) Color {
    return Color.rgb(c.r, c.g, c.b);
}

/// The colour at a lightness for a hue and chroma; the gamut clip and the clamping are `color.fromOklch`'s.
fn atLightness(l: f32, chroma: f32, hue: f32) Rgb {
    const c = if (std.math.isNan(chroma) or chroma < 0.0) 0.0 else chroma;
    return color.fromOklch(.{ .l = clampLightness(l), .c = c, .h = hue });
}

/// Whether a surface is on the text's side of a readability boundary: for light text its luminance is low enough that black cannot reach the
/// minimum; for dark text high enough that white cannot. Then the only way for `ensureContrast` to move a text colour is towards the text, on every
/// surface it is drawn on, which is what makes the pass over the pairs settle instead of oscillating.
fn safeSide(c: Rgb, light_text: bool, limit: f32) bool {
    const l = color.luminance(c);
    return if (light_text) l <= limit else l >= limit;
}

/// The lightness closest to `wanted` that is a safe background for the text's side: light text needs a dark enough surface, so its lightness comes
/// down; dark text needs a light enough one, so it goes up. Returns `wanted` when it is already safe.
fn safetyLightness(wanted: f32, chroma: f32, hue: f32, light_text: bool, limit: f32) f32 {
    const l = clampLightness(wanted);
    if (safeSide(atLightness(l, chroma, hue), light_text, limit)) return l;
    // Luminance grows with lightness at a fixed hue and chroma (through the gamut clip it never falls), so halving finds the boundary.
    var lo: f32 = if (light_text) 0.0 else l;
    var hi: f32 = if (light_text) l else 1.0;
    var step: u8 = 0;
    while (step < safety_steps) : (step += 1) {
        const mid = (lo + hi) * 0.5;
        if (safeSide(atLightness(mid, chroma, hue), light_text, limit)) {
            if (light_text) lo = mid else hi = mid;
        } else {
            if (light_text) hi = mid else lo = mid;
        }
    }
    return if (light_text) lo else hi;
}

/// A surface: the base raised (positive step) or recessed (negative) towards the foreground. A step past black or white flips, so the surface
/// still differs from the base; a text background (`limit` set) is then moved to the readable side of the boundary.
fn surfaceColor(base: color.Oklch, dir: f32, step: f32, light_text: bool, limit: ?f32) Rgb {
    const s = clampStep(step);
    var target = base.l + s * dir;
    if (target < 0.0 or target > 1.0) target = base.l - s * dir;
    if (limit) |l| target = safetyLightness(target, base.c, base.h, light_text, l);
    return atLightness(target, base.c, base.h);
}

/// A tint: the base's lightness plus a step towards the foreground, at a hue and a share of its chroma, kept readable as text's surface.
fn tintColor(base: color.Oklch, dir: f32, step: f32, hue: f32, chroma: f32, light_text: bool, limit: f32) Rgb {
    const target = base.l + clampStep(step) * dir;
    return atLightness(safetyLightness(target, chroma, hue, light_text, limit), chroma, hue);
}

/// A palette field's colour by its name (`pairs` holds names, not fields).
fn rgbOf(p: *const Palette, name: []const u8) Rgb {
    inline for (@typeInfo(Palette).@"struct".field_names) |field| {
        if (std.mem.eql(u8, field, name)) {
            const c: Color = @field(p.*, field);
            return .{ .r = c.r, .g = c.g, .b = c.b };
        }
    }
    unreachable;
}

/// Set a palette field by its name.
fn setRgb(p: *Palette, name: []const u8, c: Rgb) void {
    inline for (@typeInfo(Palette).@"struct".field_names) |field| {
        if (std.mem.eql(u8, field, name)) {
            @field(p.*, field) = Color.rgb(c.r, c.g, c.b);
            return;
        }
    }
    unreachable;
}

fn same(a: Rgb, b: Rgb) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

/// One of the colours a theme may name: the `Theme` field and the `Palette` field have the same name (`comment` becomes `dim`).
const OwnColour = struct { field: []const u8, named: ?Rgb };

/// The seven colours a theme may name, in the order `derive` settles them.
fn ownColours(t: Theme) [7]OwnColour {
    return .{
        .{ .field = "syntax_keyword", .named = t.syntax_keyword },
        .{ .field = "syntax_string", .named = t.syntax_string },
        .{ .field = "syntax_number", .named = t.syntax_number },
        .{ .field = "syntax_function", .named = t.syntax_function },
        .{ .field = "syntax_type", .named = t.syntax_type },
        .{ .field = "syntax_operator", .named = t.syntax_operator },
        .{ .field = "dim", .named = t.comment },
    };
}

/// Whether `c` reaches every pair of `pairs` whose foreground is `field`: the six syntax colours and `dim` are only ever text on a surface.
fn ownReads(p: *const Palette, field: []const u8, c: Rgb, min_text: f32, min_dim: f32) bool {
    for (pairs) |pair| {
        if (!std.mem.eql(u8, pair.fg, field)) continue;
        const minimum: f32 = switch (pair.min) {
            .text => min_text,
            .dim => min_dim,
            .mark, .surface => continue,
        };
        if (color.contrast(c, rgbOf(p, pair.bg)) < minimum) return false;
    }
    return true;
}

/// A theme's own colour as the guard should leave it: `named` exactly when it reads on every surface it is drawn on; otherwise its lightness
/// moved away from the base (`dir`), the hue and (as far as the gamut allows) the chroma kept, as little as it takes. When even the end of that
/// direction cannot reach a minimum, that end is the answer (the best black or white can do), as for the derived colours.
fn settleOwn(p: *Palette, field: []const u8, named: Rgb, dir: f32, min_text: f32, min_dim: f32) void {
    if (ownReads(p, field, named, min_text, min_dim)) {
        setRgb(p, field, named);
        return;
    }
    const o = color.toOklch(named);
    const end: f32 = if (dir > 0.0) 1.0 else 0.0;
    const far = atLightness(end, o.c, o.h);
    if (!ownReads(p, field, far, min_text, min_dim)) {
        setRgb(p, field, far);
        return;
    }
    // Contrast grows as the lightness moves away from the base, so halving between the named colour and that end finds the closest lightness
    // that reaches every minimum.
    var failing = clampLightness(o.l);
    var reaching = end;
    var step: u8 = 0;
    while (step < safety_steps) : (step += 1) {
        const mid = (failing + reaching) * 0.5;
        if (ownReads(p, field, atLightness(mid, o.c, o.h), min_text, min_dim)) {
            reaching = mid;
        } else {
            failing = mid;
        }
    }
    setRgb(p, field, atLightness(reaching, o.c, o.h));
}

/// The palette a theme makes. Pure and deterministic. Rules: `bg` is `t.background`; each surface (`window`, `gutter`, `status`, `popup`, `current_line`, `border`, `grab`) is
/// `color.elevate(background, its step)` in all but the direction: the text's side (the base's luminance, see below) picks it rather than the base's OKLab lightness, so a
/// saturated base cannot send a surface and its text opposite ways; the flip described at `Theme` still applies. `selection` has the accent's hue (and a part of its chroma) at the base's lightness plus `selection_step` towards the foreground; `match`, `match_current` and `execution_line` are tints of
/// the warning hue the same way; `text` is the foreground, `text_bright` a step brighter, `dim` a step towards the base; the accent colours (`caret`, `border_focus`, `drop_preview`, `pair`, `diag_info`, `vcs_modified`)
/// have the accent's hue; the status colours (`warn`, `caret_extra`, `diag_warning`, `diag_error`, `breakpoint`, `execution_mark`, `vcs_added`, `vcs_removed`, the badges) have fixed hues of their own (red, orange, yellow,
/// green, blue) at a lightness and chroma the guard then adjusts; the six `syntax_*` hues are the theme's own when it names them, else spread round the hue wheel at one lightness and chroma, and `dim` is the theme's `comment`
/// when it names one; those seven named colours are the colour the guard starts from and are settled after it (`settleOwn`). Last, **every pair of `pairs` is guarded**
/// (`color.ensureContrast`, lightness only, text against each surface it is drawn on, in the order of `pairs`, repeated until nothing changes or three passes), and every surface pair is kept `surface_min` apart: the result
/// meets each minimum or the best black or white can do.
///
/// Two rules keep a mid-lightness base from making the guard chase itself: the text's side is chosen by the base's *luminance* (where black and
/// white meet `min_text`), and every background a text colour is drawn on is kept far enough on that side that only the text's own end can reach the
/// minimum (`tint_margin`). Then the guard's moves all go the same way, and the three passes settle. A theme's own colours can be anywhere, on a base
/// the theme picks, which those rules do not cover, so they are settled last with one fixed direction rather than one per surface.
pub fn derive(t: Theme) Palette {
    const background = t.background;
    const base = color.toOklch(background);
    const min_text = clampMinimum(t.min_text, 4.5);
    const min_dim = clampMinimum(t.min_dim, 3.0);
    const min_mark = clampMinimum(t.min_mark, 3.0);

    // The luminance where black meets a minimum (`min * 0.05 - 0.05`) and where white does (`1.05 / min - 0.05`); between those two a text
    // background is a tie, which is what `tint_margin` clears.
    const text_black = min_text * 0.05 - 0.05;
    const text_white = 1.05 / min_text - 0.05;
    const dim_black = min_dim * 0.05 - 0.05;
    const dim_white = 1.05 / min_dim - 0.05;
    const light_text = color.luminance(background) < text_black;
    const dir: f32 = if (light_text) 1.0 else -1.0;
    const text_limit = if (light_text) text_black - tint_margin else text_white + tint_margin;
    const dim_limit = if (light_text) dim_black - tint_margin else dim_white + tint_margin;

    const accent = color.toOklch(t.accent);
    const foreground = t.foreground orelse
        atLightness(if (light_text) text_light_lightness else text_dark_lightness, text_chroma, text_hue);
    const fg = color.toOklch(foreground);
    var dim_l = fg.l - clampStep(t.dim_step) * dir;
    if (@abs(dim_l - base.l) < @abs(dim_l - fg.l)) dim_l = fg.l + clampStep(t.dim_step) * dir;

    var p: Palette = .{
        .bg = Color.rgb(background.r, background.g, background.b),
        .window = colorOf(surfaceColor(base, dir, t.window_step, light_text, null)),
        .gutter = colorOf(surfaceColor(base, dir, t.gutter_step, light_text, text_limit)),
        .status = colorOf(surfaceColor(base, dir, t.status_step, light_text, text_limit)),
        .popup = colorOf(surfaceColor(base, dir, t.popup_step, light_text, text_limit)),
        .current_line = colorOf(surfaceColor(base, dir, t.current_line_step, light_text, text_limit)),
        .border = colorOf(surfaceColor(base, dir, t.border_step, light_text, null)),
        .grab = colorOf(surfaceColor(base, dir, t.grab_step, light_text, null)),
        .grab_dots = colorOf(surfaceColor(base, dir, t.grab_step + t.grab_dots_step, light_text, null)),
        .selection = colorOf(tintColor(base, dir, t.selection_step, accent.h, accent.c * clampFraction(t.selection_chroma), light_text, dim_limit)),
        .match = colorOf(tintColor(base, dir, t.match_step, hue_yellow, warn_chroma * clampFraction(t.match_chroma), light_text, text_limit)),
        .match_current = colorOf(tintColor(base, dir, t.match_current_step, hue_yellow, warn_chroma * clampFraction(t.match_current_chroma), light_text, text_limit)),
        .execution_line = colorOf(tintColor(base, dir, t.execution_line_step, hue_yellow, warn_chroma * clampFraction(t.execution_line_chroma), light_text, text_limit)),
        .text = Color.rgb(foreground.r, foreground.g, foreground.b),
        .text_bright = colorOf(atLightness(fg.l + clampStep(t.text_bright_step) * dir, fg.c, fg.h)),
        // A theme's own comment colour (`dim`) when it names one; the derived dim otherwise. Like the syntax colours below, a named one is
        // the colour the guard starts from, so it is used exactly when it reads and only its lightness moves when it does not.
        .dim = colorOf(t.comment orelse atLightness(dim_l, fg.c, fg.h)),
        // The accent's own colours: the caret, the focused border, the drop preview and an informational diagnostic are the accent exactly;
        // the bracket pair is a lighter accent (less chroma) and a modified line's version-control mark a slightly darker one.
        .caret = Color.rgb(t.accent.r, t.accent.g, t.accent.b),
        .border_focus = Color.rgb(t.accent.r, t.accent.g, t.accent.b),
        .drop_preview = Color.rgb(t.accent.r, t.accent.g, t.accent.b),
        .diag_info = Color.rgb(t.accent.r, t.accent.g, t.accent.b),
        .pair = colorOf(atLightness(accent.l + clampStep(t.pair_step) * dir, accent.c * clampFraction(t.pair_chroma), accent.h)),
        .vcs_modified = colorOf(atLightness(accent.l + clampStep(t.vcs_modified_step) * dir, accent.c, accent.h)),
        // The status colours: fixed hues, the warning orange shared by the warn word and the extra carets.
        .warn = colorOf(atLightness(warn_lightness, warn_chroma, hue_orange)),
        .caret_extra = colorOf(atLightness(warn_lightness, warn_chroma, hue_orange)),
        .diag_error = colorOf(atLightness(error_lightness, error_chroma, hue_red)),
        .breakpoint = colorOf(atLightness(breakpoint_lightness, error_chroma, hue_red)),
        .diag_warning = colorOf(atLightness(warning_lightness, warning_chroma, hue_yellow)),
        .execution_mark = colorOf(atLightness(execution_mark_lightness, execution_mark_chroma, hue_yellow)),
        .vcs_added = colorOf(atLightness(added_lightness, added_chroma, hue_green)),
        .vcs_removed = colorOf(atLightness(removed_lightness, removed_chroma, hue_red)),
        // The badges are backgrounds: their lightness is kept where the badge text (white, or black on a light base) reaches `min_text`.
        .badge_select = colorOf(tintColor(base, dir, t.badge_step, hue_blue, badge_select_chroma, light_text, text_limit)),
        .badge_rec = colorOf(tintColor(base, dir, t.badge_step, hue_red, badge_rec_chroma, light_text, text_limit)),
        .badge_leader = colorOf(tintColor(base, dir, t.badge_step + t.badge_leader_step, hue_leader, badge_leader_chroma, light_text, text_limit)),
        .badge_text = .{ .r = if (light_text) 255 else 0, .g = if (light_text) 255 else 0, .b = if (light_text) 255 else 0 },
        // The theme's own syntax colours when it names them (each is the colour the guard starts from: used exactly when it reads, and only its
        // lightness moves when it does not), else six hues 60 degrees apart at one lightness and chroma.
        .syntax_operator = colorOf(t.syntax_operator orelse atLightness(syntax_lightness, syntax_chroma, syntax_hue_base)),
        .syntax_number = colorOf(t.syntax_number orelse atLightness(syntax_lightness, syntax_chroma, syntax_hue_base + syntax_hue_step)),
        .syntax_string = colorOf(t.syntax_string orelse atLightness(syntax_lightness, syntax_chroma, syntax_hue_base + 2 * syntax_hue_step)),
        .syntax_type = colorOf(t.syntax_type orelse atLightness(syntax_lightness, syntax_chroma, syntax_hue_base + 3 * syntax_hue_step)),
        .syntax_function = colorOf(t.syntax_function orelse atLightness(syntax_lightness, syntax_chroma, syntax_hue_base + 4 * syntax_hue_step)),
        .syntax_keyword = colorOf(t.syntax_keyword orelse atLightness(syntax_lightness, syntax_chroma, syntax_hue_base + 5 * syntax_hue_step)),
    };

    // The guard: every pair, in the order of `pairs`, again while anything moves (three passes at most). A surface pair moves the surface further
    // from the base, never the base; a text pair moves the foreground's lightness (hue and chroma kept) to reach the pair's minimum.
    var pass: u8 = 0;
    while (pass < guard_passes) : (pass += 1) {
        var changed = false;
        for (pairs) |pair| {
            const fg_rgb = rgbOf(&p, pair.fg);
            const bg_rgb = rgbOf(&p, pair.bg);
            if (pair.min == .surface) {
                if (color.contrast(fg_rgb, bg_rgb) >= surface_min) continue;
                const moved = moveApart(fg_rgb, bg_rgb, dir);
                if (!same(moved, fg_rgb)) {
                    setRgb(&p, pair.fg, moved);
                    changed = true;
                }
                continue;
            }
            const minimum = switch (pair.min) {
                .text => min_text,
                .dim => min_dim,
                .mark => min_mark,
                .surface => unreachable,
            };
            const guarded = color.ensureContrast(fg_rgb, bg_rgb, minimum);
            if (!same(guarded.color, fg_rgb)) {
                setRgb(&p, pair.fg, guarded.color);
                changed = true;
            }
        }
        if (!changed) break;
    }

    // A theme's own syntax and comment colours are the colours the guard started from. The pairs above check each against one surface at a
    // time, so a base of middle lightness can leave a surface between the minima where both black and white reach, and the guard then pulls the
    // colour one way on the base and the other on that surface. Settling them last, in the direction the guard moves the other text colours,
    // makes the answer the same whichever pair is checked first. A colour that reads on every pair is used exactly; a theme that names none is
    // untouched.
    for (ownColours(t)) |own| {
        if (own.named) |named| settleOwn(&p, own.field, named, dir, min_text, min_dim);
    }
    return p;
}

/// A surface's colour moved away from `bg` until it reaches `surface_min`, as little as it takes, in the direction it is already on (the
/// foreground's side when it is the base's own lightness). Null-free: when even the end of the range cannot reach it, that end is the answer.
fn surfaceTowards(o: color.Oklch, bg: Rgb, up: bool) Rgb {
    const end: f32 = if (up) 1.0 else 0.0;
    const at_end = atLightness(end, o.c, o.h);
    if (color.contrast(at_end, bg) < surface_min) return at_end;
    var failing = clampLightness(o.l);
    var reaching = end;
    var step: u8 = 0;
    while (step < safety_steps) : (step += 1) {
        const mid = (failing + reaching) * 0.5;
        if (color.contrast(atLightness(mid, o.c, o.h), bg) >= surface_min) {
            reaching = mid;
        } else {
            failing = mid;
        }
    }
    return atLightness(reaching, o.c, o.h);
}

/// The first step of the surface pair: away from `bg`, in the surface's own direction (`dir` when it has the base's own lightness).
fn moveApart(fg: Rgb, bg: Rgb, dir: f32) Rgb {
    const o = color.toOklch(fg);
    const b = color.toOklch(bg);
    const up = if (o.l != b.l) o.l > b.l else dir > 0;
    const first = surfaceTowards(o, bg, up);
    if (color.contrast(first, bg) >= surface_min) return first;
    const second = surfaceTowards(o, bg, !up);
    return if (color.contrast(second, bg) >= color.contrast(first, bg)) second else first;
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

test "a theme's own syntax colours are used when they read, with the guard moving only their lightness when they do not" {
    var t = dark_theme;
    t.syntax_keyword = .{ .r = 0xff, .g = 0x8f, .b = 0x40 };
    t.syntax_string = .{ .r = 0xaa, .g = 0xd9, .b = 0x4c };
    t.syntax_number = .{ .r = 0xd2, .g = 0xa6, .b = 0xff };
    t.syntax_function = .{ .r = 0xff, .g = 0xb4, .b = 0x54 };
    t.syntax_type = .{ .r = 0x59, .g = 0xc2, .b = 0xff };
    t.syntax_operator = .{ .r = 0xf2, .g = 0x96, .b = 0x68 };
    t.comment = .{ .r = 0x8a, .g = 0x93, .b = 0x9e };
    const p = derive(t);
    try testing.expectEqual(Color.rgb(0xff, 0x8f, 0x40), p.syntax_keyword);
    try testing.expectEqual(Color.rgb(0xaa, 0xd9, 0x4c), p.syntax_string);
    try testing.expectEqual(Color.rgb(0xd2, 0xa6, 0xff), p.syntax_number);
    try testing.expectEqual(Color.rgb(0xff, 0xb4, 0x54), p.syntax_function);
    try testing.expectEqual(Color.rgb(0x59, 0xc2, 0xff), p.syntax_type);
    try testing.expectEqual(Color.rgb(0xf2, 0x96, 0x68), p.syntax_operator);
    try testing.expectEqual(Color.rgb(0x8a, 0x93, 0x9e), p.dim); // the comment colour is the dim one
    try expectPairs(t, p, "own syntax colours");
    // the themes that name none still have the hue table: the colours are not any of these
    try testing.expect(!std.meta.eql(derive(dark_theme).syntax_keyword, p.syntax_keyword));
}

test "an unreadable syntax colour keeps its hue and moves only its lightness, on a dark base and on a light one" {
    var t = dark_theme;
    t.syntax_string = .{ .r = 40, .g = 70, .b = 40 }; // a dark green on a dark base
    const p = derive(t);
    const want = colourNamed(p, "syntax_string");
    const before = color.toOklch(t.syntax_string.?);
    const after = color.toOklch(want);
    try testing.expect(after.l > before.l);
    try testing.expect(hueDist(after.h, before.h) < 10);
    try testing.expect(color.contrast(want, colourNamed(p, "bg")) >= t.min_text - 0.05);
    try expectPairs(t, p, "dark green on dark");

    var lt = light_theme;
    lt.syntax_number = .{ .r = 255, .g = 235, .b = 160 }; // a pale yellow on a light base
    const lp = derive(lt);
    const got = colourNamed(lp, "syntax_number");
    try testing.expect(color.toOklch(got).l < color.toOklch(lt.syntax_number.?).l);
    try testing.expect(hueDist(color.toOklch(got).h, color.toOklch(lt.syntax_number.?).h) < 12);
    try expectPairs(lt, lp, "pale yellow on light");
}

test "own syntax colours never break the guard: random colours over random bases" {
    var prng = std.Random.DefaultPrng.init(77);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        var t = dark_theme;
        t.background = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
        t.syntax_keyword = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
        t.syntax_type = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
        t.comment = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
        try expectPairs(t, derive(t), "random syntax colours");
    }
}
