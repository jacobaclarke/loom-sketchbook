// Stereo CLIPS: four serial processors, then the graph's delay and reverb.
// No shared synth pool, graph edits, allocation, locks or Swift calls in render.
#include "CLoomDSP.h"
#include "Generated/dsp/efx.h"
#include "RackTone.h"
#include "RackVocal.h"
#include "RackSpace.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { slots = 4, block = 128, dirty = 4 };
typedef struct { uint8_t id, a, b, c, mix, extra[4]; } Control;
typedef struct { Control fx[slots]; float bpm; } Settings;
typedef struct {
    efx_slot_t slot;
    float step;
    // Full delay and every reverb type fit inside the existing RackSpace union.
    _Alignas(8) int16_t line[64 * EFX_INS_N];
} Legacy;
typedef struct {
    Control current;
    float wet;
    int hasAudio;
    union { Legacy legacy; RackTone tone; RackVocal voice; RackSpace space; } state;
} Processor;

// Triple buffer, one producer (main) and one consumer (AudioUnit). Each owns
// one index exclusively. Exchanging with the middle never waits for the other
// side and coalesces rapid edits without ever rendering half of a reorder.
struct loom_insert {
    Settings snapshots[3];
    unsigned writer, reader;
    atomic_uint middle, peak;
    atomic_bool reset;
    Processor chain[slots];
};
_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_BOOL_LOCK_FREE == 2, "CLIPS needs lock-free render controls");
_Static_assert(NEF == 20 && sizeof(Control) == 9 && EF_DELAY == 16 && EF_REVERB == 18, "CLIPS wire format");
_Static_assert(sizeof(Legacy) <= sizeof(RackSpace), "Keep per-slot memory bounded");

loom_insert *loom_insert_create(void) {
    loom_insert *lane = calloc(1, sizeof(*lane));
    if (lane) {
        lane->reader = 1;
        atomic_init(&lane->middle, 2);
        atomic_init(&lane->peak, 0);
        atomic_init(&lane->reset, 0);
    }
    return lane;
}
void loom_insert_free(loom_insert *lane) { free(lane); }
void loom_insert_reset(loom_insert *lane) { atomic_store(&lane->reset, 1); }

void loom_rack_extended(loom_insert *lane, const uint8_t records[20], const uint8_t *changes, int tempo) {
    Settings *next = &lane->snapshots[lane->writer];
    next->bpm = (float)tempo * .1f;
    for (int j = 0; j < slots; ++j) {
        Control *p = &next->fx[j];
        memcpy(p, records + j * 5, 5);
        for (int i = 0; i < 4; i++)
            p->extra[i] = p->id < NEF ? EFX[p->id].xdef[i] ^ (changes ? changes[j * 4 + i] & 127 : 0) : 0;
        if (!p->mix || p->id > 45 || tempo < 200 || tempo > 4000 ||
            (p->id == EF_REVERB && p->extra[0] >= NRV) ||
            (p->id == EF_PHASER && (p->extra[1] > 2 || p->extra[2] > 4)) ||
            (p->id == EF_JUNO && p->a > 2) || (p->id == EF_GATE && p->a >= EFX_NGATE) ||
            (p->a | p->b | p->c | p->mix) > 127) p->id = EF_OFF;
    }
    lane->writer = atomic_exchange(&lane->middle, lane->writer | dirty) & ~dirty;
}
void loom_rack_set(loom_insert *lane, const uint8_t records[20], int tempo) {
    loom_rack_extended(lane, records, NULL, tempo);
}
void loom_insert_set(loom_insert *lane, uint8_t id, uint8_t a, uint8_t b, uint8_t c, uint8_t mix, int tempo) {
    const uint8_t records[20] = {id, a, b, c, mix};
    loom_rack_set(lane, records, tempo);
}

static void start(Processor *p, Control fx) {
    p->current = fx;
    // A cold fully wet vocal path must not leak the attack once dry and
    // repeat it a second time after the pitch/FFT delay. Keep the usual
    // crossfade for changes while audio is already passing through the slot.
    int delayed = fx.id == 28 || fx.id == 29 || fx.id == 31;
    p->wet = !p->hasAudio && delayed && fx.mix == 127 ? 1.f : 0.f;
    p->hasAudio = 1;
    if (fx.id < NEF) {
        Legacy *m = &p->state.legacy;
        int mode = fx.id == EF_PHASER ? fx.extra[1] : fx.id == EF_REVERB ? fx.extra[0] : 0;
        int blocks = efx_need(fx.id, mode, 2);
        if ((unsigned)blocks > sizeof(m->line) / EFX_BLOCK) { p->current.id = 0; return; }
        memset(m, 0, offsetof(Legacy, line) + blocks * EFX_BLOCK);
        m->slot.ef = fx.id;
        m->slot.nb = (uint8_t)blocks;
    } else if (fx.id < 28 || fx.id >= 44) memset(&p->state.tone, 0, sizeof(RackTone));
    else if (fx.id < 32) memset(&p->state.voice, 0, sizeof(RackVocal));
    else memset(&p->state.space, 0, sizeof(RackSpace));
}

