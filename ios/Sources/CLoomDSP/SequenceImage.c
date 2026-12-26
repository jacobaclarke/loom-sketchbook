/* Sequence transfer adapter. LOOM-8 sends a track's pattern as stored
 * ("LPI1", firmware app/sketch.c pi_put). Sketchbook keeps the portable LFAV
 * record (Generated/seq/favorite.c), and sends back an image already planned
 * against the device's hit and trick-condition pool. */
#include "CLoomDSP.h"
#include "Generated/seq/favorite.h"
#include "Generated/dsp/sample.h"
#include <pthread.h>
#include <stdio.h>
#include <string.h>

enum { PI_HEAD = 21, PI_STEP = 1 + sizeof(step_t), PI_LANE = 3 + PAGE_STEPS,
       PI_TAIL = NHIT * sizeof(hit_t) + NTCOND };
_Static_assert(TPAT_SET == 8, "Update the LPI1 adapter with the firmware");

static pthread_mutex_t image_lock = PTHREAD_MUTEX_INITIALIZER;
static patterns_t store;

static uint32_t le32(const uint8_t *p) { return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }
static uint32_t pool_crc(const patterns_t *p)
{
    return smp_crc32_more(smp_crc32((const uint8_t *)p->hit, sizeof p->hit), p->tcond, NTCOND);
}
static int mine(const lane_t *l, int t, int n) { return l->used && l->trk == t && l->pat == n; }

/* Image into pattern 0 of its track. The pool always comes along. */
static int image_read(patterns_t *p, const uint8_t *r, size_t size, int *track, int *drum)
{
    if (!r || size < PI_HEAD + PI_TAIL || memcmp(r, "LPI1", 4) || r[4] > 1 || r[5] >= NTRK) return 0;
    unsigned ns = r[6] | (unsigned)r[7] << 8, nl = r[8];
    if (ns > PAT_STEPS || nl > NLANE || size != PI_HEAD + ns * PI_STEP + nl * PI_LANE + PI_TAIL) return 0;
    int t = r[5];
    patterns_init(p);
    tpat_t *dst = &p->pat[t][0];
    memcpy(dst, r + 13, TPAT_SET);
    const uint8_t *v = r + PI_HEAD;
    int last = -1;
    for (unsigned i = 0; i < ns; i++, v += PI_STEP) {
        if (*v <= last) return 0;
        last = *v;
        memcpy(pat_stw(p, dst, *v), v + 1, sizeof(step_t));
    }
    for (unsigned i = 0; i < nl; i++, v += PI_LANE) {
        int k = v[2] < NQUART ? lane_alloc(p->lane, t, 0, v[0] | v[1] << 8, v[2] * PAGE_STEPS) : -1;
        if (k < 0) return 0;
        memcpy(p->lane[k].val, v + 3, PAGE_STEPS);
    }
    memcpy(p->hit, v, sizeof p->hit);
    memcpy(p->tcond, v + sizeof p->hit, NTCOND);
    if (pool_crc(p) != le32(r + 9)) return 0;
    *track = t;
    *drum = r[4];
    return 1;
}

static size_t image_write(const patterns_t *p, int t, int n, int drum, uint8_t *out, size_t cap)
{
    const tpat_t *tp = &p->pat[t][n];
    size_t need = PI_HEAD + PI_TAIL;
    unsigned ns = 0, nl = 0;
    for (int i = 0; i < PAT_STEPS; i++) ns += !!memcmp(pat_st(p, tp, i), &STEP_NONE, sizeof(step_t));
    for (int k = 0; k < NLANE; k++) nl += mine(&p->lane[k], t, n);
    need += ns * PI_STEP + nl * PI_LANE;
    if (need > cap) return 0;
    uint8_t *w = out + PI_HEAD;
    for (int i = 0; i < PAT_STEPS; i++) {
        const step_t *s = pat_st(p, tp, i);
        if (!memcmp(s, &STEP_NONE, sizeof *s)) continue;
        *w = (uint8_t)i;
        memcpy(w + 1, s, sizeof *s);
        w += PI_STEP;
    }
    for (int k = 0; k < NLANE; k++) {
        const lane_t *l = &p->lane[k];
        if (!mine(l, t, n)) continue;
        w[0] = (uint8_t)l->param; w[1] = (uint8_t)(l->param >> 8); w[2] = (uint8_t)lane_page(l);
        memcpy(w + 3, l->val, PAGE_STEPS);
        w += PI_LANE;
    }
    memcpy(w, p->hit, sizeof p->hit);
    memcpy(w + sizeof p->hit, p->tcond, NTCOND);
    uint32_t crc = pool_crc(p);
    memcpy(out, "LPI1", 4);
    out[4] = (uint8_t)drum; out[5] = (uint8_t)t;
    out[6] = (uint8_t)ns; out[7] = (uint8_t)(ns >> 8); out[8] = (uint8_t)nl;
    for (int i = 0; i < 4; i++) out[9 + i] = (uint8_t)(crc >> 8 * i);
    memcpy(out + 13, tp, TPAT_SET);
    return need;
}

loom_result loom_sequence_from_image(const uint8_t *image, size_t size, uint8_t *out, size_t capacity,
                                     size_t *written)
{
    int t, drum;
    loom_result rc = LOOM_INVALID;
    char name[FAV_NAME + 1];
    pthread_mutex_lock(&image_lock);
    if (image_read(&store, image, size, &t, &drum)) {
        snprintf(name, sizeof name, "Track %d", t + 1);
        size_t n = 0;
        if ((drum ? fav_drum_encode : fav_encode)(&store, t, 0, name, out, capacity, &n) == FAV_OK) {
            *written = n;
            rc = LOOM_OK;
        }
    }
    pthread_mutex_unlock(&image_lock);
    return rc;
}

loom_result loom_sequence_to_image(const uint8_t *image, size_t size, const uint8_t *record, size_t length,
                                   uint8_t *out, size_t capacity, size_t *written)
{
    int t, drum;
    loom_result rc = LOOM_INVALID;
    pthread_mutex_lock(&image_lock);
    if (!image_read(&store, image, size, &t, &drum) || !record || length < 6) rc = LOOM_INVALID;
    else if (record[5] != (drum ? 2 : 1)) rc = LOOM_PATTERN;
    else {
        /* Pattern 1 is fresh. Only the pool from the device matters. */
        int fav = (drum ? fav_drum_restore : fav_restore)(&store, t, 1, record, length, NULL, NULL);
        if (fav == FAV_OK) {
            size_t n = image_write(&store, t, 1, drum, out, capacity);
            if (n) { *written = n; rc = LOOM_OK; }
        } else rc = fav == FAV_FULL ? LOOM_FULL : fav == FAV_TARGET ? LOOM_PATTERN : LOOM_INVALID;
    }
    pthread_mutex_unlock(&image_lock);
    return rc;
}
