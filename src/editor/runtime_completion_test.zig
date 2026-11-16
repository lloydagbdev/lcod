//! Completion through the runtime: `.complete` asks the language server (the fake one, which answers with `alpha`, `alphabet`, `beta`
//! and `gamma_ranged`, the last with an explicit edit range, and says in the detail of `alpha` what text of the line it has), the answer
//! opens the buffer's completion list. These tests are the specification; the implementation is in `runtime.zig`.
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [2][]const u8 = undefined;

/// The fake server's command, with its path absolute (it is started in the project's directory, where a relative one would not be found).
fn fakeCommand(extra: []const u8) []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_lsp, &fake_path_buf) catch @panic("the fake language server is not built");
    fake_argv[0] = fake_path_buf[0..n];
    if (extra.len == 0) return fake_argv[0..1];
    fake_argv[1] = extra;
    return fake_argv[0..2];
}

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,

    fn init(fx: *Fx, extra: []const u8, lsp_on: bool) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp_enabled = lsp_on;
        fx.rt.lsp_commands.set(.zig, fakeCommand(extra));
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fx, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    /// Opens `name` with this text, puts the caret at its end, and waits until the server has been told about it.
    fn open(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.put(name, text);
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = text.len } });
        try fx.waitUntil("the server to be ready", ready);
    }

    fn ready(fx: *Fx) bool {
        return fx.rt.available(.complete);
    }

    fn listOpen(fx: *Fx) bool {
        return fx.rt.ws.current().completionOpen();
    }

    fn waitUntil(fx: *Fx, what: []const u8, check: *const fn (*Fx) bool) !void {
        var tries: usize = 0;
        while (!check(fx)) : (tries += 1) {
            if (tries > 600) {
                std.debug.print("gave up waiting for {s}\n", .{what});
                return error.Timeout;
            }
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Lets the runtime listen for a while (for something that should not happen).
    fn listen(fx: *Fx) !void {
        for (0..40) |_| {
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn expectDoc(fx: *Fx, want: []const u8) !void {
        try core.expectText(fx.rt.ws.current().text(), want);
    }
};

fn expectRows(snap: *const core.Snapshot, want: []const []const u8) !void {
    try testing.expectEqual(want.len, snap.completion_rows.len);
    for (want, snap.completion_rows) |w, r| try testing.expectEqualStrings(w, r.label);
}

test "complete asks the server at the caret, and the answer opens the list, narrowed by what was typed" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig", "const x = al");
    try testing.expect(!fx.listOpen());
    try fx.rt.run(.complete);
    try fx.waitUntil("the completion list", Fx.listOpen);

    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try expectRows(&snap, &.{ "alpha", "alphabet" }); // `al` narrows the four offered; beta and gamma_ranged are out
    try testing.expectEqual(@as(usize, 0), snap.completion_line);
    try testing.expectEqual(@as(usize, 10), snap.completion_cell); // where `al` starts
    try testing.expectEqual(@as(u8, 3), snap.completion_rows[0].kind);

    try fx.rt.run(.completion_next); // alphabet
    try fx.rt.run(.completion_accept);
    try fx.expectDoc("const x = alphabet");
    try testing.expect(!fx.listOpen());
}

test "an item that names its range replaces that range" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig", "const x = gam");
    try fx.rt.run(.complete);
    try fx.waitUntil("the completion list", Fx.listOpen);
    try fx.rt.run(.completion_accept); // gamma_ranged is the only one that matches `gam`
    try fx.expectDoc("const x = gamma_ranged");
}

test "the server has the text as it is now: what was typed a moment ago is sent before the request" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig", "const x = ");
    try fx.rt.run(.{ .insert = "al" }); // no pause: the debounce has not run out
    try fx.rt.run(.complete);
    try fx.waitUntil("the completion list", Fx.listOpen);
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqualStrings("saw: const x = al", snap.completion_rows[0].detail); // `alpha`: what the server had of the line
}

test "typing while the answer is on its way narrows it; an edit before the word drops it" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig", "const x = al");
    try fx.rt.run(.complete);
    try fx.rt.run(.{ .insert = "ph" }); // typed after asking: the word is now `alph`
    try fx.waitUntil("the completion list", Fx.listOpen);
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try expectRows(&snap, &.{ "alpha", "alphabet" });
    try fx.rt.run(.completion_dismiss);

    // an edit before the anchor while it is on its way: the answer is about text that is no longer there
    var fx2: Fx = undefined;
    try fx2.init("", true);
    defer fx2.deinit();
    try fx2.open("b.zig", "aaa al");
    try fx2.rt.run(.complete);
    try fx2.rt.run(.{ .search = .{ .query = "aaa" } });
    try fx2.rt.run(.{ .replace_all = "b" });
    try fx2.listen();
    try testing.expect(!fx2.listOpen());
    try testing.expect(fx2.rt.lsp_completion == null); // answered, and dropped
}

test "columns in UTF-16 are converted both ways, for the position asked and the range answered" {
    var fx: Fx = undefined;
    try fx.init("--utf16", true);
    defer fx.deinit();
    try fx.open("a.zig", "é = gam"); // é is two bytes and one UTF-16 unit
    try fx.rt.run(.complete);
    try fx.waitUntil("the completion list", Fx.listOpen);
    try fx.rt.run(.completion_accept); // gamma_ranged, with a range in UTF-16 units
    try fx.expectDoc("é = gamma_ranged");
}

test "without a server there is nothing to ask: complete is not available and does nothing" {
    var fx: Fx = undefined;
    try fx.init("", false); // language servers off
    defer fx.deinit();
    try fx.put("a.zig", "const x = al");
    _ = try fx.rt.open("a.zig");
    try testing.expect(!fx.rt.available(.complete));
    try fx.rt.run(.complete);
    try fx.listen();
    try testing.expect(!fx.listOpen());
    try testing.expect(fx.rt.lsp_completion == null);
}

test "a second request replaces the first, and the list that opens is the newest" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig", "const x = al");
    try fx.rt.run(.complete);
    try fx.rt.run(.{ .insert = "p" });
    try fx.rt.run(.complete);
    try fx.waitUntil("the completion list", Fx.listOpen);
    try fx.listen(); // the older answer, if it comes, does not reopen or change the list
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try expectRows(&snap, &.{ "alpha", "alphabet" });
    try testing.expect(fx.rt.lsp_completion == null);
}
