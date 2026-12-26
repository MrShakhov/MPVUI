#include <assert.h>
#include <stdio.h>

#include "start_lead.h"

#define MS INT64_C(1000000)

// The delay of a start, and what the first new frame then has.
static void check(int64_t lead, int64_t clock, int64_t due, int64_t delay) {
    int64_t at = mp_start_with_lead(5000 * MS, lead, clock, due);
    assert(at == 5000 * MS + delay);
    if (due >= clock && due - clock < lead)
        assert(at + (due - clock) == 5000 * MS + lead);
}

int main(void) {
    const int64_t frame = 41708333;

    // A pause ends halfway through its last frame: the next one is due half a frame after the clock starts.
    int64_t due = mp_next_frame_due(1000 * MS + frame / 2, 1000 * MS, frame, NULL, 0);
    assert(due == 1000 * MS + frame);
    check(250 * MS, 1000 * MS + frame / 2, due, 250 * MS - (frame - frame / 2));

    // Frames are still queued past the clock (a pause for buffering): the first of them counts.
    int64_t offsets[] = {0, frame, 2 * frame, 3 * frame};
    assert(mp_next_frame_due(1000 * MS - 2 * frame + 1, 1000 * MS, frame, offsets, 4) == 1000 * MS - frame);
    assert(mp_next_frame_due(1000 * MS - frame, 1000 * MS, frame, offsets, 4) == 1000 * MS);
    assert(mp_next_frame_due(1000 * MS, 1000 * MS, frame, offsets, 4) == 1000 * MS + frame);
    assert(mp_next_frame_due(0, 1000 * MS, frame, offsets, 4) == 1000 * MS - 3 * frame);
    assert(mp_next_frame_due(1000 * MS, 1000 * MS, -1, offsets, 4) == 1000 * MS);

    // Every frame rate gets the same lead for its first new frame.
    check(250 * MS, 0, frame, 250 * MS - frame);
    check(250 * MS, 0, 20 * MS, 230 * MS);
    check(250 * MS, 0, 16683333, 250 * MS - 16683333);

    // A frame due after the lead needs no delay, and one that is overdue has the whole of it.
    check(250 * MS, 0, 500 * MS, 0);
    check(250 * MS, 0, 250 * MS, 0);
    check(250 * MS, 100 * MS, 60 * MS, 250 * MS);
    // No lead, no delay.
    check(0, 0, frame, 0);

    puts("Start with a lead: the first new frame is due one queue lead after the ask passed");
}