static int process(Processor *p, Control next, float bpm, float *l, float *r, int n) {
    if (!p->current.id) {
        if (!next.id) return 0;
        // Don't run a stutter, tape brake or pitch detector on the silent
        // mixer before this slot actually receives its first audio.
        int i = 0;
        while (i < n && l[i] == 0 && r[i] == 0) ++i;
        if (i == n) return 0;
        l += i; r += i; n -= i;
        start(p, next);
    }
    if (!p->current.id) return 0;
    // Mode changes reinterpret the line memory. Fade out before reinitializing.
    const int leaving = next.id != p->current.id ||
        (next.id == EF_REVERB && next.extra[0] != p->current.extra[0]) ||
        (next.id == EF_PHASER && next.extra[1] != p->current.extra[1]);
    if (!leaving) p->current = next;
    const Control fx = p->current;
    float a[block], b[block];
    memcpy(a, l, n * sizeof(float));
    memcpy(b, r, n * sizeof(float));
    float target = (float)fx.mix / 127.f;
    if (fx.id < NEF) {
        // Preserve the instrument's own non-linear mix law and knob glides.
        Legacy *m = &p->state.legacy;
        m->slot.k[0] = fx.a; m->slot.k[1] = fx.b; m->slot.k[2] = fx.c;
        m->slot.mix = fx.mix;
        memcpy(m->slot.xt, fx.extra, sizeof(fx.extra));
        efx_slot_run_at(m->step, &m->slot, 1, bpm, NULL, m->line, a, b, (uint32_t)n);
        m->step += n * bpm / (44100.f * 15.f);
        if (m->step >= 768.f) m->step -= 768.f;
        target = 1;
    } else if (fx.id < 28 || fx.id >= 44) rackTone(&p->state.tone, fx.id, fx.a, fx.b, fx.c, bpm, a, b, n);
    else if (fx.id < 32) rackVocal(&p->state.voice, fx.id, fx.a, fx.b, fx.c, bpm, a, b, n);
    else rackSpace(&p->state.space, fx.id, fx.a, fx.b, fx.c, bpm, a, b, n);

    // Changes of algorithm fade to dry, then back up with fresh history.
    // A change of knob or mix never clears the delay lines.
    if (leaving) target = 0;
    const float delta = (target - p->wet) / (float)n;
    for (int i = 0; i < n; ++i) {
        p->wet += delta;
        l[i] += p->wet * (a[i] - l[i]);
        r[i] += p->wet * (b[i] - r[i]);
    }
    p->wet = target;
    if (leaving) p->current.id = 0;
    return 1;
}

int loom_insert_run(loom_insert *lane, float *left, float *right, uint32_t frames) {
    if (atomic_load(&lane->middle) & dirty)
        lane->reader = atomic_exchange(&lane->middle, lane->reader) & ~dirty;
    const Settings *settings = &lane->snapshots[lane->reader];
    if (atomic_exchange(&lane->reset, 0)) {
        for (int j = 0; j < slots; ++j) {
            lane->chain[j].current.id = 0;
            lane->chain[j].hasAudio = 0;
        }
    }
    int active = 0;
    for (int j = 0; j < slots; ++j) {
        Processor *p = &lane->chain[j];
        Control fx = settings->fx[j];
        if (!fx.id && !p->hasAudio) {
            for (uint32_t i = 0; i < frames; ++i) {
                if (left[i] || right[i]) { p->hasAudio = 1; break; }
            }
        }
        for (uint32_t offset = 0; offset < frames && (fx.id || p->current.id); ) {
            uint32_t n = frames - offset;
            if (n > block) n = block;
            active |= process(p, fx, settings->bpm, left + offset, right + offset, (int)n);
            offset += n;
        }
    }
    // Keep short attacks between USB updates. Only the render thread raises
    // the peak; the transport reads and clears it without touching the graph.
    float peak = 0;
    for (uint32_t i = 0; i < frames; ++i) {
        if (fabsf(left[i]) > peak) peak = fabsf(left[i]);
        if (fabsf(right[i]) > peak) peak = fabsf(right[i]);
    }
    unsigned value = (unsigned)(fminf(peak, 2.f) * 65536.f);
    unsigned old = atomic_load(&lane->peak);
    while (value > old && !atomic_compare_exchange_weak(&lane->peak, &old, value)) {}
    return active;
}

float loom_insert_peak(loom_insert *lane) {
    return atomic_exchange(&lane->peak, 0) / 65536.f;
}

#if defined(__APPLE__)
// A unity EQ is the dedicated writable render point between the lane mixer
// and the delay. The graph explicitly connects it as noninterleaved Float32.
static OSStatus loom_insert_notify(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                            UInt32 bus, UInt32 frames, AudioBufferList *data) {
    if (!(*flags & kAudioUnitRenderAction_PostRender) || (*flags & kAudioUnitRenderAction_PostRenderError) ||
        bus || !data || data->mNumberBuffers != 2) return noErr;
    for (int i = 0; i < 2; i++) {
        AudioBuffer *b = &data->mBuffers[i];
        if (b->mNumberChannels != 1 || !b->mData || b->mDataByteSize < frames * sizeof(float)) return noErr;
        if (*flags & kAudioUnitRenderAction_OutputIsSilence) memset(b->mData, 0, frames * sizeof(float));
    }
    if (loom_insert_run(context, data->mBuffers[0].mData, data->mBuffers[1].mData, frames))
        *flags &= ~kAudioUnitRenderAction_OutputIsSilence; // allow line tails
    return noErr;
}
OSStatus loom_insert_attach(loom_insert *lane, AudioUnit unit) {
    return AudioUnitAddRenderNotify(unit, loom_insert_notify, lane);
}
OSStatus loom_insert_detach(loom_insert *lane, AudioUnit unit) {
    return AudioUnitRemoveRenderNotify(unit, loom_insert_notify, lane);
}
#endif
