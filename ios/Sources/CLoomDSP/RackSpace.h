// Private, 44.1 kHz stereo wet processors. Zero the slot on an ID change.
#ifndef LOOM_RACK_SPACE_H
#define LOOM_RACK_SPACE_H

#include <math.h>
#include <stdint.h>

typedef struct { float l, r; } RackSpaceFrame;
typedef struct {
    int age, attack, release;
    float delay, slope, pan;
} RackSpaceGrain;

typedef struct {
    RackSpaceFrame line[65536];
    uint32_t pos;
    RackSpaceFrame low;
    float phase, rotor, delay, depth, shape;

    // Reverse reverb needs both the tank and the full reverse history.
    float tank[4][4096], diffuser[4][512], damp[4], scale;
    RackSpaceFrame octave[2048];

    int age, span, previous, fade;
    RackSpaceGrain grain[2];
    uint32_t random;
    int next, countdown;
    int repeats, slice, stage;
    int captured, frozen;
    float play, cloud;
} RackSpace;

static inline RackSpaceFrame rackSpAdd(RackSpaceFrame a, RackSpaceFrame b) {
    return (RackSpaceFrame){a.l + b.l, a.r + b.r};
}
static inline RackSpaceFrame rackSpGain(RackSpaceFrame x, float k) {
    return (RackSpaceFrame){x.l * k, x.r * k};
}
static inline RackSpaceFrame rackSpMix(RackSpaceFrame a, RackSpaceFrame b, float k) {
    return (RackSpaceFrame){a.l + k * (b.l - a.l), a.r + k * (b.r - a.r)};
}
static inline float rackSpClean(float x) {
    return fabsf(x) < 1.e-20f ? 0.f : x;
}
// Unity slope for ordinary signals; bound feedback writes even on DC.
static inline float rackSpLimit(float x) {
    float over = fmaxf(0.f, fabsf(x) - .8f);
    return rackSpClean(x / (1.f + .65f * over));
}
static inline RackSpaceFrame rackSpSafe(RackSpaceFrame x) {
    return (RackSpaceFrame){rackSpLimit(x.l), rackSpLimit(x.r)};
}
static inline RackSpaceFrame rackSpFilter(RackSpace *s, RackSpaceFrame x, float alpha) {
    RackSpaceFrame y = rackSpMix(s->low, x, alpha);
    s->low = (RackSpaceFrame){rackSpClean(y.l), rackSpClean(y.r)};
    return s->low;
}
static inline RackSpaceFrame rackSpAt(const RackSpace *s, uint32_t back) {
    return s->line[(s->pos - back) & 65535u];
}
static inline RackSpaceFrame rackSpRead(const RackSpace *s, float back) {
    uint32_t i = (uint32_t)back;
    return rackSpMix(rackSpAt(s, i), rackSpAt(s, i + 1), back - (float)i);
}
static inline void rackSpPush(RackSpace *s, RackSpaceFrame x) {
    s->line[s->pos++ & 65535u] = x;
}
static inline float rackSpWrap(float p) { return p >= 1.f ? p - 1.f : p; }
// Parabolic sine approximation, phase in cycles.
static inline float rackSpWave(float p) {
    float x = 2.f * rackSpWrap(p) - 1.f;
    float y = 4.f * x * (fabsf(x) - 1.f);
    return y * (.775f + .225f * fabsf(y));
}
static inline float rackSpEase(float t) { return t * t * (3.f - 2.f * t); }
static inline float rackSpSlew(float *value, float target) {
    if (*value == 0.f || fabsf(*value - target) < .00003f * target) *value = target;
    else *value += .003f * (target - *value);
    return *value;
}
// Fractions of a quarter note; the middle detent is an eighth note.
static inline int rackSpTime(float beat, int knob, int cap) {
    static const float beats[8] = { .0625f, .125f, 1.f/6.f, .25f, .5f, .75f, 1.f, 1.5f };
    int frames = (int)(beat * beats[knob >> 4] + .5f);
    return frames > cap ? cap : frames;
}

// Backwards heads read two samples farther into history per frame. Latch
// length on the hop, retaining the previous head through the splice. For
// reverse reverb the heads overlap by 50% for a continuous swelling bed.
static inline RackSpaceFrame rackSpReverse(RackSpace *s, int hop, float overlap) {
    if (!s->span || s->age >= s->span) {
        s->previous = s->span;
        s->age = 0;
        s->span = hop;
        int shorter = s->previous < hop ? s->previous : hop;
        s->fade = (int)(overlap * (float)shorter);
    }
    uint32_t back = 1u + 2u * (uint32_t)s->age;
    RackSpaceFrame y = rackSpAt(s, back);
    if (s->age < s->fade) {
        float f = (float)s->age / (float)s->fade;
        y = rackSpMix(rackSpAt(s, back + 2u * (uint32_t)s->previous), y, rackSpEase(f));
    }
    ++s->age;
    return y;
}

