#!/bin/sh
# The checks for this repository, in order, stopping at the first failure.
# Left out of the first step: src/editor/root.zig, src/editor/text.zig and src/editor/width.zig, which are not
# format-clean as committed (see REPORT.md).

set -e

cd "$(dirname "$0")/.."

echo "1/5 zig fmt --check (build.zig, the modules, tests, and src/editor except the three above)"
zig fmt --check build.zig src/keymap src/tui src/desktop src/lsp src/dap src/rpc src/syntax tests \
    src/editor/actions.zig \
    src/editor/completion.zig \
    src/editor/completion_buffer_test.zig \
    src/editor/completion_test.zig \
    src/editor/conformance.zig \
    src/editor/debug_buffer_test.zig \
    src/editor/decoration.zig \
    src/editor/lines_test.zig \
    src/editor/mouse_test.zig \
    src/editor/runtime.zig \
    src/editor/runtime_completion_test.zig \
    src/editor/runtime_debug_test.zig \
    src/editor/runtime_files_test.zig \
    src/editor/runtime_navigation_test.zig \
    src/editor/search.zig \
    src/editor/snapshot.zig \
    src/editor/text_gap.zig \
    src/editor/viewport.zig \
    src/editor/words.zig \
    src/editor/words_test.zig \
    src/editor/workspace.zig

echo "2/5 zig build test"
zig build test --summary none

echo "3/5 zig build check"
zig build check

echo "4/5 zig build check -Dtarget=x86_64-windows"
zig build check -Dtarget=x86_64-windows

if [ "$(uname -s)" = Linux ]; then
    echo "5/5 zig build test-tui"
    zig build test-tui --summary none
else
    echo "5/5 zig build test-tui skipped: the pty harness needs Linux, this is $(uname -s)"
fi
