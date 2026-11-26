#!/bin/sh
# The checks for this repository, in order, stopping at the first failure.
# `--release` adds the ReleaseSafe test runs and the packaging smoke test.
set -e

release=no
while [ $# -gt 0 ]; do
    case $1 in
        --release)
            release=yes
            shift
            ;;
        -h | --help)
            echo "Usage: scripts/check.sh [--release]"
            echo "  --release  also run the ReleaseSafe tests and scripts/test-package.sh"
            exit 0
            ;;
        *)
            echo "check.sh: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

if [ "$release" = yes ]; then
    total=8
else
    total=5
fi
step=0
next_step() {
    step=$((step + 1))
    echo "$step/$total $*"
}

cd "$(dirname "$0")/.."

next_step "zig fmt --check"
zig fmt --check build.zig src tests

next_step "zig build test"
zig build test --summary none

next_step "zig build check"
zig build check

next_step "zig build check -Dtarget=x86_64-windows-gnu"
zig build check -Dtarget=x86_64-windows-gnu

if [ "$(uname -s)" = Linux ]; then
    next_step "zig build test-tui"
    zig build test-tui --summary none
else
    next_step "zig build test-tui skipped: the pty harness needs Linux, this is $(uname -s)"
fi

if [ "$release" = yes ]; then
    next_step "zig build test -Doptimize=ReleaseSafe"
    zig build test -Doptimize=ReleaseSafe --summary none

    next_step "zig build test-tui -Doptimize=ReleaseSafe"
    zig build test-tui -Doptimize=ReleaseSafe --summary none

    next_step "scripts/test-package.sh"
    scripts/test-package.sh
fi
