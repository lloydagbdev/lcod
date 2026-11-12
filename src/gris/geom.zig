//! `geom`: rectangles and the values that go with them. Logical pixels, origin top-left, y down. It imports `std`
//! only, so state code can share the types without importing a window toolkit.
const rect = @import("geom/rect.zig");

/// A rectangle in logical pixels; the type every layout function and signature uses.
pub const Rect = rect.Rect;
/// A position in logical pixels.
pub const Point = rect.Point;
/// Start, centre or end alignment along one axis.
pub const Align = rect.Align;
/// The two halves and the gap of a rectangle split in two (`Rect.splitH`, `Rect.splitV`).
pub const Halves = rect.Halves;

test {
    _ = rect;
}
