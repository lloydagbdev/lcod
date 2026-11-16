#!/bin/sh
# install.sh: install the Fugon files that sit beside this script (a release tarball).
# This is not scripts/install.sh: it needs no compiler and copies only what the tarball holds.
# POSIX sh only (no bashisms).
set -eu

prog=install.sh
here=$(CDPATH= cd "$(dirname "$0")" && pwd)

prefix=${PREFIX:-"$HOME/.local"}
do_uninstall=no
with_desktop=yes

usage() {
    cat <<'EOF'
Usage: ./install.sh [options]

Install the Fugon release in this directory.

Options:
  --prefix DIR   install under DIR (default: $PREFIX, else $HOME/.local)
  --no-desktop   skip the desktop editor and its .desktop file
  --uninstall    remove what an install into the prefix made
  -h, --help     show this help
EOF
}

die() {
    echo "$prog: $*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case $1 in
        --prefix)
            [ $# -ge 2 ] || die "--prefix needs a directory"
            prefix=$2
            shift 2
            ;;
        --prefix=*)
            prefix=${1#--prefix=}
            shift
            ;;
        --no-desktop)
            with_desktop=no
            shift
            ;;
        --uninstall)
            do_uninstall=yes
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "unknown argument: $1"
            ;;
    esac
done

[ -n "$prefix" ] || die "the prefix is empty"
case $prefix in
    /*) ;;
    *) die "the prefix must be an absolute path: $prefix" ;;
esac
# One trailing slash is what makes the paths below predictable; "/" stays as it is.
while [ "$prefix" != "/" ] && [ "$prefix" != "${prefix%/}" ]; do
    prefix=${prefix%/}
done

bin_dir=$prefix/bin
doc_dir=$prefix/share/doc/fugon
share_dir=$prefix/share/fugon
app_dir=$prefix/share/applications

remove_file() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        rm -f "$1"
        echo "removed $1"
    fi
}

remove_dir_if_empty() {
    if [ -d "$1" ] && rmdir "$1" 2>/dev/null; then
        echo "removed $1"
    fi
}

# update-desktop-database writes a cache beside the entry. Drop it only when our entry was the only thing there,
# so a system-wide prefix's cache (which lists other programs) is left alone.
remove_desktop_cache_if_alone() {
    [ -f "$app_dir/mimeinfo.cache" ] || return 0
    for entry in "$app_dir"/*; do
        [ -e "$entry" ] || continue
        case $entry in
            "$app_dir/mimeinfo.cache") ;;
            *) return 0 ;;
        esac
    done
    rm -f "$app_dir/mimeinfo.cache"
    echo "removed $app_dir/mimeinfo.cache"
}

uninstall() {
    remove_file "$bin_dir/fugon"
    remove_file "$bin_dir/fugon-desktop"
    remove_file "$app_dir/fugon-desktop.desktop"
    remove_desktop_cache_if_alone
    for name in README.md LICENSE THIRD_PARTY_NOTICES.md ROADMAP.md USER_GUIDE.md; do
        remove_file "$doc_dir/$name"
    done
    remove_file "$share_dir/VERSION"
    remove_dir_if_empty "$doc_dir"
    remove_dir_if_empty "$share_dir"
    remove_dir_if_empty "$app_dir"
    remove_dir_if_empty "$prefix/share/doc"
    remove_dir_if_empty "$prefix/share"
    remove_dir_if_empty "$bin_dir"
}

refresh_desktop_database() {
    if [ -d "$app_dir" ] && command -v update-desktop-database >/dev/null 2>&1; then
        # A missing or unreadable database is not an install failure: the entry still works.
        update-desktop-database "$app_dir" >/dev/null 2>&1 || :
    fi
}

copy_file() {
    cp "$1" "$2"
    echo "installed $2"
}

if [ "$do_uninstall" = yes ]; then
    uninstall
    exit 0
fi

[ -x "$here/bin/fugon" ] || die "$here does not look like an unpacked Fugon tarball (no bin/fugon)"
[ -f "$here/share/doc/fugon/LICENSE" ] || die "$here has no share/doc/fugon/LICENSE"

mkdir -p "$bin_dir" "$doc_dir" "$share_dir"
copy_file "$here/bin/fugon" "$bin_dir/fugon"
chmod 755 "$bin_dir/fugon"
if [ "$with_desktop" = yes ]; then
    copy_file "$here/bin/fugon-desktop" "$bin_dir/fugon-desktop"
    chmod 755 "$bin_dir/fugon-desktop"
    mkdir -p "$app_dir"
    copy_file "$here/share/applications/fugon-desktop.desktop" "$app_dir/fugon-desktop.desktop"
    chmod 644 "$app_dir/fugon-desktop.desktop"
fi
for file in "$here"/share/doc/fugon/*; do
    [ -f "$file" ] || continue
    copy_file "$file" "$doc_dir/${file##*/}"
done
copy_file "$here/share/fugon/VERSION" "$share_dir/VERSION"

version=$(cat "$share_dir/VERSION" 2>/dev/null || echo unknown)
echo
echo "installed Fugon $version in $prefix"
if [ "$with_desktop" = yes ]; then
    refresh_desktop_database
fi

case ":${PATH:-}:" in
    *":$bin_dir:"*) ;;
    *)
        echo
        echo "$bin_dir is not on your PATH; add it with:"
        echo "  export PATH=\"$bin_dir:\$PATH\""
        ;;
esac
