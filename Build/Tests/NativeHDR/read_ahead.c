#undef NDEBUG
#include <assert.h>
#include <stdio.h>

#include "ao_read_ahead.h"

#define MS(x) ((int64_t)(x) * 1000000)

int main(void) {
    // A full read ends where the output said. A short one ends earlier by the
    // samples it didn't get, down to where the read before it ended.
    assert(ao_read_end_ns(MS(2000), 4800, 4800, 48000) == MS(2000));
    assert(ao_read_end_ns(MS(2000), 4800, 1200, 48000) == MS(1925));
    assert(ao_read_end_ns(MS(2000), 4800, 0, 48000) == MS(1900));

    // With audio queued in the device, a short read isn't an underrun until
    // that has played, at the stream's end too.
    assert(!ao_short_read_underruns(true, MS(100), MS(1925)));
    assert(!ao_short_read_underruns(true, MS(1925) - 1, MS(1925)));
    assert(ao_short_read_underruns(true, MS(1925), MS(1925)));
    // Outputs that read just in time have nothing else to play.
    assert(ao_short_read_underruns(false, MS(100), MS(1925)));

    puts("Read ahead: end of short reads and underruns passed");
    return 0;
}
