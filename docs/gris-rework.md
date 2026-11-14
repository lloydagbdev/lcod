# gris: where it is and what is left to rework

gris is the windowing, GPU and drawing layer under the editor. It is internal (not a framework, not a library for
others yet). This file records the state of the code and the rework it still needs, so that the interface is not
locked in before the editor has used it.

## Where it is

The public interface is `src/gris/root.zig`:

- Window and input: `Window`, `Size`, `Event`, `Frame`, `Reason`, `Preedit`, `Key`, `Mods`, `Action`, `MouseButton`, `Cursor`.
- Drawing: `Gpu`, `Canvas`, `RectStyle`, `Color`, `Point`, `Rect`.
- Fonts: `Fonts`, `Font`, `FontDesc`, `Metrics`.
- Custom window decorations: `chrome` (geometry only).

It is a thin layer (`event.zig`, `window.zig`, `gpu.zig`, `fonts.zig`, `chrome.zig`) over internals that came from an
earlier prototype and are **not yet reshaped**: `platform/` (X11, Wayland, Win32, headless), `render/gl`,
`render/font`, `render/paint`, `input/`, `geom/`. The interface was designed from the call site
(`src/desktop/main.zig`, `src/proposal.zig`), not from those internals, so the two do not match everywhere.

The loop is pull-based and low level: `while (window.nextFrame()) |frame| { ... }`. `nextFrame` sleeps until there is a
reason (input, expose, resize, `requestFrame`, `requestFrameAfter`, `wake`, a watched descriptor), returns the first frame
before any sleeping, and never draws, clears or resizes anything for the caller.

Runtime state: only the Wayland backend has been run (it opens, draws, idles at 0% CPU). X11 and Windows compile
(`-Dtarget=x86_64-windows` links) but have not been run on the new interface. There is no macOS backend.

## Known shims in the current code

- `Fonts` is CPU-only, but a `Gpu` loads its own copy of each font into its canvas on first draw, so faces are loaded
  twice. `Font.measure` ignores fallback fonts, so it can differ from what is drawn for glyphs the font lacks.
- A `Gpu` serves one window (the one it was created from); `begin` returns null for any other.
- `Window.capturePointer` does nothing yet.
- `Window.wake` is safe from another thread only while the `Window` value does not move.
- An event that cannot be stored (out of memory) is dropped silently.
- `Window.init` alone does not show a window on Wayland: a window is mapped only once it has a buffer, and nothing
  presents one until the first `begin`/`end`. `nextFrame` returns the first frame immediately for this reason, but a
  loop built directly on `poll`/`wait` must draw before waiting. A fix was tried (present a cleared frame at the end of
  `wayland.Window.create`, after the configure is acknowledged) and not kept.
- `setDragRegions` takes rectangles only. The platform layer understands the full hit vocabulary (caption, resize
  edges, minimize/maximize/close buttons), which is what makes snap layouts work on Windows 11.

## Rework to do

### Ownership and multi-window
- Split the GL surface into a device (context, shaders, buffers, glyph atlas) and per-window targets, so one `Gpu`
  serves many windows without resizing a shared target per draw.
- Key the glyph atlas by font, size and scale, so a window moving between screens of different scale keeps sharp text.
- Waiting on several windows at once (`gris.nextFrame(&.{ &a, &b })` returning which window the frame is for).

### Fonts
- Move the atlas out of the font code: a `Font` becomes a CPU object (face, metrics, advances); the `Gpu` rasterizes and
  uploads glyphs on demand when a canvas draws them. Removes the double load and makes `measure` match the drawing.
- Fallback fonts counted in `measure`.
- Text scope: glyphs are laid out one codepoint at a time with per-glyph fallback. No shaping, ligatures, combining
  marks or bidi. A deliberate limit for now; revisit when it matters for the editor.

### Custom window decorations
- Port the old `Titlebar` (hover, press, double-click maximize, reserved rectangles, drawing of the title and control
  icons, `drawBorder`) onto the new interface. It is in git history at `715bff4`, `src/gris/app/chrome.zig`
  (`Titlebar.step`, `Titlebar.draw`, `Titlebar.drawBorder`). `src/gris/chrome.zig` already has its geometry
  (`Style`, `layoutOf`, `partAt`, `titleX`) and `regions`, which builds the platform's region list.
- `Window` needs `setRegions` with hit kinds (replacing `setDragRegions`), `minimize`, `maximize`, `restore`,
  `isMaximized`, and the resize cursors from the hit under the pointer (`platform/event.zig: cursorForHit`).
- `Canvas` needs the window's rounded corners (`setWindowCorners` exists in the paint canvas, unexposed).

### Input
- Pointer capture during a drag (X11 grabs and Win32 `SetCapture` exist inside the backends).
- `Preedit.cursor` is a single offset; the platform reports a range.
- Drag and drop, file dialogs, monitors and fullscreen are not exposed.

### Errors and lifecycle
- `Canvas.end` and the swap cannot report failure; a lost GPU context has no path to the caller.
- Dropped events on OOM; `catch {}` and `catch return` sites in the platform code that hide failures (clipboard
  conversions, poll calls); uses of `std.heap.page_allocator` in the clipboard and headless paths.

### Platform layer
- Hidden global state: the Wayland connection, the Win32 window class registration and the shared GL context are
  process-wide. An explicit context object would remove them.
- `Window.create` returns a heap pointer and the backends re-point their callbacks afterwards (`claim()`): in-place
  initialization or a stable address by construction.
- Blocking waits do not take `std.Io`.
- The three backends are selected with `inline else` and agree by convention only; a compile-time interface check
  would catch a missing function on a platform that is not being built.
- Large files (`wayland.zig` about 2,300 lines, `win32.zig` 1,250, `x11.zig` 1,130).
- Doc comments in the platform code still describe the old design (regions, wake, "the app").

### Rendering
- No image or texture drawing, no icons. The vector path stack (`render/paint/raster.zig`, `path.zig`, about 730
  lines) is internal; keep and expose it or cut it, once the editor shows whether it needs `fillPath`/`strokePath`.
- `render/paint/canvas.zig` has methods nothing in gris calls (`fillCircle`, `fillPolygon`, `fillPath`, `strokePath`,
  `scale`, `setWindowCorners`, `unloadFont`, `glyphAt`, `snapX`, `snapY`).

### Cleanup
- `input/pointer.zig` keeps `Pointer`, `Input` and `Button` from the old app layer; only `KeyEvent` is used.
- Reorganize the files by concept (`window/`, `gpu/`, `fonts/`) once the interface settles, instead of the facade files
  sitting next to the old directories.

### macOS
- No backend. It needs a Metal renderer meeting the contract in `render/gpu.zig`, a Cocoa window (`platform/native.zig`
  already has the `cocoa` variant) and a CoreText rasterizer behind `render/font/rasterizer.zig`. The build refuses
  non-Linux, non-Windows targets with `gris: unsupported target`. A macOS CI runner is the way to build and test it
  without owning a Mac.

### Testing
- X11 and Windows have not been run on the new interface; Windows is checked by cross-compiling only.
- Headless windows, `Window.inject` and `Gpu.readPixels` exist and are used by the tests; there is no CI yet.
