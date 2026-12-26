#pragma once
#include <stddef.h>
#include <stdint.h>

#define LOOM_AUDITION_FRAMES 44100
#define LOOM_SEQUENCE_MAX_FRAMES (32 * LOOM_AUDITION_FRAMES)

// Independent stereo 44.1 kHz CLIPS insert. Control calls publish snapshots;
// only the audio thread touches the effect and its delay lines.
typedef struct loom_insert loom_insert;
loom_insert *loom_insert_create(void);
void loom_insert_free(loom_insert *lane);
void loom_insert_set(loom_insert *lane, uint8_t id, uint8_t a, uint8_t b, uint8_t c, uint8_t mix, int tempo);
// Single control writer: publish all four [id, a, b, c, mix] records together.
void loom_rack_set(loom_insert *lane, const uint8_t records[20], int tempo);
// Optional 16 bytes: four XOR deltas from the catalog defaults per slot.
void loom_rack_extended(loom_insert *lane, const uint8_t records[20], const uint8_t *changes, int tempo);
// Offline mono, 44.1 kHz. Input and output are separate, equally long arrays.
void loom_take_clean(const float *dry, float *clean, uint32_t frames);
// The player carries aligned dry and clean mono in its two channels. Fold
// to a single take before pan, pitch processing and stereo effects.
typedef struct loom_take_mix loom_take_mix;
loom_take_mix *loom_take_create(void);
void loom_take_free(loom_take_mix *mix);
void loom_take_set(loom_take_mix *mix, uint8_t denoise, float pan);
void loom_take_run(loom_take_mix *mix, float *left, float *right, uint32_t frames);
void loom_insert_reset(loom_insert *lane);
// Maximum stereo sample magnitude since the previous read (post-insert).
float loom_insert_peak(loom_insert *lane);
int loom_insert_run(loom_insert *lane, float *left, float *right, uint32_t frames);
#if defined(__APPLE__)
#include <AudioToolbox/AudioToolbox.h>
OSStatus loom_take_attach(loom_take_mix *mix, AudioUnit unit);
OSStatus loom_take_detach(loom_take_mix *mix, AudioUnit unit);
OSStatus loom_insert_attach(loom_insert *lane, AudioUnit unit);
OSStatus loom_insert_detach(loom_insert *lane, AudioUnit unit);
#endif

typedef enum {
    LOOM_OK, LOOM_INVALID, LOOM_ENGINE, LOOM_MIDI, LOOM_KIT, LOOM_MULTI,
    LOOM_SAMPLE, LOOM_TABLE, LOOM_CUTS, LOOM_SILENT, LOOM_RENDER_FAILED, LOOM_PATTERN, LOOM_FULL,
    LOOM_ABSENT // App Store builds leave out the GPL-3.0 acid and 909 engines
} loom_result;

// LOOM-8 sequence transfer: the firmware's stored-pattern image ("LPI1") <-> LFAV.
// to_image plans a record against the device's current image (its pool) and
// returns an image the firmware writes into a free pattern unchanged.
loom_result loom_sequence_from_image(const uint8_t *image, size_t size, uint8_t *out, size_t capacity,
                                     size_t *written);
loom_result loom_sequence_to_image(const uint8_t *image, size_t size, const uint8_t *record, size_t length,
                                   uint8_t *out, size_t capacity, size_t *written);

// A saved Sketchbook project (pattern stream + settings, as the firmware sends it)
// described as Markdown: sounds, scenes, song, and every pattern's notes. NUL-free text.
loom_result loom_project_describe(const uint8_t *project, size_t size, char *out, size_t capacity,
                                  size_t *written);

#define LOOM_KIT_BYTES 331
// Format 21 sound or packed kit after the name (LOOM_KIT_BYTES).
// One pass at 120 bpm, bounded to 256 sixteenth notes. Returns frames written.
loom_result loom_sequence(const uint8_t *sound, size_t length, const uint8_t *record, size_t size,
                          float *out, size_t capacity, size_t *written);

// Format 21 sound (outer engine + 80 sound bytes). NULL output: preflight only.
// Synchronous, serialized internally. Not for the realtime audio thread.
loom_result loom_audition(const uint8_t *sound, size_t length, int note, float *out, size_t frames);
// 0 in App Store builds, which leave out the GPL-3.0 acid and 909 engines.
int loom_has_gpl_engines(void);
