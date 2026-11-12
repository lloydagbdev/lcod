/* FreeType shim — see ft_shim.h.
 *
 * Rendering: each glyph is rasterized at its exact pixel size (no SDF). Small
 * text takes FT_LOAD_TARGET_LCD + FT_RENDER_MODE_LCD — FreeType's subpixel
 * coverage, the class GDI/ClearType puts on screen and the goal of the port;
 * large text takes grayscale (NORMAL), replicated to three channels so the
 * atlas stays one uniform format. Bearings and advance follow the DirectWrite
 * shim's conventions (left/top from the pen, top positive downward; advances
 * linear in em), so the shared cache and quad placement do not change. */
#include "ft_shim.h"

#include <stdlib.h>
#include <string.h>

#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_LCD_FILTER_H

struct GlFt {
    FT_Library lib;
};

struct GlFtFace {
    FT_Face face;
};

static void set_err(const char** err, const char* msg) {
    if (err) *err = msg;
}

GlFt* ft_create(const char** err) {
    FT_Library lib;
    if (FT_Init_FreeType(&lib)) {
        set_err(err, "FT_Init_FreeType failed");
        return NULL;
    }
    /* A subpixel filter, or LCD rendering is unfiltered (harsh fringes). */
    FT_Library_SetLcdFilter(lib, FT_LCD_FILTER_DEFAULT);
    GlFt* f = (GlFt*)calloc(1, sizeof(GlFt));
    if (!f) {
        FT_Done_FreeType(lib);
        set_err(err, "out of memory");
        return NULL;
    }
    f->lib = lib;
    return f;
}

void ft_destroy(GlFt* f) {
    if (!f) return;
    FT_Done_FreeType(f->lib);
    free(f);
}

GlFtFace* ft_load_face(GlFt* f, const char* path, uint32_t index, const char** err) {
    FT_Face face;
    if (FT_New_Face(f->lib, path, (FT_Long)index, &face)) {
        set_err(err, "FT_New_Face failed");
        return NULL;
    }
    GlFtFace* gf = (GlFtFace*)calloc(1, sizeof(GlFtFace));
    if (!gf) {
        FT_Done_Face(face);
        set_err(err, "out of memory");
        return NULL;
    }
    gf->face = face;
    return gf;
}

void ft_release_face(GlFt* f, GlFtFace* face) {
    (void)f;
    if (!face) return;
    FT_Done_Face(face->face);
    free(face);
}

static float upm(FT_Face face) {
    return (float)(face->units_per_EM ? face->units_per_EM : 1000);
}

/* em_px as a 26.6 char size at 72 dpi (1pt = 1px), so fractional sizes work. */
static void set_size(FT_Face face, float em_px) {
    FT_Set_Char_Size(face, 0, (FT_F26Dot6)(em_px * 64.0f + 0.5f), 72, 72);
}

GlFontMetrics ft_metrics(GlFt* f, GlFtFace* face, float em_px) {
    (void)f;
    FT_Face ft = face->face;
    const float s = em_px / upm(ft);
    GlFontMetrics m;
    m.ascent = (float)ft->ascender * s;
    m.descent = -(float)ft->descender * s; /* FT descender is negative below baseline */
    m.line_height = (float)ft->height * s;
    m.line_gap = m.line_height - m.ascent - m.descent;
    return m;
}

uint16_t ft_glyph_index(GlFt* f, GlFtFace* face, uint32_t codepoint) {
    (void)f;
    return (uint16_t)FT_Get_Char_Index(face->face, codepoint);
}

float ft_glyph_advance(GlFt* f, GlFtFace* face, uint16_t glyph, float em_px) {
    (void)f;
    FT_Face ft = face->face;
    /* Linear (unhinted) advance in font units, scaled: the DirectWrite shim
     * uses the design advance too, so cell layout matches. */
    if (FT_Load_Glyph(ft, glyph, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING)) return 0.0f;
    return (float)ft->glyph->advance.x / upm(ft) * em_px;
}

int ft_rasterize(GlFt* f, GlFtFace* face, uint16_t glyph, float em_px,
                    int lcd_mode, GlGlyphBitmap* out, const char** err) {
    (void)f;
    memset(out, 0, sizeof(*out));

    FT_Face ft = face->face;
    set_size(ft, em_px);

    const int small = (em_px <= 40.0f) || lcd_mode != 0;
    const FT_Int32 flags = FT_LOAD_DEFAULT | (small ? FT_LOAD_TARGET_LCD : FT_LOAD_TARGET_NORMAL);
    if (FT_Load_Glyph(ft, glyph, flags)) {
        set_err(err, "FT_Load_Glyph failed");
        return 0;
    }
    if (FT_Render_Glyph(ft->glyph, small ? FT_RENDER_MODE_LCD : FT_RENDER_MODE_NORMAL)) {
        set_err(err, "FT_Render_Glyph failed");
        return 0;
    }

    /* Read everything out of the glyph slot BEFORE querying the advance:
     * ft_glyph_advance loads the glyph again (unscaled), which resets the
     * slot and clears the bitmap we just rendered. */
    FT_Bitmap* bm = &ft->glyph->bitmap;
    const int is_lcd = (bm->pixel_mode == FT_PIXEL_MODE_LCD);
    /* For LCD, FreeType reports width in subpixels and a padded pitch; the pixel
     * width is width/3. Grayscale reports width in pixels. */
    const uint32_t w = is_lcd ? (uint32_t)(bm->width / 3) : (uint32_t)bm->width;
    const uint32_t h = (uint32_t)bm->rows;
    const int32_t left = ft->glyph->bitmap_left;
    const int32_t top = -ft->glyph->bitmap_top; /* FT is positive-up; the seam is y-down */
    const uint8_t* buffer = bm->buffer;
    const int pitch = bm->pitch; /* bytes per row, may be negative */

    out->advance = 0.0f;
    if (w == 0 || h == 0) { /* a space: success, no pixels */
        out->advance = ft_glyph_advance(f, face, glyph, em_px);
        return 1;
    }

    uint8_t* cov = (uint8_t*)malloc((size_t)w * (size_t)h * 3u);
    if (!cov) {
        set_err(err, "out of memory");
        return 0;
    }
    for (uint32_t y = 0; y < h; ++y) {
        const uint8_t* row = buffer + (ptrdiff_t)y * (ptrdiff_t)pitch;
        uint8_t* dst = cov + (size_t)y * (size_t)w * 3u;
        if (is_lcd) {
            memcpy(dst, row, (size_t)w * 3u);
        } else {
            for (uint32_t x = 0; x < w; ++x) {
                const uint8_t v = row[x];
                dst[x * 3 + 0] = v;
                dst[x * 3 + 1] = v;
                dst[x * 3 + 2] = v;
            }
        }
    }

    out->width = w;
    out->height = h;
    out->left = left;
    out->top = top;
    out->pixels = cov;
    out->advance = ft_glyph_advance(f, face, glyph, em_px);
    return 1;
}

void ft_free_bitmap(GlGlyphBitmap* b) {
    if (!b) return;
    free(b->pixels);
    b->pixels = NULL;
}
