//! Code actions through the runtime, against the fake language server (see `codeActionReply` in `tests/fake_lsp.zig`): for a document with lines that end in blanks it offers
//! "Remove trailing whitespace on line N" (for the line the range starts on, when it is one), "Remove all trailing whitespace" and a command-only action that this client skips;
//! an error for a text that holds the word NOACTIONS. These tests are the specification; the implementation is in `runtime_lsp.zig` (the request, the answer, `takeCodeActions`
//! and applying an action, which shares what a rename does with an answer's edits).
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [1][]const u8 = undefined;

fn fakeCommand() []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_lsp, &fake_path_buf) catch @panic("the fake language server is not built");
    fake_argv[0] = fake_path_buf[0..n];
    return fake_argv[0..1];
}

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = true;
        fx.rt.syn.enabled = false;
        fx.rt.lsp.commands.set(.zig, fakeCommand());
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Opens `name` with this text, the caret at `at`, and waits until the server is ready for it.
    fn open(fx: *Fx, name: []const u8, text: []const u8, at: usize) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = at } });
        var tries: usize = 0;
        while (!fx.rt.available(.code_actions)) : (tries += 1) {
            if (tries > 600) return error.Timeout;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn doc(fx: *Fx) ![]u8 {
        return fx.rt.documentText(testing.allocator);
    }

    /// Polls until the document is `want`, or gives up.
    fn waitDoc(fx: *Fx, want: []const u8) !void {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            const got = try fx.doc();
            defer testing.allocator.free(got);
            if (std.mem.eql(u8, got, want)) return;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        const got = try fx.doc();
        defer testing.allocator.free(got);
        std.debug.print("the document is {any}, wanted {any}\n", .{ got, want });
        return error.Timeout;
    }

    /// Polls until a note comes (or gives up).
    fn waitNote(fx: *Fx) ![]const u8 {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeNote()) |n| return n;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }

    fn listen(fx: *Fx) !void {
        for (0..40) |_| {
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
};

/// Polls until a list of code actions comes, and returns its titles joined with " | " (kind and a star for the preferred one after each title), or gives up.
fn waitActions(fx: *Fx, buf: []u8) ![]const u8 {
    var tries: usize = 0;
    while (tries < 600) : (tries += 1) {
        try fx.rt.poll();
        if (fx.rt.takeCodeActions()) |items| {
            var w: std.Io.Writer = .fixed(buf);
            for (items, 0..) |it, i| {
                if (i > 0) try w.writeAll(" | ");
                try w.print("{s} [{s}]{s}", .{ it.title, it.kind, if (it.preferred) "*" else "" });
            }
            return w.buffered();
        }
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.Timeout;
}

fn selectBytes(fx: *Fx, from: usize, to: usize) !void {
    try fx.rt.run(.{ .move = .{ .to = from } });
    try fx.rt.run(.{ .extend = .{ .to = to } });
}

test "code actions are not available without a ready server, and running them anyway is harmless" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.code_actions)); // the scratch buffer has no file
    try testing.expect(!fx.rt.available(.{ .code_action = 0 })); // and there is no list
    try fx.rt.run(.code_actions);
    try fx.rt.run(.{ .code_action = 0 });
    try testing.expectEqual(@as(?[]const u8, null), fx.rt.takeNote());
    try testing.expect(fx.rt.takeCodeActions() == null);
}

test "the actions at the caret: the one for its line, the one for the document, and not the one that is only a command" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb\nc \n", 0);
    try testing.expect(fx.rt.available(.code_actions));
    try fx.rt.run(.code_actions);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "Remove trailing whitespace on line 1 [quickfix]* | Remove all trailing whitespace [source.fixAll]",
        try waitActions(&fx, &buf),
    );
    try testing.expect(fx.rt.takeCodeActions() == null); // once
    try testing.expect(fx.rt.available(.{ .code_action = 0 }));
    try testing.expect(fx.rt.available(.{ .code_action = 1 }));
    try testing.expect(!fx.rt.available(.{ .code_action = 2 })); // there are two
    // a caret on a clean line: the document's action only
    try fx.rt.run(.{ .move = .{ .to = 4 } });
    try fx.rt.run(.code_actions);
    try testing.expectEqualStrings("Remove all trailing whitespace [source.fixAll]", try waitActions(&fx, &buf));
}

