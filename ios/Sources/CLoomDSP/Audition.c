/* Offline adapter for the LOOM-8 host DSP. Generated/NOTICE has upstream
 * attribution and licenses; refresh Generated/ with generate-audition-dsp.py. */
#include "CLoomDSP.h"
#include "Generated/dsp/synth.h"
#include "Generated/dsp/fx.h"
#include "Generated/dsp/drumline.h"
#include "Generated/dsp/bass303.h"
#include "Generated/dsp/d909.h"
#include "Generated/dsp/cymbals.h"
#include "Generated/seq/favorite.h"
#include "Generated/seq/seq.h"
#include <math.h>
#include <pthread.h>
#include <string.h>

_Static_assert(NTP_SOUND == 39 && PS_N == 80, "Update the format-21 preset adapter");
_Static_assert(LOOM_AUDITION_FRAMES == (int)SY_SR, "Expected 44.1 kHz");

// Several pools, parameter tables and sample caches are global in the DSP.
// Keep even preflights under the lock, and large aligned arenas off the stack.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static _Alignas(16) uint8_t voices[SYNTH_BYTES];
static _Alignas(16) uint8_t sends[2][FXSLOT_BYTES];
static uint8_t tracks[NALLTRK][NTP];
static patterns_t patterns;
static seq_t sequence;
static _Alignas(16) uint8_t kit_memory[DRUMLINE_BYTES];
static drumline_t *const drums = (drumline_t *)kit_memory;
static int missing_sample, missing_engine;

int loom_has_gpl_engines(void)
{
#if defined(LOOM_ACID_ABSENT) || defined(LOOM_909_ABSENT)
    return 0;
#else
    return 1;
#endif
}

// Firmware hooks protect edits from its audio interrupt. Here the entire
// pattern store is private to the offline renderer under the mutex above.
uint32_t pat_lock(void) { return 0; }
void pat_unlock(uint32_t flags) { (void)flags; }

static loom_result load_sound(const uint8_t *sound, uint8_t *par)
{
    int engine = *sound++;
    if (engine >= NENGINE) return LOOM_ENGINE;
    if (engine != sound[TP_ENGINE]) return LOOM_INVALID;
    switch (engine) {
    case EG_MIDI: return LOOM_MIDI;
    case EG_DRUMLINE: return LOOM_KIT;
    case EG_MULTI: return LOOM_MULTI;
#ifdef LOOM_ACID_ABSENT
    case EG_ACID: return LOOM_ABSENT;
#endif
    case EG_JACQUARD:
        // wt_tab would otherwise silently substitute the last built-in table.
        if (sound[TP_E1] > tp_info(TP_E1, engine)->hi) return LOOM_TABLE;
        break;
    case EG_SLICE:
    case EG_SAMPLE:
    case EG_TULLE:
        if (!smp_get(sound[TP_E1])) return LOOM_SAMPLE;
        if (engine == EG_SLICE && sound[TP_E2] == SL_CUSTOM) return LOOM_CUTS;
        break;
    }

    // app/ui.c:preset_apply_u. The tail is NOT contiguous in the track.
    sound_default(par, engine);
    memcpy(par, sound, NTP_SOUND);
    for (int i = NTP_SOUND; i < PS_N; ++i)
        par[PS_X[i - NTP_SOUND]] = sound[i];

    // Check the engine's actual parameter ranges before handing untrusted
    // pack bytes to the renderer. Disabled controls retain their old values.
    for (int i = 0; i < PS_N; ++i) {
        int p = i < NTP_SOUND ? i : PS_X[i - NTP_SOUND];
        const tp_info_t *info = tp_info(p, engine);
        if (p >= TP_LSPEED && p <= TP_LX2) {
            if (par[TP_LTYPE] == LT_OFF) {
                if (par[p] > 127) return LOOM_INVALID;
                continue;
            }
            info = tp_info_par(p, par);
        }
        if (par[p] < info->lo || par[p] > (info->hi ? info->hi : 127)) return LOOM_INVALID;
    }
    if (!par[TP_VOLUME] && !par[TP_LTYPE] && !par[TP_ME0] && !par[TP_ME0 + ME_N]) return LOOM_SILENT;
    return LOOM_OK;
}

// A sound carries send amounts, not a project's returns. Use the new-project
// delay and Lush S reverb (app/project.c), both at unity and 120 bpm.
static int init_sends(fxslot_t *delay, fxslot_t *room)
{
    static const uint8_t knobs[] = {64, 64, 56}, extras[] = {RV_LUSH_S, 48, 0, 0};
    fx_init(delay);
    fx_set(delay, EF_DELAY, EFX[EF_DELAY].def, EFX[EF_DELAY].xdef);
    fx_filter(delay, 40, 127);
    fx_init(room);
    fx_set(room, EF_REVERB, knobs, extras);
    fx_filter(room, 52, 127);
    int a = fx_need(delay), b = fx_need(room);
    if (a <= 0 || b <= 0 || a + b > EFX_NB) return 0;
    efx_send_used = (efx_mask_t){{0}};
    efx_mark(&efx_send_used, 0, a + b);
    // No realtime deadline: finish clearing both delay lines before note-on.
    while (fx_memory(delay, efx_pool[0], a)) {}
    while (fx_memory(room, efx_pool[a], b)) {}
    return 1;
}

