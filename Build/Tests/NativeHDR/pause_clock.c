#include <assert.h>
#include <stdio.h>

#include "vo_pause_clock.h"

#define MS INT64_C(1000000)
#define FRAME INT64_C(41708333)
#define LEAD (250 * MS)

static void transitions(void) {
    struct mp_pause_clock c = {0};
    assert(mp_pause_clock_time(&c, 5000 * MS) == 5000 * MS);
    mp_pause_clock_set(&c, true, 1000 * MS);
    assert(c.seq == 1);
    // Stands still while paused.
    assert(mp_pause_clock_time(&c, 1000 * MS) == 1000 * MS);
    assert(mp_pause_clock_time(&c, 9000 * MS) == 1000 * MS);
    // Repeating a state changes nothing.
    mp_pause_clock_set(&c, true, 1500 * MS);
    assert(c.seq == 1 && c.changed_ns == 1000 * MS);
    mp_pause_clock_set(&c, false, 4000 * MS);
    assert(c.seq == 2 && c.paused_ns == 3000 * MS);
    // Running again from where it stopped.
    assert(mp_pause_clock_time(&c, 4000 * MS) == 1000 * MS);
    assert(mp_pause_clock_time(&c, 4100 * MS) == 1100 * MS);
    // The timebase anchor a VO derives from the snapshot gives the same clock.
    int64_t anchor_value = mp_pause_clock_time(&c, c.changed_ns);
    assert(anchor_value + (4100 * MS - c.changed_ns) == 1100 * MS);
}

static void collapsed_transitions(void) {
    // A pause and resume the VO never saw separately: the final snapshot alone
    // gives the right clock.
    struct mp_pause_clock c = {0};
    mp_pause_clock_set(&c, true, 2000 * MS);
    mp_pause_clock_set(&c, false, 2030 * MS);
    assert(c.seq == 2);
    assert(mp_pause_clock_time(&c, 3000 * MS) == 2970 * MS);
}

// The core's frame timer runs only while playing (playloop.c ignores paused
// time): frame n is due when the unpaused time reaches start + n * FRAME, is
// queued LEAD earlier (in unpaused time, never while paused) with the clock in
// force then, and its deadline is the host time at which it is due if nothing
// else pauses. Its sample time must be start + n * FRAME however late the VO
// handles it, and the clock must reach it exactly when the unpaused time does.
struct core {
    struct mp_pause_clock clock;
    int64_t pauses[4][2];
    int npauses;
};

static int64_t unpaused(const struct core *k, int64_t t) {
    int64_t u = t;
    for (int i = 0; i < k->npauses; i++) {
        if (t > k->pauses[i][0])
            u -= (t < k->pauses[i][1] ? t : k->pauses[i][1]) - k->pauses[i][0];
    }
    return u;
}

static bool is_paused(const struct core *k, int64_t t) {
    for (int i = 0; i < k->npauses; i++)
        if (t >= k->pauses[i][0] && t < k->pauses[i][1])
            return true;
    return false;
}

static void frames_across_pauses(void) {
    int64_t start = 100000 * MS;
    struct core k = {
        .pauses = {{start + 1003 * MS, start + 4000 * MS},
                   {start + 4010 * MS, start + 4013 * MS},   // right after a resume
                   {start + 7777 * MS, start + 7790 * MS}},  // shorter than a frame
        .npauses = 3,
    };
    int next_event = 0; // pause/resume events applied to the core clock
    int64_t t = start;
    for (int n = 0; n < 300; n++) {
        int64_t due_u = start + n * FRAME;
        // Advance host time in 1 ms steps until the frame is queued.
        while (is_paused(&k, t) || unpaused(&k, t) < due_u - LEAD) {
            t += MS;
            while (next_event < 2 * k.npauses &&
                   k.pauses[next_event / 2][next_event % 2] <= t) {
                mp_pause_clock_set(&k.clock, next_event % 2 == 0,
                                   k.pauses[next_event / 2][next_event % 2]);
                next_event++;
            }
        }
        struct mp_pause_clock queued_with = k.clock;
        int64_t deadline = t + (due_u - unpaused(&k, t));
        int64_t pts = mp_pause_clock_sample_time(&queued_with, deadline, false);
        assert(pts == due_u);
    }
    // The clock reaches each sample time when the unpaused time does: at any
    // host time, the core's clock equals the unpaused time.
    struct mp_pause_clock c = {0};
    int e = 0;
    for (int64_t h = start; h < start + 9000 * MS; h += 7 * MS) {
        while (e < 2 * k.npauses && k.pauses[e / 2][e % 2] <= h) {
            mp_pause_clock_set(&c, e % 2 == 0, k.pauses[e / 2][e % 2]);
            e++;
        }
        assert(mp_pause_clock_time(&c, h) == unpaused(&k, h));
    }
}

