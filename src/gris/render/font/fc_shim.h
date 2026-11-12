/* Font discovery through fontconfig (Linux). Both calls write a NUL-terminated
 * file path into `out` and the collection index into `*index`; they return 1 on
 * success, 0 when nothing fits (or fontconfig is unusable). */
#ifndef FUGON_FC_SHIM_H
#define FUGON_FC_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The best installed match for a family name ("monospace" and "sans" resolve
 * through the user's fontconfig aliases). */
int fc_family(const char* family, int bold, int italic, char* out, size_t cap, uint32_t* index);

/* A font other than the primary that has `cp`, following the default sans
 * fallback order. Colour (bitmap) fonts are skipped. */
int fc_fallback(uint32_t cp, char* out, size_t cap, uint32_t* index);

#ifdef __cplusplus
}
#endif
#endif
