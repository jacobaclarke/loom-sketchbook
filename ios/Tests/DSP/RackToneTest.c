// clang -std=c11 -O3 -ffp-contract=off ios/Tests/DSP/RackToneTest.c -lm -o /tmp/rack-tone && /tmp/rack-tone
// For sanitizers replace -O3 with -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all.
#include "../../Sources/CLoomDSP/RackTone.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: %s failed\n", __FILE__, __LINE__, #expr); exit(1); \
} } while (0)

enum { rate = 44100, block = 128, slots = 16 };
static const int ids[] = {20, 21, 22, 23, 24, 25, 26, 27, 44, 45};
enum { effects = sizeof(ids) / sizeof(ids[0]) };
_Static_assert(sizeof(RackTone) <= 1024, "Unexpected per-slot state growth");

static float sine(int frame, int hz) {
    return (float)sin((6.283185307179586 / rate) * frame * hz);
}

// Response to a constant linked input across arbitrary block boundaries.
static float level(RackTone *s, int id, int a, int b, int c, float x, int n) {
    float l[block], r[block], end = 0.f;
    while (n > 0) {
        int m = n > block ? block : n;
        for (int i = 0; i < m; ++i) { l[i] = -0.25f * x; r[i] = x; }
        rackTone(s, id, a, b, c, 120.f, l, r, m);
        for (int i = 0; i < m; ++i) {
            CHECK(fabsf(l[i] + 0.25f * r[i]) < 1.e-6f);
            if (id == 21) CHECK(fabsf(r[i]) <= 1.f);
        }
        end = r[m - 1];
        n -= m;
    }
    return end;
}

static void dynamics(void) {
    RackTone comp = {0}, slow = {0}, fast = {0};
    CHECK(level(&comp, 20, 64, 64, 64, 0.01f, 1024) == 0.01f);
    float out = level(&comp, 20, 64, 64, 64, 0.5f, 8192);
    double threshold = pow(10., (-48. + 48. * 64 / 127) / 20.);
    double expected = threshold * pow(0.5 / threshold, pow(16., -64. / 127));
    CHECK(fabs(out - expected) < 1.e-4);
    CHECK(level(&fast, 20, 64, 127, 0, 0.5f, 128) < 0.08f);
    CHECK(level(&slow, 20, 64, 127, 127, 0.5f, 128) > 0.45f);
    CHECK(level(&(RackTone){0}, 20, 0, 0, 64, 0.7f, 1024) == 0.7f);
    CHECK(level(&(RackTone){0}, 20, 127, 127, 0, 0.7f, 1024) == 0.7f);
    CHECK(level(&comp, 20, 64, 64, 64, 0.01f, rate) > 0.0099f);

    fast = slow = (RackTone){0};
    CHECK(fabsf(level(&fast, 21, 0, 0, 0, 2.f, 1) - 0.25118864f) < 1.e-6f);
    CHECK(fabsf(level(&slow, 21, 0, 127, 0, 2.f, 1) - 0.25118864f) < 1.e-6f);
    CHECK(level(&fast, 21, 0, 0, 0, 0.1f, 2205) > 0.099f);
    CHECK(level(&slow, 21, 0, 127, 0, 0.1f, 2205) < 0.025f);
    CHECK(level(&(RackTone){0}, 21, 127, 64, 127, 0.1f, 1) > 0.79f);
    CHECK(level(&(RackTone){0}, 21, 127, 64, 127, 1.f, 1) >= 0.99999f);

    RackTone gate = {0};
    CHECK(level(&gate, 22, 64, 127, 0, 0.001f, 512) == 0.f);
    CHECK(level(&gate, 22, 64, 127, 0, 0.1f, 512) > 0.099f);
    slow = fast = gate;
    CHECK(level(&gate, 22, 64, 127, 0, 0.001f, 11025) > 0.00099f);
    CHECK(level(&gate, 22, 64, 127, 0, 0.001f, 2205) < 1.e-7f);
    CHECK(level(&slow, 22, 64, 0, 127, 0.001f, 2205) > 0.00089f);
    CHECK(level(&fast, 22, 64, 0, 0, 0.001f, 2205) < 1.e-7f);
    CHECK(level(&(RackTone){0}, 22, 0, 0, 0, 0.001f, 512) > 0.00099f);
    printf("linked dynamics: 0.5 -> %.4f compressor, -12 dB ceiling, 250 ms gate hold OK\n", out);
}

