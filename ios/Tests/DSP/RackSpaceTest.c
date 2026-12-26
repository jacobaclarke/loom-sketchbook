// From repo root (no app or firmware build):
// clang -std=c11 -Wall -Wextra -Werror -O3 ios/Tests/DSP/RackSpaceTest.c -lm -o /tmp/space && /tmp/space --bench
// clang -std=c11 -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer ios/Tests/DSP/RackSpaceTest.c -lm -o /tmp/space-san && /tmp/space-san
#include "../../Sources/CLoomDSP/RackSpace.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { rate = 44100, frames = 4 * rate, slots = 16 };
static RackSpace isolated;
static RackSpace *const state = &isolated;
static float left[frames], right[frames], reference[frames], referenceR[frames];
static int effect, knobs[3];
static const char *names[] = {
    "Shimmer", "Rev reverb", "Ping pong", "Flanger", "Vibrato", "Rotary",
    "Width", "Granular", "Stutter", "Tape stop", "Reverse", "Freeze"
};

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "ID %d (%d,%d,%d) line %d failed: %s\n", effect, knobs[0], knobs[1], knobs[2], __LINE__, #test); \
    exit(EXIT_FAILURE); \
} } while (0)

static void clear(void) {
    memset(left, 0, sizeof(left));
    memset(right, 0, sizeof(right));
}

static void render(int id, int a, int b, int c, float bpm, int count, int mixed) {
    effect = id;
    knobs[0] = a; knobs[1] = b; knobs[2] = c;
    memset(state, 0, sizeof(*state));
    for (int i = 0; i < count;) {
        static const int sizes[] = {1, 7, 128, 39, 2, 113, 64};
        int n = mixed ? sizes[(i / 13 + i) % 7] : 128;
        if (i + n > count) n = count - i;
        rackSpace(state, id, a, b, c, bpm, left+i, right+i, n);
        i += n;
    }
}

static double energy(const float *x, int start, int stop) {
    double sum = 0;
    for (int i = start; i < stop; ++i) sum += (double)x[i] * x[i];
    return sum;
}

static double difference(const float *x, const float *y, int count) {
    double sum = 0;
    for (int i = 0; i < count; ++i) {
        double d = (double)x[i] - y[i];
        sum += d*d;
    }
    return sum;
}

static float peak(int count) {
    float p = 0.f;
    for (int i = 0; i < count; ++i) {
        CHECK(isfinite(left[i]) && isfinite(right[i]));
        p = fmaxf(p, fmaxf(fabsf(left[i]), fabsf(right[i])));
    }
    return p;
}

static float noise(uint32_t *seed) {
    *seed = *seed * 1664525u + 1013904223u;
    return (float)(*seed >> 8) * (1.f/8388608.f) - 1.f;
}

static void source(int count) {
    uint32_t seed = 76;
    for (int i = 0; i < count; ++i) {
        float t = (float)i / (float)rate;
        left[i] = .21f*sinf(1382.3f*t) + .08f*noise(&seed);
        right[i] = .17f*cosf(2111.1f*t) + .09f*noise(&seed);
    }
}

static void coverage(void) {
    const int count = 2 * rate;
    for (int id = 32; id <= 43; ++id) {
        clear();
        render(id, 64, 64, 64, 120.f, count, 1);
        CHECK(peak(count) == 0.f);
        left[0] = right[0] = .5f;
        render(id, 64, 64, 64, 120.f, count, 1);
        double impulse = energy(left, 0, count) + energy(right, 0, count);
        CHECK(impulse > 1.e-7 && impulse < 30.);
        source(count);
        render(id, 64, 64, 64, 120.f, count, 0);
        double e = energy(left, 0, count) + energy(right, 0, count);
        CHECK(e > 1. && e < count);
        CHECK(energy(left, 0, count) > .1 && energy(right, 0, count) > .1);
        memcpy(reference, left, sizeof(left));
        memcpy(referenceR, right, sizeof(right));
        source(count);
        render(id, 64, 64, 64, 120.f, count, 1);
        CHECK(difference(left, reference, count) + difference(right, referenceR, count) < 1.e-8*e);
        // Every knob must audibly affect a sustained stereo input.
        for (int k = 0; k < 3; ++k) {
            source(count);
            render(id, k == 0 ? 12 : 64, k == 1 ? 12 : 64, k == 2 ? 12 : 64, 120.f, count, 1);
            CHECK(difference(left, reference, count) + difference(right, referenceR, count) > .0001*e);
        }
        if (id != 32 && id != 38) {
            source(count);
            render(id, 64, 64, 64, 80.f, count, 1);
            CHECK(difference(left, reference, count) + difference(right, referenceR, count) > .001*e);
        }
        // Stress worst-case delay lengths, full-scale DC, alternating polarity
        // and independent noise at every corner of the control cube.
        float maxPeak = 0.f;
        for (int bits = 0; bits < 8; ++bits) {
            uint32_t seed = 43;
            for (int i = 0; i < frames; ++i) {
                left[i] = i < rate ? 1.f : noise(&seed);
                right[i] = i < rate ? ((i & 1) ? -1.f : 1.f) : noise(&seed);
            }
            render(id, bits & 1 ? 127 : 0, bits & 2 ? 127 : 0, bits & 4 ? 127 : 0,
                   bits & 1 ? 20.f : 400.f, frames, 1);
            maxPeak = fmaxf(maxPeak, peak(frames));
            CHECK(energy(left, 0, frames) + energy(right, 0, frames) > 1.);
        }
        CHECK(maxPeak < 3.f);
        printf("%d %-11s RMS %.4f  impulse energy %.5f  stress peak %.3f\n",
               id, names[id-32], sqrt(e/(2.*count)), impulse, (double)maxPeak);
    }
}

