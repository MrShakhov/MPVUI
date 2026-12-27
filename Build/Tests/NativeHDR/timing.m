/* Production frame timing with a real CoreMedia timebase and synthetic frames. */
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define MP_TIME_US_TO_NS(t) ((int64_t)((t) * 1000LL))
#define MP_TIME_MS_TO_NS(t) ((int64_t)((t) * 1000000LL))
#define MP_TIME_S_TO_NS(t) ((int64_t)((t) * 1000000000LL))
#define MPCLAMP(x, lo, hi) fmin(fmax(x, lo), hi)
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MP_ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define MP_NOPTS_VALUE (-1e20)
#define MP_VERBOSE(...) ((void)0)
#define MP_WARN(...) assert(!"CoreMedia timebase operation failed")

#include "timing_core.h"
#include "vo_pause_clock.h"

struct mp_image {
    double pts;
};
struct vo_frame {
    struct mp_image *current;
    bool repeat, redraw, still;
    int64_t pts;
    double playback_rate;
    bool display_synced;
    double ideal_frame_duration, duration;
    struct mp_pause_clock pause_clock;
};
struct priv {
    struct mp_image *next_image;
    double next_pts;
    CMTimebaseRef timebase;
    int64_t next_present_host_ns, next_media_pts_ns, last_media_pts_ns;
    bool next_media_pts_valid, last_media_pts_valid;
    double next_timebase_rate;
    bool next_timebase_rate_valid, next_is_redraw, next_queued_before_pause;
    bool timebase_anchor_valid, timebase_paused, playback_paused;
    double timebase_rate, timebase_applied_rate, servo_integral;
    int64_t last_rate_update_ns, last_servo_eval_ns, diag_drift_peak_ns;
    int diag_rate_update_count, diag_anchor_count;
    int64_t pool_frame_duration_ns;
    int64_t next_sample_pts_ns;
    bool presentation_host, host_replace_paused, redraw_osd_only;
    struct queued_sample {
        int64_t sample_pts_ns;
        double pts;
        CMSampleBufferRef buf;
    } queued[64];
    int num_queued;
    bool reset_flush_pending;
    void *displayLayer;
    struct mp_pause_clock host_clock;
    _Atomic uint64_t now_paused_seq;
    int64_t not_ready_drop_count, last_not_ready_drop_ns, diag_wait_count, diag_wait_total_ns;
};
struct vo {
    struct priv *priv;
};

static int64_t mp_time_ns(void) {
    return CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), NSEC_PER_SEC, kCMTimeRoundingMethod_Default).value;
}

// Image ownership is unrelated to timing. The test retains all synthetic frames.
static void mp_image_unrefp(struct mp_image **image) { *image = NULL; }
static struct mp_image *mp_image_new_ref(struct mp_image *image) { return image; }
// A layer that stays full, as it does while its timebase stands still.
static int dropped;
static bool sample_buffer_renderer_is_ready(void *layer) { (void)layer; return false; }
static bool display_layer_needs_recovery(void *layer) { (void)layer; return false; }
static void recover_display_layer(struct vo *vo, const char *reason, bool force) {
    (void)vo;
    (void)reason;
    (void)force;
}
static void record_deadline_drop(struct vo *vo) { (void)vo; dropped++; }
static void mp_sleep_ns(int64_t ns) { nanosleep(&(struct timespec){.tv_nsec = ns}, NULL); }

#include "timing_functions.h"

static void present(struct vo *vo, double pts, double rate, bool redraw) {
    struct mp_image image = {.pts = pts};
    struct vo_frame frame = {
        .current = &image,
        .pts = mp_time_ns(),
        .playback_rate = rate,
        .redraw = redraw,
        .still = redraw,
    };
    assert(draw_frame(vo, &frame));
    update_media_timebase_for_frame(vo);
    assert(vo->priv->timebase_rate == rate);
    assert(CMTimebaseGetRate(vo->priv->timebase) == (vo->priv->playback_paused ? 0 : rate));
    CMTime scheduled = CMSyncConvertTime(CMTimeMake(frame.pts, NSEC_PER_SEC), CMClockGetHostTimeClock(), vo->priv->timebase);
    assert(fabs(CMTimeGetSeconds(scheduled) - pts) < 0.02);
    mp_image_unrefp(&vo->priv->next_image);
}