// Format 21, after the name. Mirror ui.c kit_pack/kit_apply, not a preset:
// both pages of each key, six slot controls and the per-key filter envelopes.
static loom_result load_kit(const uint8_t *sound, uint8_t *par)
{
    static const uint16_t slots[] = {TP_ITYPE, TP_I1, TP_I2, TP_I3, TP_S1K3, TP_S2MIX};
    enum { keys = TP_O2FINE - TP_DRUM0, envelopes = DL_NSOUND * DFE_N };
    _Static_assert(NTP_SOUND + keys + 6 + envelopes == LOOM_KIT_BYTES, "Update kit layout");
    if (sound[TP_ENGINE] != EG_DRUMLINE) return LOOM_INVALID;
    for (int i = 0; i < LOOM_KIT_BYTES; ++i) if (sound[i] > 127) return LOOM_INVALID;
    sound_default(par, EG_DRUMLINE);
    memcpy(par, sound, NTP_SOUND);
    memcpy(par + TP_DRUM0, sound + NTP_SOUND, keys);
    sound += NTP_SOUND + keys;
    for (int i = 0; i < 6; ++i) par[slots[i]] = *sound++;
    memcpy(par + TP_DFE0, sound, envelopes);
    for (int i = 0; i < DL_NSOUND; ++i)
        if (par[TP_DRUM(i, DP_MODEL)] >= NDM) return LOOM_INVALID;
    for (int q = 0; q < 2; ++q) {
        if (par[TP_SLOT[q][SL_EF]] >= NEF) return LOOM_INVALID;
        for (int j = SL_X1; j <= SL_X4; ++j) {
            int p = TP_SLOT[q][j];
            par[p] = tp_info_par(p, par)->def;
        }
    }
    return LOOM_OK;
}

static const uint8_t *kit_cymbals(uint32_t *length)
{
    *length = sizeof cymbals;
    return cymbals;
}

static void drum_hit(void *ctx, int track, int key, int velocity, int pitch, int chop, int ring)
{
    if (track || (unsigned)key >= DL_NSOUND) return;
    // Refuse only when the pattern plays the missing sample. The native
    // sampler otherwise clamps a missing user slot to the last factory one.
    if (tracks[0][TP_DRUM(key, DP_MODEL)] == DM_SAMPLE && !smp_get(tracks[0][TP_DRUM(key, DP_K1)])) {
        missing_sample = 1;
        return;
    }
#ifdef LOOM_909_ABSENT
    if (DM_IS909(tracks[0][TP_DRUM(key, DP_MODEL)])) {
        missing_engine = 1;
        return;
    }
#endif
    drumline_hit(drums, key, velocity, pitch, chop, ring);
}

static void drum_off(void *ctx, int track, int key)
{
    if (!track) drumline_release(drums, key);
}

static int valid_trick(int component, int value)
{
    int kind = SC_OF(component);
    if (sc_is_skip(kind)) return value < 48 && SK_N(value) <= SC_RANDOM_VAL;
    return value <= (kind == SC_JUMP ? JUMP_LAST : SC_RANDOM_VAL);
}

// The favorite decoder validates record structure, not the ranges the live
// sequencer expects the editor to enforce (notably trick table indices).
static int load_pattern(const uint8_t *record, size_t size, int kit)
{
    patterns_init(&patterns);
    if (!record || (kit ? fav_drum_restore : fav_restore)(&patterns, 0, 0, record, size, NULL, NULL) != FAV_OK) return 0;
    if (kit) for (int i = 0; i < NHIT; ++i) {
        const hit_t *h = &patterns.hit[i];
        if (!valid_trick(h->comp, h->cval) || !valid_trick(h->comp2, h->cval2)) return 0;
    }
    const tpat_t *p = &patterns.pat[0][0];
    if (TP_SC(p) >= NTS || p->groove < -99 || p->groove > 99 || p->nlen > 100) return 0;
    for (int i = 0; i < NSTEP; ++i) {
        const step_t *st = pat_st(&patterns, p, i);
        if (st->vel > 127 || st->len > LEN_MAX || st->nudge < -12 || st->nudge > 12 ||
            st->cond >= COND_END || !valid_trick(st->comp, st->cval) || !valid_trick(st->comp2, st->cval2)) return 0;
        if (kit) {
            if (st->note[1] > 7 || st->note[2] || st->note[3]) return 0;
        } else for (int j = 0; j < SN; ++j) if (st->note[j] > 127) return 0;
    }
    return 1;
}

static void note_on(void *s, int track, int note, int velocity, int glide, uint32_t tag)
{
    if (!track) synth_note_on(s, track, note, velocity, glide, tag);
}
static void note_off(void *s, int track, uint32_t tag)
{
    if (!track) synth_note_off(s, track, tag);
}
static void bend(void *s, int track, int cents)
{
    if (!track) synth_bend(s, track, cents);
}

