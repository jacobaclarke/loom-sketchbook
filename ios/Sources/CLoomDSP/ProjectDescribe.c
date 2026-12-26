/* Describe a saved LOOM-8 project as text for a person or an AI: tracks, sounds,
 * scenes, the song and every pattern's notes. Reads the Sketchbook wire project
 * (firmware app/sketch.c sk_snapshot): u32 pattern-stream length, the LZ pattern
 * stream, then the settings object (67-byte header, u32 length, LZ tracks).
 * Read-only: nothing here writes a project. */
#include "CLoomDSP.h"
#include "Generated/seq/pattern.h"
#include "Generated/dsp/synth.h"
#include "Generated/dsp/drumline.h"
#include "Generated/dsp/fx.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const char *const BS_NAME[];
extern const char *const EG_NAME[];
enum { SET_HDR = 67, NAME_CH = 12, NBS_N = 10 };
#define TRK_LEN ((size_t)NTP + NAME_CH + 4)
#define SET_TRK ((size_t)NALLTRK * TRK_LEN + NTRK + NTRK * 2)
_Static_assert(NMS == 25, "the settings header's master block moved: update ProjectDescribe.c");

static const char *const TRACK_AUX[] = {"Conductor", "Throws", "FX 1", "FX 2", "Weave"};
static const char *const KEYS[12] = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"};
static const char *const TRICK[NSC] = {"", "pulse", "hold", "multiply", "velocity", "ramp up", "ramp down",
                                       "random", "portamento", "bend", "tonality", "jump", "skip lock",
                                       "skip comp", "skip", "flam"};
static const char *const DIRS[4] = {"forward", "reverse", "ping-pong", "random"};
static const char *const METERS[NMETER] = {"4/4", "3/4", "5/4", "6/4", "7/4", "6/8", "7/8", "12/8"};

typedef struct { char *p; size_t cap, n; int over; } sb_t;
static void put(sb_t *b, const char *f, ...)
{
    va_list ap;
    va_start(ap, f);
    if (b->n < b->cap) {
        int r = vsnprintf(b->p + b->n, b->cap - b->n, f, ap);
        if (r < 0 || (size_t)r >= b->cap - b->n) b->over = 1, b->n = b->cap;
        else b->n += (size_t)r;
    } else b->over = 1;
    va_end(ap);
}

static uint32_t le32(const uint8_t *p) { return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }

/* Same stream as app/lz.c. Returns bytes written, or -1 when it ends early or overruns. */
static int lz_unpack(const uint8_t *in, size_t n, uint8_t *out, size_t want, size_t *used)
{
    size_t r = 0, w = 0;
    while (w < want) {
        if (r >= n) return -1;
        unsigned c = in[r++];
        if (c < 0x80) {
            size_t len = c + 1u;
            if (len > n - r || len > want - w) return -1;
            memcpy(out + w, in + r, len); r += len; w += len;
            continue;
        }
        size_t len = (c & 0x7Fu) + 3u;
        if (n - r < 2) return -1;
        size_t dist = (size_t)(in[r] | in[r + 1] << 8) + 1u;
        r += 2;
        if (dist > w || len > want - w) return -1;
        for (; len; len--, w++) out[w] = out[w - dist];
    }
    if (used) *used = r;
    return 0;
}

static void note_name(char *o, int m)
{
    snprintf(o, 8, "%s%d", KEYS[m % 12], (m / 12 - 1) % 100);   /* MIDI 60 = C4 */
}

static void trim(char *s)
{
    for (size_t n = strlen(s); n && (s[n - 1] == '0' || s[n - 1] == '.'); n--) {
        char c = s[n - 1];
        s[n - 1] = 0;
        if (c == '.') break;
    }
}

static const char *plural(int n) { return n == 1 ? "" : "s"; }

static int has_notes(const step_t *s) { return s->note[0] || s->note[1] || s->note[2] || s->note[3]; }

