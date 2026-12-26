// From the repository root:
// clang -std=c11 -Wall -Wextra -Werror -O3 ios/Tests/DSP/RackVocalTest.c -lm -o /tmp/rack-vocal-test && /tmp/rack-vocal-test
// clang -std=c11 -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all ios/Tests/DSP/RackVocalTest.c -lm -o /tmp/rack-vocal-san && /tmp/rack-vocal-san
#include "../../Sources/CLoomDSP/RackVocal.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { rate = 44100, slots = 16 };
static const double tau = 6.283185307179586;
static RackVocal state[slots];
static float left[rate], right[rate], origL[rate], origR[rate];
static uint32_t seed = 14;
static int failures;

#define CHECK(pred) do { if (!(pred)) { \
    fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #pred); ++failures; \
} } while (0)

static float noise(void) {
    seed = 1664525u * seed + 1013904223u;
    return (seed >> 8) * (1.f / 8388608.f) - 1.f;
}

static void render(int id, int a, int b, int c, int variable) {
    memset(state, 0, sizeof(state[0]));
    memcpy(left, origL, sizeof(left));
    memcpy(right, origR, sizeof(right));
    for (int i = 0; i < rate;) {
        int n = variable ? 1 + ((i*43 + 31) % 128) : 128;
        if (i + n > rate) n = rate - i;
        rackVocal(state, id, a, b, c, 120, left+i, right+i, n);
        i += n;
    }
}

static double rms(const float *x, int n) {
    double sum = 0;
    for (int i = 0; i < n; ++i) sum += x[i]*x[i];
    return sqrt(sum / n);
}

// Independent of the detector: count and interpolate complete rising cycles.
static double pitch(const float *x, int n) {
    double first = 0, last = 0;
    int crossings = 0;
    for (int i = 1; i < n; ++i) {
        if (x[i-1] <= 0 && x[i] > 0) {
            last = i - x[i]/(x[i] - x[i-1]);
            if (!crossings++) first = last;
        }
    }
    return crossings > 1 ? rate * (crossings - 1) / (last-first) : 0;
}

// Coherent amplitude at one frequency. The formant fixture and analysis
// window are exact multiples of the fundamental, avoiding FFT-bin rounding.
static double amplitude(const float *x, int n, double hz) {
    double re = 0, im = 0, s = 0, c = 1;
    double ds = sin(tau*hz/rate), dc = cos(tau*hz/rate);
    for (int i = 0; i < n; ++i) {
        re += c*x[i]; im += s*x[i];
        double next = s*dc + c*ds;
        c = c*dc - s*ds; s = next;
    }
    return 2*hypot(re,im)/n;
}

static void testPitch(int id, int a, int b, int c, double input, double expected, int rich) {
    for (int i = 0; i < rate; ++i) {
        double t = tau * i * input / rate;
        origL[i] = (float)(.45*sin(t) + rich*(.09*sin(2*t) + .06*sin(3*t) + .04*sin(5*t)));
        origR[i] = -origL[i]; // mono-sum detectors fail here
    }
    render(id,a,b,c,1);
    const int n = rate/2;
    double hz = pitch(left+n,n), cents = 1200*log2(hz/expected);
    double level = rms(left+n,n);
    double purity = amplitude(left+n,n,hz) / (sqrt(2)*level);
    printf("%d %3d/%3d/%3d  %7.2f -> %8.3f Hz (target %8.3f, %+6.3f cents)  fundamental %.4f\n",
           id,a,b,c,input,hz,expected,cents,purity);
    CHECK(fabs(cents) < 1.0);
    CHECK(level > .18 && level < .42);
    CHECK(purity > (rich ? .94 : .995));
    for (int i = 0; i < rate; ++i) if (left[i] != -right[i]) { CHECK(0 && "stereo coherence"); break; }
}

static void testControls(void) {
    for (int i = 0; i < rate; ++i) origL[i] = origR[i] = (float)(.45*sin(tau*432*i/rate));
    render(28,127,0,64,1);
    double slow = pitch(left+4410,4410);
    render(28,127,127,64,1);
    double fast = pitch(left+4410,4410);
    printf("28 early speed comparison: %.2f vs %.2f Hz\n",slow,fast);
    CHECK(slow > 432 && slow < 438 && fast > 439.9 && fast < 440.1);
    for (int i = 0; i < rate; ++i) origL[i] = origR[i] = (float)(.45*sin(tau*6000*i/rate));
    render(29,64,64,0,1);
    double dark = rms(left+4410,rate-4410);
    render(29,64,64,127,1);
    CHECK(rms(left+4410,rate-4410) > 8*dark && dark > 0);
}

// A complex lock-in estimates frequency over a short, noisy sustained note
// without counting spurious zero crossings from its even harmonics.
static double phaseAt(const float *x, int n, double hz) {
    double re = 0, im = 0;
    for (int i = 0; i < n; ++i) {
        double phase = tau*i*hz/rate;
        double w = 1 - cos(tau*i/n);
        re += w*x[i]*cos(phase);
        im -= w*x[i]*sin(phase);
    }
    return atan2(im,re);
}

