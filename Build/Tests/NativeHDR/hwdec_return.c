#include <assert.h>
#include <stdio.h>

#include "hwdec_return.h"

#define H264 MP_HWDEC_RETURN_H264
#define HEVC MP_HWDEC_RETURN_HEVC

static bool idr(enum mp_hwdec_return_codec codec, int length_size, const uint8_t *data, size_t size) {
    return mp_hwdec_return_idr_packet(codec, length_size, data, size);
}

static void nal_length_sizes(void) {
    const uint8_t avcc[] = {1, 0x64, 0, 0x28, 0xff, 0xe1};
    assert(mp_hwdec_return_nal_length_size(H264, avcc, sizeof(avcc)) == 4);
    const uint8_t avcc2[] = {1, 0x64, 0, 0x28, 0xfd};
    assert(mp_hwdec_return_nal_length_size(H264, avcc2, sizeof(avcc2)) == 2);
    uint8_t hvcc[23] = {1};
    hvcc[21] = 0x0f;
    assert(mp_hwdec_return_nal_length_size(HEVC, hvcc, sizeof(hvcc)) == 4);
    // Annex B extradata, missing or short extradata: start codes.
    const uint8_t annexb[] = {0, 0, 0, 1, 0x67};
    assert(mp_hwdec_return_nal_length_size(H264, annexb, sizeof(annexb)) == 0);
    assert(mp_hwdec_return_nal_length_size(H264, NULL, 0) == 0);
    assert(mp_hwdec_return_nal_length_size(HEVC, hvcc, 22) == 0);
}

static void h264_length_prefixed(void) {
    // SEI, then an IDR slice.
    const uint8_t idr_pkt[] = {0, 0, 0, 2, 0x06, 0x80, 0, 0, 0, 2, 0x65, 0x88};
    assert(idr(H264, 4, idr_pkt, sizeof(idr_pkt)));
    // SPS, PPS, recovery-point SEI, then a non-IDR I slice (the files' keyframes).
    const uint8_t open_gop[] = {0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 2, 0x06, 0x06, 0, 0, 0, 2, 0x41, 0x9a};
    assert(!idr(H264, 4, open_gop, sizeof(open_gop)));
    // The first slice decides; a later IDR NAL type does not count.
    const uint8_t slice_first[] = {0, 2, 0x01, 0x9a, 0, 2, 0x65, 0x88};
    assert(!idr(H264, 2, slice_first, sizeof(slice_first)));
    // Truncated or oversized lengths are rejected.
    const uint8_t truncated[] = {0, 0, 0, 9, 0x65, 0x88};
    assert(!idr(H264, 4, truncated, sizeof(truncated)));
    assert(!idr(H264, 4, truncated, 3));
    assert(!idr(H264, 4, truncated, 0));
    // A zero-length NAL is skipped.
    const uint8_t empty_nal[] = {0, 0, 0, 0, 0, 0, 0, 1, 0x65};
    assert(idr(H264, 4, empty_nal, sizeof(empty_nal)));
}

static void h264_annex_b(void) {
    // AUD, SPS, PPS with 4- and 3-byte start codes, then an IDR slice.
    const uint8_t idr_pkt[] = {0, 0, 0, 1, 0x09, 0xf0, 0, 0, 1, 0x67, 0x64, 0, 0, 1, 0x68, 0xee, 0, 0, 0, 1, 0x65, 0x88};
    assert(idr(H264, 0, idr_pkt, sizeof(idr_pkt)));
    const uint8_t p_pkt[] = {0, 0, 0, 1, 0x09, 0xf0, 0, 0, 1, 0x41, 0x9a};
    assert(!idr(H264, 0, p_pkt, sizeof(p_pkt)));
    const uint8_t no_start[] = {0x65, 0x88, 0x84};
    assert(!idr(H264, 0, no_start, sizeof(no_start)));
}

static void hevc(void) {
    // VPS, then IDR_W_RADL.
    const uint8_t idr_w_radl[] = {0, 0, 0, 2, 0x40, 0x01, 0, 0, 0, 2, 0x26, 0x01};
    assert(idr(HEVC, 4, idr_w_radl, sizeof(idr_w_radl)));
    const uint8_t idr_n_lp[] = {0, 0, 1, 0x28, 0x01};
    assert(idr(HEVC, 0, idr_n_lp, sizeof(idr_n_lp)));
    // CRA and BLA are not closed random access points here.
    const uint8_t cra[] = {0, 0, 0, 2, 0x2a, 0x01};
    assert(!idr(HEVC, 4, cra, sizeof(cra)));
    const uint8_t bla[] = {0, 0, 0, 2, 0x20, 0x01};
    assert(!idr(HEVC, 4, bla, sizeof(bla)));
    // Other codecs never return.
    assert(!idr(MP_HWDEC_RETURN_NONE, 4, idr_w_radl, sizeof(idr_w_radl)));
}

static void state_machine(void) {
    struct mp_hwdec_return state = {0};

    // Fallbacks without decode errors or on unsupported codecs do not arm.
    mp_hwdec_return_fallback(&state, false, true);
    assert(!state.armed);
    mp_hwdec_return_fallback(&state, true, false);
    assert(!state.armed);

    // Decode-error fallback arms; only an IDR on software triggers a return.
    mp_hwdec_return_fallback(&state, true, true);
    assert(state.armed);
    assert(!mp_hwdec_return_due(&state, true, false));
    assert(!mp_hwdec_return_due(&state, false, true));
    assert(mp_hwdec_return_due(&state, true, true));
    mp_hwdec_return_started(&state);
    assert(!state.armed && state.pending_frame);
    assert(!mp_hwdec_return_due(&state, true, true));

    // A hardware frame completes the return; a later fallback arms again.
    assert(mp_hwdec_return_frame(&state));
    assert(!mp_hwdec_return_frame(&state));
    mp_hwdec_return_fallback(&state, true, true);
    assert(state.armed && state.failed == 0);

    // A failed return waits for a seek; a seek without one changes nothing.
    struct mp_hwdec_return idle = {0};
    mp_hwdec_return_seek(&idle);
    assert(!idle.armed);
    for (int n = 1; n <= MP_HWDEC_RETURN_MAX_FAILED; n++) {
        mp_hwdec_return_started(&state);
        mp_hwdec_return_fallback(&state, true, true);
        assert(state.failed == n && !state.armed && !state.pending_frame);
        assert(state.wait_for_seek == (n < MP_HWDEC_RETURN_MAX_FAILED));
        mp_hwdec_return_seek(&state);
        assert(state.armed == (n < MP_HWDEC_RETURN_MAX_FAILED));
    }

    // After the limit, new fallbacks and seeks no longer arm.
    mp_hwdec_return_fallback(&state, true, true);
    assert(!state.armed);
    mp_hwdec_return_seek(&state);
    assert(!state.armed);
}

int main(void) {
    nal_length_sizes();
    h264_length_prefixed();
    h264_annex_b();
    hevc();
    state_machine();
    puts("VideoToolbox return at IDR: length sizes, H.264, Annex B, HEVC and return states passed");
    return 0;
}
