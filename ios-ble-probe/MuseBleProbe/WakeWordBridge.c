#include "WakeWordBridge.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "ww_runner.h"

static char g_last_error[512];

const char *muse_ww_last_error(void) {
    return g_last_error;
}

/* iOS 12's libSystem lacks C11 aligned_alloc (added in iOS 13). */
void *muse_aligned_alloc(size_t alignment, size_t size) {
    if (alignment < sizeof(void *)) {
        alignment = sizeof(void *);
    }
    if ((alignment & (alignment - 1)) != 0) {
        errno = EINVAL;
        return NULL;
    }
    void *ptr = NULL;
    if (posix_memalign(&ptr, alignment, size) != 0) {
        return NULL;
    }
    return ptr;
}

typedef struct muse_ww_resampler muse_ww_resampler_t;
muse_ww_resampler_t *muse_ww_resampler_create(void);
void muse_ww_resampler_destroy(muse_ww_resampler_t *r);
void muse_ww_resampler_reset(muse_ww_resampler_t *r);
size_t muse_ww_resampler_feed(muse_ww_resampler_t *r, const int16_t *in, size_t n, int16_t *out);

struct muse_ww_handle {
    ww_runner_t *runner;
    muse_ww_resampler_t *resampler;
    float peak_score;
};

static void on_score_cb(void *user_ctx, float probability) {
    muse_ww_handle_t *h = (muse_ww_handle_t *)user_ctx;
    if (h != NULL && probability > h->peak_score) {
        h->peak_score = probability;
    }
}

muse_ww_handle_t *muse_ww_create(int sensitivity) {
    if (sensitivity < WW_SENSITIVITY_LOW || sensitivity > WW_SENSITIVITY_HIGH) {
        sensitivity = WW_SENSITIVITY_DEFAULT;
    }
    muse_ww_handle_t *h = (muse_ww_handle_t *)calloc(1, sizeof(muse_ww_handle_t));
    if (h == NULL) {
        return NULL;
    }
    ww_config_t cfg = {
        .model = NULL,
        .model_len = 0,
        .sample_rate_hz = 16000,
        .sensitivity = (ww_sensitivity_t)sensitivity,
        .vad = WW_VAD_ENERGY,
    };

    g_last_error[0] = '\0';
    int pfd[2] = {-1, -1};
    int saved_stderr = -1;
    if (pipe(pfd) == 0) {
        fflush(stderr);
        saved_stderr = dup(STDERR_FILENO);
        if (saved_stderr >= 0) {
            dup2(pfd[1], STDERR_FILENO);
        }
        close(pfd[1]);
        fcntl(pfd[0], F_SETFL, O_NONBLOCK);
    }

    h->runner = ww_runner_create(&cfg);

    if (saved_stderr >= 0) {
        fflush(stderr);
        dup2(saved_stderr, STDERR_FILENO);
        close(saved_stderr);
    }
    if (pfd[0] >= 0) {
        ssize_t n = read(pfd[0], g_last_error, sizeof(g_last_error) - 1);
        if (n > 0) {
            g_last_error[n] = '\0';
            while (n > 0 && (g_last_error[n - 1] == '\n' || g_last_error[n - 1] == '\r')) {
                g_last_error[--n] = '\0';
            }
        }
        close(pfd[0]);
    }
    if (h->runner == NULL) {
        if (g_last_error[0] == '\0') {
            snprintf(g_last_error, sizeof(g_last_error), "ww_runner_create returned NULL (no stderr)");
        }
        free(h);
        return NULL;
    }
    h->resampler = muse_ww_resampler_create();
    if (h->resampler == NULL) {
        ww_runner_destroy(h->runner);
        free(h);
        return NULL;
    }
    ww_runner_set_score_hook(h->runner, on_score_cb, h);
    return h;
}

void muse_ww_destroy(muse_ww_handle_t *h) {
    if (h == NULL) {
        return;
    }
    if (h->resampler != NULL) {
        muse_ww_resampler_destroy(h->resampler);
        h->resampler = NULL;
    }
    if (h->runner != NULL) {
        ww_runner_destroy(h->runner);
        h->runner = NULL;
    }
    free(h);
}

bool muse_ww_reset(muse_ww_handle_t *h) {
    if (h == NULL || h->runner == NULL || h->resampler == NULL) {
        return false;
    }
    muse_ww_resampler_reset(h->resampler);
    ww_runner_reset(h->runner);
    h->peak_score = 0.0f;
    return ww_runner_ok(h->runner);
}

bool muse_ww_feed_24k(
    muse_ww_handle_t *h,
    const int16_t *samples,
    size_t sample_count,
    float *out_peak_score
) {
    if (h == NULL || h->runner == NULL || h->resampler == NULL || samples == NULL || sample_count == 0) {
        if (out_peak_score != NULL) *out_peak_score = 0.0f;
        return false;
    }

    h->peak_score = 0.0f;
    bool fired = false;
    int16_t out16k[640];
    size_t offset = 0;
    while (offset < sample_count) {
        size_t take = sample_count - offset;
        if (take > 480) take = 480;
        size_t produced = muse_ww_resampler_feed(h->resampler, samples + offset, take, out16k);
        if (produced > 0) {
            ww_event_t ev = ww_runner_feed(h->runner, out16k, produced);
            if (ev == WW_EVENT_WAKE) {
                fired = true;
            }
        }
        offset += take;
    }
    if (out_peak_score != NULL) {
        *out_peak_score = h->peak_score;
    }
    return fired;
}
