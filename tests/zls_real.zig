//! The editor against the real `zls`, to know the fake server and the real one agree. Run it with `zig build test-zls`; it is not
//! part of `zig build test` because it needs `zls` installed and takes seconds. It skips itself when `zls` cannot be started.
const std = @import("std");
const editor = @import("editor");

test "zls publishes an error for a syntax error, and the editor shows it" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "const x = ;\n" }); // zls checks syntax and the AST; type errors need a build
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.lsp.enabled = true; // the default command for Zig is `zls`
    _ = try rt.open("a.zig");

    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    var tries: usize = 0;
    while (tries < 1500) : (tries += 1) { // up to 15 seconds
        try rt.poll();
        if (tries == 20 and rt.lsp.servers.items.len > 0 and rt.lsp.servers.items[0].client == null) return error.SkipZigTest; // not installed
        _ = try rt.snapshot(&snap, 3, 0);
        for (snap.rows()[0].decorations) |d| {
            if (d.kind == .diagnostic_error) {
                try std.testing.expectEqual(@as(usize, 10), d.start); // the `;`
                return;
            }
        }
        std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.NoDiagnosticFromZls;
}

/// A runtime on a temp folder with the real `zls` and `name` open with `text`, the caret at `at`; waits until the server is ready for it. Null: skip (no `zls`).
const Real = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,

    fn start(r: *Real, name: []const u8, text: []const u8, at: usize) !void {
        const gpa = std.testing.allocator;
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer r.tmp.cleanup();
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
        r.root = try r.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(r.root);
        r.rt = try editor.Runtime.init(gpa, std.testing.io, r.root, "scratch", "");
        errdefer r.rt.deinit();
        r.rt.lsp.enabled = true;
        _ = try r.rt.open(name);
        try r.rt.run(.{ .move = .{ .to = at } });
        var tries: usize = 0;
        while (!r.rt.available(.format)) : (tries += 1) {
            if (tries > 1500) return error.SkipZigTest; // no zls, or it did not come up
            try r.rt.poll();
            std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn stop(r: *Real) void {
        r.rt.deinit();
        std.testing.allocator.free(r.root);
        r.tmp.cleanup();
    }

    fn waitDoc(r: *Real, want: []const u8) !void {
        var tries: usize = 0;
        while (tries < 1500) : (tries += 1) {
            const got = try r.rt.documentText(std.testing.allocator);
            defer std.testing.allocator.free(got);
            if (std.mem.eql(u8, got, want)) return;
            try r.rt.poll();
            std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        const got = try r.rt.documentText(std.testing.allocator);
        defer std.testing.allocator.free(got);
        std.debug.print("the document is {s}\nwanted {s}\nnote: {?s}\n", .{ got, want, r.rt.takeNote() });
        return error.WrongDocument;
    }
};

test "zls formats the document" {
    var r: Real = undefined;
    try r.start("a.zig", "const   x  =  1 ;\nfn  f( ) void {  }\n", 0);
    defer r.stop();
    try r.rt.run(.format);
    try r.waitDoc("const x = 1;\nfn f() void {}\n");
}

test "zls: references of a name, and rename of it" {
    const gpa = std.testing.allocator;
    var r: Real = undefined;
    try r.start("a.zig", "const foo = 1;\nconst bar = foo + foo;\n", 7); // in the first `foo`
    defer r.stop();
    try r.rt.run(.references);
    var tries: usize = 0;
    const hits = while (tries < 1500) : (tries += 1) {
        try r.rt.poll();
        if (r.rt.takeReferences()) |h| break h;
        std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    } else return error.NoReferencesFromZls;
    defer editor.Runtime.freeHits(gpa, hits);
    try std.testing.expectEqual(@as(usize, 3), hits.items.len);

    try r.rt.run(.{ .rename = "baz" });
    try r.waitDoc("const baz = 1;\nconst bar = baz + baz;\n");
}

test "zls: the symbols of a file, in the order of the text, with the kind and the name" {
    const gpa = std.testing.allocator;
    var r: Real = undefined;
    try r.start("a.zig", "const std = @import(\"std\");\nfn alpha() void {}\nconst Beta = struct {\n    x: u8,\n};\n", 0);
    defer r.stop();
    try r.rt.run(.symbols);
    var tries: usize = 0;
    const hits = while (tries < 1500) : (tries += 1) {
        try r.rt.poll();
        if (r.rt.takeSymbols()) |h| break h;
        std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    } else return error.NoSymbolsFromZls;
    defer editor.Runtime.freeHits(gpa, hits);
    try std.testing.expect(hits.items.len >= 3);
    var last_line: usize = 0;
    var saw_alpha = false;
    for (hits.items) |h| {
        try std.testing.expect(h.line >= last_line); // the order of the text
        last_line = h.line;
        if (std.mem.endsWith(u8, h.text, " alpha")) {
            saw_alpha = true;
            try std.testing.expectEqual(@as(usize, 1), h.line);
            try std.testing.expectEqual(@as(usize, 3), h.col); // where the name is
        }
    }
    try std.testing.expect(saw_alpha);
}
