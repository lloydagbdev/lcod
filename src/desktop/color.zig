//! Colour arithmetic for the window's themes (docs/ROADMAP.md, "Later: themes", steps 2 and 3): sRGB to and from OKLab/OKLCH (a perceptual space, where equal steps look equal and a change of lightness keeps the hue),
//! WCAG relative luminance and contrast ratio, the elevation of a surface from a base, a multiply in linear light, and the readability guard `ensureContrast`. Pure: no window, no font, no allocation, no clock; any input
//! is fine and no function returns a NaN or a colour outside the gamut.
const std = @import("std");

/// An opaque sRGB colour, 8 bits a channel.
pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// OKLCH: `l` lightness 0 (black) to 1 (white), `c` chroma 0 (grey) up (about 0.37 at most in sRGB), `h` hue in degrees, 0 up to but not including 360 (0 for a grey).
pub const Oklch = struct { l: f32, c: f32, h: f32 };

/// The colour in OKLCH (Björn Ottosson's OKLab, through linear light). TODO.
pub fn toOklch(c: Rgb) Oklch {
    _ = c;
    @panic("TODO");
}

/// The sRGB colour for an OKLCH one, rounded to the nearest. A colour outside the sRGB gamut keeps its lightness and hue and loses chroma until it fits (the largest chroma that does, found by bisection):
/// never a clipped channel that shifts the hue. `l` outside 0 to 1 and a negative `c` are clamped. TODO.
pub fn fromOklch(c: Oklch) Rgb {
    _ = c;
    @panic("TODO");
}

/// WCAG relative luminance: 0 for black, 1 for white (the sRGB channels linearised, weighted 0.2126, 0.7152, 0.0722). TODO.
pub fn luminance(c: Rgb) f32 {
    _ = c;
    @panic("TODO");
}

/// WCAG contrast ratio, 1 (the same colour) to 21 (black on white): `(lighter + 0.05) / (darker + 0.05)` of the two luminances; symmetric. TODO.
pub fn contrast(a: Rgb, b: Rgb) f32 {
    _ = a;
    _ = b;
    @panic("TODO");
}

/// What `ensureContrast` made of a colour.
pub const Guarded = struct {
    color: Rgb,
    /// The contrast with the background reaches the minimum asked for.
    reached: bool,
};

/// The readability guard: `fg` as it can be read on `bg` with at least `min` contrast. A colour that already reaches it comes back unchanged (exactly). Otherwise the lightness is moved, and only the lightness
/// (the hue and, as far as the gamut allows, the chroma stay), in the direction that can reach `min`, as little as it takes (bisection on the lightness: the closest colour that reaches it). When neither
/// direction can reach `min` (a background of middle lightness and a high minimum) the answer is the better of black and white with `reached == false`: never worse than the colour it was given, never a loop. TODO.
pub fn ensureContrast(fg: Rgb, bg: Rgb, min: f32) Guarded {
    _ = fg;
    _ = bg;
    _ = min;
    @panic("TODO");
}

/// A surface raised from `base` by `delta` of lightness (OKLab units, 0 to about 0.3) towards the foreground: lighter when the base is dark (lightness below 0.5), darker when it is light. The hue and the chroma
/// stay as far as the gamut allows; the lightness is clamped to 0 to 1. `delta` 0 is `base` (within a unit of rounding). TODO.
pub fn elevate(base: Rgb, delta: f32) Rgb {
    _ = base;
    _ = delta;
    @panic("TODO");
}

/// The product of two colours in linear light, per channel (the physical "multiply": a filter on a filter): white is the identity, black absorbs, and the result is never lighter than either input. Commutative. TODO.
pub fn multiply(a: Rgb, b: Rgb) Rgb {
    _ = a;
    _ = b;
    @panic("TODO");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn rgb(r: u8, g: u8, b: u8) Rgb {
    return .{ .r = r, .g = g, .b = b };
}

fn near(a: Rgb, b: Rgb, tol: i32) bool {
    return @abs(@as(i32, a.r) - b.r) <= tol and @abs(@as(i32, a.g) - b.g) <= tol and @abs(@as(i32, a.b) - b.b) <= tol;
}

fn hueDistance(a: f32, b: f32) f32 {
    const d = @abs(a - b);
    return @min(d, 360 - d);
}

test "OKLCH of known colours: white, black, a grey, pure red" {
    const white = toOklch(rgb(255, 255, 255));
    try testing.expectApproxEqAbs(@as(f32, 1.0), white.l, 0.01);
    try testing.expect(white.c < 0.01);
    const black = toOklch(rgb(0, 0, 0));
    try testing.expectApproxEqAbs(@as(f32, 0.0), black.l, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.5999), toOklch(rgb(128, 128, 128)).l, 0.01);
    const red = toOklch(rgb(255, 0, 0));
    try testing.expectApproxEqAbs(@as(f32, 0.628), red.l, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.2577), red.c, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 29.2), red.h, 1.5);
}

