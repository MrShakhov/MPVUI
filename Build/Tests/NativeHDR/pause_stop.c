#include <assert.h>
#include <stdio.h>

#include "pause_stop.h"

#define MS INT64_C(1000000)

int main(void) {
    int64_t at = 0;
    // The last frame queued is due 200 ms after the press and lasts 41.7 ms:
    // the pause takes effect halfway through it.
    assert(mp_pause_stop_at(1000 * MS, 1200 * MS, 41708333, &at));
    assert(at == 1200 * MS + 20854166);
    // Unknown duration: at its deadline.
    assert(mp_pause_stop_at(1000 * MS, 1200 * MS, -1, &at) && at == 1200 * MS);
    // A frame whose half is already on screen, or within 1 ms: nothing to wait for.
    at = 0;
    assert(!mp_pause_stop_at(1000 * MS, 980 * MS, 41708333, &at));
    assert(!mp_pause_stop_at(1000 * MS, 1000 * MS, 1 * MS, &at));
    // No frame queued, or a deadline more than 1 s ahead (not a frame's).
    assert(!mp_pause_stop_at(1000 * MS, 0, 41708333, &at));
    assert(!mp_pause_stop_at(1000 * MS, 2100 * MS, 41708333, &at));
    assert(at == 0);
    // Just inside both bounds.
    assert(mp_pause_stop_at(1000 * MS, 1002 * MS, -1, &at) && at == 1002 * MS);
    assert(mp_pause_stop_at(1000 * MS, 2000 * MS, -1, &at) && at == 2000 * MS);

    // pause-stop-pts: reported while the pause waits for its stop, and once
    // paused there, until playback resumes or restarts.
    struct mp_pause_stop s = {.pending = true, .pts = 600.0};
    assert(mp_pause_stop_reports(&s, false));
    s.pending = false;
    s.shown = true;
    assert(mp_pause_stop_reports(&s, true));
    assert(!mp_pause_stop_reports(&s, false));
    // A seek or a new file while paused: the picture is no longer the stop's.
    mp_pause_stop_restart(&s);
    assert(!mp_pause_stop_reports(&s, true));
    puts("Scheduled pause: halfway through the last frame, past and implausible deadlines, and its report passed");
    return 0;
}
