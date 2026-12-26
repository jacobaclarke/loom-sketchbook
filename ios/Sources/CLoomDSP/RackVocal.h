// Private, wet-only 44.1 kHz stereo processors. One zeroed state per insert;
// the caller resets on ID change. No scratch allocation or shared tables.
// 28 Amount (0..100%), Speed (~162..2 ms smoothing), Reference (A4 424..455.75 Hz).
// 29 Interval (64 unison, 5 steps/semitone, capped at +/-12), Fine (about
//    +/-50 cents), Tone (dark..bright). Only the harmony is returned.
// 30 Spread (0..6 ms static separation), Delay (8..38 ms), Drift (modulation).
// 31 Shift (64 neutral, ~+/-6 semitones), Focus (broad..narrow), Amount (0..100%).
// Use solo sources, roughly 70..950 Hz for tracking. Expect octave errors
// on ambiguous pitches; blend delayed paths with care (comb filtering).
#ifndef LOOM_RACK_VOCAL_H
#define LOOM_RACK_VOCAL_H

#include <math.h>

typedef struct {
    float line[2][2048], filter[2][2];
    float dc[2], lp[2][3], past[2][256], power[256], difference[114];
    int pos, tick, history, ready, note, locked;
    float period, target, jump, fade, fadeStep;
    double ratio, delay; // preserve sub-cent slopes and long time constants
} RackVocalPitch;

typedef struct {
    float line[2][2048], phase[3], base, spread, drift;
    int pos, started;
} RackVocalDouble;

typedef struct { float re, im; } RackVocalPair;

typedef struct {
    RackVocalPair input[512], bins[512], output[256], tail[256];
    float window[512], average[257], envelope[257], gain[257];
    unsigned short reverse[512];
    int pos, started;
} RackVocalFormant;

typedef struct {
    union {
        RackVocalPitch pitch;
        RackVocalDouble doubler;
        RackVocalFormant formant;
    };
} RackVocal;

static float rackVocalSample(float x) {
    return isfinite(x) ? fminf(4.f, fmaxf(-4.f, x)) : 0.f;
}

// Four-point cubic fractional delay. All readers stay 2..2045 samples back.
static float rackVocalRead(const float *line, int pos, float delay) {
    int whole = (int)delay;
    float t = delay - whole;
    unsigned i = (unsigned)(pos - whole);
    float a = line[(i + 1) & 2047], b = line[i & 2047];
    float c = line[(i - 1) & 2047], d = line[(i - 2) & 2047];
    return b + .5f * t * ((c - a) + t * ((2*a - 5*b + 4*c - d) + t * (3*(b - c) + d - a)));
}

// One normalized difference curve for both channels, including anti-phase
// stereo. Spread the work across decimated samples instead of doing a large
// autocorrelation in a single callback. 6:1 decimation, ~9 ms memory.
static void rackVocalObserve(RackVocalPitch *p) {
    int h = p->history = (p->history + 127) & 127;
    float x = p->lp[0][2], y = p->lp[1][2];
    p->past[0][h] = p->past[0][h+128] = x;
    p->past[1][h] = p->past[1][h+128] = y;
    float e = p->power[h+1];
    p->power[h] = p->power[h+128] = e + .015f * (x*x + y*y + 1e-20f - e);
    for (int k = 6; k <= 113; ++k) {
        float dx = x - p->past[0][h+k], dy = y - p->past[1][h+k];
        p->difference[k] += .015f * (dx*dx + dy*dy + 1e-20f - p->difference[k]);
    }
}

static float rackVocalVertex(float a, float b, float c) {
    float curvature = a + c - 2*b;
    return curvature > 1e-18f ? fminf(1.f, fmaxf(-1.f, .5f*(a-c)/curvature)) : 0.f;
}

