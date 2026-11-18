//! `zig build screen -- [files...] -- step...`: drives `fugon --embed` from the command line and prints what the screen shows, so a person (or an agent)
//! can look at the terminal editor without a terminal. It starts the editor as a child process and speaks the protocol with it over pipes, as a
//! workspace would; nothing here is the editor.
//!
//! Steps, run in order after the editor has been attached at 24 rows by 80 columns:
//!
//! | step | does |
//! | --- | --- |
//! | `key:alt+k` | presses a key (the protocol's key names, `+` between modifiers `ctrl` `shift` `alt` `super` and the key: `enter`, `left`, `page_down`, `f1`, `a`) |
//! | `text:abc` | types the text after the first colon (it may hold colons and spaces) |
//! | `size:12x60` | resizes the screen (rows by columns) |
//! | `colors:light` | tells the editor its terminal is light (solarized light, fg `#657b83` bg `#fdf6e3`); `dark` (fg `#839496` bg `#002b36`); `plain` is the start, no answer |
//! | `show` | prints the screen as text, with the cursor |
//! | `attrs` | prints the runs that are not plain, with their look |
//!
//! Example: `zig build screen -- a.zig -- key:end text:} show attrs`. The exit status is 0 when every step ran.
const std = @import("std");
const protocol = @import("protocol");

/// The look of a terminal the editor is told about: what its OSC 10 and 11 answers would be.
pub const Colors = enum { light, dark, plain };

/// One step of a script.
pub const Step = union(enum) {
    key: protocol.KeyPress,
    text: []const u8,
    size: struct { rows: u16, cols: u16 },
    colors: Colors,
    show,
    attrs,
};

/// A step that is not one of the table's, or whose argument is wrong (an unknown key name, `size:24`, `size:0x80`, `colors:purple`).
pub const BadStep = error.BadStep;

/// Reads one step. `text:` keeps what follows the first colon as it is (no trimming); the others are exact.
pub fn parseStep(arg: []const u8) error{BadStep}!Step {
    _ = arg;
    @panic("TODO");
}

/// The screen as text: a header `screen rows=N cursor=R:O` (`cursor=none` without one; `O` is the byte offset in the row, as the protocol says),
/// then each of the rows the screen holds as `|` and the row's text with trailing blanks cut.
pub fn writeScreen(w: *std.Io.Writer, screen: *const protocol.screen.Screen) std.Io.Writer.Error!void {
    _ = .{ w, screen };
    @panic("TODO");
}

/// The runs whose class has a look, one per line: `R:C0-C1 "text" look` with the cell columns of the run (`C1` exclusive) and the look as words in
/// this order: `fg=#rrggbb` or `fg=iN`, `bg=...`, `bold`, `italic`, `underline=single|curly|dotted`, `reverse`, `dim`. Runs of a class with no look
/// are not shown; a look with no word at all shows as `plain-look`.
pub fn writeAttrs(w: *std.Io.Writer, screen: *const protocol.screen.Screen) std.Io.Writer.Error!void {
    _ = .{ w, screen };
    @panic("TODO");
}

/// The messages that put the editor and the client in step before the steps: `hello`, `open`, `attach`; and then, for each step, a view. The
/// real work: start `fugon --embed files...`, run `steps`, print to `out`.
pub fn main(init: std.process.Init) !void {
    _ = init;
    @panic("TODO");
}

const testing = std.testing;

fn picture(gpa: std.mem.Allocator, classes: []const protocol.ClassDef, lines: []const protocol.Row, cursor: ?protocol.Cursor) !protocol.screen.Screen {
    var s: protocol.screen.Screen = .init(gpa);
    errdefer s.deinit();
    _ = try s.apply(.{ .whole = .{ .seq = 1, .classes = classes, .lines = lines, .cursor = cursor } });
    return s;
}

