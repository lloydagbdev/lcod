//! The vocabulary of syntax colouring, with no tree-sitter in it: which language a file is, which colour group a query
//! capture belongs to, and what a coloured span is. Ported from the author's zcod (`src/core/highlight.zig`), reduced to the
//! languages this build carries and to byte ranges in place of (row, column) positions. The parser is in `syntax.zig`.
const std = @import("std");

/// The languages with a grammar in this build. More are a line in `build.zig` and one here (zcod carries eighteen).
pub const Lang = enum { zig, c, json };

/// The language for a file name, or null (plain text).
pub fn langForPath(path: []const u8) ?Lang {
    const base = std.fs.path.basename(path);
    const ext = std.fs.path.extension(base);
    const by_ext = [_]struct { []const u8, Lang }{
        .{ ".zig", .zig },   .{ ".zon", .zig },
        .{ ".c", .c },      .{ ".h", .c },
        .{ ".json", .json }, .{ ".jsonc", .json },
    };
    for (by_ext) |e| if (std.ascii.eqlIgnoreCase(ext, e[0])) return e[1];
    if (std.mem.eql(u8, base, "build.zig.zon")) return .zig;
    return null;
}

/// The colours a span can have. Few on purpose: a theme assigns one colour to each, and queries from different grammars all
/// fold into these.
pub const Group = enum { comment, string, number, keyword, constant, function, type, property, operator, punctuation };

/// The group for a query capture name (`function.method.call` is a function), or null when it should not be coloured
/// (`variable`, `spell`, `none`, ...).
pub fn groupOf(name: []const u8) ?Group {
    const eq = std.mem.eql;
    const sw = std.mem.startsWith;
    if (sw(u8, name, "comment")) return .comment;
    if (sw(u8, name, "string") or sw(u8, name, "character") or sw(u8, name, "text.literal") or
        sw(u8, name, "markup.raw") or eq(u8, name, "escape")) return .string;
    if (sw(u8, name, "number") or sw(u8, name, "float") or sw(u8, name, "constant.numeric")) return .number;
    if (sw(u8, name, "keyword") or sw(u8, name, "conditional") or sw(u8, name, "repeat") or
        sw(u8, name, "include") or sw(u8, name, "exception") or sw(u8, name, "storageclass") or
        sw(u8, name, "import") or sw(u8, name, "tag") or sw(u8, name, "text.title") or
        sw(u8, name, "markup.heading")) return .keyword;
    if (sw(u8, name, "constant") or eq(u8, name, "boolean") or sw(u8, name, "variable.builtin") or
        sw(u8, name, "text.uri") or sw(u8, name, "text.reference") or sw(u8, name, "markup.link")) return .constant;
    if (sw(u8, name, "function") or sw(u8, name, "method")) return .function;
    if (sw(u8, name, "type") or sw(u8, name, "constructor") or sw(u8, name, "label") or
        sw(u8, name, "module") or sw(u8, name, "attribute")) return .type;
    if (sw(u8, name, "property") or sw(u8, name, "field") or sw(u8, name, "variable.member") or
        sw(u8, name, "variable.parameter") or eq(u8, name, "parameter")) return .property;
    if (sw(u8, name, "operator")) return .operator;
    if (sw(u8, name, "punctuation") or eq(u8, name, "delimiter")) return .punctuation;
    return null;
}

/// A coloured range of the text, in bytes; may span several lines. Half-open.
pub const Span = struct { start: usize, end: usize, group: Group };

test "file names to languages" {
    try std.testing.expectEqual(Lang.zig, langForPath("src/main.zig").?);
    try std.testing.expectEqual(Lang.zig, langForPath("build.zig.zon").?);
    try std.testing.expectEqual(Lang.c, langForPath("/a/b/x.H").?);
    try std.testing.expectEqual(Lang.json, langForPath("package.json").?);
    try std.testing.expect(langForPath("notes.txt") == null);
    try std.testing.expect(langForPath("README") == null);
}

test "capture names fold into groups by prefix" {
    try std.testing.expectEqual(Group.function, groupOf("function.method.call").?);
    try std.testing.expectEqual(Group.keyword, groupOf("keyword.import").?);
    try std.testing.expectEqual(Group.comment, groupOf("comment.documentation").?);
    try std.testing.expectEqual(Group.constant, groupOf("variable.builtin").?);
    try std.testing.expectEqual(Group.property, groupOf("variable.parameter").?);
    try std.testing.expectEqual(Group.number, groupOf("number.float").?);
    try std.testing.expect(groupOf("variable") == null);
    try std.testing.expect(groupOf("spell") == null);
    try std.testing.expect(groupOf("none") == null);
}
