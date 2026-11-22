//! Colour arithmetic for the window's themes (docs/ROADMAP.md, "Later: themes", steps 2 and 3): sRGB to and from OKLab/OKLCH (a perceptual space, where equal steps look equal and a change of lightness keeps the hue),
//! WCAG relative luminance and contrast ratio, the elevation of a surface from a base, a multiply in linear light, and the readability guard `ensureContrast`. Pure: no window, no font, no allocation, no clock; any input
//! is fine and no function returns a NaN or a colour outside the gamut.
const std = @import("std");

/// An opaque sRGB colour, 8 bits a channel.
pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// OKLCH: `l` lightness 0 (black) to 1 (white), `c` chroma 0 (grey) up (about 0.32 at most in sRGB), `h` hue in degrees, 0 up to but not including 360 (0 for a grey).
pub const Oklch = struct { l: f32, c: f32, h: f32 };

/// Below this chroma a colour is a grey and its hue is only the residue of the matrix round trip (a grey of the 8-bit grid comes back with a
/// chroma of about 2e-8); reported as 0 instead of the arbitrary angle `atan2` gives for it. The largest chroma sRGB can show is about 0.37.
const min_chroma: f32 = 1e-4;

/// The most chroma `fromOklch` accepts before finding the gamut's own limit. sRGB's largest is about 0.37 (blue), so 0.5 is safely past it and
/// the bisection below always starts with a colour outside the gamut when the request is unreasonable.
const max_chroma: f32 = 0.5;

/// Bisection steps for the chroma of a colour outside the gamut. Each step halves the interval, which starts at no more than `max_chroma`:
/// after 24 the remaining chroma error is below 0.5 / 2^24 ~= 3e-8, far below one 8-bit channel step (1/255 ~= 0.004 in encoded sRGB).
const chroma_steps: u8 = 24;

/// Bisection steps for the guard's lightness search, over an interval of at most 1: after 24 the lightness error is below 1 / 2^24 ~= 6e-8,
/// again far below what an 8-bit channel can show.
const guard_steps: u8 = 24;

/// How far outside 0 to 1 a linear-light channel may land and still count as inside the gamut: the sRGB-to-OKLab matrix round trip leaves a
/// few units in the last place on an in-gamut colour, so 1e-5 accepts that noise and the tiny overshoot is clamped before encoding.
const gamut_epsilon: f32 = 1e-5;

/// The tolerance of a contrast comparison. One 8-bit channel step moves the WCAG ratio by at most about 0.006 near the dark end (a luminance
/// step of about 0.0003 there, and the ratio's slope is 1 / 0.05 = 20); 0.01 covers that, so a result this close below the minimum is reported
/// as reaching it. It never widens the guard's search: a colour below the minimum is still moved.
const contrast_epsilon: f32 = 0.01;

