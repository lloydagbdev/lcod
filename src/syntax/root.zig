//! Syntax highlighting with tree-sitter: see `syntax.zig`. A module of its own, with the tree-sitter C runtime and the grammars,
//! so that only the editor's runtime pulls them in.
pub const Syntax = @import("syntax.zig").Syntax;
pub const Source = @import("syntax.zig").Source;
pub const Edit = @import("syntax.zig").Edit;
pub const Lang = @import("highlight.zig").Lang;
pub const Span = @import("highlight.zig").Span;
pub const Group = @import("highlight.zig").Group;
pub const langForPath = @import("highlight.zig").langForPath;
pub const langForShebang = @import("highlight.zig").langForShebang;
pub const langFor = @import("highlight.zig").langFor;
pub const langForName = @import("highlight.zig").langForName;
pub const Info = @import("highlight.zig").Info;
pub const info = @import("highlight.zig").info;
pub const table = @import("highlight.zig").table;
pub const serverEnvName = @import("highlight.zig").serverEnvName;
pub const server_env_names = @import("highlight.zig").server_env_names;
pub const max_bytes = @import("syntax.zig").max_bytes;
pub const max_inject_depth = @import("syntax.zig").max_inject_depth;
pub const structure = @import("structure.zig");
pub const flatten = @import("syntax.zig").flatten;

test {
    _ = @import("syntax.zig");
    _ = @import("highlight.zig");
    _ = @import("pred.zig");
    _ = @import("structure.zig");
    _ = @import("corpus_test.zig");
    _ = @import("fuzz_test.zig");
}
