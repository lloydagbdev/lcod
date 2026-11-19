#!/bin/sh
# package-linux.sh: build a release tarball for this Linux machine's architecture.
# It builds with Zig into a staging directory and writes dist/fugon-<version>-linux-<arch>.tar.gz
# and dist/SHA256SUMS (or into $DIST_DIR). POSIX sh only (no bashisms).
set -eu

prog=scripts/package-linux.sh
repo=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
dist=${DIST_DIR:-"$repo/dist"}
tarball_dir=$repo/packaging/linux/tarball

usage() {
    cat <<'EOF'
Usage: scripts/package-linux.sh

Build a release tarball (and its SHA256SUMS) for this machine. The output
directory is dist/ in the repository, or $DIST_DIR when it is set.

The tarball holds bin/ and share/ as installed, install.sh, uninstall.sh,
README.txt, VERSION, LICENSE and THIRD_PARTY_NOTICES.md under one top
directory, fugon-<version>-linux-<arch>/.
EOF
}

die() {
    echo "$prog: $*" >&2
    exit 1
}

case ${1:-} in
    '') ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        die "unknown argument: $1"
        ;;
esac

# The manifest's .version, turned into the displayed version exactly as build.zig's displayVersion does: a one-letter
# pre-release is written tight ("0.0.1-a" is "0.0.1a", "0.0.1-ab" is "0.0.1ab"); any other version is shown as it is.
manifest_version() {
    sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$repo/build.zig.zon" | head -n 1
}

display_version() {
    raw=$1
    base=${raw%%-*}
    pre=${raw#*-}
    case $base in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *)
            printf '%s\n' "$raw"
            return 0
            ;;
    esac
    case $pre in
        [A-Za-z]) printf '%s%s\n' "$base" "$pre" ;;
        *) printf '%s\n' "$raw" ;;
    esac
}

raw_version=$(manifest_version)
[ -n "$raw_version" ] || die "no .version in build.zig.zon"
version=$(display_version "$raw_version")
arch=$(uname -m)
name=fugon-$version-linux-$arch
tarball=$dist/$name.tar.gz

command -v zig >/dev/null 2>&1 || die "zig not found on PATH (Zig 0.17.1 is needed to build the tarball)"
have=$(zig version 2>/dev/null || :)
[ "$have" = "0.17.1" ] || die "Zig 0.17.1 is needed, but 'zig version' printed '${have:-nothing}'"

# Everything below happens in a directory this script made, and removes only that directory.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fugon-package.XXXXXX")
[ -n "$tmp" ] && [ -d "$tmp" ] || die "mktemp did not make a directory"

cleanup() {
    case $tmp in
        /*) [ -n "$tmp" ] && [ -d "$tmp" ] && rm -rf "$tmp" ;;
    esac
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

echo "packaging Fugon $version for linux-$arch"
stage=$tmp/stage
top=$stage/$name
mkdir -p "$stage" "$dist"

cd "$repo"
zig build -Doptimize=ReleaseSafe --prefix "$top"

# The tarball's own installer, the notices (they must travel with every binary) and the version at the top.
cp "$tarball_dir/install.sh" "$tarball_dir/uninstall.sh" "$top/"
chmod 755 "$top/install.sh" "$top/uninstall.sh"
cp "$repo/LICENSE" "$repo/THIRD_PARTY_NOTICES.md" "$top/"
cp "$top/share/fugon/VERSION" "$top/VERSION"
sed -e "s/@VERSION@/$version/g" -e "s/@ARCH@/$arch/g" "$tarball_dir/README.txt" >"$top/README.txt"

# Reproducible when the tar is GNU tar: sorted names, no owners, one timestamp (SOURCE_DATE_EPOCH, the commit's date, or now).
if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
    mtime=@$SOURCE_DATE_EPOCH
elif mtime=$(git -C "$repo" log -1 --format=%cI 2>/dev/null) && [ -n "$mtime" ]; then
    :
else
    mtime=$(date -u +%Y-%m-%dT%H:%M:%SZ)
fi
set --
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    set -- --sort=name --owner=0 --group=0 --numeric-owner --mtime="$mtime"
fi
tar "$@" -czf "$tarball" -C "$stage" "$name"

( cd "$dist" && sha256sum "$name.tar.gz" >SHA256SUMS )
echo "wrote $tarball"
echo "wrote $dist/SHA256SUMS"