/// One channel of sRGB (an 8-bit value normalized to 0 to 1) in linear light, the standard transfer function: a straight line near black,
/// then the 2.4 power curve above the 0.04045 knee.
fn srgbToLinear(v: f32) f32 {
    if (v <= 0.04045) return v / 12.92;
    return std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

/// The inverse of `srgbToLinear`.
fn linearToSrgb(v: f32) f32 {
    if (v <= 0.0031308) return v * 12.92;
    return 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

/// One 8-bit channel as linear light.
fn linearChannel(c: u8) f32 {
    return srgbToLinear(@as(f32, @floatFromInt(c)) / 255.0);
}

/// A linear-light value as one 8-bit channel: clamped to 0 to 1, then the nearest integer (so the rounding never wraps or traps).
fn encodeChannel(v: f32) u8 {
    const clamped = std.math.clamp(v, 0.0, 1.0);
    return @intFromFloat(@round(clamped * 255.0));
}

/// A hue in degrees, wrapped into 0 up to but not including 360.
fn normalizeHue(degrees: f32) f32 {
    var h = @mod(degrees, 360.0);
    if (h < 0) h += 360.0;
    return h;
}

/// Linear-light sRGB for an OKLCH whose `l`, `c` and `h` are already finite and in range. The inverse of the OKLab matrices.
fn linearFromOklch(c: Oklch) [3]f32 {
    const h = c.h * std.math.pi / 180.0;
    const a = c.c * @cos(h);
    const b = c.c * @sin(h);

    const l_ = c.l + 0.3963377774 * a + 0.2158037573 * b;
    const m_ = c.l - 0.1055613458 * a - 0.0638541728 * b;
    const s_ = c.l - 0.0894841775 * a - 1.2914855480 * b;

    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;

    return .{
        4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
    };
}

/// Whether every linear-light channel is within the gamut (up to `gamut_epsilon`).
fn inGamut(linear: [3]f32) bool {
    for (linear) |v| {
        if (!(v >= -gamut_epsilon and v <= 1.0 + gamut_epsilon)) return false;
    }
    return true;
}

/// The colour in OKLCH (Björn Ottosson's OKLab, through linear light).
pub fn toOklch(c: Rgb) Oklch {
    const r = linearChannel(c.r);
    const g = linearChannel(c.g);
    const b = linearChannel(c.b);

    const l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
    const m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
    const s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;

    const l_ = std.math.cbrt(l);
    const m_ = std.math.cbrt(m);
    const s_ = std.math.cbrt(s);

    const lightness = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_;
    const a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_;
    const bb = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_;

    const chroma = @sqrt(a * a + bb * bb);
    if (chroma < min_chroma) return .{ .l = lightness, .c = chroma, .h = 0 };
    const hue = normalizeHue(std.math.atan2(bb, a) * 180.0 / std.math.pi);
    return .{ .l = lightness, .c = chroma, .h = hue };
}

/// The sRGB colour for an OKLCH one, rounded to the nearest. A colour outside the sRGB gamut keeps its lightness and hue and loses chroma until it fits (the largest chroma that does, found by bisection):
/// never a clipped channel that shifts the hue. `l` outside 0 to 1 and a negative `c` are clamped.
pub fn fromOklch(c: Oklch) Rgb {
    const l = if (std.math.isNan(c.l)) 0.0 else std.math.clamp(c.l, 0.0, 1.0);
    const chroma = if (std.math.isNan(c.c) or c.c < 0.0) 0.0 else @min(c.c, max_chroma);
    const hue = if (std.math.isFinite(c.h)) normalizeHue(c.h) else 0.0;

    var used = chroma;
    if (!inGamut(linearFromOklch(.{ .l = l, .c = used, .h = hue }))) {
        // The gamut is star-shaped around the grey axis at this lightness: chroma 0 is always inside, the request is outside, and the
        // largest chroma that fits is found by halving the interval between the two.
        var lo: f32 = 0.0;
        var hi = chroma;
        var step: u8 = 0;
        while (step < chroma_steps) : (step += 1) {
            const mid = (lo + hi) * 0.5;
            if (inGamut(linearFromOklch(.{ .l = l, .c = mid, .h = hue }))) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        used = lo;
    }

    const linear = linearFromOklch(.{ .l = l, .c = used, .h = hue });
    return .{
        .r = encodeChannel(linearToSrgb(linear[0])),
        .g = encodeChannel(linearToSrgb(linear[1])),
        .b = encodeChannel(linearToSrgb(linear[2])),
    };
}

/// WCAG relative luminance: 0 for black, 1 for white (the sRGB channels linearised, weighted 0.2126, 0.7152, 0.0722).
pub fn luminance(c: Rgb) f32 {
    return 0.2126 * linearChannel(c.r) + 0.7152 * linearChannel(c.g) + 0.0722 * linearChannel(c.b);
}

/// WCAG contrast ratio, 1 (the same colour) to 21 (black on white): `(lighter + 0.05) / (darker + 0.05)` of the two luminances; symmetric.
pub fn contrast(a: Rgb, b: Rgb) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// What `ensureContrast` made of a colour.
pub const Guarded = struct {
    color: Rgb,
    /// The contrast with the background reaches the minimum asked for.
    reached: bool,
};

/// Search one direction from `fg`'s lightness to the end of the range (white when `up`, black otherwise) for the first colour that reaches
/// `min`, keeping the hue and chroma. Null when even the end of the range cannot reach it.
fn guardTowards(fg: Oklch, bg: Rgb, min: f32, up: bool) ?Rgb {
    const end: f32 = if (up) 1.0 else 0.0;
    const at_end = fromOklch(.{ .l = end, .c = fg.c, .h = fg.h });
    if (contrast(at_end, bg) < min) return null;

    // The original lightness is the end that fails; the far end of the range is the one that reaches. Contrast grows monotonically as the
    // colour moves away from the background, so halving the interval finds the closest lightness that reaches the minimum.
    var failing = std.math.clamp(fg.l, 0.0, 1.0);
    var reaching = end;
    var step: u8 = 0;
    while (step < guard_steps) : (step += 1) {
        const mid = (failing + reaching) * 0.5;
        const candidate = fromOklch(.{ .l = mid, .c = fg.c, .h = fg.h });
        if (contrast(candidate, bg) >= min) {
            reaching = mid;
        } else {
            failing = mid;
        }
    }
    return fromOklch(.{ .l = reaching, .c = fg.c, .h = fg.h });
}

/// The readability guard: `fg` as it can be read on `bg` with at least `min` contrast. A colour that already reaches it comes back unchanged (exactly). Otherwise the lightness is moved, and only the lightness
/// (the hue and, as far as the gamut allows, the chroma stay), in the direction that can reach `min`, as little as it takes (bisection on the lightness: the closest colour that reaches it). When neither
/// direction can reach `min` (a background of middle lightness and a high minimum) the answer is the better of black and white with `reached == false`: never worse than the colour it was given, never a loop.
pub fn ensureContrast(fg: Rgb, bg: Rgb, min: f32) Guarded {
    // A NaN minimum is not a request for anything: the lowest possible contrast is 1, so leave the colour alone (as with any min <= 1).
    const minimum = if (std.math.isNan(min)) 1.0 else min;
    if (contrast(fg, bg) >= minimum) return .{ .color = fg, .reached = true };

    const o = toOklch(fg);
    const bg_l = toOklch(bg).l;
    // Away from the background: lighter on a dark one, darker on a light one. At exactly 0.5 either side is as far, so the end of the range
    // with more contrast goes first.
    const prefer_up = if (bg_l < 0.5)
        true
    else if (bg_l > 0.5)
        false
    else
        contrast(.{ .r = 255, .g = 255, .b = 255 }, bg) >= contrast(.{ .r = 0, .g = 0, .b = 0 }, bg);

    const candidate = guardTowards(o, bg, minimum, prefer_up) orelse
        guardTowards(o, bg, minimum, !prefer_up) orelse {
        // Neither pure end reaches the minimum; the best a colour can do on this background is the lighter of black and white. It is never
        // worse than the input: a foreground between the background and a pure end has less contrast than that end.
        const white: Rgb = .{ .r = 255, .g = 255, .b = 255 };
        const black: Rgb = .{ .r = 0, .g = 0, .b = 0 };
        const best = if (contrast(white, bg) >= contrast(black, bg)) white else black;
        return .{ .color = best, .reached = false };
    };
    return .{ .color = candidate, .reached = contrast(candidate, bg) >= minimum - contrast_epsilon };
}

/// A surface raised from `base` by `delta` of lightness (OKLab units, 0 to about 0.3) towards the foreground: lighter when the base is dark (lightness below 0.5), darker when it is light. The hue and the chroma
/// stay as far as the gamut allows; the lightness is clamped to 0 to 1. `delta` 0 is `base` (within a unit of rounding).
pub fn elevate(base: Rgb, delta: f32) Rgb {
    const o = toOklch(base);
    const step = if (std.math.isNan(delta)) 0.0 else delta;
    const target = if (o.l < 0.5) o.l + step else o.l - step;
    return fromOklch(.{ .l = target, .c = o.c, .h = o.h });
}

/// The product of two colours in linear light, per channel (the physical "multiply": a filter on a filter): white is the identity, black absorbs, and the result is never lighter than either input. Commutative.
pub fn multiply(a: Rgb, b: Rgb) Rgb {
    return .{
        .r = encodeChannel(linearToSrgb(linearChannel(a.r) * linearChannel(b.r))),
        .g = encodeChannel(linearToSrgb(linearChannel(a.g) * linearChannel(b.g))),
        .b = encodeChannel(linearToSrgb(linearChannel(a.b) * linearChannel(b.b))),
    };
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
    try testing.expectApproxEqAbs(@as(f32, 4.54), contrast(rgb(118, 118, 118), rgb(255, 255, 255)), 0.01); // #767676 on white, the classic 4.5 grey (#777777 is 4.48)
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
