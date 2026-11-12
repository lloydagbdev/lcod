//! A colour: 8 bits per channel, straight (not premultiplied) alpha. The GPU layer converts it.
/// A colour with 8 bits per channel and straight (not premultiplied) alpha; 255 is opaque.
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    /// An opaque colour from its red, green and blue channels.
    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b };
    }
};
