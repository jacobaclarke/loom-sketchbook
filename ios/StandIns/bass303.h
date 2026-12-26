/* SPDX-License-Identifier: MPL-2.0
 * Sketchbook: a silent stand-in for LOOM-8's acid engine (dsp/bass303.c, GPL-3.0-only),
 * which these builds leave out. Only the interface synth.c calls is declared here; no code of the engine. */
#ifndef BASS303_H
#define BASS303_H
#include <stdint.h>

#define LOOM_ACID_ABSENT 1

enum {
    BASS303_CUTOFF, BASS303_RESO, BASS303_ENVMOD, BASS303_DECAY,
    BASS303_ACCENT, BASS303_WAVE, BASS303_TUNE, BASS303_VOLUME,
    BASS303_DRIVE, BASS303_DRVTYPE, BASS303_SLIDE, BASS303_ACCDEC,
    BASS303_SOFTATK, BASS303_AMPDEC, BASS303_FBHPF, BASS303_SHAPER,
    BASS303_NPARAMS
};
enum { BASS303_DRV_OFF, BASS303_DRV_SOFT, BASS303_DRV_RAT };

typedef struct bass303 {
    int idle, gate;
    int param[BASS303_NPARAMS];
} bass303_t;

void bass303_init(bass303_t *b);
void bass303_note_on(bass303_t *b, int note, int accent, int slide);
void bass303_note_off(bass303_t *b);
void bass303_all_off(bass303_t *b);
void bass303_render(bass303_t *b, float *out, int n);
void bass303_set_lite(bass303_t *b, int on);
void bass303_pitch(bass303_t *b, float mul);
int bass303_max(int i);
void bass303_set(bass303_t *b, int i, int value);
int bass303_get(const bass303_t *b, int i);
float bass303_cutoff_hz(int v);
#endif
