#!/bin/sh
# The checks for this repository, in order, stopping at the first failure.
set -e

cd "$(dirname "$0")/.."

echo "1/5 zig fmt --check"
zig fmt --check build.zig src tests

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
