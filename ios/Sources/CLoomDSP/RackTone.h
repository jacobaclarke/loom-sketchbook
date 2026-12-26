#ifndef LOOM_RACK_TONE_H
#define LOOM_RACK_TONE_H

#include <float.h>
#include <math.h>

// 44.1 kHz, wet only. One zeroed RackTone per slot; reset on ID change.
// Integrator states belong to a channel; detectors and gains are stereo linked.
typedef struct {
    float a1, a2, a3, direct, band, low;
} RackToneFilter;

typedef struct { float i1, i2; } RackToneIntegrator;

typedef struct {
    RackToneIntegrator first, second;
    float previous, shaped, dc, tone;
} RackToneChannel;

typedef struct {
    RackToneChannel channel[2];
    RackToneFilter first, second;
    int configured, a, b, c;
    float threshold, slope, attack, release, drive, amount, bias, offset, tone;
    int holdFrames;
    float peak, envelope, target, gain;
    int count;
} RackTone;

static inline float rackToneDb(float db) { return exp2f(db * 0.166096405f); }
static inline float rackToneRate(float ms) { return 1.f - expf(-1.f / (44.1f * ms)); }
static inline float rackToneZap(float x) { return fabsf(x) < 1.e-20f ? 0.f : x; }

// Trapezoidal state-variable filter. Mix direct, unity-peak band and low
// outputs from the same two integrators. No history conversion on retuning.
static RackToneFilter rackToneFilter(float hz, float q, float warp,
                                     float direct, float band, float low) {
    float g = tanf(0.000071237929f * hz) * warp; // pi / 44100
    float k = 1.f / q;
    float a1 = 1.f / (1.f + g * (g + k));
    return (RackToneFilter){a1, g * a1, g * g * a1, direct, k * band, low};
}

static inline float rackToneTick(const RackToneFilter *f, RackToneIntegrator *v, float x) {
    float d = x - v->i2;
    float bp = f->a1 * v->i1 + f->a2 * d;
    float lp = v->i2 + f->a2 * v->i1 + f->a3 * d;
    v->i1 = 2.f * bp - v->i1;
    v->i2 = 2.f * lp - v->i2;
    return f->direct * x + f->band * bp + f->low * lp;
}

static inline float rackToneSaturate(float x) {
    x = fminf(3.f, fmaxf(-3.f, x));
    float xx = x * x;
    return x * (27.f + xx) / (27.f + 9.f * xx);
}

// Filter drive is exactly linear at zero. Keep some clean headroom for EQ
// boosts and resonance, then bound overloads in long chains of wet slots.
static inline float rackToneDrive(float x, float drive) {
    float y = drive * x;
    return x * (1.f + 0.55f * drive) / sqrtf(1.f + y * y);
}

static inline float rackToneGuard(float x) {
    float excess = fabsf(x) - 2.f;
    if (excess <= 0.f) return x;
    return copysignf(2.f + excess / (1.f + 0.5f * excess), x);
}

