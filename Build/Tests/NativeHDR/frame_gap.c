#include <assert.h>
#include <math.h>
#include <stdio.h>

#include "frame_gap.h"

#define FRAME (1001.0 / 24000.0)
#define TOLERANCE 0.0005

static void near(double a, double b) { assert(fabs(a - b) < 1e-9); }

int main(void) {
    // A step of two or three whole frames is frames missing: one frame.
    near(mp_unmatched_frame_duration(2 * FRAME, FRAME, TOLERANCE), FRAME);
    near(mp_unmatched_frame_duration(3 * FRAME, FRAME, TOLERANCE), FRAME);
    // Matroska rounds timestamps to 1 ms: a gap within the tolerance per frame.
    near(mp_unmatched_frame_duration(0.083, FRAME, TOLERANCE), FRAME);
    near(mp_unmatched_frame_duration(0.084, FRAME, TOLERANCE), FRAME);
    // One frame, or a step that isn't a whole number of frames, is a real
    // change of rate and counts as it is.
    near(mp_unmatched_frame_duration(FRAME, FRAME, TOLERANCE), FRAME);
    near(mp_unmatched_frame_duration(1.5 * FRAME, FRAME, TOLERANCE), 1.5 * FRAME);
    near(mp_unmatched_frame_duration(2 * FRAME + 0.005, FRAME, TOLERANCE), 2 * FRAME + 0.005);
    // 30 -> 15 fps: twice the duration, also whole. Only a step that matches no
    // frame before it reaches this helper, so a sustained change is a run of
    // matching steps and keeps its own duration (video.c).
    near(mp_unmatched_frame_duration(2.0 / 30, 1.0 / 30, TOLERANCE), 1.0 / 30);
    // Without a cadence (first frames, unknown container rate) or a duration,
    // nothing is corrected.
    near(mp_unmatched_frame_duration(2 * FRAME, 0, TOLERANCE), 2 * FRAME);
    near(mp_unmatched_frame_duration(2 * FRAME, -1, TOLERANCE), 2 * FRAME);
    near(mp_unmatched_frame_duration(0, FRAME, TOLERANCE), 0);
    near(mp_unmatched_frame_duration(-1, FRAME, TOLERANCE), -1);
    puts("Frame gap: missing frames, rounded timestamps, real changes and unknown cadence passed");
    return 0;
}
