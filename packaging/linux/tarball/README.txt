Fugon @VERSION@ for Linux (@ARCH@)
=====================================

Fugon is a code editor: non-modal, with a leader key for everything that is
not typing, multiple carets, text tools built in, a language-server client and
git awareness. This tarball holds two interfaces over the same editor core:

  bin/fugon          the terminal editor (libvaxis)
  bin/fugon-desktop  the desktop editor (gris, GL/EGL)

It also holds the manual pages and notes under share/doc/fugon/, a desktop
entry under share/applications/, the installed version in share/fugon/VERSION,
and the license (LICENSE) and third-party notices (THIRD_PARTY_NOTICES.md) at
the top of the directory.

Runtime requirements
--------------------

Both programs are dynamically linked against the system's glibc.

  fugon          needs only the C library (glibc: libc.so.6).

  fugon-desktop  needs the OpenGL/EGL, X11 or Wayland, keyboard and font stack.
                 The libraries it links to directly:
                   libGL.so.1  libEGL.so.1  libX11.so.6
                   libwayland-client.so.0  libwayland-egl.so.1
                   libwayland-cursor.so.0  libxkbcommon.so.0
                   libfreetype.so.6  libfontconfig.so.1
                 It also pulls in, through those:
                   libGLX.so.0  libGLdispatch.so.0  libXext.so.6
                   libxcb.so.1  libXau.so.6  libharfbuzz.so.0

The versions below are what this @ARCH@ build was made against (find yours
with "ldd bin/fugon" and "ldd bin/fugon-desktop").

Fedora (the package names were checked with "rpm -qf" on the build machine):

  sudo dnf install glibc libglvnd-glx libglvnd-egl libglvnd libX11 libXext \
      libXau libxcb libwayland-client libwayland-egl libwayland-cursor \
      libxkbcommon freetype fontconfig harfbuzz

Some of the above draw in these; install them too if a distribution splits
them out: libpng zlib-ng-compat bzip2-libs libxml2 glib2 pcre2 libffi
graphite2 libbrotli.

Debian/Ubuntu (these package names were not checked on the build machine;
a "?" marks one to verify on your release):

  sudo apt install libc6 libgl1 libegl1 libglx0 libglvnd0 libx11-6 libxext6 \
      libxau6 libxcb1 libwayland-client0 libwayland-egl1? libwayland-cursor0 \
      libxkbcommon0 libfreetype6 libfontconfig1 libharfbuzz0b libpng16-16 \
      zlib1g libbz2-1.0 libxml2 libglib2.0-0 libpcre2-8-0 libffi8? \
      libgraphite2-3 libbrotli1

The terminal editor also needs a terminal that speaks enough of xterm's
sequences (almost all do); the desktop editor needs a running X11 or Wayland
session. Neither is needed for "fugon --version".

Install
-------

There are two ways to install this release. Both copy only the files in this
directory; neither needs Zig or any other compiler.

  ./install.sh                     install under $HOME/.local
  ./install.sh --prefix DIR        install under DIR (DIR must be absolute)
  ./install.sh --no-desktop        leave out the desktop editor and .desktop file
  PREFIX=DIR ./install.sh          the same as --prefix DIR

If DIR/bin is not on your PATH, add it, for example:

  export PATH="$HOME/.local/bin:$PATH"

The desktop entry is installed as DIR/share/applications/fugon-desktop.desktop;
install.sh refreshes the desktop database when update-desktop-database exists.

Uninstall
---------

  ./uninstall.sh                   remove an install under $HOME/.local
  ./uninstall.sh --prefix DIR      remove an install under DIR
  ./install.sh --uninstall ...     the same

Uninstall removes exactly the files this installer wrote (fugon,
fugon-desktop, the .desktop file, share/doc/fugon/*, share/fugon/VERSION) and
the directories it made if they are empty. It does not remove anything else.

Upgrading is the same as installing: unpack the newer tarball and run
install.sh with the same --prefix.
