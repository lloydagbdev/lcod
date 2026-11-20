//! The editor against the real `clangd`, to know the fake server and the real one agree for C. Run it with `zig build test-clangd`; it is not part of `zig build test` because
//! it needs `clangd` installed and takes seconds. It skips itself when `clangd` cannot be started. NOTE: written on a machine without `clangd`, so it has only ever been seen to
//! skip: the first run on a machine that has it may need its expectations looked at.
const std = @import("std");
const editor = @import("editor");

test "clangd publishes an error for a syntax error in a C file, and the editor shows it on that line" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // clangd needs no compile_commands.json for a syntax error: it parses the file with default flags
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.c", .data = "int x = ;\n" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.lsp.enabled = true; // the default command for C is `clangd`
    _ = try rt.open("a.c");

    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    var tries: usize = 0;
    while (tries < 1500) : (tries += 1) { // up to 15 seconds
        try rt.poll();
        if (tries == 20 and rt.lsp.servers.items.len > 0 and rt.lsp.servers.items[0].client == null) return error.SkipZigTest; // not installed
        _ = try rt.snapshot(&snap, 3, 0);
        for (snap.rows()[0].decorations) |d| {
            if (d.kind == .diagnostic_error) return; // an error on the first line (where exactly is clangd's wording of the problem)
        }
        std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.NoDiagnosticFromClangd;
}
