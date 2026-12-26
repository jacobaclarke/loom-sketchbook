/* SPDX-License-Identifier: MPL-2.0
 * Sketchbook: acid previews are silent (see bass303.h). */
#include "bass303.h"
#include <string.h>

void bass303_init(bass303_t *b) { memset(b, 0, sizeof *b); b->idle = 1; }
void bass303_note_on(bass303_t *b, int note, int accent, int slide) { (void)note; (void)accent; (void)slide; b->gate = 1; }
void bass303_note_off(bass303_t *b) { b->gate = 0; }
void bass303_all_off(bass303_t *b) { b->gate = 0; b->idle = 1; }
void bass303_render(bass303_t *b, float *out, int n)
{
    memset(out, 0, (size_t)(n > 0 ? n : 0) * sizeof *out);
    b->idle = 1;
}
void bass303_set_lite(bass303_t *b, int on) { (void)b; (void)on; }
void bass303_pitch(bass303_t *b, float mul) { (void)b; (void)mul; }
int bass303_max(int i) { return i == BASS303_DRVTYPE ? BASS303_DRV_RAT : 127; }
void bass303_set(bass303_t *b, int i, int value) { if (i >= 0 && i < BASS303_NPARAMS) b->param[i] = value; }
int bass303_get(const bass303_t *b, int i) { return i >= 0 && i < BASS303_NPARAMS ? b->param[i] : 0; }
/* The Filter page's readout: a plain exponential sweep, 314 Hz .. 2.4 kHz. */
float bass303_cutoff_hz(int v)
{
    float x = (float)(v < 0 ? 0 : v > 127 ? 127 : v) / 127.0f, hz = 314.0f;
    for (int i = 0; i < 64; i++) hz *= 1.0f + x * 0.0317f;
    return hz;
}