// Steady-state RMS gain; all probes have integral periods in the last 200 ms.
static float response(int id, int a, int b, int c, int hz, float amplitude) {
    RackTone s = {0};
    float l[block], r[block];
    double power = 0., dc = 0.;
    const int window = rate / 5;
    for (int t = 0; t < 2 * window; t += block) {
        int n = 2 * window - t;
        if (n > block) n = block;
        for (int i = 0; i < n; ++i) { l[i] = amplitude * sine(t + i, hz); r[i] = 0.f; }
        rackTone(&s, id, a, b, c, 99.f, l, r, n);
        for (int i = 0; i < n; ++i) {
            CHECK(r[i] == 0.f);
            if (t + i < window) continue;
            power += (double)l[i] * l[i];
            dc += l[i];
        }
    }
    CHECK(fabs(dc / window) < 0.001);
    return (float)(sqrt(2. * power / window) / amplitude);
}

static void filters(void) {
    float ess = response(23, 64, 64, 127, 6000, 0.2f);
    CHECK(ess < 0.2f);
    CHECK(response(23, 64, 64, 127, 300, 0.2f) > 0.99f);
    CHECK(response(23, 64, 64, 0, 6000, 0.2f) == 1.f);
    CHECK(response(23, 64, 127, 127, 6000, 0.2f) == 1.f);
    CHECK(response(23, 0, 64, 127, 6000, 0.2f) > 0.85f);
    // The quiet channel alone would be below threshold. Both channels must
    // receive the same band reduction when the loud side triggers it.
    RackTone linked = {0};
    float l[block], r[block];
    for (int j = 0; j < 20; ++j) {
        for (int i = 0; i < block; ++i) {
            l[i] = 0.2f * sine(j * block + i, 6000);
            r[i] = -l[i] / 32.f;
        }
        rackTone(&linked, 23, 64, 64, 127, 120.f, l, r, block);
        for (int i = 0; i < block; ++i) CHECK(fabsf(l[i] + 32.f * r[i]) < 1.e-6f);
    }
    float boost = response(24, 64, 127, 64, 820, 0.08f);
    float cut = response(24, 64, 0, 64, 820, 0.08f);
    CHECK(fabsf(boost - 5.6234f) < 0.01f && fabsf(boost * cut - 1.f) < 0.001f);
    CHECK(response(24, 64, 64, 64, 820, 0.08f) == 1.f);
    CHECK(response(24, 64, 127, 0, 1650, 0.08f) > 3.f);
    CHECK(response(24, 64, 127, 127, 1650, 0.08f) < 1.15f);
    CHECK(response(24, 127, 127, 64, 820, 0.08f) < 1.01f);
    for (int id = 25; id <= 26; ++id) {
        int pass = id == 25 ? 6000 : 80, stop = id == 25 ? 80 : 6000;
        CHECK(response(id, 64, 64, 0, pass, 0.08f) > 0.98f);
        CHECK(response(id, 64, 64, 0, stop, 0.08f) < 0.02f);
        CHECK(response(id, 64, 64, 127, pass, 0.08f) > 3.f);
        CHECK(response(id, 64, 127, 0, 620, 0.08f) > 2.9f);
        CHECK(response(id, 64, 0, 0, 620, 0.08f) < 0.55f);
        CHECK(response(id, id == 25 ? 0 : 127, 64, 0, stop, 0.08f) > 0.98f);
    }
    CHECK(response(27, 127, 127, 0, 100, 0.08f) > 5.f);
    CHECK(response(27, 0, 127, 0, 100, 0.08f) < 1.1f);
    CHECK(response(27, 64, 127, 0, 4000, 0.08f) < 1.01f);
    CHECK(response(27, 64, 0, 0, 100, 0.08f) == 1.f);
    CHECK(response(27, 64, 0, 127, 100, 0.08f) > 3.f);
    printf("de-esser at 6 kHz: %.2f dB; bell at 820 Hz: %+.2f/%+.2f dB; HP/LP and shelf OK\n",
           20. * log10(ess), 20. * log10(boost), 20. * log10(cut));
}

static void amplifiers(void) {
    for (int id = 44; id <= 45; ++id) {
        float clean = response(id, 0, 64, 64, 400, 0.05f);
        float hot = response(id, 127, 64, 64, 400, 0.05f);
        CHECK(hot > 5.f * clean);
        CHECK(response(id, 127, 64, 64, 400, 0.9f) < 1.5f);
    }
    CHECK(response(44, 64, 127, 64, 400, 0.05f) < 0.8f * response(44, 64, 64, 64, 400, 0.05f));
    CHECK(response(44, 0, 64, 127, 6000, 0.1f) > 8.f * response(44, 0, 64, 0, 6000, 0.1f));
    CHECK(response(45, 0, 127, 64, 3000, 0.1f) > 2.f * response(45, 0, 0, 64, 3000, 0.1f));
    CHECK(response(45, 0, 64, 0, 6000, 0.1f) > 3.f * response(45, 0, 64, 127, 6000, 0.1f));
    puts("tube and amp: saturation, tone, bias/DC rejection and cabinet roll-off OK");
}

