//! Version-control awareness, with no editor types in it: which line of a text changed since the committed version (`diff`), where the
//! repository is and which branch is checked out (`gitdir`), and what the committed version of a file is (`git`), and which paths the ignore files leave out (`ignore`). Git only. The editor's
//! runtime connects it to buffers; see `docs/design-vcs.md`.
pub const diff = @import("diff.zig");
pub const gitdir = @import("gitdir.zig");
pub const git = @import("git.zig");
/// Which paths git ignores, read from the ignore files themselves.
pub const ignore = @import("ignore.zig");
/// Whether a file is ignored, for a running editor: the ignore files are read when needed and looked at again now and then.
pub const checker = @import("checker.zig");

test {
    _ = @import("diff.zig");
    _ = @import("gitdir.zig");
    _ = @import("git.zig");
    _ = @import("ignore.zig");
    _ = @import("checker.zig");
}
