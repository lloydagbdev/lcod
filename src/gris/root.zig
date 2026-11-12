const std = @import("std");

pub const name = "gris";

// TEMPORARY exports for src/proposal.zig; replace with the real public API.
pub const Window = @import("platform/window.zig").Window;
pub const Surface = @import("render/gpu.zig").Surface;
pub const Canvas = @import("render/paint/canvas.zig").Canvas;
pub const Color = @import("render/paint/color.zig").Color;
pub const Rect = @import("geom.zig").Rect;
pub const Font = @import("render/paint/canvas.zig").Font;
pub const KeyEvent = @import("platform/event.zig").KeyEvent;

test "name" {
    try std.testing.expectEqualStrings("gris", name);
}

test {
    _ = @import("geom.zig");
    _ = @import("input/keys.zig");
    _ = @import("input/pointer.zig");
    _ = @import("platform/window.zig");
    _ = @import("render/gpu.zig");
    _ = @import("render/font/rasterizer.zig");
    _ = @import("render/font/packer.zig");
    _ = @import("render/font/pages.zig");
    _ = @import("render/font/atlas.zig");
    _ = @import("render/font/glyphs.zig");
    _ = @import("render/paint/canvas.zig");
    _ = @import("render/paint/theme.zig");
    _ = @import("app/run.zig");
    _ = @import("app/chrome.zig");
    _ = @import("app/testing.zig");
}
