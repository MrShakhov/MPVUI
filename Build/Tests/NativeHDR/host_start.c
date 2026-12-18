#include <assert.h>
#include <stdio.h>

#include "ao_avfoundation_start.h"

#define MS INT64_C(1000000)

// The synchronizer's own reading after setRate:1 time:media atHostTime:at
// (it runs from earlier so that it reaches `media` at `at`).
static int64_t synchronizer(int64_t media, int64_t at, int64_t now) {
    return media + (now - at);
}

static void no_start(void) {
    struct avf_scheduled_start s = {0};
    // As before the change: end of data minus clock, from now.
    assert(avf_start_position(&s, 7000 * MS, 100 * MS) == 7000 * MS);
    assert(avf_start_deadline(&s, 7300 * MS, 7000 * MS, 100 * MS) == 400 * MS);
}

static void before_and_after_start(void) {
    // Paused at 60 s, start asked at 1.0 s for 1.4 s.
    struct avf_scheduled_start s = {.at_ns = 1400 * MS, .media_ns = 60000 * MS};
    for (int64_t now = 1000 * MS; now <= 2000 * MS; now += 50 * MS) {
        int64_t clock = synchronizer(s.media_ns, s.at_ns, now);
        int64_t pos = avf_start_position(&s, clock, now);
        // Whatever the synchronizer reads, sample t is heard at
        // at + (t - media): the time it reaches t.
        int64_t media = 60250 * MS;
        assert(avf_start_deadline(&s, media, pos, now) == s.at_ns + (media - s.media_ns));
        if (now < s.at_ns)
            assert(pos == s.media_ns); // pacing measures lead from the start
    }
    // A clock that still reads the frozen pause point right after the call
    // (the timebase updates asynchronously) gives the same deadline.
    assert(avf_start_deadline(&s, 60100 * MS, avf_start_position(&s, 60000 * MS, 1001 * MS),
                              1001 * MS) == 1500 * MS);
}

static void start_offsets(void) {
    // Started at 1.4 s from 60 s; read 100 ms later.
    assert(avf_start_offset_ns(60100 * MS, 1.0, 100 * MS, 60000 * MS) == 0);
    // Started 30 ms late: the clock reads 30 ms behind the timeline.
    assert(avf_start_offset_ns(60070 * MS, 1.0, 100 * MS, 60000 * MS) == -30 * MS);
    // Still at rate 0: a miss, behind by all the time since the start.
    assert(avf_start_missed(0.0));
    assert(!avf_start_missed(1.0));
    assert(avf_start_offset_ns(60000 * MS, 0.0, 100 * MS, 60000 * MS) == -100 * MS);
}

static void late_starts(void) {
    struct avf_scheduled_start s = {.at_ns = 1400 * MS, .media_ns = 60000 * MS};
    int64_t threshold = 150 * MS, grace = 2000 * MS;
    // At rate 0 the player may still be starting: wait, up to the grace.
    assert(avf_late_start(&s, 60000 * MS, 0.0, 1500 * MS, threshold, grace) == AVF_LATE_WAITING);
    assert(avf_late_start(&s, 60000 * MS, 0.0, 3399 * MS, threshold, grace) == AVF_LATE_WAITING);
    // Still at rate 0 2 s after the start (a warm start that never moves): restart.
    assert(avf_late_start(&s, 60000 * MS, 0.0, 3400 * MS, threshold, grace) == AVF_LATE_RESTART);
    // Moved within the threshold, on the timeline: in step.
    assert(avf_late_start(&s, 60120 * MS, 1.0, 1520 * MS, threshold, grace) == AVF_LATE_IN_STEP);
    // Moved later than the threshold: its clock reads on the timeline (a past
    // host time anchors it there), but the sound is late, so restart.
    assert(avf_late_start(&s, 60300 * MS, 1.0, 1700 * MS, threshold, grace) == AVF_LATE_RESTART);
    // Moved in time but off the timeline.
    assert(avf_late_start(&s, 59900 * MS, 1.0, 1500 * MS, threshold, grace) == AVF_LATE_RESTART);
    assert(avf_late_start(&s, 60300 * MS, 1.0, 1500 * MS, threshold, grace) == AVF_LATE_RESTART);
}

static void restarts_on_timeline(void) {
    struct avf_scheduled_start s = {.at_ns = 1400 * MS, .media_ns = 60000 * MS};
    int64_t media = 0;
    // 300 ms after the start the timeline stands at 60.3 s, fed to 68 s.
    assert(avf_restart_on_timeline(&s, 1700 * MS, 68000 * MS, 1000 * MS, &media));
    assert(media == 60300 * MS);
    // Not fed far enough past that point to preroll from it.
    media = 0;
    assert(!avf_restart_on_timeline(&s, 1700 * MS, 61000 * MS, 1000 * MS, &media));
    assert(media == 0);
    // Before the start time there is nothing to restart from, nor without a start.
    assert(!avf_restart_on_timeline(&s, 1300 * MS, 68000 * MS, 1000 * MS, &media));
    struct avf_scheduled_start none = {0};
    assert(!avf_restart_on_timeline(&none, 1700 * MS, 68000 * MS, 1000 * MS, &media));
}

int main(void) {
    no_start();
    before_and_after_start();
    start_offsets();
    late_starts();
    restarts_on_timeline();
    puts("AVFoundation host start: deadlines before and after the start, offsets, late starts, starts that never move and restarts on the timeline passed");
    return 0;
}