// Cache control-rate math, including across short render calls.
static void rackToneConfigure(RackTone *s, int id, int a, int b, int c) {
    float u = a / 127.f, v = b / 127.f, w = c / 127.f;
    float bipolar = (b - 64) / (b < 64 ? 64.f : 63.f);
    switch (id) {
    case 20: // -48..0 dBFS, 1:1..16:1, 0.2..80 ms; fixed 100 ms peak decay
        s->threshold = rackToneDb(-48.f + 48.f * u);
        s->slope = 1.f - exp2f(-4.f * v);
        s->attack = rackToneRate(0.2f * powf(400.f, w));
        s->release = expf(-8.f / 4410.f);
        if (!s->configured) s->target = s->gain = 1.f;
        break;
    case 21: // -12..0 dBFS, 10..500 ms, 0..18 dB input gain
        s->threshold = rackToneDb(-12.f * (1.f - u) * (1.f - u));
        s->release = rackToneRate(10.f * powf(50.f, v));
        s->drive = rackToneDb(18.f * w * w);
        if (!s->configured) s->gain = 1.f;
        break;
    case 22: // -78..-18 dBFS, 0..250 ms, 5..500 ms
        s->threshold = rackToneDb(-78.f + 60.f * u);
        s->holdFrames = (int)(11025.f * v * v + 0.5f);
        s->attack = rackToneRate(0.5f);
        s->release = rackToneRate(5.f * powf(100.f, w));
        if (s->count > s->holdFrames) s->count = s->holdFrames;
        break;
    case 23: // 3..12 kHz, -54..-6 dBFS, 0..100% band reduction
        s->first = rackToneFilter(3000.f * exp2f(2.f * u), 1.5f, 1.f, 0.f, 1.f, 0.f);
        s->threshold = rackToneDb(-54.f + 48.f * v);
        s->amount = w;
        s->attack = rackToneRate(0.7f);
        s->release = 1.f - rackToneRate(40.f);
        break;
    case 24: { // 40 Hz..16 kHz, +/-15 dB (64 = unity), Q 0.3..8
        float amp = rackToneDb(7.5f * bipolar);
        float q = 0.3f * powf(8.f / 0.3f, w);
        s->first = rackToneFilter(40.f * powf(400.f, u), q * amp, 1.f,
                                  1.f, amp * amp - 1.f, 0.f);
        break;
    }
    case 25: case 26: { // 20 Hz..18 kHz, Q 0.5..3, pre-filter drive
        float hz = 20.f * powf(900.f, u), q = 0.5f + 2.5f * v * v * v;
        s->first = id == 25 ? rackToneFilter(hz, q, 1.f, 1.f, -1.f, -1.f)
                            : rackToneFilter(hz, q, 1.f, 0.f, 0.f, 1.f);
        s->drive = 6.f * w * w;
        break;
    }
    case 27: { // 40..360 Hz low shelf, 0..15 dB, post-shelf drive
        float amp = rackToneDb(7.5f * v);
        s->first = rackToneFilter(40.f * powf(9.f, u), 0.70710678f, 1.f / sqrtf(amp),
                                  1.f, amp - 1.f, amp * amp - 1.f);
        s->drive = 6.f * w * w;
        break;
    }
    case 44: // 1..16x, bipolar bias, 1.2..18 kHz tone low-pass
        s->drive = exp2f(4.f * u);
        s->bias = 0.6f * bipolar;
        s->offset = rackToneSaturate(s->bias);
        s->first = rackToneFilter(1200.f * powf(15.f, w), 0.70710678f, 1.f, 0.f, 0.f, 1.f);
        break;
    case 45: // 1..32x, treble tilt, bright/open to dark/resonant speaker
        s->drive = exp2f(5.f * u);
        s->tone = 0.8f * bipolar;
        s->bias = 0.14f;
        s->offset = rackToneSaturate(s->bias);
        s->first = rackToneFilter(125.f - 50.f * w, 0.72f + 0.55f * w, 1.f, 1.f, -1.f, -1.f);
        s->second = rackToneFilter(6800.f - 4200.f * w, 0.72f + 0.25f * w, 1.f, 0.f, 0.f, 1.f);
        break;
    }
    s->configured = id;
    s->a = a; s->b = b; s->c = c;
}

static inline float rackTonePeak(float l, float r) { return fmaxf(fabsf(l), fabsf(r)); }

static inline float rackToneShape(const RackTone *s, float x, int cab) {
    float y = rackToneSaturate(x * s->drive + s->bias) - s->offset;
    return cab ? 0.8f * rackToneSaturate(y * 1.65f) : 0.85f * y;
}

static inline float rackToneAmp(RackTone *s, RackToneChannel *ch, float x, int cab) {
    // Midpoint interpolation and a [1 2 1]/4 decimator around the nonlinear stages.
    float mid = rackToneShape(s, 0.5f * (ch->previous + x), cab);
    float end = rackToneShape(s, x, cab);
    float y = 0.25f * (ch->shaped + 2.f * mid + end);
    ch->previous = x;
    ch->shaped = end;
    if (cab) {
        ch->tone += 0.145f * (y - ch->tone);
        y += s->tone * (y - 1.35f * ch->tone);
        y = rackToneTick(&s->first, &ch->first, y);
        return rackToneTick(&s->second, &ch->second, y);
    }
    ch->dc += 0.00256f * (y - ch->dc); // reject bias-induced DC below ~18 Hz
    return rackToneTick(&s->first, &ch->first, y - ch->dc);
}

