//! Version-control awareness, with no editor types in it: which line of a text changed since the committed version (`diff`), where the
//! repository is and which branch is checked out (`gitdir`), and what the committed version of a file is (`git`). Git only. The editor's
//! runtime connects it to buffers; see `docs/design-vcs.md`.
pub const diff = @import("diff.zig");
pub const gitdir = @import("gitdir.zig");
pub const git = @import("git.zig");

test {
    _ = @import("diff.zig");
    _ = @import("gitdir.zig");
    _ = @import("git.zig");
}
