/* SPDX-License-Identifier: MPL-2.0
 * Sketchbook: a silent stand-in for LOOM-8's 909 models (dsp/d909.c, GPL-3.0-only),
 * which these builds leave out. Only the interface drumline.c and Audition.c call is declared here. */
#ifndef D909_H
#define D909_H
#include <stdint.h>

#define LOOM_909_ABSENT 1
#define D9_F_SHORT 1
#define D9_F_LONG 2
enum { D9_KICK, D9_SNARE, D9_TOM, D9_RIM, D9_CLAP, D9_CH, D9_OH, D9_RIDE, D9_CRASH, ND9 };

typedef struct { int which; } d909_t;

extern const uint8_t *(*d909_res_get)(uint32_t *len);
extern const uint8_t *(*d909_card_get)(int s, uint32_t *len);
int d909_res_ok(void);
void d909_start(d909_t *v, int which, const float *k, float semi, float lscale, int flags, uint32_t seed);
int d909_render(d909_t *v, float *out, int n);
#endif
