/* gris DirectWrite shim — COM, now C++.
 *
 * C++ (not C) because grayscale antialiasing comes from IDWriteFactory3's
 * CreateGlyphRunAnalysis, which *overloads* the base method name — not
 * expressible through a C vtable, and __uuidof gives the IIDs without linking
 * guid symbols (Zig's MinGW libs don't export them). The Zig side still sees
 * plain `extern "C"` functions and opaque handles.
 *
 * Rendering: each glyph is rasterized to an 8-bit-per-channel coverage bitmap
 * at its exact pixel size (no SDF). Small text gets grid-fitted **ClearType**
 * coverage — three subpixel channels per pixel, the same thing GDI (and hence
 * Sublime on Windows) puts on screen; large text gets smooth grayscale,
 * replicated to three channels so the atlas is one uniform RGBA format. The
 * text pass then blends per channel (see the backend shaders). */
#include "dwrite_shim.h"

#ifdef _WIN32
#include <windows.h>
#include <dwrite_3.h>
#include <cstdlib>
#include <cstring>

struct GlDwrite {
    IDWriteFactory* factory;
    IDWriteFactory3* factory3; // for grayscale antialiasing; may be null
};

struct GlFace {
    IDWriteFontFace* face;
    float design_per_em;
};

static void set_err(const char** err, const char* msg) {
    if (err) *err = msg;
}

extern "C" GlDwrite* dw_create(const char** err) {
    IDWriteFactory* f = nullptr;
    HRESULT hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
                                     reinterpret_cast<IUnknown**>(&f));
    if (FAILED(hr) || !f) {
        set_err(err, "DWriteCreateFactory failed");
        return nullptr;
    }
    GlDwrite* d = static_cast<GlDwrite*>(calloc(1, sizeof(GlDwrite)));
    if (!d) {
        f->Release();
        set_err(err, "out of memory");
        return nullptr;
    }
    d->factory = f;
    // Best-effort: grayscale antialiasing needs this. Old systems just do not.
    f->QueryInterface(__uuidof(IDWriteFactory3), reinterpret_cast<void**>(&d->factory3));
    return d;
}

extern "C" void dw_destroy(GlDwrite* d) {
    if (!d) return;
    if (d->factory3) d->factory3->Release();
    if (d->factory) d->factory->Release();
    free(d);
}

extern "C" GlFace* dw_load_face(GlDwrite* d, const wchar_t* path, uint32_t index, const char** err) {
    IDWriteFontFile* file = nullptr;
    HRESULT hr = d->factory->CreateFontFileReference(path, nullptr, &file);
    if (FAILED(hr) || !file) {
        set_err(err, "CreateFontFileReference failed");
        return nullptr;
    }

    IDWriteFontFace* face = nullptr;
    hr = d->factory->CreateFontFace(DWRITE_FONT_FACE_TYPE_TRUETYPE, 1, &file, index,
                                    DWRITE_FONT_SIMULATIONS_NONE, &face);
    file->Release();
    if (FAILED(hr) || !face) {
        set_err(err, "CreateFontFace failed");
        return nullptr;
    }

    DWRITE_FONT_METRICS fm;
    face->GetMetrics(&fm);

    GlFace* gf = static_cast<GlFace*>(calloc(1, sizeof(GlFace)));
    if (!gf) {
        face->Release();
        set_err(err, "out of memory");
        return nullptr;
    }
    gf->face = face;
    gf->design_per_em = static_cast<float>(fm.designUnitsPerEm);
    return gf;
}

/* The file path and collection index of a system font, as UTF-16 into `out`. 0 when it has no local file. */
static int font_path(IDWriteFont* font, wchar_t* out, size_t cap, uint32_t* index) {
    IDWriteFontFace* face = nullptr;
    if (FAILED(font->CreateFontFace(&face)) || !face) return 0;
    int ok = 0;
    UINT32 n = 0;
    face->GetFiles(&n, nullptr);
    if (n >= 1) {
        IDWriteFontFile* file = nullptr;
        n = 1;
        if (SUCCEEDED(face->GetFiles(&n, &file)) && file) {
            const void* key = nullptr;
            UINT32 key_size = 0;
            IDWriteFontFileLoader* loader = nullptr;
            IDWriteLocalFontFileLoader* local = nullptr;
            if (SUCCEEDED(file->GetReferenceKey(&key, &key_size)) &&
                SUCCEEDED(file->GetLoader(&loader)) &&
                SUCCEEDED(loader->QueryInterface(__uuidof(IDWriteLocalFontFileLoader),
                                                 reinterpret_cast<void**>(&local)))) {
                if (SUCCEEDED(local->GetFilePathFromKey(key, key_size, out, static_cast<UINT32>(cap)))) {
                    *index = face->GetIndex();
                    ok = 1;
                }
                local->Release();
            }
            if (loader) loader->Release();
            file->Release();
        }
    }
    face->Release();
    return ok;
}

