#!/bin/sh
# install.sh: install the Lcod files that sit beside this script (a release tarball).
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

Install the Lcod release in this directory.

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
doc_dir=$prefix/share/doc/lcod
share_dir=$prefix/share/lcod
app_dir=$prefix/share/applications
icon_dir=$prefix/share/icons/hicolor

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
    remove_file "$bin_dir/lcod"
    remove_file "$bin_dir/lcod-desktop"
    remove_file "$app_dir/lcod-desktop.desktop"
    remove_desktop_cache_if_alone
    for size in 16x16 24x24 32x32 48x48 64x64 128x128 256x256 512x512; do
        remove_file "$icon_dir/$size/apps/lcod.png"
        remove_dir_if_empty "$icon_dir/$size/apps"
        remove_dir_if_empty "$icon_dir/$size"
    done
    remove_file "$icon_dir/scalable/apps/lcod.svg"
    remove_dir_if_empty "$icon_dir/scalable/apps"
    remove_dir_if_empty "$icon_dir/scalable"
    remove_dir_if_empty "$icon_dir"
    remove_dir_if_empty "$prefix/share/icons"
    for name in README.md LICENSE THIRD_PARTY_NOTICES.md ROADMAP.md ARCHITECTURE.md STATUS.md USER_GUIDE.md; do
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

refresh_icon_cache() {
    # Only where a cache already exists (a system prefix): a fresh ~/.local theme needs none. A failure is not an install failure.
    if [ -f "$icon_dir/icon-theme.cache" ] && command -v gtk-update-icon-cache >/dev/null 2>&1; then
        gtk-update-icon-cache -q -t "$icon_dir" >/dev/null 2>&1 || :
    fi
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

[ -x "$here/bin/lcod" ] || die "$here does not look like an unpacked Lcod tarball (no bin/lcod)"
[ -f "$here/share/doc/lcod/LICENSE" ] || die "$here has no share/doc/lcod/LICENSE"

mkdir -p "$bin_dir" "$doc_dir" "$share_dir"
copy_file "$here/bin/lcod" "$bin_dir/lcod"
chmod 755 "$bin_dir/lcod"
if [ "$with_desktop" = yes ]; then
    copy_file "$here/bin/lcod-desktop" "$bin_dir/lcod-desktop"
    chmod 755 "$bin_dir/lcod-desktop"
    mkdir -p "$app_dir"
    copy_file "$here/share/applications/lcod-desktop.desktop" "$app_dir/lcod-desktop.desktop"
    chmod 644 "$app_dir/lcod-desktop.desktop"
    for icon in "$here"/share/icons/hicolor/*/apps/lcod.*; do
        [ -f "$icon" ] || continue
        rel=${icon#"$here"/share/icons/hicolor/}
        mkdir -p "$icon_dir/${rel%/*}"
        copy_file "$icon" "$icon_dir/$rel"
        chmod 644 "$icon_dir/$rel"
    done
fi
for file in "$here"/share/doc/lcod/*; do
    [ -f "$file" ] || continue
    copy_file "$file" "$doc_dir/${file##*/}"
done
copy_file "$here/share/lcod/VERSION" "$share_dir/VERSION"

version=$(cat "$share_dir/VERSION" 2>/dev/null || echo unknown)
echo
echo "installed Lcod $version in $prefix"
if [ "$with_desktop" = yes ]; then
    refresh_desktop_database
    refresh_icon_cache
fi

case ":${PATH:-}:" in
    *":$bin_dir:"*) ;;
    *)
        echo
        echo "$bin_dir is not on your PATH; add it with:"
        echo "  export PATH=\"$bin_dir:\$PATH\""
        ;;
esac
