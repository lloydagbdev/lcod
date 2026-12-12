#!/bin/sh
# test-package.sh: smoke-test the Linux release tarball, with no network access.
# It packages into a temporary DIST_DIR, verifies the checksum, unpacks, installs into a temporary prefix,
# runs both binaries, validates the desktop entry, uninstalls, and checks nothing is left behind.
# POSIX sh only (no bashisms).
set -eu

prog=scripts/test-package.sh
repo=$(CDPATH= cd "$(dirname "$0")/.." && pwd)

fail() {
    echo "$prog: $*" >&2
    exit 1
}

[ "$(uname -s)" = Linux ] || fail "the release tarball is Linux only, this is $(uname -s)"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lcod-test-package.XXXXXX")
[ -n "$tmp" ] && [ -d "$tmp" ] || fail "mktemp did not make a directory"
cleanup() {
    case $tmp in
        /*) [ -n "$tmp" ] && [ -d "$tmp" ] && rm -rf "$tmp" ;;
    esac
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

echo "== packaging into $tmp/dist"
DIST_DIR="$tmp/dist" "$repo/scripts/package-linux.sh" || fail "scripts/package-linux.sh failed"

set -- "$tmp"/dist/lcod-*.tar.gz
if [ $# -ne 1 ] || [ ! -f "$1" ]; then
    fail "expected exactly one tarball in $tmp/dist (found $#: $1)"
fi
tarball=$1
[ -f "$tmp/dist/SHA256SUMS" ] || fail "$tmp/dist/SHA256SUMS is missing"

echo "== verifying SHA256SUMS"
( cd "$tmp/dist" && sha256sum -c SHA256SUMS ) || fail "the checksum does not verify"

name=${tarball##*/}
name=${name%.tar.gz}
echo "== unpacking $name"
mkdir -p "$tmp/unpack"
tar -xzf "$tarball" -C "$tmp/unpack" || fail "tar could not unpack $tarball"
top=$tmp/unpack/$name
[ -d "$top" ] || fail "the tarball has no top directory $name"

for file in bin/lcod bin/lcod-desktop install.sh uninstall.sh README.txt VERSION LICENSE THIRD_PARTY_NOTICES.md; do
    [ -e "$top/$file" ] || fail "the tarball is missing $file"
done
for file in install.sh uninstall.sh bin/lcod bin/lcod-desktop; do
    [ -x "$top/$file" ] || fail "$file in the tarball is not executable"
done
version=$(tr -d '\n' <"$top/VERSION")
[ -n "$version" ] || fail "the tarball's VERSION is empty"

echo "== installing into $tmp/prefix"
prefix=$tmp/prefix
"$top/install.sh" --prefix "$prefix" || fail "the tarball's install.sh failed"

[ -x "$prefix/bin/lcod" ] || fail "install.sh did not install bin/lcod"
[ -x "$prefix/bin/lcod-desktop" ] || fail "install.sh did not install bin/lcod-desktop"
for file in LICENSE THIRD_PARTY_NOTICES.md; do
    [ -f "$prefix/share/doc/lcod/$file" ] || fail "install.sh did not install share/doc/lcod/$file"
done

echo "== running the installed programs"
got=$("$prefix/bin/lcod" --version) || fail "lcod --version failed"
case $got in
    *"$version"*) ;;
    *) fail "lcod --version printed '$got', which does not name version $version" ;;
esac

# --version must not need a display (or a window system at all).
got=$(env -u DISPLAY -u WAYLAND_DISPLAY "$prefix/bin/lcod-desktop" --version) || fail "lcod-desktop --version failed without a display"
case $got in
    *"$version"*) ;;
    *) fail "lcod-desktop --version printed '$got', which does not name version $version" ;;
esac

entry=$prefix/share/applications/lcod-desktop.desktop
[ -f "$entry" ] || fail "install.sh did not install $entry"
if command -v desktop-file-validate >/dev/null 2>&1; then
    echo "== validating $entry"
    desktop-file-validate "$entry" || fail "desktop-file-validate rejected $entry"
else
    echo "== desktop-file-validate is not installed: skipping the .desktop validation"
fi

for size in 16x16 48x48 256x256 512x512; do
    [ -f "$prefix/share/icons/hicolor/$size/apps/lcod.png" ] || fail "install.sh did not install the $size icon"
done
[ -f "$prefix/share/icons/hicolor/scalable/apps/lcod.svg" ] || fail "install.sh did not install the scalable icon"
grep -q '^Icon=lcod$' "$entry" || fail "$entry does not name the icon (Icon=lcod)"

echo "== installing with --no-desktop into $tmp/prefix-no-desktop"
prefix_no=$tmp/prefix-no-desktop
"$top/install.sh" --prefix "$prefix_no" --no-desktop || fail "install.sh --no-desktop failed"
[ -x "$prefix_no/bin/lcod" ] || fail "--no-desktop did not install bin/lcod"
if [ -e "$prefix_no/bin/lcod-desktop" ]; then
    fail "--no-desktop installed bin/lcod-desktop"
fi
if [ -e "$prefix_no/share/icons" ]; then
    fail "--no-desktop installed icons"
fi
if [ -e "$prefix_no/share/applications/lcod-desktop.desktop" ]; then
    fail "--no-desktop installed the .desktop file"
fi
"$top/uninstall.sh" --prefix "$prefix_no" || fail "uninstall.sh failed for the --no-desktop prefix"
left=$(find "$prefix_no" -mindepth 1 ! -type d -print)
[ -z "$left" ] || fail "--no-desktop uninstall left files under $prefix_no: $left"

echo "== uninstalling $tmp/prefix"
"$top/uninstall.sh" --prefix "$prefix" || fail "the tarball's uninstall.sh failed"

left=$(find "$prefix" -mindepth 1 ! -type d -print)
[ -z "$left" ] || fail "uninstall left files under $prefix: $left"
full=$(find "$prefix" -mindepth 1 -type d ! -empty -print)
[ -z "$full" ] || fail "uninstall left non-empty directories under $prefix: $full"

echo "== test-package: OK ($name)"