static void testNoteChanges(void) {
    // No reset between notes. Put a noisy harmonic voice on R only and
    // measure the settled output of each note after 150 ms of acquisition.
    const double notes[] = { 110, 220, 329.6275569, 261.6255653 };
    const int length = rate/4;
    double phase = 0;
    for (int i = 0; i < rate; ++i) {
        int k = i/length;
        double hz = notes[k] * exp2((k&1 ? 36. : -36.)/1200.);
        phase += tau*hz/rate;
        origL[i] = 0;
        origR[i] = (float)(.32*sin(phase) + .07*sin(2*phase) + .05*sin(4*phase) + .0005*noise());
    }
    render(28,127,116,64,1);
    double worst = 0;
    for (int k = 0; k < 4; ++k) {
        int n = rate/20;
        const float *x = right + (k+1)*length-2*n;
        double diff = phaseAt(x+n,n,notes[k]) - phaseAt(x,n,notes[k]);
        double hz = notes[k] + remainder(diff/tau-notes[k]*n/rate,1.)*rate/n;
        CHECK(amplitude(x,2*n,notes[k]) > .28);
        double cents = 1200*log2(hz/notes[k]);
        CHECK(fabs(cents) < 1.0);
        worst = fmax(worst,fabs(cents));
    }
    printf("28 right-only note changes: worst settled error %.3f cents\n",worst);
    CHECK(rms(left,rate) == 0);
}

static void testDoubling(void) {
    memset(origL,0,sizeof(origL)); memset(origR,0,sizeof(origR));
    origL[0] = origR[0] = 1;
    render(30,127,0,0,1);
    CHECK(fabsf(left[220]-.5625f) < .001f && fabsf(left[221]-.5625f) < .001f);
    CHECK(right[485] > .95f && left[0] == 0 && right[0] == 0);
    render(30,0,127,0,1);
    CHECK(left[1676] > .8f && left[1676] == right[1676]);
    for (int i = 0; i < rate; ++i) origL[i] = origR[i] = (float)(.45*sin(tau*330*i/rate));
    render(30,0,64,127,1);
    CHECK(!memcmp(left,right,sizeof(left)));
    render(30,127,64,127,1);
    double min = 1000, max = 0, diff = 0;
    for (int i = 4410; i < rate; i += 4410) {
        double hz = pitch(left+i,4410);
        if (hz < min) min = hz;
        if (hz > max) max = hz;
    }
    for (int i = 4410; i < rate; ++i) diff += (left[i]-right[i])*(left[i]-right[i]);
    printf("30 drift %.2f..%.2f Hz, stereo difference RMS %.3f\n",min,max,sqrt(diff/(rate-4410)));
    CHECK(max-min > 2 && min > 324 && max < 336 && diff > 1000);
}

static double resonance(double distance, double width) {
    return 1/(1+(distance/width)*(distance/width));
}

static int strongest(const float *x, int low, int high) {
    int peak = 0;
    double best = 0;
    for (int hz = low; hz <= high; hz += 100) {
        double mag = amplitude(x+rate/2,rate/2,hz);
        if (mag > best) { best = mag; peak = hz; }
    }
    return peak;
}

static void testFormants(void) {
    // Harmonic source with two independently measurable vowel resonances,
    // not just a test for brightness, gain, or changed PCM.
    memset(origL,0,sizeof(origL)); memset(origR,0,sizeof(origR));
    for (int h = 1; h <= 42; ++h) {
        double hz = h*100;
        double gain = .075*(.07 + resonance(hz-700,160) + .85*resonance(hz-2200,210));
        for (int i = 0; i < rate; ++i) origL[i] += (float)(gain*sin(tau*i*hz/rate + .37*h*h));
    }
    CHECK(strongest(origL,300,1200) == 700 && strongest(origL,1400,3400) == 2200);
    for (int shift = 16; shift <= 112; shift += 96) {
        render(31,shift,94,127,1);
        int f1 = strongest(left,300,1200), f2 = strongest(left,1400,3400);
        double ratio = exp2((shift-64)/128.);
        double fundamental = amplitude(left+rate/2,rate/2,100);
        printf("31 shift %+4.1f st: 700/2200 -> %d/%d Hz (ideal %.0f/%.0f), F0 amplitude %.5f\n",
               (shift-64)*12./128.,f1,f2,700*ratio,2200*ratio,fundamental);
        CHECK(fabs(f1-700*ratio) < 75 && fabs(f2-2200*ratio) < 120);
        CHECK(fundamental > .002 && amplitude(left+rate/2,rate/2,100*ratio) < .1*fundamental);
        CHECK(rms(right,rate) < 1e-6 && rms(left,rate) > .035 && rms(left,rate) < .25);
    }
    double narrow = amplitude(left+rate/2,rate/2,2200);
    render(31,112,0,127,1);
    CHECK(amplitude(left+rate/2,rate/2,2200) > 1.5*narrow);
}