static void automation(void) {
    uint32_t seed = 0;
    for (int id = 32; id <= 43; ++id) {
        effect = id;
        source(frames);
        memset(state, 0, sizeof(*state));
        // Force the free-running counter to wrap during the test.
        state->pos = UINT32_MAX - 40000u;
        for (int i = 0; i < frames;) {
            int n = 1 + (int)(128.f*fabsf(noise(&seed)));
            if (n > 128) n = 128;
            if (i + n > frames) n = frames - i;
            for (int k = 0; k < 3; ++k) {
                (void)noise(&seed);
                knobs[k] = (int)(seed >> 25);
            }
            static const float tempos[] = {20.f, 400.f, 0.f, NAN, 117.37f};
            rackSpace(state, id, knobs[0], knobs[1], knobs[2], tempos[i%5], left+i, right+i, n);
            i += n;
        }
        CHECK(peak(frames) < 5.f);
    }
}

static double magnitude(const float *data, int start, int count, double cycles) {
    double re = 0., im = 0.;
    for (int i = 0; i < count; ++i) {
        double a = 6.283185307179586 * cycles * i;
        re += data[start+i] * cos(a);
        im += data[start+i] * sin(a);
    }
    return 2. * hypot(re, im) / count;
}

static void tone(int count, double cycles) {
    for (int i = 0; i < count; ++i)
        left[i] = right[i] = (float)(.2 * sin(6.283185307179586 * cycles * i));
}

static void verbs(void) {
    // Use a tone phase-coherent with the octave heads, compare at 2*f.
    double freq = 7./1024.;
    tone(frames, freq);
    render(32, 64, 0, 110, 120.f, frames, 1);
    double clean = magnitude(left, 98304, 65536, 2.*freq);
    tone(frames, freq);
    render(32, 64, 127, 110, 120.f, frames, 1);
    double shimmer = magnitude(left, 98304, 65536, 2.*freq);
    CHECK(shimmer > .005 && shimmer > clean*10.);
    clear();
    left[0] = right[0] = .5f;
    render(33, 64, 127, 120, 120.f, frames, 1);
    double early = energy(left, 0, rate);
    double late = energy(left, rate, 2*rate);
    CHECK(early > .001 && late > 1.e-5 && late < early);
    clear();
    left[0] = right[0] = .5f;
    render(33, 64, 0, 120, 120.f, frames, 1);
    CHECK(energy(left, rate, 2*rate) < late*.001);
}

static void delays(void) {
    for (int j = 1; j <= 2; ++j) {
        int d = j * 11025;
        clear();
        left[0] = right[0] = .5f;
        render(34, 64, 100, 127, 120.f/(float)j, 4*d, 1);
        CHECK(energy(left, 0, d) == 0. && energy(right, 0, 2*d) == 0.);
        CHECK(left[d] > .47f && right[2*d] > .3f && left[3*d] > .2f);
        CHECK(left[2*d] == 0.f && right[3*d] == 0.f);
        // Two unequal pulses must emerge in opposite order at the expected times.
        clear();
        left[d/4] = .3f; left[d/2] = .6f;
        render(42, 64, 0, 0, 120.f/(float)j, 4*d, 1);
        CHECK(left[2*d - 1 - d/2] == .6f && left[2*d - 1 - d/4] == .3f);
        CHECK(energy(right, 0, 4*d) == 0.);
    }
}

static void modulation(void) {
    clear();
    left[0] = .5f;
    render(35, 64, 0, 127, 120.f, rate, 1);
    CHECK(left[12] == .5f && left[24] > .3f && left[36] > .2f && left[0] == 0.f);
    tone(rate, .01);
    render(36, 64, 100, 0, 120.f, rate, 1);
    int shortest = rate, longest = 0, last = -1;
    for (int i = 1000; i < rate; ++i) {
        if (left[i-1] <= 0.f && left[i] > 0.f) {
            if (last > 0 && i-last < shortest) shortest = i-last;
            if (last > 0 && i-last > longest) longest = i-last;
            last = i;
        }
    }
    CHECK(shortest < 98 && longest > 102);
    for (int id = 37; id <= 38; ++id) {
        tone(rate, .01);
        memcpy(reference, left, sizeof(left));
        render(id, 64, 64, 64, 120.f, rate, 1);
        CHECK(difference(left, right, rate) > 10.);
        if (id == 38) {
            for (int i = 0; i < rate; ++i)
                CHECK(fabsf(.5f*(left[i] + right[i]) - reference[i]) < 1.e-6f);
        }
    }
}

