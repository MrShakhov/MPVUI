#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "ao_avfoundation_preroll.h"

#define MS INT64_C(1000000)

static void happy_path(void) {
    struct avf_preroll s = {0};
    assert(avf_preroll_step(&s, 0, true, true, false) == AVF_PREROLL_NONE); // idle
    avf_preroll_begin(&s, 1000 * MS);
    assert(avf_preroll_active(&s));
    // Not primed: no preroll even if the item says ready.
    assert(avf_preroll_step(&s, 1050 * MS, false, true, false) == AVF_PREROLL_NONE);
    assert(s.state == AVF_PREROLL_PRIMING);
    assert(avf_preroll_step(&s, 1100 * MS, true, false, false) == AVF_PREROLL_NONE);
    assert(s.state == AVF_PREROLL_WAITING);
    assert(avf_preroll_step(&s, 1200 * MS, true, true, false) == AVF_PREROLL_ISSUE);
    assert(s.state == AVF_PREROLL_PREROLLING);
    // Issued once.
    assert(avf_preroll_step(&s, 1250 * MS, true, true, false) == AVF_PREROLL_NONE);
    assert(avf_preroll_finished(&s, s.generation, true));
    assert(s.state == AVF_PREROLL_PREPARED && avf_preroll_active(&s));
    assert(avf_preroll_step(&s, 9000 * MS, true, true, false) == AVF_PREROLL_NONE);
}

static void parked_then_kick_then_bound(void) {
    struct avf_preroll s = {0};
    avf_preroll_begin(&s, 0);
    assert(avf_preroll_step(&s, 100 * MS, true, false, false) == AVF_PREROLL_NONE);
    assert(avf_preroll_step(&s, 2499 * MS, true, false, false) == AVF_PREROLL_NONE);
    assert(avf_preroll_step(&s, 2500 * MS, true, false, false) == AVF_PREROLL_KICK);
    assert(avf_preroll_step(&s, 2600 * MS, true, false, false) == AVF_PREROLL_NONE); // once
    assert(avf_preroll_step(&s, 4999 * MS, true, false, false) == AVF_PREROLL_NONE);
    assert(avf_preroll_step(&s, 5000 * MS, true, false, false) == AVF_PREROLL_FAIL);
    assert(s.state == AVF_PREROLL_FAILED && !avf_preroll_active(&s));
    assert(strstr(s.failure, "ReadyToPlay"));
    assert(avf_preroll_step(&s, 6000 * MS, true, true, false) == AVF_PREROLL_NONE);
}

static void never_primed(void) {
    struct avf_preroll s = {0};
    avf_preroll_begin(&s, 0);
    // No kick while the stream fills: a seek can't help it.
    assert(avf_preroll_step(&s, 3000 * MS, false, false, false) == AVF_PREROLL_NONE);
    assert(avf_preroll_step(&s, 5000 * MS, false, false, false) == AVF_PREROLL_FAIL);
    assert(strstr(s.failure, "fill"));
}

static void interrupted_and_slow_preroll(void) {
    struct avf_preroll s = {0};
    avf_preroll_begin(&s, 0);
    avf_preroll_step(&s, 10 * MS, true, true, false);
    assert(!avf_preroll_finished(&s, s.generation, false));
    assert(s.state == AVF_PREROLL_FAILED && strstr(s.failure, "interrupted"));

    avf_preroll_begin(&s, 0);
    assert(avf_preroll_step(&s, 10 * MS, true, true, false) == AVF_PREROLL_ISSUE);
    assert(avf_preroll_step(&s, 2009 * MS, true, true, false) == AVF_PREROLL_NONE);
    assert(avf_preroll_step(&s, 2010 * MS, true, true, false) == AVF_PREROLL_FAIL);
}

static void item_failure(void) {
    struct avf_preroll s = {0};
    avf_preroll_begin(&s, 0);
    assert(avf_preroll_step(&s, 10 * MS, false, false, true) == AVF_PREROLL_FAIL);
    assert(s.state == AVF_PREROLL_FAILED);
}

static void seek_restarts(void) {
    // A seek tears the item down and begins again: the first preroll's late
    // completion doesn't count for the second.
    struct avf_preroll s = {0};
    avf_preroll_begin(&s, 0);
    avf_preroll_step(&s, 10 * MS, true, true, false);
    uint64_t first = s.generation;
    avf_preroll_reset(&s);
    assert(s.state == AVF_PREROLL_IDLE);
    avf_preroll_begin(&s, 100 * MS);
    avf_preroll_step(&s, 110 * MS, true, true, false);
    assert(s.state == AVF_PREROLL_PREROLLING);
    assert(avf_preroll_finished(&s, first, false)); // stale: ignored
    assert(s.state == AVF_PREROLL_PREROLLING);
    assert(avf_preroll_finished(&s, s.generation, true));
    assert(s.state == AVF_PREROLL_PREPARED);
    // The bound counts from the new begin.
    struct avf_preroll t = {0};
    avf_preroll_begin(&t, 0);
    avf_preroll_reset(&t);
    avf_preroll_begin(&t, 4000 * MS);
    assert(avf_preroll_step(&t, 8999 * MS, true, false, false) != AVF_PREROLL_FAIL);
    // A begin straight over a running preroll (a new item) also outdates it.
    struct avf_preroll u = {0};
    avf_preroll_begin(&u, 0);
    avf_preroll_step(&u, 10 * MS, true, true, false);
    uint64_t old = u.generation;
    avf_preroll_begin(&u, 20 * MS);
    avf_preroll_step(&u, 30 * MS, true, true, false);
    assert(avf_preroll_finished(&u, old, false));
    assert(u.state == AVF_PREROLL_PREROLLING);
}

int main(void) {
    happy_path();
    parked_then_kick_then_bound();
    never_primed();
    interrupted_and_slow_preroll();
    item_failure();
    seek_restarts();
    puts("AVFoundation passthrough preroll: prepared, parked, unprimed, interrupted, failed and restarted passed");
    return 0;
}
