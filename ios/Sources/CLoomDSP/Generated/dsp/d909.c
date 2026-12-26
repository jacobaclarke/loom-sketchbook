/* SPDX-License-Identifier: MPL-2.0
 * Sketchbook: 909 hits are silent (see d909.h). */
#include "d909.h"
#include <string.h>

const uint8_t *(*d909_res_get)(uint32_t *len);
const uint8_t *(*d909_card_get)(int s, uint32_t *len);
int d909_res_ok(void) { return 0; }
void d909_start(d909_t *v, int which, const float *k, float semi, float lscale, int flags, uint32_t seed)
{
    (void)k; (void)semi; (void)lscale; (void)flags; (void)seed;
    v->which = which;
}
int d909_render(d909_t *v, float *out, int n)
{
    (void)v;
    memset(out, 0, (size_t)(n > 0 ? n : 0) * sizeof *out);
    return 0;
}
