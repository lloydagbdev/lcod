const std = @import("std");

const gris = @import("gris");

const bg = gris.Color.rgb(28, 30, 38);
const fg = gris.Color.rgb(200, 205, 215);
const keyword = gris.Color.rgb(86, 156, 214);
const caret_color = gris.Color.rgb(224, 146, 78);

/// Stands for the editor acting on input.
fn insertText(s: []const u8) void {
    _ = s;
}

pub fn main(init: std.process.Init) !void {
    var window = try gris.Window.init(init.gpa, .{ .title = "Fugon", .size = .{ .w = 1000, .h = 700 } });
    defer window.deinit();
    window.watchFds(&.{}); // a service's pipe goes here; `window.wake()` is the way in from another thread

    var gpu = try gris.Gpu.init(init.gpa, &window);
    defer gpu.deinit();

    var fonts = try gris.Fonts.init(init.gpa);
    defer fonts.deinit();
    const mono = try fonts.load(.{ .family = "monospace", .size = 14, .fallback = &.{"Noto Color Emoji"} });
    const m = mono.metrics();

    var scroll_y: f32 = 0;
    var composing: ?gris.Preedit = null;

    while (window.nextFrame()) |frame| {
        for (frame.events) |ev| switch (ev) {
            .close => window.close(),
            .key => |k| if (k.action != .release and k.mods.ctrl) switch (k.key) {
                .q => window.close(),
                .c => window.setClipboard("the selection"),
                .v => if (window.clipboard()) |pasted| insertText(pasted),
                else => {},
            },
            .preedit => |p| composing = p,
            .button => |b| window.capturePointer(b.pressed),
            .scroll => |s| scroll_y += s.delta.y,
            .text, .focus => {},
        };

        var canvas = gpu.begin(&window) orelse continue;
        defer canvas.end();
        canvas.rect(frame.bounds, .{ .fill = bg });

        const gutter: f32 = 48;
        {
            canvas.save();
            defer canvas.restore();
            canvas.clip(.{ .x = gutter, .w = frame.bounds.w - gutter, .h = frame.bounds.h });
            canvas.translate(0, -scroll_y);
            const after_keyword = canvas.text(mono, "const", .{ .x = gutter + 8, .y = m.ascent }, keyword);
            const after_rest = canvas.text(mono, " x = 1;", .{ .x = after_keyword, .y = m.ascent }, fg);
            if (composing) |p| {
                const after_composing = canvas.text(mono, p.text, .{ .x = after_rest, .y = m.ascent }, fg);
                canvas.line(.{ .x = after_rest, .y = m.line_height }, .{ .x = after_composing, .y = m.line_height }, 1, fg);
            }
        }

        const caret: gris.Rect = .{ .x = gutter + 8, .y = 0, .w = 2, .h = m.line_height };
        canvas.rect(caret, .{ .fill = caret_color });
        window.setImeRect(caret);
        window.setCursor(if (frame.pointer) |p| (if (p.x > gutter) .text else .default) else .default);
        window.requestFrameAfter(0.5); // the caret blink
    }
}

test "typing arrives as events in a headless window, and what is drawn can be read back" {
    var window = gris.Window.init(std.testing.allocator, .{ .headless = true, .size = .{ .w = 64, .h = 48 } }) catch return error.SkipZigTest;
    defer window.deinit();
    var gpu = gris.Gpu.init(std.testing.allocator, &window) catch return error.SkipZigTest;
    defer gpu.deinit();

    window.inject(.{ .text = 'a' });
    const frame = window.nextFrame() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u21, 'a'), frame.events[0].text);

    var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
    canvas.rect(frame.bounds, .{ .fill = gris.Color.rgb(1, 2, 3) });
    canvas.end();

    var pixels: [64 * 48 * 4]u8 = undefined;
    try gpu.readPixels(&window, &pixels);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, pixels[0..4]);
}