static inline float rackSpDiffuse(RackSpace *s, int path, int len, float x) {
    float *line = s->diffuser[path];
    float y = line[(s->pos - (uint32_t)len) & 511u] - .58f * x;
    line[s->pos & 511u] = rackSpClean(x + .58f * y);
    return y;
}
static inline float rackSpTank(RackSpace *s, int path, float delay, float tone) {
    uint32_t d = (uint32_t)delay, p = s->pos - d;
    float *line = s->tank[path];
    float x = line[p & 4095u];
    x += (delay - (float)d) * (line[(p - 1u) & 4095u] - x);
    s->damp[path] = rackSpClean(s->damp[path] + tone * (x - s->damp[path]));
    return s->damp[path];
}
// Two half-window-offset read heads at 2x speed, triangular crossfade.
static inline RackSpaceFrame rackSpOctave(RackSpace *s, RackSpaceFrame x) {
    uint32_t p = s->pos & 2047u, head = (2u * p) & 2047u;
    float w = 1.f - fabsf((float)p / 1024.f - 1.f);
    RackSpaceFrame up = rackSpMix(s->octave[head ^ 1024u], s->octave[head], w);
    s->octave[p] = x;
    return up;
}
// Change taps by crossfade rather than sweeping through the entire history
// when a division changes. Queue any newer target until the splice finishes.
static inline RackSpaceFrame rackSpEcho(RackSpace *s, int target) {
    if (!s->span) s->span = target;
    if (!s->fade && target != s->span) {
        s->previous = s->span;
        s->span = target;
        s->fade = 512;
    }
    RackSpaceFrame y = rackSpAt(s, (uint32_t)s->span);
    if (s->fade) {
        y = rackSpMix(y, rackSpAt(s, (uint32_t)s->previous), (float)s->fade / 512.f);
        --s->fade;
    }
    return y;
}

static void rackSpVerb(RackSpace *s, int reverse, int hop, float size, float amount,
                       float tone, float *l, float *r, int n) {
    float shift = reverse ? 0.f : amount;
    float regen = reverse ? .32f + .63f * amount : .72f + .2f * size - .15f * shift;
    float target = reverse ? 1.f : .42f + size;
    for (int i = 0; i < n; ++i) {
        float k = rackSpSlew(&s->scale, target);
        float a = rackSpTank(s, 0, 1429.f*k, tone);
        float b = rackSpTank(s, 1, 1873.f*k, tone);
        float c = rackSpTank(s, 2, 2381.f*k, tone);
        float d = rackSpTank(s, 3, 2801.f*k, tone);
        RackSpaceFrame y = { .5f*(a + c), .5f*(b - d) };
        RackSpaceFrame up = {0};
        if (!reverse) {
            up = rackSpGain(rackSpOctave(s, y), shift);
            y = rackSpAdd(y, rackSpGain(up, .65f));
        }
        float x = rackSpDiffuse(s, 2, 431, rackSpDiffuse(s, 0, 173, l[i]));
        float z = rackSpDiffuse(s, 3, 509, rackSpDiffuse(s, 1, 227, r[i]));
        x = .48f*x + .19f*up.l;
        z = .48f*z + .19f*up.r;
        // Normalized Hadamard feedback matrix (energy preserving before damping).
        float g = .5f * regen;
        uint32_t p = s->pos & 4095u;
        s->tank[0][p] = rackSpLimit(x + g*(a + b + c + d));
        s->tank[1][p] = rackSpLimit(z + g*(a - b + c - d));
        s->tank[2][p] = rackSpLimit(x + g*(a + b - c - d));
        s->tank[3][p] = rackSpLimit(-z + g*(a - b - c + d));
        if (reverse) {
            RackSpaceFrame out = rackSpReverse(s, hop, 1.f);
            rackSpPush(s, y);
            y = out;
        } else ++s->pos;
        l[i] = y.l;
        r[i] = y.r;
    }
}

