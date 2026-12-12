#!/bin/sh
# make-icons.sh: regenerate the icon files that are committed from the logo sources in docs/logo (needs ImageMagick).
# Run it after changing an SVG there, and commit the result; the build and the installers only copy what is committed.
#   packaging/icons/hicolor/<n>x<n>/apps/lcod.png   the freedesktop icon theme sizes (from docs/logo/lcod-icon.svg)
#   packaging/icons/hicolor/scalable/apps/lcod.svg  the same icon, as vector
#   packaging/icons/lcod.ico                        the Windows icon (16 to 256 px)
#   src/desktop/icons/lcod-<n>.rgba                 raw RGBA of the icon at 16, 32, 64 and 128 px, embedded in the window editor (its window icon)
#   docs/logo/png/                                  the marks and icons as PNG at 512 px, for slides and READMEs
# POSIX sh only.
set -eu

repo=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
logo=$repo/docs/logo
out=$repo/packaging/icons

command -v magick >/dev/null 2>&1 || { echo "make-icons.sh: ImageMagick (magick) is needed" >&2; exit 1; }

render() { # render SVG SIZE PNG
    magick -background none -density 1200 "$1" -resize "${2}x${2}" -strip "$3"
}

rm -rf "$out"
mkdir -p "$out/hicolor/scalable/apps" "$logo/png"
cp "$logo/lcod-icon.svg" "$out/hicolor/scalable/apps/lcod.svg"
for n in 16 24 32 48 64 128 256 512; do
    mkdir -p "$out/hicolor/${n}x${n}/apps"
    render "$logo/lcod-icon.svg" "$n" "$out/hicolor/${n}x${n}/apps/lcod.png"
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lcod-icons.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
for n in 16 24 32 48 64 128 256; do render "$logo/lcod-icon.svg" "$n" "$tmp/$n.png"; done
magick "$tmp/16.png" "$tmp/24.png" "$tmp/32.png" "$tmp/48.png" "$tmp/64.png" "$tmp/128.png" "$tmp/256.png" "$out/lcod.ico"

mkdir -p "$repo/src/desktop/icons"
for n in 16 32 64 128; do
    magick -background none -density 1200 "$logo/lcod-icon.svg" -resize "${n}x${n}" -depth 8 "rgba:$repo/src/desktop/icons/lcod-$n.rgba"
done

render "$logo/lcod-mark-white.svg" 512 "$logo/png/lcod-mark-white-512.png"
render "$logo/lcod-mark-black.svg" 512 "$logo/png/lcod-mark-black-512.png"
render "$logo/lcod-icon.svg" 512 "$logo/png/lcod-icon-512.png"
render "$logo/lcod-icon-inverse.svg" 512 "$logo/png/lcod-icon-inverse-512.png"
echo "wrote $out and $logo/png"
