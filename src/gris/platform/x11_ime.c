/* X11 input-method shim.
 *
 * XCreateIC is variadic, and calling it from Zig with the attribute/value pairs
 * gave an unusable context (typing produced garbage). The varargs live here in
 * C instead, behind opaque pointers, and Zig sees plain fixed-argument calls.
 * Best-effort: with no input-method server XOpenIM returns NULL and the caller
 * falls back to XLookupString. */
#include <X11/Xlib.h>
#include <X11/Xutil.h>

#include <stdlib.h>

typedef struct {
    XIM im;
    XIC ic;
} GlIm;

GlIm* gl_im_create(Display* dpy, unsigned long win) {
    XIM im = XOpenIM(dpy, NULL, NULL, NULL);
    if (!im) return NULL;
    XIC ic = XCreateIC(im,
                       XNInputStyle,   XIMPreeditNothing | XIMStatusNothing,
                       XNClientWindow, (Window)win,
                       XNFocusWindow,  (Window)win,
                       (void*)NULL);
    if (!ic) {
        XCloseIM(im);
        return NULL;
    }
    XSetICFocus(ic);
    GlIm* g = (GlIm*)malloc(sizeof(GlIm));
    if (!g) {
        XDestroyIC(ic);
        XCloseIM(im);
        return NULL;
    }
    g->im = im;
    g->ic = ic;
    return g;
}

void gl_im_destroy(GlIm* g) {
    if (!g) return;
    XDestroyIC(g->ic);
    XCloseIM(g->im);
    free(g);
}

void gl_im_focus(GlIm* g, int on) {
    if (!g) return;
    if (on) XSetICFocus(g->ic);
    else XUnsetICFocus(g->ic);
}

/* 1 when the input method consumed the event (caller must not handle it). */
int gl_im_filter(GlIm* g, XEvent* ev) {
    if (!g) return 0;
    return XFilterEvent(ev, None) ? 1 : 0;
}

/* Committed UTF-8 text for a key event. Returns bytes written, or -1 on buffer
 * overflow (retry with a larger buffer). */
int gl_im_lookup(GlIm* g, XKeyEvent* ev, char* out, int outlen) {
    if (!g) return 0;
    KeySym ks;
    Status st;
    int n = Xutf8LookupString(g->ic, ev, out, outlen, &ks, &st);
    if (st == XBufferOverflow) return -1;
    return n;
}
