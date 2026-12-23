#undef NDEBUG
#include <assert.h>
#include <stdio.h>

#include "cache_level.h"

int main(void) {
    // The audio queue has taken 3 s ahead: 0.25 s in the demuxer isn't low.
    assert(mp_cache_level(0.25, 0.25, 5, 3) == 3.25);
    // Video is the short one, and audio the output holds doesn't help it.
    assert(mp_cache_level(0.5, 4, 0.5, 2) == 0.5);
    assert(mp_cache_level(0.25, 0.25, 0.75, 3) == 0.75);
    assert(mp_cache_level(0, 0, 0, 2) == 0);
    // Audio only, or a video stream of unknown length.
    assert(mp_cache_level(0.25, 0.25, -1, 1) == 1.25);
    // No audio in this demuxer, or none held.
    assert(mp_cache_level(0.5, -1, 9, 2) == 0.5);
    assert(mp_cache_level(0.5, 0.5, 9, 0) == 0.5);
    // Never below the demuxer's own count.
    assert(mp_cache_level(6, 1, 2, 1) == 6);

    puts("Cache level: audio the output holds passed");
    return 0;
}
