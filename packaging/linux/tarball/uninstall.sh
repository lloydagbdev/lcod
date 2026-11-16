#!/bin/sh
# uninstall.sh: the same as "install.sh --uninstall" (a release tarball).
# POSIX sh only (no bashisms).
set -eu

here=$(CDPATH= cd "$(dirname "$0")" && pwd)
exec "$here/install.sh" --uninstall "$@"