test "steps: keys with modifiers in any order, text with colons, sizes, colours, show and attrs" {
    const k1 = (try parseStep("key:alt+k")).key;
    try testing.expectEqual(protocol.Key.k, k1.key);
    try testing.expect(k1.mods.alt and !k1.mods.ctrl and !k1.mods.shift);
    try testing.expectEqual(protocol.Action.press, k1.action);
    const k2 = (try parseStep("key:ctrl+shift+end")).key;
    try testing.expectEqual(protocol.Key.end, k2.key);
    try testing.expect(k2.mods.ctrl and k2.mods.shift and !k2.mods.alt);
    try testing.expectEqual(protocol.Key.enter, (try parseStep("key:enter")).key.key);
    try testing.expectEqual(protocol.Key.page_down, (try parseStep("key:page_down")).key.key);
    try testing.expectEqual(protocol.Key.n5, (try parseStep("key:alt+n5")).key.key);

    try testing.expectEqualStrings("hello: world", (try parseStep("text:hello: world")).text);
    try testing.expectEqualStrings("", (try parseStep("text:")).text);
    try testing.expectEqualStrings(" } ", (try parseStep("text: } ")).text);

    const sz = (try parseStep("size:12x60")).size;
    try testing.expectEqual(@as(u16, 12), sz.rows);
    try testing.expectEqual(@as(u16, 60), sz.cols);
    try testing.expectEqual(Colors.light, (try parseStep("colors:light")).colors);
    try testing.expectEqual(Colors.dark, (try parseStep("colors:dark")).colors);
    try testing.expectEqual(Colors.plain, (try parseStep("colors:plain")).colors);
    try testing.expect((try parseStep("show")) == .show);
    try testing.expect((try parseStep("attrs")) == .attrs);
}

test "steps that are not steps are errors, never a panic" {
    for ([_][]const u8{ "", "frob", "key:", "key:nope", "key:alt+", "key:alt+alt+k+", "size:24", "size:0x80", "size:24x0", "size:axb", "size:70000x80", "colors:purple", "colors:", "show:1", "attrs:x", "TEXT:x", "text" }) |bad| {
        try testing.expectError(error.BadStep, parseStep(bad));
    }
}

test "show prints the header, the rows with trailing blanks cut, and the cursor" {
    const row0 = [_]protocol.Run{.{ .text = "ab" }};
    const row1 = [_]protocol.Run{ .{ .text = "c " }, .{ .text = "d  " } };
    var s = try picture(testing.allocator, &.{}, &.{ &row0, &row1 }, .{ .row = 0, .offset = 1 });
    defer s.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeScreen(&w, &s);
    try testing.expectEqualStrings("screen rows=2 cursor=0:1\n|ab\n|c d\n", w.buffered());

    var none = try picture(testing.allocator, &.{}, &.{&row0}, null);
    defer none.deinit();
    var w2: std.Io.Writer = .fixed(&buf);
    try writeScreen(&w2, &none);
    try testing.expectEqualStrings("screen rows=1 cursor=none\n|ab\n", w2.buffered());
}

test "attrs prints only runs that have a look, with cell columns, in a fixed order of words" {
    const classes = [_]protocol.ClassDef{
        .{ .name = "mark", .look = .{ .bold = true, .underline = .single } },
        .{ .name = "named" }, // no look: not shown
        .{ .name = "bar", .look = .{ .fg = 0x112233, .bg_index = 4, .italic = true, .reverse = true, .dim = true, .underline = .curly } },
        .{ .name = "empty", .look = .{} },
    };
    const row0 = [_]protocol.Run{
        .{ .text = "fn f" },
        .{ .text = "()", .class = 1 },
        .{ .text = " void", .class = 3 },
        .{ .text = "!", .class = 2 },
    };
    const row1 = [_]protocol.Run{ .{ .text = "é世", .class = 4 }, .{ .text = "x", .class = 4 }, .{ .text = "z", .class = 2 } };
    var s = try picture(testing.allocator, &classes, &.{ &row0, &row1 }, null);
    defer s.deinit();
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeAttrs(&w, &s);
    try testing.expectEqualStrings(
        "0:4-6 \"()\" bold underline=single\n" ++
            "0:6-11 \" void\" fg=#112233 bg=i4 italic underline=curly reverse dim\n" ++
            "1:0-3 \"é世\" plain-look\n" ++
            "1:3-4 \"x\" plain-look\n",
        w.buffered(),
    );
}