// Find the earliest convincing local minimum near the global minimum, then
// refine at full sample rate. Using only the integer lag audibly detunes
// upper voices at every read-head splice. Returns zero for unvoiced frames.
static float rackVocalPeriod(const RackVocalPitch *p) {
    const float *power = p->power + p->history;
    if (*power < 1e-9f) return 0;
    float score[114], best = 1.f;
    for (int k = 6; k <= 113; ++k) {
        score[k] = p->difference[k] / (*power + power[k]);
        if (k > 6 && k < 113 && score[k] < best) best = score[k];
    }
    if (best > .16f) return 0;
    for (int k = 7; k <= 112; ++k) {
        if (score[k] > best*1.35f + .045f || score[k] > score[k-1] || score[k] >= score[k+1]) continue;
        float coarse = 6.f * (k + rackVocalVertex(score[k-1], score[k], score[k+1]));
        int lag = (int)(coarse + .5f);
        float d0 = 0, d1 = 0, d2 = 0;
        for (int ch = 0; ch < 2; ++ch) {
            const float *v = p->line[ch];
            for (int i = 0; i < 576; i += 3) {
                unsigned j = (unsigned)(p->pos - i), t = j - (unsigned)lag;
                float x = v[j & 2047];
                float a = x - v[(t+1) & 2047], b = x - v[t & 2047], c = x - v[(t-1) & 2047];
                d0 += a*a; d1 += b*b; d2 += c*c;
            }
        }
        return lag + rackVocalVertex(d0, d1, d2);
    }
    return 0;
}

static void rackVocalTrack(RackVocalPitch *p, int id, int amount, int reference) {
    float period = rackVocalPeriod(p);
    if (period) p->period = period;
    if (id != 28) return;
    p->target = 1.f;
    if (!period) {
        p->locked = 0;
        return;
    }
    // Nearest chromatic note relative to A4 (64 = 440 Hz, .25 Hz/step).
    // Two cents of hysteresis on either side of the semitone boundary.
    float note = 12.f * log2f(44100.f / (period * (440.f + .25f * (reference - 64))));
    if (!p->locked || fabsf(note - p->note) > .52f) p->note = (int)roundf(note);
    p->locked = 1;
    p->target = exp2f((p->note - note) * (amount / (127.f * 12.f)));
}

// Delay slope sets instantaneous pitch. Crossfade to a second tap exactly
// one detected input period away, *not* a fixed grain size. Thus a sustained
// periodic signal stays coherent through the splice. About 20 ms latency.
// Chords/noise have no unique period: correction releases, harmony uses the
// last period (or a fixed grain on startup). Harmony also moves formants.
static void rackVocalTranspose(RackVocalPitch *p, int id, int a, int b, int c,
                               float *l, float *r, int n) {
    int harmony = id == 29;
    float speed = .005f, pole = 0;
    if (harmony) {
        float semis = fminf(12.f, fmaxf(-12.f, roundf((a-64) * .2f)));
        p->target = exp2f((semis + (b-64)/128.f) / 12.f);
        float dark = 1.f - c/127.f;
        pole = .91f * dark * dark;
        // Two-pole prefilter also rolls off highs before upward resampling.
        pole += (1.f - pole) * .32f * fmaxf(0.f, p->target-1.f);
    } else {
        float slow = 1.f - b/127.f;
        speed = 1.f / (88.f + 7056.f * slow * slow);
        if (!p->delay) p->target = 1.f;
    }
    if (!p->delay) {
        p->delay = 882.f;
        p->period = 576.f;
        p->ratio = p->target;
    }
    for (int i = 0; i < n; ++i) {
        for (int ch = 0; ch < 2; ++ch) {
            float x = rackVocalSample(ch ? r[i] : l[i]);
            p->dc[ch] += .004f * (x - p->dc[ch]);
            float u = x - p->dc[ch];
            for (int j = 0; j < 3; ++j) {
                p->lp[ch][j] += .23f * (u - p->lp[ch][j]);
                u = p->lp[ch][j];
            }
            if (harmony) {
                for (int j = 0; j < 2; ++j) {
                    x += pole * (p->filter[ch][j] - x);
                    p->filter[ch][j] = x;
                }
            }
            p->line[ch][p->pos] = x;
        }
        // Flush decaying filter states before silence turns them denormal.
        if (!(p->tick & 63)) {
            for (int ch = 0; ch < 2; ++ch) {
                if (fabsf(p->dc[ch]) < 1e-20f) p->dc[ch] = 0;
                for (int j = 0; j < 3; ++j)
                    if (fabsf(p->lp[ch][j]) < 1e-20f) p->lp[ch][j] = 0;
                for (int j = 0; j < 2; ++j)
                    if (fabsf(p->filter[ch][j]) < 1e-20f) p->filter[ch][j] = 0;
            }
        }
        if (++p->tick % 6 == 0) rackVocalObserve(p);
        if (p->tick == 192) {
            p->tick = 0;
            if (p->ready < 5) ++p->ready;
            if (p->ready == 5) rackVocalTrack(p, id, a, c);
        }
        p->ratio += speed * (p->target - p->ratio);
        if (!p->jump && fabs(p->delay - 882.f) > .5f * p->period) {
            p->jump = p->delay < 882.f ? p->period : -p->period;
            p->fadeStep = 1.f / fminf(224.f, .8f * p->period);
            p->fade = 0;
        }
        float mix = p->fade * p->fade * (3.f - 2.f*p->fade);
        for (int ch = 0; ch < 2; ++ch) {
            float x = rackVocalRead(p->line[ch], p->pos, p->delay);
            if (p->jump) x += mix * (rackVocalRead(p->line[ch], p->pos, p->delay + p->jump) - x);
            (ch ? r : l)[i] = x;
        }
        if (p->jump && (p->fade += p->fadeStep) >= 1.f) {
            p->delay += p->jump;
            p->jump = 0;
        }
        p->delay += 1.f - p->ratio;
        p->pos = (p->pos + 1) & 2047;
    }
}