test "to OKLCH and back gives the colour back, over a grid of all of sRGB" {
    var r: u16 = 0;
    while (r <= 255) : (r += 15) {
        var g: u16 = 0;
        while (g <= 255) : (g += 15) {
            var b: u16 = 0;
            while (b <= 255) : (b += 15) {
                const c = rgb(@intCast(r), @intCast(g), @intCast(b));
                const back = fromOklch(toOklch(c));
                try testing.expect(near(c, back, 1));
            }
        }
    }
}

test "a colour outside the gamut loses chroma, not its hue; lightness and chroma out of range are clamped" {
    const vivid = fromOklch(.{ .l = 0.5, .c = 0.5, .h = 140 }); // far too saturated for sRGB
    const o = toOklch(vivid);
    try testing.expectApproxEqAbs(@as(f32, 0.5), o.l, 0.02);
    try testing.expect(hueDistance(o.h, 140) < 5);
    try testing.expect(o.c < 0.5);
    try testing.expect(near(fromOklch(.{ .l = 1.7, .c = 0.3, .h = 10 }), rgb(255, 255, 255), 1));
    try testing.expect(near(fromOklch(.{ .l = -3, .c = 0.3, .h = 10 }), rgb(0, 0, 0), 1));
    const neg = fromOklch(.{ .l = 0.5, .c = -1, .h = 10 }); // a negative chroma is a grey
    try testing.expect(near(neg, rgb(neg.r, neg.r, neg.r), 1));
    _ = fromOklch(.{ .l = std.math.inf(f32), .c = std.math.nan(f32), .h = std.math.inf(f32) }); // no panic
}

test "luminance and contrast: the WCAG numbers" {
    try testing.expectApproxEqAbs(@as(f32, 1.0), luminance(rgb(255, 255, 255)), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), luminance(rgb(0, 0, 0)), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.2126), luminance(rgb(255, 0, 0)), 0.002);
    try testing.expectApproxEqAbs(@as(f32, 21.0), contrast(rgb(255, 255, 255), rgb(0, 0, 0)), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 21.0), contrast(rgb(0, 0, 0), rgb(255, 255, 255)), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1.0), contrast(rgb(40, 50, 60), rgb(40, 50, 60)), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 4.54), contrast(rgb(119, 119, 119), rgb(255, 255, 255)), 0.05); // #777 on white, the classic 4.5 grey
}

test "the guard leaves a readable colour alone and moves only the lightness of an unreadable one" {
    const bg = rgb(28, 30, 38); // the window's dark background
    const fine = rgb(200, 205, 215);
    const same = ensureContrast(fine, bg, 4.5);
    try testing.expect(same.reached);
    try testing.expectEqual(fine, same.color); // exactly

    const faint = rgb(60, 62, 72);
    const out = ensureContrast(faint, bg, 4.5);
    try testing.expect(out.reached);
    try testing.expect(contrast(out.color, bg) >= 4.5 - 0.02);
    try testing.expect(contrast(out.color, bg) < 4.5 + 0.6); // as little as it takes: the closest colour that reaches it
    try testing.expect(toOklch(out.color).l > toOklch(faint).l); // lighter, on a dark background

    // a coloured one keeps its hue
    const bluish = rgb(40, 60, 120);
    const g = ensureContrast(bluish, bg, 4.5);
    try testing.expect(g.reached);
    try testing.expect(hueDistance(toOklch(g.color).h, toOklch(bluish).h) < 6);

    // on a light background it goes darker
    const light = rgb(245, 245, 250);
    const paleText = rgb(200, 200, 210);
    const dk = ensureContrast(paleText, light, 4.5);
    try testing.expect(dk.reached);
    try testing.expect(toOklch(dk.color).l < toOklch(paleText).l);
}