static void sampling(void) {
    // At zero scatter, align the carrier to the hop to measure pitch exactly.
    double f = 3./352.;
    tone(rate, f);
    render(39, 0, 0, 127, 120.f, rate, 1);
    CHECK(magnitude(left, 1024, 35200, 2.*f) > .18);
    CHECK(magnitude(left, 1024, 35200, f) < .001);
    clear();
    left[101] = .4f;
    render(40, 64, 0, 64, 120.f, rate, 1);
    CHECK(left[101] == .4f && left[101+2756] == .4f && left[101+5512] == 0.f);
    tone(2*rate, .005);
    render(41, 127, 127, 127, 120.f, 2*rate, 1);
    CHECK(energy(left, 0, 20000) > 100. && energy(left, 22050, 44100) == 0.);
    CHECK(energy(left, 50000, 64000) > 100. && energy(left, 67000, 87000) > 100.);
    // Silence must not disarm Freeze. A later opposite-channel signal cannot
    // replace a captured loop, and zero drift must produce exact periodicity.
    clear();
    left[rate] = .4f;
    for (int i = rate+2000; i < 2*rate; ++i) right[i] = .7f;
    render(43, 0, 0, 0, 120.f, 2*rate, 1);
    CHECK(energy(right, 0, 2*rate) == 0. && energy(left, rate, 2*rate) > 2.);
    CHECK(difference(left+rate+3000, left+rate+3000+1764, 32000) == 0.);
}

// Interleave a different slot while comparing with the single-slot render.
// Guard samples catch writes past any legal block size, including n == 1.
static void isolation(void) {
    static RackSpace other;
    for (int id = 32; id <= 43; ++id) {
        source(rate);
        render(id, 64, 64, 64, 120.f, rate, 0);
        memcpy(reference, left, sizeof(left));
        memcpy(referenceR, right, sizeof(right));
        source(rate);
        memset(state, 0, sizeof(*state));
        memset(&other, 0, sizeof(other));
        for (int i = 0, n = 1; i < rate; n = n%128 + 1) {
            if (i + n > rate) n = rate - i;
            float x[130], y[130];
            x[0] = y[0] = x[n+1] = y[n+1] = -23.f;
            memcpy(x+1, left+i, (size_t)n*sizeof(float));
            memcpy(y+1, right+i, (size_t)n*sizeof(float));
            rackSpace(state, id, 64, 64, 64, 120.f, x+1, y+1, n);
            CHECK(x[0] == -23.f && x[n+1] == -23.f && y[0] == -23.f && y[n+1] == -23.f);
            CHECK(difference(x+1, reference+i, n) + difference(y+1, referenceR+i, n) < 1.e-7);
            rackSpace(&other, id, 127, 0, 96, 185.f, x+1, y+1, n);
            i += n;
        }
    }
}

static void benchmark(void) {
    static RackSpace bank[slots];
    const int blocks = 1024;
    source(128);
    double checksum = 0.;
    for (int type = 31; type <= 43; ++type) {
        memset(bank, 0, slots*sizeof(*bank));
        clock_t start = clock();
        for (int block = 0; block < blocks; ++block) {
            for (int k = 0; k < slots; ++k) {
                int id = type == 31 ? 32 + k%12 : type;
                float x[128], y[128];
                memcpy(x, left, sizeof(x)); memcpy(y, right, sizeof(y));
                rackSpace(bank+k, id, 64, 64, 64, 120.f, x, y, 128);
                checksum += x[(block+k)%128] + y[(block+2*k)%128];
            }
        }
        double seconds = (double)(clock() - start)/CLOCKS_PER_SEC;
        printf("16 x %-11s %6.2f us / 128 frames  %5.2f%% of one core\n",
               type == 31 ? "mixed" : names[type-32], seconds*1.e6/blocks,
               100.*seconds*rate/(blocks*128));
    }
    CHECK(isfinite(checksum) && checksum != 0.);
}

int main(int argc, char **argv) {
    printf("RackSpace: %zu bytes per slot\n", sizeof(RackSpace));
    CHECK(sizeof(RackSpace) < 1000000);
    coverage();
    isolation();
    automation();
    verbs();
    delays();
    modulation();
    sampling();
    puts("RackSpace signal checks passed");
    if (argc == 2 && strcmp(argv[1], "--bench") == 0) benchmark();
    return 0;
}
