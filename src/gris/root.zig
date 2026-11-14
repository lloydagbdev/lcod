const std = @import("std");

// ---- window and input ----
pub const Window = @import("window.zig").Window;
pub const Size = @import("window.zig").Size;
pub const Event = @import("event.zig").Event;
pub const Frame = @import("event.zig").Frame;
pub const Reason = @import("event.zig").Reason;
pub const Preedit = @import("event.zig").Preedit;
pub const Key = @import("event.zig").Key;
pub const Mods = @import("event.zig").Mods;
pub const Action = @import("event.zig").Action;
pub const MouseButton = @import("event.zig").MouseButton;
pub const Cursor = @import("event.zig").Cursor;

// ---- drawing ----
pub const Gpu = @import("gpu.zig").Gpu;
pub const Canvas = @import("gpu.zig").Canvas;
pub const RectStyle = @import("gpu.zig").RectStyle;
pub const Color = @import("gpu.zig").Color;
pub const Point = @import("geom.zig").Point;
pub const Rect = @import("geom.zig").Rect;

// ---- custom window decorations (geometry only for now) ----
pub const chrome = @import("chrome.zig");

// ---- fonts ----
pub const Fonts = @import("fonts.zig").Fonts;
pub const Font = @import("fonts.zig").Font;
pub const FontDesc = @import("fonts.zig").FontDesc;
pub const Metrics = @import("fonts.zig").Metrics;

test {
    _ = @import("event.zig");
    _ = @import("window.zig");
    _ = @import("gpu.zig");
    _ = @import("fonts.zig");
    _ = @import("chrome.zig");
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
}