extern "C" int dw_find_family(GlDwrite* d, const wchar_t* family, int bold, int italic,
                              wchar_t* out, size_t cap, uint32_t* index) {
    IDWriteFontCollection* coll = nullptr;
    if (FAILED(d->factory->GetSystemFontCollection(&coll, FALSE)) || !coll) return 0;
    int ok = 0;
    UINT32 fi = 0;
    BOOL exists = FALSE;
    IDWriteFontFamily* fam = nullptr;
    IDWriteFont* font = nullptr;
    if (SUCCEEDED(coll->FindFamilyName(family, &fi, &exists)) && exists &&
        SUCCEEDED(coll->GetFontFamily(fi, &fam)) && fam &&
        SUCCEEDED(fam->GetFirstMatchingFont(
            bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
            italic ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL, &font)) &&
        font) {
        ok = font_path(font, out, cap, index);
        font->Release();
    }
    if (fam) fam->Release();
    coll->Release();
    return ok;
}

/* The first system family with a regular face that has `codepoint`. */
extern "C" int dw_find_fallback(GlDwrite* d, uint32_t codepoint, wchar_t* out, size_t cap, uint32_t* index) {
    IDWriteFontCollection* coll = nullptr;
    if (FAILED(d->factory->GetSystemFontCollection(&coll, FALSE)) || !coll) return 0;
    int ok = 0;
    const UINT32 count = coll->GetFontFamilyCount();
    for (UINT32 i = 0; i < count && !ok; ++i) {
        IDWriteFontFamily* fam = nullptr;
        IDWriteFont* font = nullptr;
        if (SUCCEEDED(coll->GetFontFamily(i, &fam)) && fam &&
            SUCCEEDED(fam->GetFirstMatchingFont(DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                                                DWRITE_FONT_STYLE_NORMAL, &font)) &&
            font) {
            BOOL has = FALSE;
            if (SUCCEEDED(font->HasCharacter(codepoint, &has)) && has) ok = font_path(font, out, cap, index);
            font->Release();
        }
        if (fam) fam->Release();
    }
    coll->Release();
    return ok;
}

extern "C" void dw_release_face(GlDwrite* d, GlFace* face) {
    (void)d;
    if (!face) return;
    if (face->face) face->face->Release();
    free(face);
}

extern "C" GlFontMetrics dw_metrics(GlDwrite* d, GlFace* face, float em_px) {
    (void)d;
    DWRITE_FONT_METRICS fm;
    face->face->GetMetrics(&fm);
    const float s = em_px / face->design_per_em;
    GlFontMetrics m;
    m.ascent = static_cast<float>(fm.ascent) * s;
    m.descent = static_cast<float>(fm.descent) * s;
    m.line_gap = static_cast<float>(fm.lineGap) * s;
    m.line_height = m.ascent + m.descent + m.line_gap;
    return m;
}

extern "C" uint16_t dw_glyph_index(GlDwrite* d, GlFace* face, uint32_t codepoint) {
    (void)d;
    UINT32 cp = codepoint;
    UINT16 g = 0;
    face->face->GetGlyphIndices(&cp, 1, &g);
    return g;
}

extern "C" float dw_glyph_advance(GlDwrite* d, GlFace* face, uint16_t glyph, float em_px) {
    (void)d;
    DWRITE_GLYPH_METRICS m;
    UINT16 g = glyph;
    face->face->GetDesignGlyphMetrics(&g, 1, &m, FALSE);
    return static_cast<float>(m.advanceWidth) * em_px / face->design_per_em;
}