static void describe_pattern(sb_t *b, const patterns_t *P, int t, int n, const char *who, int kit, int meter)
{
    const tpat_t *tp = &P->pat[t][n];
    int len = tp_len(tp), count = 0, lo = 128, hi = -1, lanes = 0, tricks = 0, cond = 0;
    int pc[12] = {0}, sounds[NDRUM] = {0};
    for (int i = 0; i < len; i++) {
        const step_t *s = pat_st(P, tp, i);
        if (!has_notes(s)) continue;
        count++;
        if (s->comp || s->comp2) tricks++;
        if (s->cond) cond++;
        if (kit) { for (int k = 0; k < NDRUM; k++) if (kit_has(s, k + 1)) sounds[k]++; continue; }
        for (int j = 0; j < SN; j++) if (s->note[j]) {
            if (s->note[j] < lo) lo = s->note[j];
            if (s->note[j] > hi) hi = s->note[j];
            pc[s->note[j] % 12]++;
        }
    }
    if (!count) return;
    for (int i = 0; i < NLANE; i++) {
        const lane_t *l = &P->lane[i];
        if (l->used && l->trk == t && l->pat == n && !lane_is_note(l->param)) lanes++;
    }
    int halves = scale_halves(TP_SC(tp)), barH = METER_SIX[meter] * 2;
    char a[8], z[8], fl[16];
    snprintf(fl, sizeof fl, "%g", halves / 2.0);
    put(b, "\n##### %s, pattern %d\n\n", who, n + 1);
    put(b, "- %d steps, each %s sixteenth%s long, plays %s", len, fl, halves == 2 ? "" : "s", DIRS[TP_DIR(tp) & 3]);
    int from, to;
    pat_loop(tp, &from, &to);
    if (from || to != len) put(b, ", loop steps %d-%d", from + 1, to);
    put(b, "\n- %d step%s with %s", count, plural(count), kit ? "drum hits" : "notes");
    if (!kit && hi >= 0) {
        note_name(a, lo); note_name(z, hi);
        put(b, "; range %s to %s (%d semitones); pitch classes:", a, z, hi - lo);
        int order[12];
        for (int i = 0; i < 12; i++) order[i] = i;
        for (int i = 1; i < 12; i++) for (int j = i; j && pc[order[j]] > pc[order[j - 1]]; j--) {
            int tmp = order[j]; order[j] = order[j - 1]; order[j - 1] = tmp;
        }
        for (int i = 0; i < 12 && pc[order[i]]; i++) put(b, " %s×%d", KEYS[order[i]], pc[order[i]]);
    }
    put(b, "\n");
    if (kit) {
        put(b, "- sound usage:");
        for (int k = 0; k < NDRUM; k++) if (sounds[k]) put(b, " %s×%d", DL_SOUND_NAME[k], sounds[k]);
        put(b, "\n");
    }
    if (tricks || cond) put(b, "- %d step%s with tricks, %d with a chance or condition\n", tricks, plural(tricks), cond);
    if (lanes) put(b, "- %d parameter-lock or motion lane%s (knob movement is not listed)\n", lanes, plural(lanes));
    put(b, "\n```text\n");
    int bar = -1;
    for (int i = 0; i < len; i++) {
        const step_t *s = pat_st(P, tp, i);
        if (!has_notes(s)) continue;
        int pos = i * halves, b0 = pos / barH, within = pos % barH;
        if (b0 != bar) {
            if (bar >= 0) put(b, "\n");
            put(b, "bar %d:", b0 + 1);
            bar = b0;
        }
        char t0[16];
        snprintf(t0, sizeof t0, "%g", 1 + within / 2.0);
        double ls = s->len ? step_len_q(s->len) / 4.0 * halves / 2.0 : tp->nlen / 100.0 * halves / 2.0;
        char ln[16];
        snprintf(ln, sizeof ln, "%.2f", ls); trim(ln);
        put(b, " [%s ", t0);
        if (kit) {
            int first = 1;
            for (int k = 0; k < NDRUM; k++) if (kit_has(s, k + 1)) { put(b, "%s%s", first ? "" : "+", DL_SOUND_NAME[k]); first = 0; }
        } else {
            int first = 1;
            for (int j = 0; j < SN; j++) if (s->note[j]) {
                note_name(a, s->note[j]); put(b, "%s%s", first ? "" : "+", a); first = 0;
            }
        }
        put(b, " v%d", s->vel);
        if (!kit) put(b, " l%s", ln);
        if (s->nudge) put(b, " nudge%+d", s->nudge);
        if (s->comp && SC_OF(s->comp) < NSC) put(b, " {%s}", TRICK[SC_OF(s->comp)]);
        if (s->comp2 && SC_OF(s->comp2) < NSC) put(b, " {%s}", TRICK[SC_OF(s->comp2)]);
        if (s->cond) put(b, " ?");
        put(b, "]");
    }
    put(b, "\n```\n");
}

