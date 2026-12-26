// Non-destructive CLIPS denoising. Analysis and synthesis run once on the
// decode queue. Only a phase-aligned crossfade runs on the audio thread.
#include "CLoomDSP.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "RackVocal.h"

// Reuse the formant processor's 44.1 kHz sine window and radix-2 transform.
enum { N = 512, hop = N/2, bins = hop+1, probes = 128, levels = 96 };
typedef struct {
    RackVocalFormant fft;
    uint8_t histogram[bins][levels];
    float noise[bins], power[bins], smooth[bins];
} Analysis;

static void transform(RackVocalFormant *f) {
    rackVocalFFT(f, 1);
    rackVocalFFT(f, 8);
    rackVocalFFT(f, 64);
}

static float analyse(Analysis *a, const float *dry, int count, int start) {
    RackVocalFormant *f = &a->fft;
    float energy = 0;
    for (int i = 0; i < N; ++i) {
        int j = start+i;
        float x = j >= 0 && j < count ? dry[j] * f->window[i] : 0;
        f->bins[f->reverse[i]] = (RackVocalPair){x, 0};
        energy += x*x;
    }
    transform(f);
    for (int k = 0; k < bins; ++k) {
        RackVocalPair z = f->bins[k];
        a->power[k] = z.re*z.re + z.im*z.im;
    }
    return energy;
}

// Estimate power independently at each frequency. Sample across the whole
// original take, not just its intro or audible trim. Skip digital padding.
static int profile(Analysis *a, const float *dry, int count) {
    int windows = 1 + (count-N)/hop, used = 0;
    if (windows > probes) windows = probes;
    for (int i = 0; i < windows; ++i) {
        int start = i * (count-N) / (windows-1);
        if (analyse(a, dry, count, start) < 1e-10f) continue;
        ++used;
        for (int k = 0; k < bins; ++k) {
            // 1.5 dB buckets, bounded memory even for a minute-long take.
            int index = (int)(2*log2f(a->power[k] + 1e-12f) + 76);
            ++a->histogram[k][index < 0 ? 0 : index >= levels ? levels-1 : index];
        }
    }
    if (used < 4) return 0;
    for (int k = 0; k < bins; ++k) {
        int q = (used+3)/4, index = 0;
        while ((q -= a->histogram[k][index]) > 0) ++index;
        // For stationary Gaussian noise the lower quartile of bin power is
        // -ln(0.75) times its mean. Avoid treating loud sustained notes as room tone.
        float mean = exp2f((index - 75.5f)*.5f) / .287682f;
        a->noise[k] = fminf(mean, k <= 1 ? .45f : .05f);
    }
    for (int k = 0; k < bins; ++k) {
        // Protect narrow sustained harmonics even without a silent passage.
        int l = k >= 3 ? k-3 : k+3, r = k+3 < bins ? k+3 : k-3;
        // Keep some sensitivity to quiet fan tones and low mains hum.
        float floor = k <= 1 ? .45f : k == 2 ? .005f : 0;
        a->power[k] = fminf(a->noise[k], floor + 4*(a->noise[l]+a->noise[r]));
    }
    memcpy(a->noise, a->power, sizeof a->noise);
    return 1;
}