static loom_result render(int note, float *out, size_t *written)
{
    enum { block = 256, gate = 96 * block };
    int count = written ? LOOM_SEQUENCE_MAX_FRAMES : LOOM_AUDITION_FRAMES;
    synth_t *s = (synth_t *)voices;
    fxslot_t *delay = (fxslot_t *)sends[0], *room = (fxslot_t *)sends[1];
    for (int t = 1; t < NTRK; ++t) sound_default(tracks[t], EG_KNIT);
    synth_init(s, tracks);
    synth_sound_new(0);
    if (!init_sends(delay, room)) return LOOM_RENDER_FAILED;
    seq_sink_t sink = {.ctx = s, .note_on = note_on, .note_off = note_off, .bend = bend};
    const uint8_t *par = tracks[0];
    int kit = par[TP_ENGINE] == EG_DRUMLINE;
    if (kit) {
        missing_sample = missing_engine = 0;
        d909_res_get = kit_cymbals;
        drumline_init(drums, par);
        drumline_filter(drums, par[TP_FTYPE], par[TP_CUT], par[TP_RES], par[TP_FENV], par[TP_KTRK]);
        sink.drum = drum_hit;
        sink.drum_off = drum_off;
    }
    if (written) {
        seq_init(&sequence, &patterns, tracks);
        seq_start(&sequence, 1);
        seq_advance(&sequence, 0, &sink);
    } else synth_note_on(s, 0, note, 100, 0, 1);
    for (int pos = 0; pos < count;) {
        int n = count - pos < block ? count - pos : block;
        float l[block] = {0}, r[block] = {0}, a[block] = {0}, b[block] = {0};
        if (written) n = seq_until_event(&sequence, n);
        else if (pos == gate) synth_note_off(s, 0, 1);
        efx_song = (float)pos / (2 * SY_SR); // bars at 120 bpm
        synth_prepare(s, n);
        if (kit) {
            if (missing_sample) return LOOM_SAMPLE;
            if (missing_engine) return LOOM_ABSENT;
            float kick[block] = {0};
            drumline_render_kick(drums, l, r, a, b, kick, n);
            synth_kit_slots(s, 0, l, r, kick, n);
        } else synth_render(s, 0, NVOICE, l, r, a, b, n);
        if (kit || par[TP_SEND1]) fx_process(delay, a, l, r, n);
        if (kit || par[TP_SEND2]) fx_process(room, b, l, r, n);
        for (int i = 0; i < n; ++i) {
            out[pos + i] = 0.5f * (l[i] + r[i]);
        }
        pos += n;
        if (written) {
            seq_advance(&sequence, n, &sink);
            if (sequence.t[0].pass) count = pos;
        }
    }
    // De-click at the actual wrap, not the maximum allocation.
    float peak = 0, energy = 0;
    for (int j = 0; j < count; ++j) {
        float v = out[j];
        if (!isfinite(v)) return LOOM_RENDER_FAILED;
        if (j < 32) v *= (float)j / 32;
        if (count - j <= 1323) v *= (float)(count - 1 - j) / 1323;
        peak = fmaxf(peak, fabsf(v));
        energy += v * v;
        out[j] = v;
    }
    if (written) *written = count;
    if (peak < 1e-5f) return LOOM_SILENT;
    if (!isfinite(energy)) return LOOM_RENDER_FAILED;
    // One linear gain, not a clipper. Bound both peaks and sustained levels;
    // don't promote nearly silent tails to full volume.
    float gain = fminf(6, fminf(0.55f / peak, 0.12f / sqrtf(energy / count)));
    for (int i = 0; i < count; ++i) out[i] *= gain;
    return LOOM_OK;
}

loom_result loom_audition(const uint8_t *sound, size_t length, int note, float *out, size_t frames)
{
    if (!sound || length != 1 + PS_N || note < 0 || note > 127 || (out && frames != LOOM_AUDITION_FRAMES))
        return LOOM_INVALID;
    pthread_mutex_lock(&lock);
    loom_result result = load_sound(sound, tracks[0]);
    if (result == LOOM_OK && out) result = render(note, out, NULL);
    pthread_mutex_unlock(&lock);
    return result;
}

loom_result loom_sequence(const uint8_t *sound, size_t length, const uint8_t *record, size_t size,
                          float *out, size_t capacity, size_t *written)
{
    int kit = length == LOOM_KIT_BYTES;
    if (!sound || (!kit && length != 1 + PS_N) || !out || !written || capacity < LOOM_SEQUENCE_MAX_FRAMES)
        return LOOM_INVALID;
    pthread_mutex_lock(&lock);
    loom_result result = kit ? load_kit(sound, tracks[0]) : load_sound(sound, tracks[0]);
    if (result == LOOM_OK) result = load_pattern(record, size, kit) ? render(0, out, written) : LOOM_PATTERN;
    pthread_mutex_unlock(&lock);
    return result;
}
