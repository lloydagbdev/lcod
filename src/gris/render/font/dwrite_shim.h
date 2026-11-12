/* DirectWrite shim — COM in C.
 *
 * Zig's translate-c cannot import the COM vtables of the Windows SDK cleanly,
 * so the DirectWrite calls live here, in plain C, behind one opaque handle and
 * a handful of functions. Zig drives opaque pointers and never sees a vtable.
 *
 * What it does: one factory, faces from files (never the system collection),
 * codepoint -> glyph index, per-glyph metrics, and per-glyph rasterization to
 * an RGB8 coverage bitmap (ClearType 3x1 for small text, replicated grayscale
 * for large). */
#ifndef FUGON_DWRITE_SHIM_H
#define FUGON_DWRITE_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct GlDwrite GlDwrite;
typedef struct GlFace GlFace;

typedef struct {
    uint32_t width;
    uint32_t height;
    int32_t  left;    /* x offset from the pen (baseline origin) */
    int32_t  top;     /* y offset from the pen (baseline origin) */
    float    advance; /* horizontal advance in px */
    uint8_t* pixels;  /* width*height RGB8 coverage (grayscale is replicated); NULL when empty */
} GlGlyphBitmap;

typedef struct {
    float ascent;      /* above the baseline, px, positive */
    float descent;     /* below the baseline, px, positive */
    float line_gap;    /* extra leading, px */
    float line_height; /* ascent + descent + line_gap */
} GlFontMetrics;

/* Creates the factory. Returns NULL and sets *err on failure. */
GlDwrite* dw_create(const char** err);
void      dw_destroy(GlDwrite* d);

/* Loads a face from a font file (never the system collection). */
GlFace* dw_load_face(GlDwrite* d, const wchar_t* path, uint32_t index, const char** err);
void    dw_release_face(GlDwrite* d, GlFace* face);

/* The system font matching a family name, or the first one that has a codepoint: the file path (UTF-16, into
 * `out`) and the face index inside it. Return 0 when there is none. */
int dw_find_family(GlDwrite* d, const wchar_t* family, int bold, int italic, wchar_t* out, size_t cap,
                   uint32_t* index);
int dw_find_fallback(GlDwrite* d, uint32_t codepoint, wchar_t* out, size_t cap, uint32_t* index);

GlFontMetrics dw_metrics(GlDwrite* d, GlFace* face, float em_px);

uint16_t dw_glyph_index(GlDwrite* d, GlFace* face, uint32_t codepoint);
float    dw_glyph_advance(GlDwrite* d, GlFace* face, uint16_t glyph, float em_px);

/* Rasterizes one glyph at em_px. gdi_mode != 0 selects GDI-classic rendering
 * (grid-fitted, crisper) over natural. Returns 0 on failure, 1 on success; an
 * empty bitmap (a space) is still success. */
int  dw_rasterize(GlDwrite* d, GlFace* face, uint16_t glyph, float em_px,
                         int gdi_mode, GlGlyphBitmap* out, const char** err);
void dw_free_bitmap(GlGlyphBitmap* b);

#ifdef __cplusplus
}
#endif
#endif