void loom_take_clean(const float *dry, float *clean, uint32_t frames) {
    if (!frames) return;
    Analysis *a = frames >= N+3*hop && frames <= 44100*60 ? calloc(1, sizeof(*a)) : NULL;
    if (a) rackVocalTables(&a->fft);
    if (!a || !profile(a, dry, (int)frames)) {
        memcpy(clean, dry, sizeof(float)*frames);
        free(a);
        return;
    }
    RackVocalFormant *f = &a->fft;
    memset(clean, 0, sizeof(float)*frames);
    // Include both partial windows: squared overlap is unity right up to
    // the first and last samples. No leading FFT delay or missing tail.
    for (int start = -hop; start < (int)frames; start += hop) {
        analyse(a, dry, (int)frames, start);
        for (int k = 0; k < bins; ++k) {
            float p = a->power[k], n = a->noise[k];
            // A single loud click must not hold the noise floor open for
            // many windows; the fast path below still sees its full peak.
            a->smooth[k] += .32f * (fminf(p, 10*n) - a->smooth[k]);
            // A local Wiener estimate, with an instantaneous path for onsets.
            float signal = fmaxf(0, fmaxf(a->smooth[k] - n, p - 4*n));
            float gain = signal / (signal + 1.5f*n + 1e-15f);
            // Gentle release reduces isolated, whistling spectral remnants.
            f->gain[k] = fmaxf(.08f, fmaxf(gain, .75f*f->gain[k]));
        }
        for (int k = 0; k < bins; ++k) {
            float l = f->gain[k ? k-1 : k], r = f->gain[k < hop ? k+1 : k];
            f->envelope[k] = fmaxf(f->gain[k], .45f*(l+r)) / N;
        }
        // Conjugate, bit-reverse and transform again for the real inverse.
        for (int i = 0; i < N; ++i) {
            float g = f->envelope[i <= hop ? i : N-i];
            RackVocalPair z = f->bins[i];
            f->input[f->reverse[i]] = (RackVocalPair){g*z.re, -g*z.im};
        }
        memcpy(f->bins, f->input, sizeof f->bins);
        transform(f);
        for (int i = 0; i < N; ++i) {
            int j = start+i;
            if (j >= 0 && j < (int)frames) clean[j] += f->window[i]*f->bins[i].re;
        }
    }
    free(a);
}

// The two channels share a player clock even for a loop, seek or stutter.
// One atomic control snapshot; the render thread alone owns the ramp.
struct loom_take_mix {
    atomic_uint control;
    unsigned last, remaining;
    float wet, left, right, target, l, r;
};
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "CLIPS requires lock-free control");
loom_take_mix *loom_take_create(void) {
    loom_take_mix *m = calloc(1, sizeof(*m));
    if (m) {
        atomic_init(&m->control, 32768);
        m->last = UINT32_MAX;
    }
    return m;
}
void loom_take_free(loom_take_mix *m) { free(m); }
void loom_take_set(loom_take_mix *m, uint8_t denoise, float pan) {
    unsigned p = (unsigned)(32768 + 32767*fmaxf(-1, fminf(1, pan)));
    atomic_store(&m->control, ((denoise <= 100 ? denoise : 0) << 16) | p);
}
void loom_take_run(loom_take_mix *m, float *left, float *right, uint32_t frames) {
    unsigned control = atomic_load(&m->control);
    if (m->last != control) {
        float amount = (control >> 16)*.01f;
        float pan = ((int)(control & 65535) - 32768)/32767.f;
        m->target = amount * (1.5f - .5f*amount);
        m->l = fminf(1, 1-pan);
        m->r = fminf(1, 1+pan);
        m->remaining = m->last == UINT32_MAX ? 1 : 128;
        m->last = control;
    }
    for (uint32_t i = 0; i < frames; ++i) {
        if (m->remaining) {
            float step = 1.f/m->remaining--;
            m->wet += step*(m->target-m->wet);
            m->left += step*(m->l-m->left);
            m->right += step*(m->r-m->right);
        }
        float x = left[i] + m->wet*(right[i]-left[i]);
        left[i] = m->left*x;
        right[i] = m->right*x;
    }
}

#if defined(__APPLE__)
static OSStatus take_notify(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                            UInt32 bus, UInt32 frames, AudioBufferList *data) {
    if (!(*flags & kAudioUnitRenderAction_PostRender) || bus || !data || data->mNumberBuffers != 2 ||
        (*flags & (kAudioUnitRenderAction_PostRenderError | kAudioUnitRenderAction_OutputIsSilence))) return noErr;
    for (int i = 0; i < 2; ++i) {
        AudioBuffer *b = &data->mBuffers[i];
        if (b->mNumberChannels != 1 || !b->mData || b->mDataByteSize < frames*sizeof(float)) return noErr;
    }
    loom_take_run(context, data->mBuffers[0].mData, data->mBuffers[1].mData, frames);
    return noErr;
}
OSStatus loom_take_attach(loom_take_mix *m, AudioUnit unit) { return AudioUnitAddRenderNotify(unit, take_notify, m); }
OSStatus loom_take_detach(loom_take_mix *m, AudioUnit unit) { return AudioUnitRemoveRenderNotify(unit, take_notify, m); }
#endif
