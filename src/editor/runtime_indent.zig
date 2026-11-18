//! The indentation of the line Enter starts, from the syntax tree. The text rule (`Buffer.newlineWith` without hints: the line's own
//! indentation, one more after an opening bracket) is right in tidy code and wrong after a statement that continues over several lines, or when the
//! bracket before the caret is in a comment. With a tree the runtime says better per caret (`core.IndentHint`) and the buffer still does the one edit.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");

/// `newline` in the current buffer. With a tree, a hint for every selection:
/// - in a comment or a string (`structure.inCommentOrString` for the byte at the caret or the byte before it, so the end of a line comment counts): `.keep`, the line's own indentation and no more;
/// - inside a bracket pair (`structure.containerAt`: `()`, `[]`, `{}`): `.inside` with `base`, the leading blanks of the line where that pair opens;
/// - anywhere else (the top level): `.top`, no indentation.
/// Without a tree, no hints: the text rule.
pub fn newline(rt: *Runtime) Runtime.Error!void {
    // TODO: hints from the tree. Until then, the text rule.
    try rt.ws.run(.newline);
}
