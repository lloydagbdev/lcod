#!/bin/sh
# install.sh: build this source checkout and install Lcod under a prefix.
# POSIX sh only (no bashisms); run it from anywhere, it finds the repository itself.
set -eu

prog=scripts/install.sh
repo=$(CDPATH= cd "$(dirname "$0")/.." && pwd)

prefix=${PREFIX:-"$HOME/.local"}
zig=zig
do_uninstall=no
with_desktop=yes

usage() {
    cat <<'EOF'
Usage: scripts/install.sh [options]

Build Lcod with Zig 0.17.1 and install it under a prefix.

Options:
  --prefix DIR   install under DIR (default: $PREFIX, else $HOME/.local)
  --uninstall    remove what an install into the prefix made
  --no-desktop   skip the desktop editor and its .desktop file (no GUI stack needed)
  --zig PATH     the Zig 0.17.1 command to use (default: zig on PATH)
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
        --uninstall)
            do_uninstall=yes
            shift
            ;;
        --no-desktop)
            with_desktop=no
            shift
            ;;
        --zig)
            [ $# -ge 2 ] || die "--zig needs a command"
            zig=$2
            shift 2
            ;;
        --zig=*)
            zig=${1#--zig=}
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

check_zig() {
    command -v "$zig" >/dev/null 2>&1 || die "zig not found (looked for '$zig'); install Zig 0.17.1 or pass --zig PATH"
    have=$("$zig" version 2>/dev/null || :)
    [ "$have" = "0.17.1" ] ||
        die "Zig 0.17.1 is needed, but '$zig version' printed '${have:-nothing}'; install Zig 0.17.1 (see build.zig.zon)"
}

if [ "$do_uninstall" = yes ]; then
    uninstall
    exit 0
fi

check_zig

echo "building Lcod with Zig 0.17.1 into $prefix"
cd "$repo"
if [ "$with_desktop" = yes ]; then
    "$zig" build -Doptimize=ReleaseSafe --prefix "$prefix"
else
    "$zig" build -Doptimize=ReleaseSafe -Ddesktop=false --prefix "$prefix"
fi

version=$(cat "$share_dir/VERSION" 2>/dev/null || echo unknown)
echo
echo "installed Lcod $version in $prefix"
echo "  $bin_dir/lcod"
if [ -e "$bin_dir/lcod-desktop" ]; then
    echo "  $bin_dir/lcod-desktop"
    echo "  $app_dir/lcod-desktop.desktop"
    refresh_desktop_database
    refresh_icon_cache
fi
echo "  $doc_dir"
echo "  $share_dir/VERSION"

case ":${PATH:-}:" in
    *":$bin_dir:"*) ;;
    *)
        echo
        echo "$bin_dir is not on your PATH; add it with:"
        echo "  export PATH=\"$bin_dir:\$PATH\""
        ;;
esac