static float rackVocalWave(float *phase, float hz) {
    float x = *phase + hz * (2.f / 44100.f);
    if (x >= 1.f) x -= 2.f;
    *phase = x;
    float y = 4.f * x * (1.f - fabsf(x));
    return y * (.775f + .225f*fabsf(y));
}

// Two offset performances; spread introduces separation and independent
// wander. At zero spread both sides share one delay trajectory. No dry tap.
static void rackVocalDoubler(RackVocalDouble *d, int a, int b, int c, float *l, float *r, int n) {
    float spread = a/127.f, base = 8.f + 30.f * (b/127.f), drift = c/127.f;
    if (!d->started) {
        d->started = 1;
        d->base = base; d->spread = spread; d->drift = drift;
        d->phase[1] = .27f; d->phase[2] = -.43f;
    }
    for (int i = 0; i < n; ++i) {
        d->base += .001f * (base - d->base);
        d->spread += .001f * (spread - d->spread);
        d->drift += .001f * (drift - d->drift);
        float center = d->base + 2.5f*d->drift*rackVocalWave(&d->phase[0], .37f);
        float left = center - d->spread * (3.f + 1.7f*d->drift*rackVocalWave(&d->phase[1], .71f));
        float right = center + d->spread * (3.f + 1.7f*d->drift*rackVocalWave(&d->phase[2], .59f));
        d->line[0][d->pos] = rackVocalSample(l[i]);
        d->line[1][d->pos] = rackVocalSample(r[i]);
        l[i] = rackVocalRead(d->line[0], d->pos, left * 44.1f);
        r[i] = rackVocalRead(d->line[1], d->pos, right * 44.1f);
        d->pos = (d->pos + 1) & 2047;
    }
}

// Sine-window WOLA, 512 points / 256 hop. One complex FFT packs L+iR;
// conjugate-bin pairs carry combined stereo power and share a real gain.
// No bin relocation: the envelope moves but harmonic spacing stays put.
static void rackVocalTables(RackVocalFormant *f) {
    double s = 0, c = 1;
    for (int i = 0; i < 512; ++i) {
        f->window[i] = (float)s;
        double ns = s * .9999811752826011 + c * .006135884649154475;
        c = c * .9999811752826011 - s * .006135884649154475;
        s = ns;
        f->reverse[i] = (unsigned short)((f->reverse[i >> 1] >> 1) | ((i & 1) << 8));
    }
    f->started = 1;
}

// Three radix-2 stages at a time. Twiddles are in the window table too.
static void rackVocalFFT(RackVocalFormant *f, int start) {
    for (int half = start; half < start*8; half *= 2) {
        int stride = 512 / half;
        for (int i = 0; i < 512; i += 2*half) {
            for (int j = 0; j < half; ++j) {
                int k = j * stride;
                float w = f->window[k], v = k < 256 ? f->window[k+256] : -f->window[k-256];
                RackVocalPair a = f->bins[i+j], b = f->bins[i+j+half];
                float re = b.re*v + b.im*w, im = b.im*v - b.re*w;
                f->bins[i+j] = (RackVocalPair){ a.re + re, a.im + im };
                f->bins[i+j+half] = (RackVocalPair){ a.re - re, a.im - im };
            }
        }
    }
}

