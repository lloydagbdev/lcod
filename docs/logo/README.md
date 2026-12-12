# Lcod logo

The mark is `[O]`: a ring between two square selection brackets. Brackets have square ends and mitred corners (no rounding).
For now it is one-colour only: all white or all black.

| File | Use |
|---|---|
| `lcod-mark-white.svg` | the mark alone, white, on dark backgrounds |
| `lcod-mark-black.svg` | the mark alone, black, on light backgrounds |
| `lcod-icon.svg` | the app icon: white mark on a black rounded square (this is the installed icon) |
| `lcod-icon-inverse.svg` | black mark on a white rounded square |
| `png/` | the same at 512 px |

Geometry (128 grid): brackets are 10 wide strokes from x 22 to 42 and 86 to 106, y 24 to 104; the ring is centred at 64,64 with radius 20 and stroke 12.
Keep clear space around the mark of at least the ring's stroke width times two; do not go below 16 px.
The plain-text form, where an image cannot go, is `[O]`.

`scripts/make-icons.sh` regenerates `packaging/icons/` (the freedesktop theme sizes, the scalable SVG and `lcod.ico`) and `png/` from these SVGs; commit its output.
The installers copy `packaging/icons/`: the Linux tarball and `scripts/install.sh` put the theme under `share/icons/hicolor` (the desktop entry says `Icon=lcod`), the Windows zip puts `lcod.ico` in `share\lcod` and the Start Menu shortcut uses it.
The desktop editor's `app_id` is `lcod-desktop`, the name of its desktop entry, so Linux desktops (Wayland and X11) match the window to the installed icon. The window's own icon (the X11 taskbar, the Windows title bar and taskbar) is set from `src/desktop/icons/lcod-<n>.rgba`, embedded in the desktop editor and given to gris as `Config.icons`; `make-icons.sh` writes those files too. On Wayland the desktop takes the icon from the desktop entry.