static void seek_while_paused(void) {
    // A frame queued while paused is due now: it lands on the paused clock,
    // and the next frame after the resume follows it by one frame.
    struct mp_pause_clock c = {0};
    mp_pause_clock_set(&c, true, 5000 * MS);
    int64_t seek = 5400 * MS;
    int64_t pts = mp_pause_clock_sample_time(&c, seek, false);
    assert(pts == mp_pause_clock_time(&c, seek));
    assert(pts == 5000 * MS);
    // mpv's timer restarts from the seek frame: the next is due one frame
    // after it in unpaused time, i.e. one frame after the resume.
    int64_t resume = 9000 * MS;
    mp_pause_clock_set(&c, false, resume);
    assert(mp_pause_clock_sample_time(&c, resume + FRAME, false) == pts + FRAME);
}

// A pause and a seek within one wait of the VO thread: the pause goes first,
// so the reset sees the paused state.
static void pause_before_reset(void) {
    int pending = MP_VO_PENDING_RESET | MP_VO_PENDING_PAUSE;
    assert(mp_vo_pending_next(&pending) == MP_VO_PENDING_PAUSE);
    assert(mp_vo_pending_next(&pending) == MP_VO_PENDING_RESET);
    assert(mp_vo_pending_next(&pending) == 0 && pending == 0);
    pending = MP_VO_PENDING_RESET;
    assert(mp_vo_pending_next(&pending) == MP_VO_PENDING_RESET);
    assert(mp_vo_pending_next(&pending) == 0);
    pending = 0;
    assert(mp_vo_pending_next(&pending) == 0);
}

static void scheduled_resume(void) {
    // Paused at 1 s, resume asked at 2 s for 2.4 s: still until 2.4 s, then
    // running from the paused point.
    struct mp_pause_clock c = {0};
    mp_pause_clock_set(&c, true, 1000 * MS);
    mp_pause_clock_set(&c, false, 2400 * MS);
    assert(mp_pause_clock_time(&c, 2000 * MS) == 1000 * MS);
    assert(mp_pause_clock_time(&c, 2400 * MS) == 1000 * MS);
    assert(mp_pause_clock_time(&c, 2500 * MS) == 1100 * MS);
    // A frame the core queues at 2 s for 2.6 s (its timer counts from the
    // scheduled start) is shown 200 ms after the paused point.
    assert(mp_pause_clock_sample_time(&c, 2600 * MS, false) == 1200 * MS);
    // A redraw due now, before the start, shows the paused point.
    assert(mp_pause_clock_sample_time(&c, 2000 * MS, false) == 1000 * MS);
}

static void pause_before_scheduled_resume(void) {
    // Paused again at 2.1 s, before the resume at 2.4 s: the clock never
    // moved, and a later resume continues from the same point.
    struct mp_pause_clock c = {0};
    mp_pause_clock_set(&c, true, 1000 * MS);
    mp_pause_clock_set(&c, false, 2400 * MS);
    mp_pause_clock_set(&c, true, 2100 * MS);
    assert(c.seq == 3);
    assert(mp_pause_clock_time(&c, 2100 * MS) == 1000 * MS);
    assert(mp_pause_clock_time(&c, 3000 * MS) == 1000 * MS);
    mp_pause_clock_set(&c, false, 5000 * MS);
    assert(mp_pause_clock_time(&c, 5000 * MS) == 1000 * MS);
    assert(mp_pause_clock_time(&c, 5050 * MS) == 1050 * MS);
    // A pause after the scheduled resume was reached counts as usual.
    struct mp_pause_clock d = {0};
    mp_pause_clock_set(&d, true, 1000 * MS);
    mp_pause_clock_set(&d, false, 2400 * MS);
    mp_pause_clock_set(&d, true, 2500 * MS);
    assert(mp_pause_clock_time(&d, 9000 * MS) == 1100 * MS);
}