static inline float rackSpDrive(float x, float drive) {
    return (1.f + .7f * drive) * x / (1.f + drive * fabsf(x));
}
static void rackSpMod(RackSpace *s, int id, float speed, float depthTarget, float thirdTarget,
                      float *l, float *r, int n) {
    if (!s->pos) {
        s->depth = depthTarget;
        s->shape = thirdTarget;
    }
    for (int i = 0; i < n; ++i) {
        RackSpaceFrame x = {l[i], r[i]}, y;
        s->depth = rackSpClean(s->depth + .003f*(depthTarget - s->depth));
        s->shape = rackSpClean(s->shape + .003f*(thirdTarget - s->shape));
        float depth = s->depth, third = s->shape;
        float p = s->phase, wave = rackSpWave(p);
        s->phase = rackSpWrap(p + speed);
        if (id == 35) {
            // Comb cancellation comes from the rack's parallel dry path.
            y.l = rackSpRead(s, 12.f + depth*154.f*(1.f + wave)).l;
            y.r = rackSpRead(s, 12.f + depth*154.f*(1.f + rackSpWave(p + .25f))).r;
            x = rackSpSafe(rackSpAdd(x, rackSpGain(rackSpFilter(s, y, .81f), .9f*third)));
        } else if (id == 36) {
            float tri = 1.f - 4.f*fabsf(rackSpWrap(p + .25f) - .5f);
            float shape = third < .5f ? wave + 2.f*third*(tri - wave)
                : rackSpDrive(tri, (third - .5f)*12.f);
            y = rackSpRead(s, 2.f + depth*147.f*(1.f + shape));
        } else {
            // Slower bass drum and fast treble horn with quadrature AM/Doppler.
            x.l = rackSpDrive(x.l, 5.f*third*third);
            x.r = rackSpDrive(x.r, 5.f*third*third);
            RackSpaceFrame bass = rackSpFilter(s, x, .105f);
            RackSpaceFrame horn = {x.l - bass.l, x.r - bass.r};
            float pan = depth * rackSpWave(p + .25f);
            float drum = depth * rackSpWave(s->rotor);
            float dpan = depth * rackSpWave(s->rotor + .25f);
            s->rotor = rackSpWrap(s->rotor + .73f*speed);
            // Keep the two bands separate in disjoint regions of the ring.
            y.l = (1.f + .58f*pan)*rackSpRead(s, 33.f + 30.f*depth*wave).l
                + (1.f + .32f*dpan)*rackSpRead(s, 290.f + 16.f*drum).l;
            y.r = (1.f - .58f*pan)*rackSpRead(s, 33.f - 30.f*depth*wave).r
                + (1.f - .32f*dpan)*rackSpRead(s, 290.f - 16.f*drum).r;
            s->line[(s->pos - 257u) & 65535u] = bass;
            x = horn;
        }
        rackSpPush(s, x);
        l[i] = y.l;
        r[i] = y.r;
    }
}

static void rackSpWidth(RackSpace *s, float width, float delay, float bass,
                        float *l, float *r, int n) {
    for (int i = 0; i < n; ++i) {
        RackSpaceFrame x = {l[i], r[i]}, band = rackSpFilter(s, x, .004f + .06f*bass*bass);
        float mid = .5f * (x.l + x.r);
        float high = mid - .5f*(band.l + band.r);
        float side = .5f * ((x.l - x.r) - (band.l - band.r));
        // Delayed high mid adds width to mono. Opposite polarity keeps the sum intact.
        float tap = rackSpRead(s, rackSpSlew(&s->delay, delay)).l;
        float spread = rackSpLimit(width * (1.85f*side + .85f*tap));
        rackSpPush(s, (RackSpaceFrame){high, 0.f});
        l[i] = mid + spread;
        r[i] = mid - spread;
    }
}

// A pair of 50%-overlapped stereo grains. Each start latches pitch, duration,
// position and pan. Reading faster than real time needs extra initial history.
static void rackSpGranular(RackSpace *s, int hop, float scatter, float pitch,
                           float *l, float *r, int n) {
    for (int i = 0; i < n; ++i) {
        if (!s->countdown) {
            RackSpaceGrain *g = &s->grain[s->next];
            s->random = s->random * 1664525u + 1013904223u;
            float random = (float)(s->random >> 8) * (1.f/16777216.f);
            g->age = 0;
            // Complement the other head's release even if size changes mid-grain.
            int last = s->grain[s->next ^ 1].release;
            g->attack = last ? last : hop;
            g->release = hop;
            g->delay = 2.f + .5f*(float)hop + (float)(g->attack + hop)*fmaxf(0.f, pitch - 1.f)
                     + scatter*random*13230.f;
            g->slope = 1.f - pitch;
            g->pan = (random - .5f)*scatter;
            s->next ^= 1;
            s->countdown = g->attack;
        }
        --s->countdown;
        RackSpaceFrame y = {0};
        for (int j = 0; j < 2; ++j) {
            RackSpaceGrain *g = &s->grain[j];
            if (g->age >= g->attack + g->release) continue;
            float t = (float)g->age;
            float w = rackSpEase(g->age < g->attack ? t/(float)g->attack
                                      : 1.f - (float)(g->age - g->attack)/(float)g->release);
            RackSpaceFrame v = rackSpRead(s, g->delay + t*g->slope);
            y.l += w * v.l * (1.f + g->pan);
            y.r += w * v.r * (1.f - g->pan);
            ++g->age;
        }
        rackSpPush(s, (RackSpaceFrame){l[i], r[i]});
        l[i] = y.l;
        r[i] = y.r;
    }
}