test "a selection asks for its own range: the line it starts on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb \nc\n", 0);
    try selectBytes(&fx, 4, 8); // from the start of line 2 into line 3
    try fx.rt.run(.code_actions);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "Remove trailing whitespace on line 2 [quickfix]* | Remove all trailing whitespace [source.fixAll]",
        try waitActions(&fx, &buf),
    );
}

test "nothing to offer is a note, not a list" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a\nb\n", 0);
    try fx.rt.run(.code_actions);
    const note = try fx.waitNote();
    try testing.expectEqualStrings("no code actions", note);
    try testing.expect(fx.rt.takeCodeActions() == null);
    try testing.expect(!fx.rt.available(.{ .code_action = 0 }));
}

test "a server that cannot give code actions is a note with its words" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  NOACTIONS\n", 0);
    try fx.rt.run(.code_actions);
    const note = try fx.waitNote();
    try testing.expectEqualStrings("code actions failed: code actions are not supported", note);
}

test "applying an action edits the text in one undo step, and the list is out of date after it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb \nc  \n", 0);
    try fx.rt.run(.code_actions);
    var buf: [512]u8 = undefined;
    _ = try waitActions(&fx, &buf);
    try fx.rt.run(.{ .code_action = 0 }); // the line's own
    const first = try fx.doc();
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("a\nb \nc  \n", first);
    try testing.expect(fx.rt.ws.current().isDirty());
    try fx.rt.run(.{ .code_action = 1 }); // the whole document's, from the same list (its edits were made for the text the list was asked for: see the next test)
    // The list was asked for the text before the first action: after the first one applied it is out of date, so the second is refused with a word.
    const note = (fx.rt.takeNote()) orelse return error.NoNote;
    try testing.expectEqualStrings("text changed since the actions were listed: not applied", note);
    const still = try fx.doc();
    defer testing.allocator.free(still);
    try testing.expectEqualStrings("a\nb \nc  \n", still);
    try fx.rt.run(.undo); // one step for the first
    const back = try fx.doc();
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("a  \nb \nc  \n", back);
}

test "the whole document's action, from a fresh list, is one undo step too" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb \nc  \n", 4);
    try fx.rt.run(.code_actions);
    var buf: [512]u8 = undefined;
    _ = try waitActions(&fx, &buf);
    try fx.rt.run(.{ .code_action = 1 });
    try fx.waitDoc("a\nb\nc\n");
    try fx.rt.run(.undo);
    const back = try fx.doc();
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("a  \nb \nc  \n", back);
}

test "an action that is out of range does nothing; text that changed while asking drops the list; text that changed after it was shown refuses the action" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb\n", 0);
    try fx.rt.run(.code_actions);
    var buf: [512]u8 = undefined;
    _ = try waitActions(&fx, &buf);
    try fx.rt.run(.{ .code_action = 7 });
    const same = try fx.doc();
    defer testing.allocator.free(same);
    try testing.expectEqualStrings("a  \nb\n", same);

    try fx.rt.run(.code_actions);
    try fx.rt.run(.{ .insert = "x" }); // before the answer comes
    const note = try fx.waitNote();
    try testing.expectEqualStrings("text changed while asking: no code actions", note);
    try testing.expect(fx.rt.takeCodeActions() == null);

    try fx.rt.run(.code_actions);
    _ = try waitActions(&fx, &buf);
    try fx.rt.run(.{ .insert = "y" }); // after it was shown
    try fx.rt.run(.{ .code_action = 0 });
    const n2 = (fx.rt.takeNote()) orelse return error.NoNote;
    try testing.expectEqualStrings("text changed since the actions were listed: not applied", n2);
    const got = try fx.doc();
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("xya  \nb\n", got); // both typed at the caret, after the x
}