static void rackVocalEnvelope(RackVocalFormant *f, int focus) {
    for (int k = 0; k <= 256; ++k) {
        RackVocalPair a = f->bins[k], b = f->bins[(512-k)&511];
        float power = a.re*a.re + a.im*a.im + b.re*b.re + b.im*b.im + 1e-12f;
        // Average over time as well as frequency, so beating partials don't
        // require a frequency kernel wider than the formants themselves.
        f->average[k] += .3f * (power - f->average[k]);
        f->envelope[k] = f->average[k];
    }
    // Zero-phase smoothing along frequency. High focus resolves narrower
    // peaks, at the cost of following individual partials on high voices.
    float width = 1.f - focus/127.f;
    float q = .16f + .64f * width * width;
    for (int k = 1; k <= 256; ++k) f->envelope[k] += q * (f->envelope[k-1] - f->envelope[k]);
    for (int k = 255; k >= 0; --k) f->envelope[k] += q * (f->envelope[k+1] - f->envelope[k]);
}

static void rackVocalWarp(RackVocalFormant *f, int shift, int amount) {
    float step = exp2f((64-shift)/128.f); // -6 to +5.91 semitones
    for (int k = 0; k <= 256; ++k) {
        float x = fminf(255.999f, k*step);
        int j = (int)x;
        float wanted = f->envelope[j] + (x-j)*(f->envelope[j+1] - f->envelope[j]);
        float gain = sqrtf(wanted / f->envelope[k]);
        // Restore some of the peak contrast lost to the analysis window.
        gain *= 1.f + .7f * (gain-1.f) / (gain+1.f);
        // Only warp the vocal band. Limit boosts: we cannot create a
        // missing harmonic, nor should silence between peaks become hiss.
        float band = fminf(1.f, fminf(k*.5f, fmaxf(0.f, (128-k)/32.f)));
        f->gain[k] = (1.f + band * (amount/127.f) * (fminf(8.f, gain) - 1.f)) / 512.f;
    }
    // Conjugate, scale and bit-reverse in place for the inverse transform.
    for (int i = 0; i < 512; ++i) {
        int j = f->reverse[i];
        if (i > j) continue;
        RackVocalPair a = f->bins[i], b = f->bins[j];
        float ga = f->gain[i > 256 ? 512-i : i], gb = f->gain[j > 256 ? 512-j : j];
        f->bins[j] = (RackVocalPair){ a.re*ga, -a.im*ga };
        f->bins[i] = (RackVocalPair){ b.re*gb, -b.im*gb };
    }
}

// Pipeline the transform over eight 32-sample slices. Even 1-frame calls
// never do a whole transform pair at once. Fixed 768-sample latency.
static void rackVocalSlice(RackVocalFormant *f, int a, int b, int c) {
    switch ((f->pos >> 5) & 7) {
    case 0:
        // Commit only after all 256 samples of the prior hop were read.
        for (int i = 0; i < 256; ++i) {
            RackVocalPair x = f->bins[i], y = f->bins[i+256];
            float u = f->window[i], v = f->window[i+256];
            f->output[i] = (RackVocalPair){ f->tail[i].re + x.re*u, f->tail[i].im - x.im*u };
            f->tail[i] = (RackVocalPair){ y.re*v, -y.im*v };
        }
        for (int i = 0; i < 512; ++i) {
            RackVocalPair x = f->input[(f->pos+i) & 511];
            f->bins[f->reverse[i]] = (RackVocalPair){ x.re*f->window[i], x.im*f->window[i] };
        }
        break;
    case 1: rackVocalFFT(f, 1); break;
    case 2: case 6: rackVocalFFT(f, 8); break;
    case 3: case 7: rackVocalFFT(f, 64); break;
    case 4: rackVocalEnvelope(f, b); break;
    case 5: rackVocalWarp(f, a, c); rackVocalFFT(f, 1); break;
    }
}

static void rackVocal(RackVocal *s, int id, int a, int b, int c, float bpm,
                      float *l, float *r, int n) {
    (void)bpm;
    if (id == 28 || id == 29) {
        rackVocalTranspose(&s->pitch, id, a, b, c, l, r, n);
    } else if (id == 30) {
        rackVocalDoubler(&s->doubler, a, b, c, l, r, n);
    } else if (id == 31) {
        RackVocalFormant *f = &s->formant;
        if (!f->started) rackVocalTables(f);
        for (int i = 0; i < n; ++i) {
            if (!(f->pos & 31)) rackVocalSlice(f, a, b, c);
            f->input[f->pos] = (RackVocalPair){ rackVocalSample(l[i]), rackVocalSample(r[i]) };
            RackVocalPair y = f->output[f->pos & 255];
            l[i] = y.re; r[i] = y.im;
            f->pos = (f->pos + 1) & 511;
        }
    }
}

#endif