// A start waits, paused, until the frames after it are with the VO. They are given
// as due so long after the start as if it were the moment of the pause.
static void frames_before_a_start(void) {
    struct mp_pause_clock c = {0};
    mp_pause_clock_set(&c, true, 1000 * MS);
    mp_pause_clock_set(&c, false, 1300 * MS);
    mp_pause_clock_set(&c, true, 5000 * MS);
    int64_t start = 5700 * MS;
    struct mp_pause_clock started = c;
    mp_pause_clock_set(&started, false, start);
    for (int n = 0; n < 10; n++) {
        int64_t pts = mp_pause_clock_sample_time(&c, c.changed_ns + n * FRAME, true);
        // One after the other, and each due when the clock gets there.
        assert(pts == 4700 * MS + n * FRAME);
        assert(mp_pause_clock_time(&started, start + n * FRAME) == pts);
    }
    // The next one, queued after the start, follows them.
    assert(mp_pause_clock_sample_time(&started, start + 10 * FRAME, false) == 4700 * MS + 10 * FRAME);
}

// The layer's clock is the pause clock plus the stretch.
static void seek_opens_a_stretch(void) {
    int64_t ahead = 1000 * MS, shift = 0;
    // Old frames wait up to 300 ms past the seek. The new one is due 20 ms after it.
    int64_t seek = 8000 * MS, last_old = seek + 300 * MS, due = seek + 20 * MS;
    for (int again = 0; again < 3; again++) {
        int64_t begin = last_old + FRAME;
        int64_t next = mp_pause_clock_stretch(shift, due, begin, ahead);
        // The clock jumps on, past the first new frame and all the old ones.
        assert(next > shift && seek + next > begin);
        // The second new frame is still ahead of it.
        assert(due + FRAME + next > seek + next);
        // A start given as far ahead as can be takes the clock back by as much:
        // not to an old frame.
        assert(due + next - ahead == begin);
        // The next seek counts from the frames this one left.
        seek += 500 * MS;
        due = seek + 20 * MS;
        last_old = due + 10 * FRAME + next;
        shift = next;
    }
    // Old frames long past: the clock stays, and never goes back.
    assert(mp_pause_clock_stretch(shift, 90000 * MS, 9000 * MS, ahead) == shift);
}

int main(void) {
    transitions();
    collapsed_transitions();
    frames_across_pauses();
    seek_while_paused();
    pause_before_reset();
    scheduled_resume();
    pause_before_scheduled_resume();
    frames_before_a_start();
    seek_opens_a_stretch();
    // The frame queued last is due 41.7 ms after the clock, which stands still: time-pos is
    // that much before it. A VO that shows each frame at its deadline has shown it already.
    int64_t stopped = 5000 * MS, due = stopped + 41708333;
    assert(mp_playback_ahead_of_picture(true, due, stopped) == 41708333);
    assert(mp_playback_ahead_of_picture(false, due, stopped) == 0);
    // No frame queued, one already due, or an implausible time: nothing.
    assert(mp_playback_ahead_of_picture(true, 0, stopped) == 0);
    assert(mp_playback_ahead_of_picture(true, stopped - MS, stopped) == 0);
    assert(mp_playback_ahead_of_picture(true, stopped + 1000 * MS, stopped) == 0);

    puts("VO pause clock: transitions, collapsed, frames across pauses, seek while paused, pause before reset, scheduled resume, frames before a start and seek stretches passed");
    return 0;
}