test "a background of middle lightness cannot give a high minimum: the answer is the better of black and white, and says so" {
    const mid = rgb(119, 119, 119);
    const out = ensureContrast(rgb(130, 130, 130), mid, 7.0);
    try testing.expect(!out.reached);
    const w = contrast(rgb(255, 255, 255), mid);
    const k = contrast(rgb(0, 0, 0), mid);
    const best = if (w >= k) rgb(255, 255, 255) else rgb(0, 0, 0);
    try testing.expectEqual(best, out.color);
    // a minimum it can reach is reached
    try testing.expect(ensureContrast(rgb(130, 130, 130), mid, 4.0).reached);
}

test "the guard over many colours: reached or the best possible, never worse, deterministic, the hue kept" {
    var prng = std.Random.DefaultPrng.init(2026);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        const fg = rgb(rand.int(u8), rand.int(u8), rand.int(u8));
        const bg = rgb(rand.int(u8), rand.int(u8), rand.int(u8));
        const min: f32 = if (i % 2 == 0) 4.5 else 3.0;
        const out = ensureContrast(fg, bg, min);
        const again = ensureContrast(fg, bg, min);
        try testing.expectEqual(out, again);
        const before = contrast(fg, bg);
        const after = contrast(out.color, bg);
        if (out.reached) {
            try testing.expect(after >= min - 0.03);
            if (before >= min) try testing.expectEqual(fg, out.color);
        } else {
            // black or white, the one with more contrast, and no worse than what it was given
            try testing.expect(after >= before - 0.001);
            try testing.expect(after >= @max(contrast(rgb(0, 0, 0), bg), contrast(rgb(255, 255, 255), bg)) - 0.001);
        }
        // a coloured text keeps its hue when the guard could reach the minimum by lightness alone
        const o = toOklch(fg);
        if (out.reached and before < min and o.c > 0.05) {
            const n = toOklch(out.color);
            if (n.c > 0.03) try testing.expect(hueDistance(o.h, n.h) < 12);
        }
    }
}

test "elevating a surface: lighter on a dark base, darker on a light one, the hue kept, clamped, never out of the gamut" {
    const dark = rgb(28, 30, 38);
    const up = elevate(dark, 0.05);
    try testing.expectApproxEqAbs(toOklch(dark).l + 0.05, toOklch(up).l, 0.01);
    try testing.expect(hueDistance(toOklch(dark).h, toOklch(up).h) < 4);
    const light = rgb(240, 240, 245);
    const down = elevate(light, 0.05);
    try testing.expectApproxEqAbs(toOklch(light).l - 0.05, toOklch(down).l, 0.01);
    try testing.expect(near(elevate(dark, 0), dark, 1));
    try testing.expect(near(elevate(light, 0), light, 1));
    try testing.expectApproxEqAbs(@as(f32, 0.7), toOklch(elevate(rgb(255, 255, 255), 0.3)).l, 0.01); // white is light: darker
    const blue = elevate(rgb(0, 0, 255), 0.1); // a saturated base: stays a valid colour, no panic
    _ = blue;
    const edge = elevate(rgb(0, 0, 0), 0.9); // far past the end: clamped
    try testing.expect(toOklch(edge).l <= 1.0 and toOklch(edge).l >= 0.4);
}

test "multiply in linear light: white is the identity, black absorbs, never lighter, commutative" {
    const c = rgb(200, 120, 40);
    try testing.expect(near(multiply(rgb(255, 255, 255), c), c, 1));
    try testing.expectEqual(rgb(0, 0, 0), multiply(rgb(0, 0, 0), c));
    const m = multiply(c, rgb(128, 128, 128));
    try testing.expect(m.r <= c.r and m.g <= c.g and m.b <= c.b);
    try testing.expectEqual(multiply(c, rgb(90, 200, 60)), multiply(rgb(90, 200, 60), c));
    // physical: 50% grey (in linear light about 0.214) times 50% grey is about 4.6% linear, sRGB about 60
    const sq = multiply(rgb(128, 128, 128), rgb(128, 128, 128));
    try testing.expect(sq.r >= 55 and sq.r <= 66);
}

test "no colour makes a NaN or a panic: every channel pattern through the whole chain" {
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        const a = rgb(rand.int(u8), rand.int(u8), rand.int(u8));
        const b = rgb(rand.int(u8), rand.int(u8), rand.int(u8));
        const o = toOklch(a);
        try testing.expect(!std.math.isNan(o.l) and !std.math.isNan(o.c) and !std.math.isNan(o.h));
        try testing.expect(o.h >= 0 and o.h < 360);
        _ = elevate(a, rand.float(f32) * 0.5);
        _ = multiply(a, b);
        _ = ensureContrast(a, b, 1 + rand.float(f32) * 20);
    }
}
