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
