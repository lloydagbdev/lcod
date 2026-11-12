/* FreeType shim — the Linux glyph rasterizer, the twin of
 * dwrite_shim.h. One library, faces from files (never a font server),
 * codepoint -> glyph index, per-glyph metrics, and per-glyph rasterization to
 * an RGB8 coverage bitmap: LCD subpixel (three channels) for small text,
 * grayscale replicated to three channels for large, so the atlas is one
 * uniform RGBA format and the text pass blends per channel on both platforms. */
#ifndef FUGON_FT_SHIM_H
#define FUGON_FT_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct GlFt GlFt;
typedef struct GlFtFace GlFtFace;

typedef struct {
    uint32_t width;
    uint32_t height;
    int32_t  left;    /* x offset from the pen (baseline origin) */
    int32_t  top;     /* y offset from the pen (baseline origin), y down */
    float    advance; /* horizontal advance in px */
    uint8_t* pixels;  /* width*height RGB8 coverage (grayscale is replicated); NULL when empty */
} GlGlyphBitmap;

typedef struct {
    float ascent;      /* above the baseline, px, positive */
    float descent;     /* below the baseline, px, positive */
    float line_gap;    /* extra leading, px */
    float line_height; /* ascent + descent + line_gap */
} GlFontMetrics;

/* Creates the library. Returns NULL and sets *err on failure. */
GlFt* ft_create(const char** err);
void  ft_destroy(GlFt* f);

/* Loads a face from a font file (path is UTF-8). */
GlFtFace* ft_load_face(GlFt* f, const char* path, uint32_t index, const char** err);
void      ft_release_face(GlFt* f, GlFtFace* face);

GlFontMetrics ft_metrics(GlFt* f, GlFtFace* face, float em_px);

uint16_t ft_glyph_index(GlFt* f, GlFtFace* face, uint32_t codepoint);
float    ft_glyph_advance(GlFt* f, GlFtFace* face, uint16_t glyph, float em_px);

/* Rasterizes one glyph at em_px. lcd_mode != 0 forces the subpixel path; small
 * sizes take it anyway. Returns 0 on failure, 1 on success; an empty bitmap (a
 * space) is still success. */
int  ft_rasterize(GlFt* f, GlFtFace* face, uint16_t glyph, float em_px,
                     int lcd_mode, GlGlyphBitmap* out, const char** err);
void ft_free_bitmap(GlGlyphBitmap* b);

#ifdef __cplusplus
}
#endif
#endif