loom_result loom_project_describe(const uint8_t *in, size_t size, char *out, size_t capacity, size_t *written)
{
    if (!in || !out || !written || size < 4 + SET_HDR + 4) return LOOM_INVALID;
    uint32_t plen = le32(in);
    if (plen == 0 || plen > size - 4 || size - 4 - plen < SET_HDR + 4) return LOOM_INVALID;
    const uint8_t *set = in + 4 + plen;
    size_t setn = size - 4 - plen;
    if (le32(set) != 0x384D4F4Cu || le32(set + 4) != 40 || le32(set + SET_HDR) != setn - SET_HDR - 4)
        return LOOM_INVALID;
    patterns_t *P = calloc(1, sizeof *P);
    uint8_t *trk = malloc(SET_TRK);
    if (!P || !trk) { free(P); free(trk); return LOOM_FULL; }
    size_t sizes[3] = {sizeof(patterns_t), offsetof(patterns_t, tcond),
                       offsetof(patterns_t, mod_time) + sizeof P->tcond};
    int ok = 0;
    for (int i = 0; i < 3 && !ok; i++) {
        size_t used = 0;
        memset(P, 0, sizeof *P);
        ok = !lz_unpack(in + 4, plen, (uint8_t *)P, sizes[i], &used) && used == plen;
    }
    size_t used = 0;
    if (!ok || lz_unpack(set + SET_HDR + 4, setn - SET_HDR - 4, trk, SET_TRK, &used) || used != setn - SET_HDR - 4) {
        free(P); free(trk);
        return LOOM_INVALID;
    }

    sb_t b = {out, capacity, 0, 0};
    int tempo = set[20] | set[21] << 8, meter = P->song.meter < NMETER ? P->song.meter : MET_44;
    int groove = set[23];
    put(&b, "- Tempo: %g BPM\n- Time signature: %s\n", tempo / 10.0, METERS[meter]);
    if (groove < NGROOVE) put(&b, "- Groove: %s (each track has its own amount)\n", GR_NAME[groove]);

    put(&b, "\n#### Tracks and sounds\n\n");
    int kitTrack[NTRK] = {0};
    for (int t = 0; t < NALLTRK; t++) {
        const uint8_t *par = trk + (size_t)t * TRK_LEN;
        char name[NAME_CH + 1];
        memcpy(name, par + NTP, NAME_CH); name[NAME_CH] = 0;
        if (t >= NTRK) continue;
        int eng = par[TP_ENGINE];
        kitTrack[t] = eng == EG_DRUMLINE;
        int mute = trk[NALLTRK * TRK_LEN + t];
        put(&b, "- Track %d: engine **%s**", t + 1, eng < NENGINE ? EG_NAME[eng] : "unknown");
        if (name[0]) put(&b, ", preset \"%s\"", name);
        if (eng != EG_DRUMLINE && eng != EG_MIDI) put(&b, ", octave %+d", par[TP_OCT] - 2);
        if (par[TP_PLAYER]) put(&b, ", player %d (arp/strum/hold)", par[TP_PLAYER]);
        if (mute) put(&b, ", muted in the mix");
        put(&b, "\n");
    }
    put(&b, "- Conductor: sets key, scale and chord degree; tracks routed to it follow its chords\n");

    put(&b, "\n#### Scenes\n\n");
    int shown = 0;
    for (int s = 0; s < NSCENE; s++) {
        const scene_t *sc = &P->scene[s];
        if (!sc->used) continue;
        shown++;
        put(&b, "- Scene %d: ", s + 1);
        if (sc->brain_scale < NBS_N) put(&b, "key %s %s, chord degree %d; ", KEYS[sc->brain_key % 12], BS_NAME[sc->brain_scale], sc->brain_deg + 1);
        for (int t = 0; t < NSEQT; t++) {
            const char *who = t < NTRK ? NULL : TRACK_AUX[t - NTRK];
            if (sc->pat[t] == PAT_NONE) continue;
            if (who) put(&b, "%s P%d", who, sc->pat[t] + 1); else put(&b, "T%d P%d", t + 1, sc->pat[t] + 1);
            if (sc->mute >> t & 1) put(&b, " (muted)");
            put(&b, ", ");
        }
        b.n -= b.n >= 2 && b.p[b.n - 2] == ',' ? 2 : 0;
        put(&b, "\n");
    }
    if (!shown) put(&b, "No scenes in use.\n");

    put(&b, "\n#### Song arrangement\n\n");
    if (!P->song.len) put(&b, "No song arrangement; the project plays scene by scene.\n");
    else {
        put(&b, "%d slot%s, %s:\n", P->song.len, plural(P->song.len), P->song.loop ? "loops" : "stops at the end");
        for (int i = 0; i < P->song.len && i < NSONG; i++) {
            const song_slot_t *sl = &P->song.slot[i];
            if (sl->rep == SONG_AUTO) put(&b, "%d. Scene %d for as long as its longest pattern\n", i + 1, sl->scene + 1);
            else if (slot_short(sl->rep)) put(&b, "%d. Scene %d for %d sixteenths\n", i + 1, sl->scene + 1, sl->rep - SONG_BARS);
            else put(&b, "%d. Scene %d for %d bar%s\n", i + 1, sl->scene + 1, sl->rep ? sl->rep : 1, plural(sl->rep ? sl->rep : 1));
        }
    }

    put(&b, "\n#### Patterns\n");
    for (int t = 0; t < NSEQT; t++) {
        char who[40];
        if (t < NTRK) {
            const uint8_t *par = trk + (size_t)t * TRK_LEN;
            int eng = par[TP_ENGINE];
            char name[NAME_CH + 1];
            memcpy(name, par + NTP, NAME_CH); name[NAME_CH] = 0;
            snprintf(who, sizeof who, "Track %d (%s%s%s)", t + 1, eng < NENGINE ? EG_NAME[eng] : "?", name[0] ? ", " : "", name);
        } else snprintf(who, sizeof who, "%s track%s", TRACK_AUX[t - NTRK], t == AUX_BRAIN ? " (chords)" : "");
        if (t == AUX_PUNCH) continue;
        for (int n = 0; n < NPATT; n++) describe_pattern(&b, P, t, n, who, t < NTRK && kitTrack[t], meter);
    }
    free(P); free(trk);
    if (b.over) return LOOM_FULL;
    *written = b.n;
    return LOOM_OK;
}
