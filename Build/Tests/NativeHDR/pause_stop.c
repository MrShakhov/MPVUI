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

    // time-pos after a frame step on a paused player: the step resumes the
    // pause clock, queues the next frame due a frame later and pauses at
    // once, so the clock stands still 41.7 ms before that frame's time.
    int64_t stepped = 5000 * MS + 41708333, stopped = 5000 * MS;
    // A VO that shows each frame at its deadline (null, gpu) shows the
    // stepped frame: nothing to subtract, time-pos is the stepped frame's.
    assert(mp_playback_ahead_of_picture(false, stepped, stopped) == 0);
    // One that presents on the pause clock keeps it back while paused.
    assert(mp_playback_ahead_of_picture(true, stepped, stopped) == 41708333);
    // No frame queued, one already due, or an implausible time: nothing.
    assert(mp_playback_ahead_of_picture(true, 0, stopped) == 0);
    assert(mp_playback_ahead_of_picture(true, stopped - MS, stopped) == 0);
    assert(mp_playback_ahead_of_picture(true, stopped + 1000 * MS, stopped) == 0);
    puts("Scheduled pause: halfway through the last frame, past and implausible deadlines, and its report passed");
    puts("Playback time after a frame step: the stepped frame unless the VO presents on the pause clock passed");
    return 0;
}