extern "C" int dw_rasterize(GlDwrite* d, GlFace* face, uint16_t glyph, float em_px,
                                   int gdi_mode, GlGlyphBitmap* out, const char** err) {
    memset(out, 0, sizeof(*out));

    FLOAT advance = 0.0f;
    DWRITE_GLYPH_RUN run;
    memset(&run, 0, sizeof(run));
    run.fontFace = face->face;
    run.fontEmSize = em_px;
    run.glyphCount = 1;
    run.glyphIndices = &glyph;
    run.glyphAdvances = &advance;
    run.glyphOffsets = nullptr;
    run.isSideways = FALSE;
    run.bidiLevel = 0;

    DWRITE_MATRIX xform = { 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f };
    IDWriteGlyphRunAnalysis* a = nullptr;
    bool cleartype = false;

    if (d->factory3) {
        // Grid-fit + ClearType coverage for the text sizes (what GDI, and
        // Sublime, render); smooth grayscale only for large sizes, where
        // subpixel fringes would show and curves matter more than stems.
        const bool small = em_px <= 40.0f || gdi_mode != 0;
        cleartype = small;
        const DWRITE_RENDERING_MODE1 rm = small ? DWRITE_RENDERING_MODE1_GDI_CLASSIC
                                                : DWRITE_RENDERING_MODE1_NATURAL_SYMMETRIC;
        const DWRITE_GRID_FIT_MODE gf = small ? DWRITE_GRID_FIT_MODE_ENABLED
                                              : DWRITE_GRID_FIT_MODE_DISABLED;
        HRESULT hr = d->factory3->CreateGlyphRunAnalysis(
            &run, &xform, rm, DWRITE_MEASURING_MODE_NATURAL, gf,
            small ? DWRITE_TEXT_ANTIALIAS_MODE_CLEARTYPE : DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE,
            0.0f, 0.0f, &a);
        if (FAILED(hr) || !a) {
            set_err(err, "CreateGlyphRunAnalysis (factory3) failed");
            return 0;
        }
    } else {
        const bool small = em_px <= 40.0f || gdi_mode != 0;
        cleartype = small;
        HRESULT hr = d->factory->CreateGlyphRunAnalysis(
            &run, 1.0f, &xform,
            small ? DWRITE_RENDERING_MODE_GDI_CLASSIC : DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
            DWRITE_MEASURING_MODE_NATURAL, 0.0f, 0.0f, &a);
        if (FAILED(hr) || !a) {
            set_err(err, "CreateGlyphRunAnalysis failed");
            return 0;
        }
    }

    // Small: 3 bytes per pixel (subpixel coverage). Large: 1 byte, replicated.
    const DWRITE_TEXTURE_TYPE texType = cleartype ? DWRITE_TEXTURE_CLEARTYPE_3x1
                                                  : DWRITE_TEXTURE_ALIASED_1x1;
    const int bpp = cleartype ? 3 : 1;

    RECT b;
    memset(&b, 0, sizeof(b));
    HRESULT hr = a->GetAlphaTextureBounds(texType, &b);
    if (FAILED(hr) || b.right <= b.left || b.bottom <= b.top) {
        a->Release();
        out->advance = dw_glyph_advance(d, face, glyph, em_px);
        return 1; // empty (space, control): success with no pixels
    }

    const int w = b.right - b.left;
    const int h = b.bottom - b.top;
    const size_t n = static_cast<size_t>(w) * static_cast<size_t>(h);
    uint8_t* buf = static_cast<uint8_t*>(malloc(n * static_cast<size_t>(bpp)));
    if (!buf) {
        a->Release();
        set_err(err, "out of memory");
        return 0;
    }
    hr = a->CreateAlphaTexture(texType, &b, buf, static_cast<UINT32>(n * static_cast<size_t>(bpp)));
    a->Release();
    if (FAILED(hr)) {
        free(buf);
        set_err(err, "CreateAlphaTexture failed");
        return 0;
    }

    // The atlas is uniformly 3-channel: the ClearType texture already is; the
    // grayscale one is replicated. The texture rows are in R,G,B order for an
    // RGB-ordered LCD (verified against GDI's on-screen fringe direction).
    uint8_t* cov = static_cast<uint8_t*>(malloc(n * 3));
    if (!cov) {
        free(buf);
        set_err(err, "out of memory");
        return 0;
    }
    if (bpp == 3) {
        memcpy(cov, buf, n * 3);
    } else {
        for (size_t i = 0; i < n; ++i) {
            const uint8_t v = buf[i];
            cov[i * 3 + 0] = v;
            cov[i * 3 + 1] = v;
            cov[i * 3 + 2] = v;
        }
    }
    free(buf);

    out->width = static_cast<uint32_t>(w);
    out->height = static_cast<uint32_t>(h);
    out->left = b.left;
    out->top = b.top;
    out->advance = dw_glyph_advance(d, face, glyph, em_px);
    out->pixels = cov;
    return 1;
}

extern "C" void dw_free_bitmap(GlGlyphBitmap* b) {
    if (!b) return;
    free(b->pixels);
    b->pixels = nullptr;
}

#else

extern "C" GlDwrite* dw_create(const char** e) { if (e) *e = "DirectWrite is Windows-only"; return nullptr; }
extern "C" void dw_destroy(GlDwrite*) {}
extern "C" GlFace* dw_load_face(GlDwrite*, const wchar_t*, uint32_t, const char**) { return nullptr; }
extern "C" int dw_find_family(GlDwrite*, const wchar_t*, int, int, wchar_t*, size_t, uint32_t*) { return 0; }
extern "C" int dw_find_fallback(GlDwrite*, uint32_t, wchar_t*, size_t, uint32_t*) { return 0; }
extern "C" void dw_release_face(GlDwrite*, GlFace*) {}
extern "C" GlFontMetrics dw_metrics(GlDwrite*, GlFace*, float) { return GlFontMetrics{}; }
extern "C" uint16_t dw_glyph_index(GlDwrite*, GlFace*, uint32_t) { return 0; }
extern "C" float dw_glyph_advance(GlDwrite*, GlFace*, uint16_t, float) { return 0; }
extern "C" int dw_rasterize(GlDwrite*, GlFace*, uint16_t, float, int, GlGlyphBitmap*,
                            const char**) { return 0; }
extern "C" void dw_free_bitmap(GlGlyphBitmap*) {}

#endif
