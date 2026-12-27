#include <assert.h>
#include <stdio.h>

#include "start_lead.h"

#define MS INT64_C(1000000)

int main(void) {
    const int64_t frame = 41708333, lead = 250 * MS, notice = MP_START_NOTICE_NS;

    // Nothing waits in the VO: the first new frame gets the whole lead, whatever the frame rate.
    assert(mp_start_delay(lead, notice, 0) == lead);
    assert(mp_start_delay(lead, notice, frame) == lead - frame);
    assert(mp_start_delay(lead, 2 * 16683333, 16683333) == lead - 16683333);
    // An overdue frame gets no more than that.
    assert(mp_start_delay(lead, notice, -40 * MS) == lead);

    // After a pause soon after a start only some frames wait: the new one still gets its lead.
    assert(mp_start_delay(lead, notice, 160 * MS) == 90 * MS);

    // A lead of frames waits, or more: only their notice is left.
    assert(mp_start_delay(lead, notice, 170 * MS) == notice);
    assert(mp_start_delay(lead, notice, lead) == notice);
    assert(mp_start_delay(lead, notice, lead + frame) == notice);

    // The notice is never longer than the lead. No lead, no delay.
    assert(mp_start_delay(50 * MS, notice, 50 * MS) == 50 * MS);
    assert(mp_start_delay(0, notice, frame) == 0);

    puts("Start delay: a lead for the first new frame, a notice for those that wait passed");
}