static void rackSpStutter(RackSpace *s, int period, int repeats, float fade,
                          float *l, float *r, int n) {
    for (int i = 0; i < n; ++i) {
        if (!s->span) {
            s->span = period;
            s->repeats = repeats;
            s->slice = 0;
            s->fade = 8 + (int)(fade*fade*.44f*(float)period);
        }
        // First pass records and auditions a slice, then ignores live input.
        if (!s->slice) s->line[s->age] = (RackSpaceFrame){l[i], r[i]};
        RackSpaceFrame y = s->line[s->age];
        int fromEnd = s->span - 1 - s->age;
        // Smooth the splice rather than multiplying the downbeat transient by zero.
        if (!s->age) s->low = (RackSpaceFrame){0};
        if (s->age < 32) y = rackSpFilter(s, y, .15f + .85f*(float)s->age/32.f);
        if (fromEnd < s->fade) y = rackSpGain(y, rackSpEase((float)fromEnd / (float)s->fade));
        if (++s->age == s->span) {
            s->age = 0;
            if (++s->slice == s->repeats) s->span = 0;
        }
        l[i] = y.l;
        r[i] = y.r;
    }
}

// Repeating brake, stopped, spin-up and one beat at speed. Re-anchor under
// silence, then splice to the running transport near the end of spin-up.
static void rackSpTape(RackSpace *s, int brake, int hold, int spin, int beat,
                       float *l, float *r, int n) {
    for (int i = 0; i < n; ++i) {
        if (!s->span) {
            if (s->stage == 1 && !hold) s->stage = 2;
            s->span = s->stage == 0 ? brake : s->stage == 1 ? hold : s->stage == 2 ? spin : beat;
            s->age = 0;
        }
        float t = (float)s->age / (float)s->span;
        RackSpaceFrame y = {0};
        if (s->stage == 0 || s->stage == 2) {
            float speed = s->stage == 0 ? 1.f - t : t;
            float lag = (float)s->age * (s->stage == 0 ? .5f*t : 1.f - .5f*t);
            y = rackSpGain(rackSpRead(s, 1.f + lag), rackSpEase(fminf(1.f, speed*5.f)));
            if (s->stage == 2 && t > .85f)
                y = rackSpMix(y, rackSpAt(s, 1), rackSpEase((t - .85f) / .15f));
        } else if (s->stage == 3) y = rackSpAt(s, 1);
        if (++s->age == s->span) {
            s->stage = (s->stage + 1) & 3;
            s->span = 0;
        }
        rackSpPush(s, (RackSpaceFrame){l[i], r[i]});
        l[i] = y.l;
        r[i] = y.r;
    }
}

static inline RackSpaceFrame rackSpLoop(RackSpace *s, float p) {
    int i = (int)p;
    float f = p - (float)i;
    RackSpaceFrame y = rackSpMix(s->line[i], s->line[i+1], f);
    if (i < s->fade) {
        int tail = i + s->span;
        RackSpaceFrame old = rackSpMix(s->line[tail], s->line[tail+1], f);
        y = rackSpMix(old, y, rackSpEase(p / (float)s->fade));
    }
    return y;
}
// Wait for a signal, capture once and hold until slot reset. Pad the head so
// the overlap doesn't remove the attack. Smear blends a detuned, diffused copy.
static void rackSpFreeze(RackSpace *s, int window, float drift, float smear,
                         float *l, float *r, int n) {
    for (int i = 0; i < n; ++i) {
        RackSpaceFrame y = {0};
        if (!s->frozen) {
            if (!s->captured && fabsf(l[i]) + fabsf(r[i]) > .00001f) {
                s->fade = window < 6144 ? window / 24 : 256;
                s->captured = s->fade;
            }
            if (s->captured) {
                s->line[s->captured++] = (RackSpaceFrame){l[i], r[i]};
                if (s->captured >= window + s->fade + 1) {
                    s->frozen = 1;
                    s->cloud = .4f*(float)window;
                }
            }
        } else {
            int available = s->captured - s->fade - 1;
            s->span = window < available ? window : available;
            if (s->play >= (float)s->span) s->play = 0.f;
            if (s->cloud >= (float)s->span) s->cloud = 0.f;
            RackSpaceFrame copy = rackSpLoop(s, s->cloud);
            copy.l = rackSpDiffuse(s, 0, 347, copy.l);
            copy.r = rackSpDiffuse(s, 1, 461, copy.r);
            y = rackSpMix(rackSpLoop(s, s->play), copy, .75f*smear);
            float wobble = .075f * drift * rackSpWave(s->phase);
            s->phase = rackSpWrap(s->phase + .37f/44100.f);
            s->play += 1.f + wobble;
            s->cloud += 1.f - wobble - .037f*smear;
            if (s->play >= (float)s->span) s->play -= (float)s->span;
            if (s->cloud >= (float)s->span) s->cloud -= (float)s->span;
            ++s->pos;
        }
        l[i] = y.l;
        r[i] = y.r;
    }
}

