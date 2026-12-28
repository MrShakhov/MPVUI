#include <assert.h>
#include <math.h>
#include <stdio.h>

#include "audio_start_lag.h"

#define MS INT64_C(1000000)

static void lag(void) {
    // Audio 40 ms after video, at normal and double speed.
    assert(fabs(mp_audio_start_lag(10.0, 10.04, 1.0) - 0.04) < 1e-9);
    assert(fabs(mp_audio_start_lag(10.0, 10.04, 2.0) - 0.02) < 1e-9);
    // Audio first or together: no lag.
    assert(mp_audio_start_lag(10.04, 10.0, 1.0) == 0);
    assert(mp_audio_start_lag(10.0, 10.0, 1.0) == 0);
    // Unknown values or a bad speed: no lag.
    assert(mp_audio_start_lag(NAN, 10.0, 1.0) == 0);
    assert(mp_audio_start_lag(10.0, NAN, 1.0) == 0);
    assert(mp_audio_start_lag(10.0, 10.04, 0) == 0);
    // A sub-microsecond gap (a new file at 0) still counts.
    assert(mp_audio_start_lag(0.0, 1e-7, 1.0) > 0);
}

static void prepares(void) {
    assert(mp_audio_start_lag_prepares(true, true, 0.04));
    assert(mp_audio_start_lag_prepares(true, true, MP_AUDIO_START_LAG_MAX));
    assert(!mp_audio_start_lag_prepares(true, true, MP_AUDIO_START_LAG_MAX + 0.1));
    assert(!mp_audio_start_lag_prepares(false, true, 0.04)); // playing: old timer
    assert(!mp_audio_start_lag_prepares(true, false, 0.04)); // option off
}

static void start_at(void) {
    int64_t now = 1000 * MS;
    // Host start at T: audio at T + lag.
    assert(mp_audio_start_at(1350 * MS, now, 0.04) == 1390 * MS);
    // No host time: lag after now.
    assert(mp_audio_start_at(0, now, 0.04) == 1040 * MS);
    // A host time already passed counts from now.
    assert(mp_audio_start_at(900 * MS, now, 0.04) == 1040 * MS);
    // No lag: the video's time, or now (0).
    assert(mp_audio_start_at(1350 * MS, now, 0) == 1350 * MS);
    assert(mp_audio_start_at(0, now, 0) == 0);
}

static void rest(void) {
    int64_t now = 1000 * MS;
    // Paused 150 ms into a gap of 600.
    assert(fabs(mp_audio_start_rest(1450 * MS, 850 * MS, now) - 0.45) < 1e-9);
    // Before the video has started: all of it.
    assert(fabs(mp_audio_start_rest(1850 * MS, 1250 * MS, now) - 0.6) < 1e-9);
    // A video that started at once.
    assert(fabs(mp_audio_start_rest(1450 * MS, 0, now) - 0.45) < 1e-9);
    // The audio plays already.
    assert(mp_audio_start_rest(900 * MS, 300 * MS, now) == 0);
}

static void lag_start(void) {
    // No lag: the output unpauses with the video.
    assert(mp_audio_lag_start(0, false) == MP_AUDIO_LAG_NONE);
    assert(mp_audio_lag_start(0, true) == MP_AUDIO_LAG_NONE);
    // A lag the output can start at a host time: scheduled.
    assert(mp_audio_lag_start(0.5, true) == MP_AUDIO_LAG_SCHEDULED);
    // It can't (a passthrough preroll not done): held paused for the core to
    // start, not started now, which would play the audio 0.5 s early.
    assert(mp_audio_lag_start(0.5, false) == MP_AUDIO_LAG_HELD);
}

int main(void) {
    lag();
    prepares();
    start_at();
    rest();
    lag_start();
    printf("lag, prepare decision, scheduled start, rest at a pause and unscheduled lag passed\n");
    return 0;
}
