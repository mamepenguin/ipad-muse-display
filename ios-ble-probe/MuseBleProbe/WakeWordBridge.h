#ifndef MUSE_WAKEWORD_BRIDGE_H
#define MUSE_WAKEWORD_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct muse_ww_handle muse_ww_handle_t;

/* Returns the last initialization error message captured from stderr (may be empty). */
const char *muse_ww_last_error(void);

muse_ww_handle_t *muse_ww_create(int sensitivity);
void muse_ww_destroy(muse_ww_handle_t *h);
bool muse_ww_reset(muse_ww_handle_t *h);

/*
 * Feed 24 kHz mono PCM16LE samples into the resampler + "Hey Muse" wakeword runner.
 * Returns true if wakeword fired during this call.
 * If out_peak_score != NULL, writes the highest probability seen in this chunk.
 */
bool muse_ww_feed_24k(
    muse_ww_handle_t *h,
    const int16_t *samples,
    size_t sample_count,
    float *out_peak_score
);

#ifdef __cplusplus
}
#endif

#endif /* MUSE_WAKEWORD_BRIDGE_H */