static void rackSpace(RackSpace *s, int id, int a, int b, int c, float bpm,
                      float *l, float *r, int n) {
    float u = (float)a/127.f, v = (float)b/127.f, w = (float)c/127.f;
    if (!(bpm >= 20.f && bpm <= 400.f)) bpm = 120.f;
    float beat = 2646000.f / bpm;
    float tone = .07f + .9f*w*w;
    switch (id) {
    case 32: case 33: // Shimmer / reverse reverb
        rackSpVerb(s, id == 33, rackSpTime(beat*.5f, a, 16383), u, v, tone, l, r, n);
        break;
    case 34: { // Ping pong: launch mid left, retain some difference on the right.
        int time = rackSpTime(beat, a, 65534);
        for (int i = 0; i < n; ++i) {
            RackSpaceFrame y = rackSpFilter(s, rackSpEcho(s, time), tone);
            RackSpaceFrame x = {.5f*(l[i]+r[i]) + .92f*v*y.r, .2f*(r[i]-l[i]) + .92f*v*y.l};
            rackSpPush(s, rackSpSafe(x));
            l[i] = y.l;
            r[i] = y.r;
        }
        break;
    }
    case 35: case 36: case 37: { // Flanger, vibrato and rotary: cycles per beat
        float cycles = id == 35 ? .03125f + 1.97f*u*u : .25f + 6.f*u*u;
        rackSpMod(s, id, cycles/beat, v, w, l, r, n);
        break;
    }
    case 38: // Stereo widen: side gain, Haas delay, mono bass crossover
        rackSpWidth(s, u, 44.f + 1102.f*v*v, w, l, r, n);
        break;
    case 39: // Granular: size, scatter, continuous -12..+12 semitones
        rackSpGranular(s, (int)fminf(8820.f, 352.f + beat*.22f*u*u), v,
                       exp2f(((float)c - 64.f) / (c < 64 ? 64.f : 63.f)), l, r, n);
        break;
    case 40: // Stutter: subdivision, 2..9 passes per slice, release fade
        rackSpStutter(s, rackSpTime(beat*.5f, 127-a, 65535), 2 + b/16, w, l, r, n);
        break;
    case 41: // Tape stop: brake, silent hold and return in fractions of a beat
        rackSpTape(s, (int)fminf(126000.f, beat*(.125f + .875f*u)), (int)(beat*v),
                   (int)fminf(126000.f, beat*(.125f + .875f*w)), (int)(beat + .5f), l, r, n);
        break;
    case 42: { // Reverse: hop, regeneration and splice width
        // Half a second stays on-grid at 60/120 BPM. The longest splice
        // still fits: 2 * 22050 * 1.47 < 65536, including the outgoing head.
        int hop = rackSpTime(beat, a, 22050);
        for (int i = 0; i < n; ++i) {
            RackSpaceFrame y = rackSpReverse(s, hop, .01f + .46f*w*w);
            RackSpaceFrame x = {l[i], r[i]};
            rackSpPush(s, rackSpSafe(rackSpAdd(x, rackSpGain(y, .87f*v))));
            l[i] = y.l;
            r[i] = y.r;
        }
        break;
    }
    case 43: // Freeze: window (bounded by capture), pitch drift and diffusion
        rackSpFreeze(s, (int)fminf(55000.f, 1764.f + beat*1.5f*u*u), v, w, l, r, n);
        break;
    }
}

#endif