static void rackTone(RackTone *s, int id, int a, int b, int c, float bpm, float *l, float *r, int n) {
    (void)bpm;
    if (s->configured != id || s->a != a || s->b != b || s->c != c)
        rackToneConfigure(s, id, a, b, c);
    switch (id) {
    case 20:
        for (int i = 0; i < n; ++i) {
            // Keep every peak, evaluate the dB ratio just once per 8 frames,
            // and smooth gain at sample rate. The clock spans block boundaries.
            s->peak = fmaxf(s->peak, rackTonePeak(l[i], r[i]));
            if (++s->count == 8) {
                s->envelope = fmaxf(s->peak, s->envelope * s->release);
                s->target = s->envelope > s->threshold
                    ? powf(s->threshold / s->envelope, s->slope) : 1.f;
                s->peak = 0.f;
                s->count = 0;
            }
            s->gain += s->attack * (s->target - s->gain);
            l[i] *= s->gain;
            r[i] *= s->gain;
        }
        break;
    case 21:
        for (int i = 0; i < n; ++i) {
            float left = l[i] * s->drive, right = r[i] * s->drive;
            float peak = rackTonePeak(left, right);
            s->gain += s->release * (1.f - s->gain);
            // Leave one float epsilon for division/multiplication rounding.
            if (peak * s->gain > s->threshold)
                s->gain = (s->threshold * (1.f - FLT_EPSILON)) / peak;
            l[i] = left * s->gain;
            r[i] = right * s->gain;
        }
        break;
    case 22:
        for (int i = 0; i < n; ++i) {
            float peak = rackTonePeak(l[i], r[i]);
            // While held, a peak within 3 dB of the threshold renews the hold.
            int trigger = peak >= s->threshold * (s->count ? 0.7071f : 1.f);
            if (trigger || s->count) {
                s->count = trigger ? s->holdFrames : s->count - 1;
                s->gain += s->attack * (1.f - s->gain);
            } else {
                s->gain -= s->release * s->gain;
            }
            l[i] *= s->gain;
            r[i] *= s->gain;
        }
        break;
    case 23:
        for (int i = 0; i < n; ++i) {
            float left = rackToneTick(&s->first, &s->channel[0].first, l[i]);
            float right = rackToneTick(&s->first, &s->channel[1].first, r[i]);
            s->envelope = fmaxf(rackTonePeak(left, right), s->envelope * s->release);
            float reduction = s->envelope > s->threshold
                ? s->amount * (1.f - s->threshold / s->envelope) : 0.f;
            s->gain += s->attack * (reduction - s->gain);
            l[i] -= s->gain * left;
            r[i] -= s->gain * right;
        }
        break;
    case 24: case 25: case 26: case 27:
        for (int j = 0; j < 2; ++j) {
            float *samples = j ? r : l;
            for (int i = 0; i < n; ++i) {
                float x = samples[i];
                if (id == 25 || id == 26) x = rackToneDrive(x, s->drive);
                x = rackToneTick(&s->first, &s->channel[j].first, x);
                if (id == 27) x = rackToneDrive(x, s->drive);
                samples[i] = rackToneGuard(x);
            }
        }
        break;
    case 44: case 45:
        for (int j = 0; j < 2; ++j) {
            float *samples = j ? r : l;
            for (int i = 0; i < n; ++i)
                samples[i] = rackToneAmp(s, &s->channel[j], samples[i], id == 45);
        }
        break;
    default: return;
    }
    s->envelope = rackToneZap(s->envelope);
    s->gain = rackToneZap(s->gain);
    for (int j = 0; j < 2; ++j) {
        RackToneChannel *ch = &s->channel[j];
        ch->first.i1 = rackToneZap(ch->first.i1);
        ch->first.i2 = rackToneZap(ch->first.i2);
        ch->second.i1 = rackToneZap(ch->second.i1);
        ch->second.i2 = rackToneZap(ch->second.i2);
        ch->dc = rackToneZap(ch->dc);
        ch->tone = rackToneZap(ch->tone);
    }
}

#endif