static float noise(uint32_t *seed) {
    *seed = 1664525u * *seed + 1013904223u;
    return (float)(*seed >> 8) * (1.f / 8388608.f) - 1.f;
}

static void stress(void) {
    const int knobs[] = {0, 64, 127};
    uint32_t seed = 7;
    float peak = 0.f;
    for (int k = 0; k < effects; ++k) {
        int id = ids[k];
        RackTone s = {0}, split = {0};
        float l[block] = {0}, r[block] = {0}, left[block], right[block];
        rackTone(&s, id, 64, 64, 64, 120.f, l, r, block);
        for (int i = 0; i < block; ++i) CHECK(l[i] == 0.f && r[i] == 0.f);
        split = s;
        // All 27 corners/centers, then rapid live modulation, never resetting.
        for (int run = 0; run < 27 * 16 + 512; ++run) {
            int p = run < 27 * 16 ? run / 16 : (run * 17) % 27;
            int a = knobs[p % 3], b = knobs[p / 3 % 3], c = knobs[p / 9];
            for (int i = 0; i < block; ++i) {
                l[i] = run % 16 == 0 ? (i == 0 ? 1.f : 0.f) : noise(&seed);
                r[i] = (run & 1) ? noise(&seed) : 0.5f * sine(i, 9200);
            }
            memcpy(left, l, sizeof l); memcpy(right, r, sizeof r);
            rackTone(&s, id, a, b, c, 120.f, l, r, block);
            int n = 1 + run % 127;
            rackTone(&split, id, a, b, c, 60.f, right, left, n);
            rackTone(&split, id, a, b, c, 60.f, right + n, left + n, block - n);
            double d = (127 - a) / 127.;
            double ceiling = id == 21 ? pow(10., -0.6 * d * d) : 4.;
            for (int i = 0; i < block; ++i) {
                CHECK(isfinite(l[i]) && isfinite(r[i]));
                CHECK(fabsf(left[i] - l[i]) < 1.e-5f && fabsf(right[i] - r[i]) < 1.e-5f);
                peak = fmaxf(peak, fmaxf(fabsf(l[i]), fabsf(r[i])));
                CHECK(peak <= 4.f);
                CHECK(fmaxf(fabsf(l[i]), fabsf(r[i])) <= ceiling + 1.e-6);
            }
        }
        // Low-frequency, high-Q tails must decay even after a hot impulse.
        for (int j = 0; j < 3 * rate; j += block) {
            memset(l, 0, sizeof l); memset(r, 0, sizeof r);
            if (j == 0) { l[0] = 2.f; r[0] = -2.f; }
            rackTone(&s, id, 0, 127, 127, 120.f, l, r, block);
        }
        for (int i = 0; i < block; ++i) CHECK(fabsf(l[i]) + fabsf(r[i]) < 1.e-6f);
    }
    printf("0/64/127 controls, automation, swaps, splits 1..128 and tails: peak %.4f\n", peak);
}

// Independent input per slot (not a cascade that quickly converges to silence).
static void benchmark(void) {
    uint32_t seed = 77;
    float dry[slots][2][block], l[block], r[block];
    for (int j = 0; j < slots; ++j)
        for (int i = 0; i < block; ++i) {
            dry[j][0][i] = 0.5f * noise(&seed);
            dry[j][1][i] = 0.5f * noise(&seed);
        }
    const int blocks = (rate + block - 1) / block;
    printf("%zu bytes/slot; CPU ms per audio second, 16 slots (128 frames):\n", sizeof(RackTone));
    for (int k = 0; k <= effects; ++k) {
        RackTone states[slots] = {0};
        double sum = 0.;
        clock_t start = clock();
        for (int frame = 0; frame < blocks; ++frame) {
            for (int j = 0; j < slots; ++j) {
                int id = k == effects ? ids[j % effects] : ids[k];
                memcpy(l, dry[j][0], sizeof l); memcpy(r, dry[j][1], sizeof r);
                rackTone(&states[j], id, 64, id == 24 ? 89 : 64, 64, 120.f, l, r, block);
                sum += l[frame % block] + r[(frame * 7) % block];
            }
        }
        double ms = 1000. * (clock() - start) / CLOCKS_PER_SEC * rate / (blocks * block);
        CHECK(isfinite(sum) && sum != 0.);
        if (k == effects) printf("mixed: %.2f ms\n", ms);
        else printf("%d: %.2f ms  ", ids[k], ms);
    }
}

int main(void) {
    dynamics();
    filters();
    amplifiers();
    stress();
    benchmark();
    return 0;
}