// A sample in the layer, `ahead` seconds after its timebase.
static void queue_ahead(struct priv *p, double ahead) {
    int64_t now = cm_time_to_ns(CMTimebaseGetTime(p->timebase));
    queued_add(p, now + MP_TIME_S_TO_NS(ahead), 0, (CMSampleBufferRef)(void *)CFSTR("sample"));
}

static double timebase_seconds(struct priv *p) { return CMTimeGetSeconds(CMTimebaseGetTime(p->timebase)); }

int main(void) {
    struct priv p = {0};
    struct vo vo = {.priv = &p};
    assert(CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &p.timebase) == noErr);
    reset_media_timing(&p);

    // Every changed rate must apply on its first frame, including small changes
    // and rates outside the removed estimator's 0.05...8 range.
    double rates[] = {1.5, 0.5, 2, 1.005, 1, 0.01, 100};
    for (size_t i = 0; i < sizeof(rates) / sizeof(rates[0]); i++) {
        int anchors = p.diag_anchor_count;
        present(&vo, 2 + i * 0.037, rates[i], false);
        assert(p.diag_anchor_count == anchors + 1);
    }

    // A paused redraw stores the new nominal rate while keeping the clock stopped.
    p.playback_paused = true;
    present(&vo, 4, 0.75, true);
    p.playback_paused = false;
    present(&vo, 4.041, 0.75, false);

    // A redraw while playing is drawn now, but its frame can be up to the queue
    // lead ahead. It leaves the timebase to the frames that have a schedule, also
    // when it is the first one after a pause.
    for (int resumed = 0; resumed < 2; resumed++) {
        if (resumed)
            p.timebase_anchor_valid = false;
        int anchors = p.diag_anchor_count;
        struct mp_image ahead = {.pts = 4.291};
        struct vo_frame overlay = {.current = &ahead, .redraw = true, .still = true, .playback_rate = 0.75};
        assert(draw_frame(&vo, &overlay));
        update_media_timebase_for_frame(&vo);
        assert(p.diag_anchor_count == anchors);
        assert(fabs(CMTimeGetSeconds(CMTimebaseGetTime(p.timebase)) - 4.041) < 0.02);
        mp_image_unrefp(&p.next_image);
    }
    // While paused it shows its frame at once.
    p.playback_paused = true;
    struct mp_image shown = {.pts = 4.291};
    struct vo_frame paused_overlay = {.current = &shown, .redraw = true, .still = true, .playback_rate = 0.75};
    assert(draw_frame(&vo, &paused_overlay));
    update_media_timebase_for_frame(&vo);
    assert(fabs(CMTimeGetSeconds(CMTimebaseGetTime(p.timebase)) - 4.291) < 0.001);
    mp_image_unrefp(&p.next_image);
    p.playback_paused = false;

    // With frames waiting in the layer it changes the OSD only: they stay, and so
    // does the picture.
    for (int playing = 0; playing < 2; playing++) {
        p.playback_paused = !playing;
        queue_ahead(&p, 0.2);
        assert(draw_frame(&vo, &paused_overlay));
        assert(p.redraw_osd_only && !p.next_image);
        queued_drop(&p, p.num_queued);
        assert(draw_frame(&vo, &paused_overlay));
        assert(!p.redraw_osd_only && p.next_image == &shown);
        mp_image_unrefp(&p.next_image);
    }

    // Seek resets must not delay the first frame's new rate or infer speed from
    // the timestamp discontinuity. The same applies to irregular frame cadence.
    reset_media_timing(&p);
    present(&vo, 20, 1.25, false);
    present(&vo, 3, 1.25, false);
    present(&vo, 3.2, 1.25, false);

    // A frame with nothing to draw takes its sample time from the pause clock
    // it was queued with, which stands still while paused.
    struct vo_frame empty = {.pause_clock = {0}};
    p.host_replace_paused = true;
    mp_pause_clock_set(&empty.pause_clock, true, mp_time_ns() - MP_TIME_MS_TO_NS(500));
    int64_t paused_at = mp_pause_clock_time(&empty.pause_clock, mp_time_ns());
    assert(draw_frame(&vo, &empty));
    assert(p.next_sample_pts_ns == paused_at);
    assert(!p.host_replace_paused);

    // A redraw while a paused reset waits for the seek's first frame draws
    // nothing: mpv's current frame is from before the seek. The seek's frame
    // itself (a real deadline) is drawn.
    struct mp_image before_seek = {.pts = 30};
    p.reset_flush_pending = true;
    struct vo_frame redraw = {.current = &before_seek, .redraw = true, .still = true};
    assert(draw_frame(&vo, &redraw));
    assert(!p.next_image);
    struct vo_frame seek_frame = {.current = &before_seek, .still = true, .pts = mp_time_ns(), .playback_rate = 1};
    assert(draw_frame(&vo, &seek_frame));
    assert(p.next_image == &before_seek);
    mp_image_unrefp(&p.next_image);
    p.reset_flush_pending = false;
    assert(draw_frame(&vo, &redraw));
    assert(p.next_image == &before_seek);
    mp_image_unrefp(&p.next_image);

    // In media presentation a frame queued before such a pause and drawn after it
    // goes behind the frames in the layer. It doesn't replace the picture, move
    // the timebase or wait for a deadline.
    reset_media_timing(&p);
    present(&vo, 40, 1, false);
    p.playback_paused = true;
    assert(CMTimebaseSetRate(p.timebase, 0) == noErr);
    CMTime stopped = CMTimebaseGetTime(p.timebase);
    struct mp_image next = {.pts = 40.25};
    struct vo_frame in_flight = {.current = &next, .pts = mp_time_ns() - MP_TIME_MS_TO_NS(1), .playback_rate = 1};
    // Also when the first pause ended just before, with no frame drawn since.
    for (int again = 0; again < 2; again++) {
        p.timebase_anchor_valid = !again;
        assert(draw_frame(&vo, &in_flight));
        assert(!replaces_paused_picture(&p));
        update_media_timebase_for_frame(&vo);
        assert(CMTimeCompare(CMTimebaseGetTime(p.timebase), stopped) == 0);
        assert(wait_until_ready_for_more_media_data(&vo, p.next_present_host_ns));
        assert(!dropped);
        mp_image_unrefp(&p.next_image);
    }
    // So does a stepped frame while others wait before it.
    in_flight.still = true;
    queue_ahead(&p, 0.2);
    assert(draw_frame(&vo, &in_flight));
    assert(!replaces_paused_picture(&p));
    mp_image_unrefp(&p.next_image);
    queued_drop(&p, p.num_queued);
    in_flight.still = false;
    // With none, a stepped frame, a frame queued while paused and the first one
    // after a seek are what the pause is to show.
    struct vo_frame shown_frames[] = {in_flight, in_flight, in_flight};
    shown_frames[0].still = true;
    mp_pause_clock_set(&shown_frames[1].pause_clock, true, mp_time_ns());
    for (int i = 0; i < 3; i++) {
        if (i == 2) {
            reset_media_timing(&p);
            p.playback_paused = true;
        }
        assert(draw_frame(&vo, &shown_frames[i]));
        assert(replaces_paused_picture(&p));
        mp_image_unrefp(&p.next_image);
    }
    p.playback_paused = false;

    // The media timebase stops and starts when the core did, however late the VO
    // thread gets to it. A pause before a start that is still ahead leaves it.
    reset_media_timing(&p);
    p.host_clock = (struct mp_pause_clock){0};
    present(&vo, 50, 1, false);
    struct mp_pause_clock core = {0};
    double pressed = timebase_seconds(&p);
    queue_ahead(&p, -0.02);
    queue_ahead(&p, 0.04);
    mp_pause_clock_set(&core, true, mp_time_ns());
    atomic_store(&p.now_paused_seq, core.seq);
    mp_sleep_ns(MP_TIME_MS_TO_NS(60));
    queued_drop_shown(&p); // the one on screen at the pause stays
    set_media_timebase_paused(&vo, &core);
    assert(p.playback_paused && fabs(timebase_seconds(&p) - pressed) < 0.02);
    queued_drop_shown(&p);
    assert(p.num_queued == 2);
    queued_drop(&p, p.num_queued);
    mp_pause_clock_set(&core, false, mp_time_ns() + MP_TIME_MS_TO_NS(80));
    set_media_timebase_paused(&vo, &core);
    assert(fabs(timebase_seconds(&p) - pressed + 0.08) < 0.02);
    struct mp_pause_clock again = core;
    mp_pause_clock_set(&again, true, mp_time_ns());
    set_media_timebase_paused(&vo, &again);
    assert(fabs(timebase_seconds(&p) - pressed) < 0.02);
    mp_pause_clock_set(&again, false, mp_time_ns());
    mp_sleep_ns(MP_TIME_MS_TO_NS(60));
    set_media_timebase_paused(&vo, &again);
    assert(fabs(timebase_seconds(&p) - pressed - 0.06) < 0.02);
    assert(!p.playback_paused && CMTimebaseGetRate(p.timebase) == 1);

    // A frame queued just before a pause reaches a full layer whose timebase
    // stands still. It plays after the pause, so it is kept, even past the
    // deadline it had.
    p.presentation_host = true;
    mp_pause_clock_set(&p.host_clock, true, mp_time_ns());
    for (int late = 0; late < 2; late++) {
        int64_t start = mp_time_ns();
        assert(wait_until_ready_for_more_media_data(&vo, start + MP_TIME_MS_TO_NS(late ? -1 : 100)));
        assert(mp_time_ns() - start < MP_TIME_MS_TO_NS(50));
    }
    assert(!dropped);
    mp_pause_clock_set(&p.host_clock, false, mp_time_ns());
    // Before a start the layer doesn't drain either.
    mp_pause_clock_set(&p.host_clock, true, mp_time_ns());
    mp_pause_clock_set(&p.host_clock, false, mp_time_ns() + MP_TIME_S_TO_NS(5));
    assert(wait_until_ready_for_more_media_data(&vo, mp_time_ns() - MP_TIME_MS_TO_NS(1)));
    assert(!dropped);
    p.host_clock = (struct mp_pause_clock){0};
    // A pause ends the wait for room, before the VO thread has it.
    p.presentation_host = false;
    atomic_store(&p.now_paused_seq, 1);
    int64_t waited = mp_time_ns();
    assert(wait_until_ready_for_more_media_data(&vo, waited + MP_TIME_MS_TO_NS(100)));
    assert(mp_time_ns() - waited < MP_TIME_MS_TO_NS(50) && !dropped);
    atomic_store(&p.now_paused_seq, 0);
    // While playing, a frame the layer doesn't take by its deadline is dropped.
    assert(!wait_until_ready_for_more_media_data(&vo, mp_time_ns() + MP_TIME_MS_TO_NS(20)));
    assert(dropped == 1);

    CFRelease(p.timebase);
    puts("Presentation timing: first-frame speed changes, paused and playing redraws, seek, irregular cadence, empty frames on the pause clock, redraws during a paused reset or with frames waiting, the timebase across pauses and frames queued across a pause or before a start passed");
    return 0;
}
