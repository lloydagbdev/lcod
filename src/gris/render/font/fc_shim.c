/* Font discovery on Linux through fontconfig: a family name to a file, and a
 * codepoint to a file that has it. Files only (path + collection index), so
 * FreeType loads the result like any other font. Nothing here is required to
 * render: a failed lookup returns 0 and the caller draws what it has. */
#include "fc_shim.h"

#include <fontconfig/fontconfig.h>
#include <string.h>

static int g_init = 0;
static FcFontSet* g_sorted = NULL; /* the default sans fallback order, built once */

static int ensure_init(void) {
    if (!g_init) {
        if (!FcInit()) return 0;
        g_init = 1;
    }
    return 1;
}

static int emit(FcPattern* font, char* out, size_t cap, uint32_t* index) {
    FcChar8* file = NULL;
    int idx = 0;
    if (FcPatternGetString(font, FC_FILE, 0, &file) != FcResultMatch) return 0;
    if (strlen((const char*)file) >= cap) return 0;
    FcPatternGetInteger(font, FC_INDEX, 0, &idx);
    strcpy(out, (const char*)file);
    *index = (uint32_t)(idx & 0xffff); /* the high bits select a variable-font instance */
    return 1;
}

static int is_color(FcPattern* font) {
    FcBool c = FcFalse;
    return FcPatternGetBool(font, FC_COLOR, 0, &c) == FcResultMatch && c;
}

int fc_family(const char* family, int bold, int italic, char* out, size_t cap, uint32_t* index) {
    if (!ensure_init() || !family) return 0;
    FcPattern* pat = FcPatternCreate();
    if (!pat) return 0;
    FcPatternAddString(pat, FC_FAMILY, (const FcChar8*)family);
    FcPatternAddInteger(pat, FC_WEIGHT, bold ? FC_WEIGHT_BOLD : FC_WEIGHT_REGULAR);
    FcPatternAddInteger(pat, FC_SLANT, italic ? FC_SLANT_ITALIC : FC_SLANT_ROMAN);
    FcPatternAddBool(pat, FC_SCALABLE, FcTrue);
    FcConfigSubstitute(NULL, pat, FcMatchPattern);
    FcDefaultSubstitute(pat);
    FcResult res;
    FcPattern* font = FcFontMatch(NULL, pat, &res);
    int ok = font ? emit(font, out, cap, index) : 0;
    if (font) FcPatternDestroy(font);
    FcPatternDestroy(pat);
    return ok;
}

int fc_fallback(uint32_t cp, char* out, size_t cap, uint32_t* index) {
    if (!ensure_init()) return 0;
    if (!g_sorted) {
        FcPattern* pat = FcPatternCreate();
        if (!pat) return 0;
        FcPatternAddString(pat, FC_FAMILY, (const FcChar8*)"sans-serif");
        FcPatternAddBool(pat, FC_SCALABLE, FcTrue);
        FcConfigSubstitute(NULL, pat, FcMatchPattern);
        FcDefaultSubstitute(pat);
        FcResult res;
        g_sorted = FcFontSort(NULL, pat, FcFalse, NULL, &res);
        FcPatternDestroy(pat);
        if (!g_sorted) return 0;
    }
    for (int i = 0; i < g_sorted->nfont; i++) {
        FcPattern* font = g_sorted->fonts[i];
        FcCharSet* cs = NULL;
        if (FcPatternGetCharSet(font, FC_CHARSET, 0, &cs) != FcResultMatch) continue;
        if (!FcCharSetHasChar(cs, cp)) continue;
        if (is_color(font)) continue; /* bitmap emoji: FreeType path draws gray text only */
        return emit(font, out, cap, index);
    }
    return 0;
}
