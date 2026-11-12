/* The wayland backend's C surface: the protocol headers and EGL, without X11. */
#define EGL_NO_X11 1
#define WL_EGL_PLATFORM 1
#include "wayland-client.h"
#include "wayland-egl.h"
#include "wayland-cursor.h"
#include "xdg-shell-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"
#include "fractional-scale-v1-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "text-input-unstable-v3-client-protocol.h"
#include "primary-selection-unstable-v1-client-protocol.h"
#include "EGL/egl.h"
#include "EGL/eglext.h"
#include "xkbcommon/xkbcommon.h"
#include "xkbcommon/xkbcommon-compose.h"
#include "sys/mman.h"
#include "unistd.h"
