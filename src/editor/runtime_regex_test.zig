//! Regular-expression search through the runtime: the find state (matches, status, invalid), replacing with `$1`, undo, search in files. The matcher itself is tested in
//! `regex.zig` and `search.zig`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fixture) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn open(fx: *Fixture, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        _ = try fx.rt.open(name);
    }

    fn expectDoc(fx: *Fixture, want: []const u8) !void {
        const got = try fx.rt.documentText(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

test "a regex search holds its matches, shows the first and counts them" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "foo1 bar22\nfoo333\n");
    try fx.rt.run(.{ .search = .{ .query = "\\d+", .regex = true } });
    const st = fx.rt.searchStatus();
    try testing.expect(st.active and !st.invalid);
    try testing.expectEqual(@as(usize, 3), st.count);
    try testing.expectEqual(@as(usize, 1), st.index);
    try fx.rt.run(.search_next);
    try testing.expectEqual(@as(usize, 2), fx.rt.searchStatus().index);
}

test "an invalid pattern is an active search with no matches, flagged invalid; typing on makes it valid" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "f(x) g\n");
    try fx.rt.run(.{ .search = .{ .query = "f(", .regex = true } });
    var st = fx.rt.searchStatus();
    try testing.expect(st.active and st.invalid);
    try testing.expectEqual(@as(usize, 0), st.count);
    try fx.rt.run(.{ .search = .{ .query = "f\\(", .regex = true } });
    st = fx.rt.searchStatus();
    try testing.expect(st.active and !st.invalid);
    try testing.expectEqual(@as(usize, 1), st.count);
    // a literal search for the same text is not a pattern at all
    try fx.rt.run(.{ .search = .{ .query = "f(", .regex = false } });
    st = fx.rt.searchStatus();
    try testing.expect(!st.invalid);
    try testing.expectEqual(@as(usize, 1), st.count);
}

test "replace all with groups is one undo step, and a literal search keeps $1 literal" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "john smith\nada lovelace\n");
    try fx.rt.run(.{ .search = .{ .query = "(\\w+) (\\w+)", .regex = true } });
    try fx.rt.run(.{ .replace_all = "$2, $1" });
    try fx.expectDoc("smith, john\nlovelace, ada\n");
    try fx.rt.run(.undo);
    try fx.expectDoc("john smith\nada lovelace\n");

    try fx.rt.run(.{ .search = .{ .query = "ada", .regex = false } });
    try fx.rt.run(.{ .replace_all = "$1" });
    try fx.expectDoc("john smith\n$1 lovelace\n");
}

test "replace current with groups, then the next match is current" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a1 b2 c3\n");
    try fx.rt.run(.{ .search = .{ .query = "([a-z])(\\d)", .regex = true } });
    try fx.rt.run(.{ .replace_current = "$2$1" });
    try fx.expectDoc("1a b2 c3\n");
    try fx.rt.run(.{ .replace_current = "$2$1" });
    try fx.expectDoc("1a 2b c3\n");
}

test "replace with an invalid pattern changes nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a(b\n");
    try fx.rt.run(.{ .search = .{ .query = "(", .regex = true } });
    try testing.expect(!fx.rt.available(.{ .replace_all = "x" }));
    try fx.rt.run(.{ .replace_all = "x" });
    try fx.expectDoc("a(b\n");
}

test "the macro keeps the regex flag of a recorded search" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a1 b2\n");
    try fx.rt.run(.record_start);
    try fx.rt.run(.{ .search = .{ .query = "\\d", .regex = true } });
    try fx.rt.run(.record_stop);
    try fx.rt.run(.search_clear);
    try fx.rt.run(.replay);
    const st = fx.rt.searchStatus();
    try testing.expect(st.active and !st.invalid);
    try testing.expectEqual(@as(usize, 2), st.count);
}

test "search in files takes the pattern, one line at a time, so ^ and $ mean the line" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "needle one\nhay needle\nn33dle\n" });
    const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "^n\\w+", .regex = true });
    defer core.Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqual(@as(usize, 0), hits.items[0].line);
    try testing.expectEqual(@as(usize, 2), hits.items[1].line);
    const bad = try fx.rt.searchProject(testing.allocator, .{ .query = "(", .regex = true });
    defer core.Runtime.freeHits(testing.allocator, bad);
    try testing.expectEqual(@as(usize, 0), bad.items.len);
}