static void testIdentityAndBlocks(void) {
    static float refL[rate], refR[rate];
    for (int i = 0; i < rate; ++i) { origL[i] = noise(); origR[i] = noise(); }
    for (int id = 28; id <= 31; ++id) {
        render(id,104,67,93,0);
        memcpy(refL,left,sizeof(left)); memcpy(refR,right,sizeof(right));
        render(id,104,67,93,1);
        CHECK(!memcmp(left,refL,sizeof(left)) && !memcmp(right,refR,sizeof(right)));
        if (id == 30) continue;
        render(id,id==28 ? 0 : 64,64,127,1);
        int delay = id == 31 ? 768 : 882;
        double error = 0;
        for (int i = 0; i < rate; ++i) {
            error = fmax(error,fabs(left[i] - (i<delay ? 0 : origL[i-delay])));
            error = fmax(error,fabs(right[i] - (i<delay ? 0 : origR[i-delay])));
        }
        printf("%d neutral delay %d samples; maximum error %.3g\n",id,delay,error);
        CHECK(error < 2e-6);
    }
    render(31,0,127,0,1);
    for (int i = 768; i < rate; ++i) if (fabs(left[i] - origL[i-768]) > 2e-6) { CHECK(0 && "zero amount"); break; }
}

static void stress(void) {
    for (int id = 28; id <= 31; ++id) {
        memset(state,0,sizeof(state[0]));
        double peak = 0;
        for (int k = 0; k < 2048; ++k) {
            int n = 1 + k % 128;
            for (int j = 0; j < n; ++j) {
                left[j] = k < 128 ? 0 : k < 384 ? 1 : k < 1024 ? noise() : sinf(.00005f*k*j);
                right[j] = k < 384 ? 0 : k < 1024 ? noise() : -left[j];
            }
            if (k == 777) { left[0] = NAN; right[0] = INFINITY; }
            rackVocal(state,id,k&1 ? 127:0,k&2 ? 127:0,k&4 ? 127:0,120,left,right,n);
            for (int j = 0; j < n; ++j) {
                if (!isfinite(left[j]) || !isfinite(right[j])) { CHECK(0 && "nonfinite sample"); return; }
                peak = fmax(peak,fmax(fabs(left[j]),fabs(right[j])));
            }
            if (k == 127) CHECK(peak == 0);
        }
        printf("%d automation stress peak %.3f\n",id,peak);
        CHECK(peak > .5 && peak < 4);
    }
}

static void bench(int id) {
    static float buf[slots][2][128];
    float src[128];
    double checksum = 0;
    memset(state,0,sizeof(state));
    for (int i = 0; i < 128; ++i) src[i] = (float)(.35*sin(tau*i/128.) + .1*sin(tau*3*i/128.));
    const int count = 690;
    clock_t start = clock();
    for (int k = 0; k < count; ++k) {
        for (int j = 0; j < slots; ++j) {
            memcpy(buf[j][0],src,sizeof(src)); memcpy(buf[j][1],src,sizeof(src));
            rackVocal(&state[j],id ? id : 28+j%4,99,73,107,120,buf[j][0],buf[j][1],128);
            checksum += buf[j][0][k%128];
        }
    }
    double cpu = (clock()-start)/(double)CLOCKS_PER_SEC;
    printf("16 slots %2d (0=mixed): %.1f us/128 frames, %.2f%% of one core, checksum %.3f\n",
           id,cpu*1e6/count,100*cpu*rate/(128*count),checksum);
    CHECK(isfinite(checksum) && fabs(checksum) > .001);
}

int main(void) {
    printf("RackVocal %zu bytes/slot\n",sizeof(RackVocal));
    CHECK(sizeof(RackVocal) < 1024*1024);
    testPitch(28,127,127,64,431,440,0);
    testPitch(28,127,96,64,113,110,1);
    testPitch(28,127,80,64,76.5,440*exp2(-30./12),1);
    testPitch(28,127,96,64,891,880,0);
    testPitch(28,127,127,32,438,432,1);
    testPitch(28,64,64,64,217,217*pow(220./217,64./127),1);
    testPitch(28,0,127,64,333,333,0);
    testPitch(29,99,64,96,197,197*exp2(7./12),1);
    testPitch(29,39,64,127,440,440*exp2(-5./12),0);
    testPitch(29,64,0,80,250,250*exp2(-.5/12),0);
    testPitch(29,0,64,64,550,275,0);
    testPitch(29,127,64,127,91.5,183,1);
    testControls(); testNoteChanges(); testDoubling(); testFormants(); testIdentityAndBlocks(); stress();
    for (int id = 28; id <= 31; ++id) bench(id);
    bench(0);
    if (failures) { fprintf(stderr,"%d failures\n",failures); return EXIT_FAILURE; }
    puts("PASS");
    return EXIT_SUCCESS;
}
