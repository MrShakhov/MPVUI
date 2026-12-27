#include <assert.h>
#include <stdio.h>

#include "audio_join.h"

int main(void) {
    // The track is read from 1 s before the picture: its audio is no use until it covers the wait.
    assert(!mp_audio_can_join(10, 9.2, 1, false, true, false));
    assert(!mp_audio_can_join(10, 10.9, 1, false, true, false));
    assert(mp_audio_can_join(10, 11, 1, false, true, false));
    // The picture went on meanwhile.
    assert(!mp_audio_can_join(10.5, 11, 1, false, true, false));
    assert(mp_audio_can_join(10, 10, 0, false, true, false));

    // The track has caught up, or was never behind: a live stream gets no further ahead.
    assert(mp_audio_can_join(10, 10.3, 1, false, false, false));
    assert(mp_audio_can_join(10, MP_NOPTS_VALUE, 1, true, false, false));

    // Nothing more comes: the end of the file, or a full cache.
    assert(mp_audio_can_join(10, 10.2, 1, false, true, true));
    assert(mp_audio_can_join(10, MP_NOPTS_VALUE, 1, true, true, true));

    // Without timestamps, any packet will do.
    assert(!mp_audio_can_join(10, MP_NOPTS_VALUE, 1, true, true, false));
    assert(mp_audio_can_join(10, MP_NOPTS_VALUE, 1, false, true, false));
    assert(mp_audio_can_join(MP_NOPTS_VALUE, 5, 1, false, true, false));

    puts("Audio join: the wait counts from the start passed");
    return 0;
}
